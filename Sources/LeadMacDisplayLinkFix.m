#import "LeadMacDisplayLinkFix.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#if !__has_feature(objc_arc)
#error "LeadMac requires ARC (-fobjc-arc)"
#endif

static void (*sLogFn)(NSString *message) = NULL;
static atomic_bool sLoggedFirstActivation = false;

static Class sCADisplayLinkClass = Nil;
static SEL sSelDLWithTarget = NULL;
static SEL sSelDisplayLinkDidFire = NULL;
static SEL sSelAddToRunLoop = NULL;
static SEL sSelIsPaused = NULL;
static SEL sSelSetPaused = NULL;
static SEL sSelInvalidate = NULL;

static Ivar sIvarUnderlying = NULL;
static Ivar sIvarForwarder = NULL;
static Ivar sIvarHandler = NULL;
static Ivar sIvarRunLoop = NULL;
static Ivar sIvarRunLoopModes = NULL;
static Ivar sIvarFwdDisplayLink = NULL;
static ptrdiff_t sOffsetLock = 0;
static ptrdiff_t sOffsetClientPaused = 0;
static ptrdiff_t sOffsetProviderPaused = 0;
static ptrdiff_t sOffsetForwarderDisplayLink = 0;
static BOOL sForwarderDisplayLinkIsWeak = NO;

static void (*sOrigAddToRunLoop)(id, SEL, NSRunLoop *, NSRunLoopMode) = NULL;
static void (*sOrigSetPaused)(id, SEL, BOOL) = NULL;
static void (*sOrigProviderDidUpdate)(id, SEL, id) = NULL;
static void (*sOrigDisplayAvailDidChange)(id, SEL, id) = NULL;
static void (*sOrigCADLInvalidate)(id, SEL) = NULL;

static const void *kLeadFallbackDLMarkerKey = &kLeadFallbackDLMarkerKey;
static const void *kLeadFallbackDLInvalidatedKey = &kLeadFallbackDLInvalidatedKey;

static void LeadDLFixLog(NSString *msg) {
    void (*fn)(NSString *) = sLogFn;
    if (fn && msg) {
        fn(msg);
    }
}

static BOOL LeadIsObjectEncoding(const char *enc) {
    return enc != NULL && enc[0] == '@';
}

static BOOL LeadIsBlockEncoding(const char *enc) {
    return enc != NULL && enc[0] == '@' && enc[1] == '?';
}

static BOOL LeadIsBoolEncoding(const char *enc) {
    return enc != NULL && ((enc[0] == 'c' || enc[0] == 'B') && enc[1] == '\0');
}

static BOOL LeadIsUnfairLockEncoding(const char *enc) {
    if (enc == NULL) return NO;
    return strncmp(enc, "{os_unfair_lock_s=", 18) == 0;
}

// Decode ObjC runtime nibble-encoded strong/weak ivar layout for `cls`.
// Each non-zero byte encodes (high nibble = words skipped, low nibble = words marked),
// starting from superclass instance size rounded up to sizeof(void *).
static BOOL LeadLayoutContainsOffset(Class cls, const uint8_t * _Nullable layout, ptrdiff_t targetOffset) {
    if (!cls || !layout || targetOffset < 0) return NO;
    const size_t ptrSize = sizeof(void *);
    Class superCls = class_getSuperclass(cls);
    size_t superSize = superCls ? class_getInstanceSize(superCls) : 0;
    size_t cursor = (superSize + ptrSize - 1) & ~(ptrSize - 1);
    size_t target = (size_t)targetOffset;
    if (target < cursor || (target % ptrSize) != 0) {
        return NO;
    }
    for (const uint8_t *p = layout; *p != 0; p++) {
        uint8_t skip = (uint8_t)((*p >> 4) & 0x0F);
        uint8_t scan = (uint8_t)(*p & 0x0F);
        cursor += (size_t)skip * ptrSize;
        size_t scanEnd = cursor + (size_t)scan * ptrSize;
        if (target >= cursor && target < scanEnd) {
            return YES;
        }
        cursor = scanEnd;
    }
    return NO;
}

static BOOL LeadReadBoolAtOffset(id obj, ptrdiff_t offset) {
    const unsigned char *ptr = (const unsigned char *)(__bridge const void *)obj + offset;
    return (*ptr) != 0;
}

static os_unfair_lock_t LeadLockPtr(id obj) {
    return (os_unfair_lock_t)(void *)((char *)(__bridge void *)obj + sOffsetLock);
}

static id LeadLoadForwarderDisplayLink(id forwarder) {
    if (!forwarder) return nil;
    if (sForwarderDisplayLinkIsWeak) {
        __weak id *slot = (__weak id *)(void *)((char *)(__bridge void *)forwarder + sOffsetForwarderDisplayLink);
        return *slot;
    }
    return sIvarFwdDisplayLink ? object_getIvar(forwarder, sIvarFwdDisplayLink) : nil;
}

static void LeadSyncUnderlyingDisplayLink(id nsDisplayLink) {
    if (!nsDisplayLink || !sCADisplayLinkClass) return;

    os_unfair_lock_t lock = LeadLockPtr(nsDisplayLink);

    id forwarder = nil;
    BOOL needCreate = NO;

    os_unfair_lock_lock(lock);
    id handler = object_getIvar(nsDisplayLink, sIvarHandler);
    if (handler != nil) {
        id existing = object_getIvar(nsDisplayLink, sIvarUnderlying);
        if (existing != nil) {
            // Strictly self-gating: never touch native Metal CADisplayLink instances.
            if (objc_getAssociatedObject(existing, kLeadFallbackDLMarkerKey) == nil) {
                os_unfair_lock_unlock(lock);
                return;
            }
            // AppKit may invalidate _underlyingDisplayLink during window hide/move
            // without clearing the ivar when recreation fails. Drop dead fallback
            // and fall through to recreate when active again.
            if (objc_getAssociatedObject(existing, kLeadFallbackDLInvalidatedKey) != nil) {
                object_setIvar(nsDisplayLink, sIvarUnderlying, nil);
            } else {
                id rl = object_getIvar(nsDisplayLink, sIvarRunLoop);
                id rawModes = object_getIvar(nsDisplayLink, sIvarRunLoopModes);
                BOOL hasModes = [rawModes isKindOfClass:[NSSet class]] && [(NSSet *)rawModes count] > 0;
                BOOL cp = LeadReadBoolAtOffset(nsDisplayLink, sOffsetClientPaused);
                BOOL pp = LeadReadBoolAtOffset(nsDisplayLink, sOffsetProviderPaused);
                BOOL wantPaused = (cp || pp || rl == nil || !hasModes);
                BOOL curPaused = ((BOOL (*)(id, SEL))objc_msgSend)(existing, sSelIsPaused);
                if (curPaused != wantPaused) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(existing, sSelSetPaused, wantPaused);
                }
                os_unfair_lock_unlock(lock);
                return;
            }
        }

        id rl = object_getIvar(nsDisplayLink, sIvarRunLoop);
        id rawModes = object_getIvar(nsDisplayLink, sIvarRunLoopModes);
        BOOL hasModes = [rawModes isKindOfClass:[NSSet class]] && [(NSSet *)rawModes count] > 0;
        BOOL cp = LeadReadBoolAtOffset(nsDisplayLink, sOffsetClientPaused);
        BOOL pp = LeadReadBoolAtOffset(nsDisplayLink, sOffsetProviderPaused);
        if (!cp && !pp && rl != nil && hasModes) {
            forwarder = object_getIvar(nsDisplayLink, sIvarForwarder);
            needCreate = (forwarder != nil);
        }
    }
    os_unfair_lock_unlock(lock);

    if (!needCreate) {
        return;
    }

    // Native _NSDisplayLink failed to create CADisplayLink for CGDirectDisplayID.
    // Instantiate QuartzCore's default CADisplayLink targeting AppKit's own forwarder.
    id created = ((id (*)(id, SEL, id, SEL))objc_msgSend)(
        sCADisplayLinkClass, sSelDLWithTarget, forwarder, sSelDisplayLinkDidFire);
    if (!created) {
        return;
    }
    objc_setAssociatedObject(created, kLeadFallbackDLMarkerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BOOL installed = NO;

    os_unfair_lock_lock(lock);
    if (object_getIvar(nsDisplayLink, sIvarHandler) != nil &&
        object_getIvar(nsDisplayLink, sIvarUnderlying) == nil) {
        BOOL cp = LeadReadBoolAtOffset(nsDisplayLink, sOffsetClientPaused);
        BOOL pp = LeadReadBoolAtOffset(nsDisplayLink, sOffsetProviderPaused);
        NSRunLoop *rl = object_getIvar(nsDisplayLink, sIvarRunLoop);
        id rawModes = object_getIvar(nsDisplayLink, sIvarRunLoopModes);
        if (!cp && !pp && rl != nil && [rawModes isKindOfClass:[NSSet class]] && [(NSSet *)rawModes count] > 0) {
            object_setIvar(nsDisplayLink, sIvarUnderlying, created);
            for (NSRunLoopMode mode in (NSSet *)rawModes) {
                ((void (*)(id, SEL, id, id))objc_msgSend)(created, sSelAddToRunLoop, rl, mode);
            }
            installed = YES;
        }
    }
    os_unfair_lock_unlock(lock);

    if (installed) {
        if (!atomic_exchange(&sLoggedFirstActivation, true)) {
            LeadDLFixLog(@"DisplayLink fix activated: fallback CADisplayLink attached to _NSDisplayLink");
        }
    } else {
        ((void (*)(id, SEL))objc_msgSend)(created, sSelInvalidate);
    }
}

static void LeadHookedAddToRunLoop(id self, SEL _cmd, NSRunLoop *runLoop, NSRunLoopMode mode) {
    sOrigAddToRunLoop(self, _cmd, runLoop, mode);
    LeadSyncUnderlyingDisplayLink(self);
}

static void LeadHookedSetPaused(id self, SEL _cmd, BOOL paused) {
    sOrigSetPaused(self, _cmd, paused);
    LeadSyncUnderlyingDisplayLink(self);
}

static void LeadHookedProviderDidUpdate(id self, SEL _cmd, id provider) {
    sOrigProviderDidUpdate(self, _cmd, provider);
    id dl = LeadLoadForwarderDisplayLink(self);
    if (dl) {
        LeadSyncUnderlyingDisplayLink(dl);
    }
}

static void LeadHookedDisplayAvailDidChange(id self, SEL _cmd, id note) {
    sOrigDisplayAvailDidChange(self, _cmd, note);
    id dl = LeadLoadForwarderDisplayLink(self);
    if (dl) {
        LeadSyncUnderlyingDisplayLink(dl);
    }
}

static void LeadHookedCADLInvalidate(id self, SEL _cmd) {
    if (objc_getAssociatedObject(self, kLeadFallbackDLMarkerKey) != nil) {
        objc_setAssociatedObject(self, kLeadFallbackDLInvalidatedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    sOrigCADLInvalidate(self, _cmd);
}

void LeadMacInstallDisplayLinkFix(void (* _Nullable logFn)(NSString *message)) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLogFn = logFn;

        const char *disableEnv = getenv("LEADMAC_DISABLE_DISPLAYLINK_FIX");
        if (disableEnv && strcmp(disableEnv, "1") == 0) {
            LeadDLFixLog(@"DisplayLink fix disabled via LEADMAC_DISABLE_DISPLAYLINK_FIX=1");
            return;
        }

        Class nsdlCls = objc_getClass("_NSDisplayLink");
        Class fwdCls = objc_getClass("_NSDisplayLinkForwarder");
        Class cadlCls = objc_getClass("CADisplayLink");
        if (!nsdlCls || !fwdCls || !cadlCls) {
            LeadDLFixLog(@"DisplayLink fix skipped: required classes missing");
            return;
        }

        SEL selAdd = @selector(addToRunLoop:forMode:);
        SEL selSetPaused = @selector(setPaused:);
        SEL selIsPaused = @selector(isPaused);
        SEL selInvalidate = @selector(invalidate);
        SEL selDLWithTarget = sel_registerName("displayLinkWithTarget:selector:");
        SEL selDidFire = sel_registerName("displayLinkDidFire:");
        SEL selProviderUpdate = sel_registerName("providerDidUpdate:");
        SEL selDisplayAvail = sel_registerName("displayAvailabilityDidChange:");

        Method mAdd = class_getInstanceMethod(nsdlCls, selAdd);
        Method mSetPaused = class_getInstanceMethod(nsdlCls, selSetPaused);
        Method mProvUpdate = class_getInstanceMethod(fwdCls, selProviderUpdate);
        Method mDispAvail = class_getInstanceMethod(fwdCls, selDisplayAvail);
        Method mDidFire = class_getInstanceMethod(fwdCls, selDidFire);
        Method mCADLFactory = class_getClassMethod(cadlCls, selDLWithTarget);
        Method mCADLAdd = class_getInstanceMethod(cadlCls, selAdd);
        Method mCADLIsPaused = class_getInstanceMethod(cadlCls, selIsPaused);
        Method mCADLSetPaused = class_getInstanceMethod(cadlCls, selSetPaused);
        Method mCADLInvalidate = class_getInstanceMethod(cadlCls, selInvalidate);

        if (!mAdd || !mSetPaused || !mProvUpdate || !mDispAvail || !mDidFire ||
            !mCADLFactory || !mCADLAdd || !mCADLIsPaused || !mCADLSetPaused || !mCADLInvalidate) {
            LeadDLFixLog(@"DisplayLink fix skipped: required methods missing");
            return;
        }

        Ivar ivUnderlying = class_getInstanceVariable(nsdlCls, "_underlyingDisplayLink");
        Ivar ivForwarder = class_getInstanceVariable(nsdlCls, "_forwarder");
        Ivar ivHandler = class_getInstanceVariable(nsdlCls, "_handler");
        Ivar ivRunLoop = class_getInstanceVariable(nsdlCls, "_runLoop");
        Ivar ivRunLoopModes = class_getInstanceVariable(nsdlCls, "_runLoopModes");
        Ivar ivLock = class_getInstanceVariable(nsdlCls, "_lock");
        Ivar ivClientPaused = class_getInstanceVariable(nsdlCls, "_clientPaused");
        Ivar ivProviderPaused = class_getInstanceVariable(nsdlCls, "_providerPaused");
        Ivar ivFwdDL = class_getInstanceVariable(fwdCls, "_displayLink");

        if (!ivUnderlying || !ivForwarder || !ivHandler || !ivRunLoop || !ivRunLoopModes ||
            !ivLock || !ivClientPaused || !ivProviderPaused || !ivFwdDL) {
            LeadDLFixLog(@"DisplayLink fix skipped: required ivars missing");
            return;
        }

        if (!LeadIsObjectEncoding(ivar_getTypeEncoding(ivUnderlying)) ||
            !LeadIsObjectEncoding(ivar_getTypeEncoding(ivForwarder)) ||
            !LeadIsBlockEncoding(ivar_getTypeEncoding(ivHandler)) ||
            !LeadIsObjectEncoding(ivar_getTypeEncoding(ivRunLoop)) ||
            !LeadIsObjectEncoding(ivar_getTypeEncoding(ivRunLoopModes)) ||
            !LeadIsUnfairLockEncoding(ivar_getTypeEncoding(ivLock)) ||
            !LeadIsBoolEncoding(ivar_getTypeEncoding(ivClientPaused)) ||
            !LeadIsBoolEncoding(ivar_getTypeEncoding(ivProviderPaused)) ||
            !LeadIsObjectEncoding(ivar_getTypeEncoding(ivFwdDL))) {
            LeadDLFixLog(@"DisplayLink fix skipped: ivar type encoding mismatch");
            return;
        }

        // Verify _NSDisplayLink strong/weak ivar layout: all 5 accessed object ivars
        // must be strong (especially _underlyingDisplayLink) and none may be weak.
        const uint8_t *nsdlStrongLayout = class_getIvarLayout(nsdlCls);
        const uint8_t *nsdlWeakLayout = class_getWeakIvarLayout(nsdlCls);
        Ivar strongRequiredIvars[] = { ivUnderlying, ivForwarder, ivHandler, ivRunLoop, ivRunLoopModes };
        if (nsdlStrongLayout == NULL) {
            LeadDLFixLog(@"DisplayLink fix skipped: _NSDisplayLink strong ivar layout missing");
            return;
        }
        for (size_t i = 0; i < sizeof(strongRequiredIvars) / sizeof(strongRequiredIvars[0]); i++) {
            ptrdiff_t off = ivar_getOffset(strongRequiredIvars[i]);
            if (!LeadLayoutContainsOffset(nsdlCls, nsdlStrongLayout, off) ||
                LeadLayoutContainsOffset(nsdlCls, nsdlWeakLayout, off)) {
                LeadDLFixLog(@"DisplayLink fix skipped: _NSDisplayLink strong/weak ivar layout mismatch");
                return;
            }
        }

        // Verify _NSDisplayLinkForwarder._displayLink exact ownership bit.
        const uint8_t *fwdWeakLayout = class_getWeakIvarLayout(fwdCls);
        const uint8_t *fwdStrongLayout = class_getIvarLayout(fwdCls);
        ptrdiff_t fwdOffset = ivar_getOffset(ivFwdDL);
        BOOL fwdInWeak = LeadLayoutContainsOffset(fwdCls, fwdWeakLayout, fwdOffset);
        BOOL fwdInStrong = LeadLayoutContainsOffset(fwdCls, fwdStrongLayout, fwdOffset);
        if (fwdInWeak == fwdInStrong) {
            LeadDLFixLog(@"DisplayLink fix skipped: _NSDisplayLinkForwarder ivar ownership ambiguous");
            return;
        }
        sForwarderDisplayLinkIsWeak = fwdInWeak;

        sCADisplayLinkClass = cadlCls;
        sSelDLWithTarget = selDLWithTarget;
        sSelDisplayLinkDidFire = selDidFire;
        sSelAddToRunLoop = selAdd;
        sSelIsPaused = selIsPaused;
        sSelSetPaused = selSetPaused;
        sSelInvalidate = selInvalidate;

        sIvarUnderlying = ivUnderlying;
        sIvarForwarder = ivForwarder;
        sIvarHandler = ivHandler;
        sIvarRunLoop = ivRunLoop;
        sIvarRunLoopModes = ivRunLoopModes;
        sIvarFwdDisplayLink = ivFwdDL;
        sOffsetLock = ivar_getOffset(ivLock);
        sOffsetClientPaused = ivar_getOffset(ivClientPaused);
        sOffsetProviderPaused = ivar_getOffset(ivProviderPaused);
        sOffsetForwarderDisplayLink = fwdOffset;

        // Capture original IMPs before swapping so concurrent callers never observe NULL.
        sOrigAddToRunLoop = (void (*)(id, SEL, NSRunLoop *, NSRunLoopMode))method_getImplementation(mAdd);
        sOrigSetPaused = (void (*)(id, SEL, BOOL))method_getImplementation(mSetPaused);
        sOrigProviderDidUpdate = (void (*)(id, SEL, id))method_getImplementation(mProvUpdate);
        sOrigDisplayAvailDidChange = (void (*)(id, SEL, id))method_getImplementation(mDispAvail);
        sOrigCADLInvalidate = (void (*)(id, SEL))method_getImplementation(mCADLInvalidate);

        method_setImplementation(mAdd, (IMP)LeadHookedAddToRunLoop);
        method_setImplementation(mSetPaused, (IMP)LeadHookedSetPaused);
        method_setImplementation(mProvUpdate, (IMP)LeadHookedProviderDidUpdate);
        method_setImplementation(mDispAvail, (IMP)LeadHookedDisplayAvailDidChange);
        method_setImplementation(mCADLInvalidate, (IMP)LeadHookedCADLInvalidate);

        LeadDLFixLog(@"DisplayLink fix installed (self-gating _NSDisplayLink -> CADisplayLink)");
    });
}
