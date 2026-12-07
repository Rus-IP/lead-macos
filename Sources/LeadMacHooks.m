#if !__has_feature(objc_arc)
#error "LeadMac requires ARC (-fobjc-arc)"
#endif

#import "LeadMacHooks.h"
#import "LeadMacGhostLogic.h"
#import "LeadMacUI.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

// Minimal forward declarations matching SharedCore.framework MTProtoKit ABI
@interface LeadMTRequestResponseInfo : NSObject
- (instancetype)initWithNetworkType:(int32_t)networkType
                          timestamp:(NSTimeInterval)timestamp
                           duration:(NSTimeInterval)duration;
@end

@interface LeadMTRequest : NSObject
@property (nonatomic, strong, readonly) NSData *payload;
@property (nonatomic, copy, nullable) void (^completed)(id boxedResponse, id info, id error);
@property (nonatomic, strong, readonly) id (^responseParser)(NSData *);
- (void)setPayload:(NSData *)payload
          metadata:(id)metadata
     shortMetadata:(id)shortMetadata
    responseParser:(id (^)(NSData *))responseParser;
@end

@interface LeadMTRequestMessageService : NSObject
- (void)addRequest:(id)request;
@end

@interface LeadPendingFakeDecision : NSObject
@property (nonatomic, strong) LeadMacDecision *decision;
@property (nonatomic, copy, nullable) NSData *pendingReadPayload;
@end

@implementation LeadPendingFakeDecision
@end

@interface LeadPendingReadEntry : NSObject
@property (nonatomic, copy) NSData *payload;
@property (nonatomic, assign) int32_t functionID;
@property (nonatomic, assign) CFAbsoluteTime timestamp;
@end

@implementation LeadPendingReadEntry
@end

@interface LeadPendingReadBucket : NSObject
@property (nonatomic, strong) NSMutableArray<LeadPendingReadEntry *> *entries;
@property (nonatomic, assign) CFAbsoluteTime lastUpdated;
@end

@implementation LeadPendingReadBucket
@end

@interface LeadWeakBox : NSObject
@property (nonatomic, weak) id value;
@end

@implementation LeadWeakBox
@end

static NSString *const kLeadReadOnReplyMarker = @"LeadReadOnReply";
static const void *kLeadDecisionKey = &kLeadDecisionKey;
static const void *kLeadFunctionIDKey = &kLeadFunctionIDKey;
static const void *kLeadSparkleUserDriverKey = &kLeadSparkleUserDriverKey;

static const off_t kLeadMaxLogFileSize = 2 * 1024 * 1024; // 2 MiB
static const CFAbsoluteTime kLeadPendingReadTTL = 86400.0; // 24 hours

static atomic_llong sLeadTotalRequests = 0;
static atomic_llong sLeadBlockedRequests = 0;
static atomic_llong sLeadRewrittenRequests = 0;
static atomic_long sLeadMarkCounter = 0;
static atomic_int sLeadPendingReadCount = 0;

static BOOL LeadEnvFlagEnabled(const char *name) {
    const char *val = getenv(name);
    return val != NULL && val[0] != '\0' && val[0] != '0';
}

static BOOL LeadDiagGhostEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enabled = LeadEnvFlagEnabled("LEADMAC_DIAG_GHOST");
    });
    return enabled;
}

static BOOL LeadDiagUnmatchedEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enabled = LeadEnvFlagEnabled("LEADMAC_DIAG_UNMATCHED");
    });
    return enabled;
}

static BOOL LeadProbeOnlyEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enabled = LeadEnvFlagEnabled("LEADMAC_PROBE_ONLY");
    });
    return enabled;
}

static BOOL LeadIsReadOnReplyMarker(id metadata) {
    if (metadata == kLeadReadOnReplyMarker) return YES;
    return [metadata isKindOfClass:[NSString class]] &&
           [(NSString *)metadata isEqualToString:kLeadReadOnReplyMarker];
}

// Pending blocked read payloads per peerKey for Read on Reply
static NSMutableDictionary<NSString *, LeadPendingReadBucket *> *sPendingReads = nil;
static NSObject *LeadPendingReadsLock(void) {
    static NSObject *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSObject alloc] init];
    });
    return lock;
}

static void LeadClearPendingReadsIfDisabled(void) {
    LeadMacConfig cfg = LeadMacLoadConfig(nil);
    if (cfg.ghostEnabled && cfg.readOnReply && cfg.hideReadMessages) return;
    @synchronized (LeadPendingReadsLock()) {
        [sPendingReads removeAllObjects];
        atomic_store_explicit(&sLeadPendingReadCount, 0, memory_order_release);
    }
}

static void LeadRememberPendingRead(NSString *peerKey, NSData *payload, int32_t functionID) {
    if (!peerKey.length || payload.length < 8) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized (LeadPendingReadsLock()) {
        if (!sPendingReads) {
            sPendingReads = [NSMutableDictionary dictionary];
        }
        // Cap distinct chats to avoid unbounded growth in long sessions; evict oldest by timestamp
        if (!sPendingReads[peerKey] && sPendingReads.count >= 256) {
            NSString *evictKey = nil;
            CFAbsoluteTime oldestTS = 0.0;
            for (NSString *candidateKey in sPendingReads) {
                LeadPendingReadBucket *candidate = sPendingReads[candidateKey];
                if (!evictKey || candidate.lastUpdated < oldestTS) {
                    evictKey = candidateKey;
                    oldestTS = candidate.lastUpdated;
                }
            }
            if (evictKey) {
                [sPendingReads removeObjectForKey:evictKey];
            }
        }
        LeadPendingReadBucket *bucket = sPendingReads[peerKey];
        if (!bucket) {
            bucket = [[LeadPendingReadBucket alloc] init];
            bucket.entries = [NSMutableArray array];
            sPendingReads[peerKey] = bucket;
        }
        NSMutableArray<LeadPendingReadEntry *> *entries = bucket.entries;
        for (NSInteger i = (NSInteger)entries.count - 1; i >= 0; i--) {
            if (entries[(NSUInteger)i].functionID == functionID) {
                [entries removeObjectAtIndex:(NSUInteger)i];
            }
        }
        LeadPendingReadEntry *entry = [[LeadPendingReadEntry alloc] init];
        entry.payload = payload;
        entry.functionID = functionID;
        entry.timestamp = now;
        [entries addObject:entry];
        bucket.lastUpdated = now;
        atomic_store_explicit(&sLeadPendingReadCount, (int)sPendingReads.count, memory_order_release);
    }
}

static NSArray<NSData *> *LeadTakePendingReads(NSString *peerKey) {
    if (!peerKey.length || atomic_load_explicit(&sLeadPendingReadCount, memory_order_acquire) == 0) {
        return @[];
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized (LeadPendingReadsLock()) {
        LeadPendingReadBucket *bucket = sPendingReads[peerKey];
        if (!bucket) return @[];
        [sPendingReads removeObjectForKey:peerKey];
        atomic_store_explicit(&sLeadPendingReadCount, (int)sPendingReads.count, memory_order_release);

        NSMutableArray<NSData *> *fresh = [NSMutableArray arrayWithCapacity:bucket.entries.count];
        for (LeadPendingReadEntry *entry in bucket.entries) {
            if ((now - entry.timestamp) <= kLeadPendingReadTTL) {
                [fresh addObject:entry.payload];
            }
        }
        return fresh;
    }
}

NSString *LeadMacLogFilePath(void) {
    static NSString *path;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *envPath = getenv("LEADMAC_LOG_PATH");
        if (envPath && envPath[0] != '\0') {
            path = [NSString stringWithUTF8String:envPath];
            return;
        }
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/LeadMac"];
        NSError *err = nil;
        if ([[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&err]) {
            path = [dir stringByAppendingPathComponent:@"leadmac.log"];
        } else {
            path = @"/tmp/leadmac.log";
        }
    });
    return path;
}

static dispatch_queue_t LeadMacLogQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_autorelease_frequency(
            DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
        q = dispatch_queue_create("ru.leadmac.log", attr);
    });
    return q;
}

static dispatch_queue_t LeadMacCompletionQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_autorelease_frequency(
            DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
        q = dispatch_queue_create("ru.leadmac.completion", attr);
    });
    return q;
}

// Accessed exclusively on LeadMacLogQueue
static int sLogFD = -1;
static off_t sLogFileSize = 0;

static int LeadEnsureLogFDOnQueue(void) {
    NSString *logPath = LeadMacLogFilePath();
    const char *cpath = logPath.fileSystemRepresentation;
    if (!cpath) return -1;

    if (sLogFD < 0) {
        sLogFD = open(cpath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
        if (sLogFD < 0) return -1;
        struct stat st;
        sLogFileSize = (fstat(sLogFD, &st) == 0) ? st.st_size : 0;
    }

    if (sLogFileSize >= kLeadMaxLogFileSize) {
        close(sLogFD);
        sLogFD = -1;
        sLogFileSize = 0;
        NSString *rotatedPath = [logPath stringByAppendingString:@".1"];
        const char *crotated = rotatedPath.fileSystemRepresentation;
        if (crotated) {
            (void)rename(cpath, crotated);
        }
        sLogFD = open(cpath, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0644);
        if (sLogFD < 0) return -1;
        sLogFileSize = 0;
    }

    return sLogFD;
}

void LeadMacLog(NSString *tag, NSString *message, BOOL sync) {
    NSString *tagCopy = [tag copy];
    NSString *msgCopy = [message copy];
    BOOL probeOnly = LeadProbeOnlyEnabled();

    dispatch_block_t writeBlock = ^{
        struct timeval tv;
        gettimeofday(&tv, NULL);
        struct tm tmBuf;
        localtime_r(&tv.tv_sec, &tmBuf);
        char ts[32];
        snprintf(ts, sizeof(ts), "%04d-%02d-%02d %02d:%02d:%02d.%03d",
                 tmBuf.tm_year + 1900, tmBuf.tm_mon + 1, tmBuf.tm_mday,
                 tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec, (int)(tv.tv_usec / 1000));

        NSString *stamped = [NSString stringWithFormat:@"%s [%@] %@\n", ts, tagCopy, msgCopy];
        NSData *data = [stamped dataUsingEncoding:NSUTF8StringEncoding];

        int fd = LeadEnsureLogFDOnQueue();
        if (fd < 0) {
            NSLog(@"[%@] %@", tagCopy, msgCopy);
            return;
        }
        if (probeOnly) {
            NSLog(@"[%@] %@", tagCopy, msgCopy);
        }
        if (!data || data.length == 0) return;

        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t remaining = (size_t)data.length;
        while (remaining > 0) {
            ssize_t written = write(fd, bytes, remaining);
            if (written < 0) {
                if (errno == EINTR) continue;
                close(sLogFD);
                sLogFD = -1;
                sLogFileSize = 0;
                break;
            }
            if (written == 0) break;
            bytes += written;
            remaining -= (size_t)written;
            sLogFileSize += (off_t)written;
        }
    };

    if (sync) {
        dispatch_sync(LeadMacLogQueue(), writeBlock);
    } else {
        dispatch_async(LeadMacLogQueue(), writeBlock);
    }
}

NSInteger LeadMacWriteBugMark(void) {
    long n = atomic_fetch_add(&sLeadMarkCounter, 1) + 1;
    LeadMacLog(@"LeadMacDiag:mark", [NSString stringWithFormat:@"%ld", n], NO);
    return (NSInteger)n;
}

static BOOL LeadStringLooksRelevant(NSString *str) {
    if (!str.length) return NO;
    static NSArray<NSString *> *needles;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        needles = @[
            @"updatestatus",
            @"typing",
            @"readhistory",
            @"readdiscussion",
            @"readmessagecontents",
            @"readstories",
            @"incrementstoryviews",
            @"sponsored",
            @"screenshot",
            @"forwardmessages",
            @"sendmessage",
            @"sendmedia",
            @"sendmultimedia",
            @"sendinlinebotresult"
        ];
    });
    for (NSString *needle in needles) {
        if ([str rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static BOOL LeadMetadataLooksRelevant(id metadata, id shortMetadata) {
    if ([shortMetadata isKindOfClass:[NSString class]] && LeadStringLooksRelevant((NSString *)shortMetadata)) {
        return YES;
    }
    if ([metadata isKindOfClass:[NSString class]] && LeadStringLooksRelevant((NSString *)metadata)) {
        return YES;
    }
    return NO;
}

// Original IMP storage
static void (*sOrigSetPayloadIMP)(id, SEL, NSData *, id, id, id (^)(NSData *));
static void (*sOrigAddRequestIMP)(id, SEL, id);
typedef id (*LeadInitDeviceModelIMP)(__attribute__((ns_consumed)) id, SEL, NSString *) __attribute__((ns_returns_retained));
static LeadInitDeviceModelIMP sOrigInitDeviceModelIMP;
typedef id (*LeadSparkleInitIMP)(__attribute__((ns_consumed)) id, SEL, NSBundle *, NSBundle *, id, id) __attribute__((ns_returns_retained));
static LeadSparkleInitIMP sOrigSparkleInitIMP;

__attribute__((ns_returns_retained))
static id LeadSwizzledSparkleInit(__attribute__((ns_consumed)) id self,
                                  SEL _cmd,
                                  NSBundle *hostBundle,
                                  NSBundle *applicationBundle,
                                  id userDriver,
                                  id delegate) {
    id updater = sOrigSparkleInitIMP(self, _cmd, hostBundle, applicationBundle, userDriver, delegate);
    if (updater && userDriver) {
        LeadWeakBox *box = [[LeadWeakBox alloc] init];
        box.value = userDriver;
        objc_setAssociatedObject(updater, kLeadSparkleUserDriverKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return updater;
}

static BOOL LeadSwizzledSparkleStartUpdater(__unused id self,
                                            __unused SEL _cmd,
                                            __unused NSError *__autoreleasing *outError) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LeadMacLog(@"LeadMac", @"Sparkle SPUUpdater neutralized (updates disabled in patched build)", NO);
    });
    return YES;
}

static void LeadSwizzledSparkleCheckForUpdates(id self, __unused SEL _cmd) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LeadMacLog(@"LeadMac", @"Blocked Sparkle update check", NO);
    });
    LeadWeakBox *box = objc_getAssociatedObject(self, kLeadSparkleUserDriverKey);
    id userDriver = box.value;
    SEL notFoundSel = @selector(showUpdateNotFoundWithError:acknowledgement:);
    if (userDriver && [userDriver respondsToSelector:notFoundSel]) {
        NSError *noUpdateErr = [NSError errorWithDomain:@"SUSparkleErrorDomain"
                                                   code:1001
                                               userInfo:@{
                                                   NSLocalizedDescriptionKey: @"Updates are disabled in Telegram-Lead."
                                               }];
        dispatch_async(dispatch_get_main_queue(), ^{
            void (*sendMsg)(id, SEL, NSError *, void (^)(void)) =
                (void (*)(id, SEL, NSError *, void (^)(void)))objc_msgSend;
            sendMsg(userDriver, notFoundSel, noUpdateErr, ^{});
        });
    }
}

static void LeadSwizzledSparkleNoOpVoid(__unused id self, __unused SEL _cmd) {
}

static void LeadSwizzledSparkleNoOpBool(__unused id self, __unused SEL _cmd, __unused BOOL flag) {
}

static BOOL LeadSwizzledSparkleReturnNO(__unused id self, __unused SEL _cmd) {
    return NO;
}

static id LeadSwizzledSparkleReturnNil(__unused id self, __unused SEL _cmd) {
    return nil;
}

__attribute__((ns_returns_retained))
static id LeadSwizzledInitDeviceModel(__attribute__((ns_consumed)) id self, SEL _cmd, NSString *deviceModelName) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id enabledObj = [defaults objectForKey:kLeadFakeDeviceEnabledKey];
    BOOL enabled = (enabledObj && [enabledObj respondsToSelector:@selector(boolValue)]) ? [enabledObj boolValue] : NO;
    NSString *custom = enabled ? [defaults stringForKey:kLeadFakeDeviceNameKey] : nil;
    NSString *trimmed = [custom stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *effective = trimmed.length > 0 ? trimmed : deviceModelName;
    if (trimmed.length > 0) {
        LeadMacLog(@"LeadMac", [NSString stringWithFormat:@"Fake device model applied: %@", trimmed], NO);
    }
    return sOrigInitDeviceModelIMP(self, _cmd, effective);
}

static void LeadSwizzledSetPayload(id self, SEL _cmd,
                                   NSData *payload,
                                   id metadata,
                                   id shortMetadata,
                                   id (^responseParser)(NSData *)) {
    NSData *effectivePayload = payload;
    if (objc_getAssociatedObject(self, kLeadDecisionKey) != nil) {
        objc_setAssociatedObject(self, kLeadDecisionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (objc_getAssociatedObject(self, kLeadFunctionIDKey) != nil) {
        objc_setAssociatedObject(self, kLeadFunctionIDKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (!payload || payload.length < 4 || LeadIsReadOnReplyMarker(metadata)) {
        sOrigSetPayloadIMP(self, _cmd, effectivePayload, metadata, shortMetadata, responseParser);
        return;
    }

    int32_t functionID = 0;
    [payload getBytes:&functionID length:sizeof(functionID)];
    if (LeadMacIsSendMethod(functionID)) {
        objc_setAssociatedObject(self, kLeadFunctionIDKey, @(functionID), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (LeadMacIsHandledMethod(functionID)) {
        LeadMacConfig cfg = LeadMacLoadConfig(nil);
        LeadMacDecision *decision = LeadMacEvaluateOutgoingPayload(payload, cfg);

        if (decision.action == LeadMacActionRewritePayload && decision.replacementPayload) {
            effectivePayload = decision.replacementPayload;
            if (LeadDiagGhostEnabled()) {
                long long n = atomic_fetch_add(&sLeadRewrittenRequests, 1) + 1;
                LeadMacLog(@"LeadMacDiag:ghost",
                           [NSString stringWithFormat:@"REWRITE %@ (ctor=0x%08x) count=%lld",
                            decision.methodName, (uint32_t)decision.functionID, n],
                           NO);
            }
        } else if (decision.action == LeadMacActionFakeResponse && decision.fakeResponseData) {
            LeadPendingFakeDecision *pending = [[LeadPendingFakeDecision alloc] init];
            pending.decision = decision;
            if (decision.pendingReadPeerKey.length > 0) {
                pending.pendingReadPayload = payload;
            }
            objc_setAssociatedObject(self, kLeadDecisionKey, pending, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else if (decision.unmatchedTypingPayload) {
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"UNMATCHED_TYPING len=%lu", (unsigned long)payload.length],
                       NO);
        }
    } else if (LeadDiagUnmatchedEnabled() && !LeadMacIsSendMethod(functionID) && LeadMetadataLooksRelevant(metadata, shortMetadata)) {
        NSString *shortTag = [shortMetadata isKindOfClass:[NSString class]] ? (NSString *)shortMetadata : @"<non-string>";
        LeadMacLog(@"LeadMacDiag:ghost",
                   [NSString stringWithFormat:@"UNMATCHED_META ctor=0x%08x short=%@",
                    (uint32_t)functionID, shortTag],
                   NO);
    }

    sOrigSetPayloadIMP(self, _cmd, effectivePayload, metadata, shortMetadata, responseParser);
}

static void LeadSwizzledAddRequest(id self, SEL _cmd, id request) {
    if (LeadDiagGhostEnabled()) {
        long long total = atomic_fetch_add(&sLeadTotalRequests, 1) + 1;
        if (total == 1 || total == 5 || total == 20 || (total % 100 == 0)) {
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"TRAFFIC addRequest total=%lld blocked=%lld rewritten=%lld",
                        total,
                        atomic_load(&sLeadBlockedRequests),
                        atomic_load(&sLeadRewrittenRequests)],
                       NO);
        }
    }

    LeadPendingFakeDecision *pendingFake = request ? objc_getAssociatedObject(request, kLeadDecisionKey) : nil;
    if (pendingFake) {
        objc_setAssociatedObject(request, kLeadDecisionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (objc_getAssociatedObject(request, kLeadFunctionIDKey) != nil) {
            objc_setAssociatedObject(request, kLeadFunctionIDKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        LeadMacDecision *decision = pendingFake.decision;
        NSData *fakeData = decision.fakeResponseData;
        if (decision.pendingReadPeerKey.length > 0 && pendingFake.pendingReadPayload.length >= 8) {
            LeadRememberPendingRead(decision.pendingReadPeerKey, pendingFake.pendingReadPayload, decision.functionID);
        }

        NSString *methodName = decision.methodName ?: @"unknown";
        uint32_t fnID = (uint32_t)decision.functionID;
        if (LeadDiagGhostEnabled()) {
            long long blocked = atomic_fetch_add(&sLeadBlockedRequests, 1) + 1;
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"BLOCK %@ (0x%08x) (fake=%luB) blocked=%lld",
                        methodName, fnID, (unsigned long)fakeData.length, blocked],
                       NO);
        }

        LeadMTRequest *req = (LeadMTRequest *)request;
        void (^completed)(id, id, id) = [req.completed copy];
        id (^parser)(NSData *) = [req.responseParser copy];
        if ([req respondsToSelector:@selector(setCompleted:)]) {
            req.completed = nil;
        }

        if (completed && fakeData) {
            dispatch_async(LeadMacCompletionQueue(), ^{
                @try {
                    Class infoClass = objc_getClass("MTRequestResponseInfo");
                    id info = nil;
                    SEL infoSel = @selector(initWithNetworkType:timestamp:duration:);
                    if (infoClass && [infoClass instancesRespondToSelector:infoSel]) {
                        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                        info = [(LeadMTRequestResponseInfo *)[infoClass alloc] initWithNetworkType:1
                                                                                         timestamp:now
                                                                                          duration:0.045];
                    }
                    id parsed = parser ? parser(fakeData) : fakeData;
                    if (parser && !parsed) {
                        LeadMacLog(@"LeadMacDiag:ghost",
                                   [NSString stringWithFormat:@"PARSE_NIL %@ (0x%08x) (fake=%luB)",
                                    methodName, fnID, (unsigned long)fakeData.length],
                                   NO);
                    }
                    completed(parsed, info, nil);
                } @catch (NSException *ex) {
                    LeadMacLog(@"LeadMac",
                               [NSString stringWithFormat:@"Exception faking response (%@ 0x%08x): %@",
                                methodName, fnID, ex],
                               NO);
                }
            });
        }
        return;
    }

    // Read on Reply: when sending to a peer, release any held read receipts for that peer.
    if (request) {
        NSNumber *fnNum = objc_getAssociatedObject(request, kLeadFunctionIDKey);
        if (fnNum) {
            objc_setAssociatedObject(request, kLeadFunctionIDKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (atomic_load_explicit(&sLeadPendingReadCount, memory_order_acquire) > 0 &&
                LeadMacIsSendMethod(fnNum.intValue)) {
                LeadMacConfig cfg = LeadMacLoadConfig(nil);
                if (cfg.ghostEnabled && cfg.readOnReply && cfg.hideReadMessages) {
                    LeadMTRequest *req = (LeadMTRequest *)request;
                    NSString *peerKey = LeadMacExtractSendTargetPeerKey(req.payload);
                    NSArray<NSData *> *pending = LeadTakePendingReads(peerKey);
                    if (pending.count > 0) {
                        Class reqClass = objc_getClass("MTRequest");
                        for (NSData *readPayload in pending) {
                            if (!reqClass) break;
                            LeadMTRequest *readReq = [[reqClass alloc] init];
                            [readReq setPayload:readPayload
                                       metadata:kLeadReadOnReplyMarker
                                  shortMetadata:kLeadReadOnReplyMarker
                                 responseParser:^id(NSData *data) {
                                     return data ?: [NSData data];
                                 }];
                            readReq.completed = ^(__unused id r, __unused id i, __unused id e) {};
                            sOrigAddRequestIMP(self, _cmd, readReq);
                        }
                        if (LeadDiagGhostEnabled()) {
                            LeadMacLog(@"LeadMacDiag:ghost",
                                       [NSString stringWithFormat:@"READ_ON_REPLY flushed=%lu",
                                        (unsigned long)pending.count],
                                       NO);
                        }
                    }
                }
            }
        }
    }

    sOrigAddRequestIMP(self, _cmd, request);
}

static BOOL LeadInstallSwizzle(const char *className, SEL selector, IMP newIMP, IMP *outOrigIMP) {
    Class cls = objc_getClass(className);
    if (!cls) {
        LeadMacLog(@"LeadMac", [NSString stringWithFormat:@"Hook failed: class %s not found", className], YES);
        return NO;
    }
    Method m = class_getInstanceMethod(cls, selector);
    if (!m) {
        LeadMacLog(@"LeadMac", [NSString stringWithFormat:@"Hook failed: -[%s %s] not found",
                                className, sel_getName(selector)], YES);
        return NO;
    }
    if (outOrigIMP) {
        *outOrigIMP = method_getImplementation(m);
    }
    IMP prev = method_setImplementation(m, newIMP);
    if (outOrigIMP && prev) {
        *outOrigIMP = prev;
    }
    return YES;
}

static BOOL LeadInstallOptionalSwizzle(Class cls, SEL selector, IMP newIMP, IMP *outOrigIMP) {
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, selector);
    if (!m) return NO;
    if (outOrigIMP) {
        *outOrigIMP = method_getImplementation(m);
    }
    IMP prev = method_setImplementation(m, newIMP);
    if (outOrigIMP && prev) {
        *outOrigIMP = prev;
    }
    return YES;
}

static BOOL LeadInstallSparkleNeutralization(void) {
    Class cls = objc_getClass("SPUUpdater");
    if (!cls) {
        return NO;
    }
    BOOL ok = YES;
    ok &= LeadInstallOptionalSwizzle(cls,
                                     @selector(initWithHostBundle:applicationBundle:userDriver:delegate:),
                                     (IMP)LeadSwizzledSparkleInit,
                                     (IMP *)&sOrigSparkleInitIMP);
    ok &= LeadInstallOptionalSwizzle(cls, @selector(startUpdater:), (IMP)LeadSwizzledSparkleStartUpdater, NULL);
    ok &= LeadInstallOptionalSwizzle(cls, @selector(checkForUpdates), (IMP)LeadSwizzledSparkleCheckForUpdates, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(checkForUpdatesInBackground), (IMP)LeadSwizzledSparkleNoOpVoid, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(checkForUpdateInformation), (IMP)LeadSwizzledSparkleNoOpVoid, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(resetUpdateCycle), (IMP)LeadSwizzledSparkleNoOpVoid, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(resetUpdateCycleAfterShortDelay), (IMP)LeadSwizzledSparkleNoOpVoid, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(updaterTimerDidFire), (IMP)LeadSwizzledSparkleNoOpVoid, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(automaticallyChecksForUpdates), (IMP)LeadSwizzledSparkleReturnNO, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(automaticallyDownloadsUpdates), (IMP)LeadSwizzledSparkleReturnNO, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(canCheckForUpdates), (IMP)LeadSwizzledSparkleReturnNO, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(setAutomaticallyChecksForUpdates:), (IMP)LeadSwizzledSparkleNoOpBool, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(setAutomaticallyDownloadsUpdates:), (IMP)LeadSwizzledSparkleNoOpBool, NULL);
    LeadInstallOptionalSwizzle(cls, @selector(clearFeedURLFromUserDefaults), (IMP)LeadSwizzledSparkleReturnNil, NULL);
    return ok;
}

static void LeadLogABIEncodings(void) {
    Class infoCls = objc_getClass("MTRequestResponseInfo");
    Method infoInit = infoCls ? class_getInstanceMethod(infoCls, @selector(initWithNetworkType:timestamp:duration:)) : NULL;
    const char *infoEnc = infoInit ? method_getTypeEncoding(infoInit) : "NOT_FOUND";

    Class reqCls = objc_getClass("MTRequest");
    Method setPayloadM = reqCls ? class_getInstanceMethod(reqCls, @selector(setPayload:metadata:shortMetadata:responseParser:)) : NULL;
    Method completedM = reqCls ? class_getInstanceMethod(reqCls, @selector(completed)) : NULL;
    const char *setEnc = setPayloadM ? method_getTypeEncoding(setPayloadM) : "NOT_FOUND";
    const char *compEnc = completedM ? method_getTypeEncoding(completedM) : "NOT_FOUND";

    Class apiEnvCls = objc_getClass("MTApiEnvironment");
    Method devM = apiEnvCls ? class_getInstanceMethod(apiEnvCls, @selector(initWithDeviceModelName:)) : NULL;
    const char *devEnc = devM ? method_getTypeEncoding(devM) : "NOT_FOUND";

    LeadMacLog(@"LeadMac",
               [NSString stringWithFormat:@"ABI encodings: responseInfoInit=%s setPayload=%s completed=%s deviceModel=%s",
                infoEnc, setEnc, compEnc, devEnc],
               YES);
}

__attribute__((constructor))
static void LeadMacInit(void) {
    @autoreleasepool {
        LeadMacEnsureDefaultSettings(nil);

        NSBundle *mainBundle = [NSBundle mainBundle];
        NSDictionary *info = mainBundle.infoDictionary;
        LeadMacConfig cfg = LeadMacLoadConfig(nil);

        LeadMacLog(@"LeadMac",
                   [NSString stringWithFormat:@"Loaded pid=%d bundle=%@ ver=%@(%@) ghost=%d enabledSub=%ld log=%@",
                    getpid(), mainBundle.bundleIdentifier,
                    info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"],
                    cfg.ghostEnabled, (long)LeadMacEnabledGhostFeatureCount(nil), LeadMacLogFilePath()],
                   YES);

        LeadLogABIEncodings();

        BOOL ok1 = LeadInstallSwizzle("MTRequest",
                                      @selector(setPayload:metadata:shortMetadata:responseParser:),
                                      (IMP)LeadSwizzledSetPayload,
                                      (IMP *)&sOrigSetPayloadIMP);
        BOOL ok2 = LeadInstallSwizzle("MTRequestMessageService",
                                      @selector(addRequest:),
                                      (IMP)LeadSwizzledAddRequest,
                                      (IMP *)&sOrigAddRequestIMP);
        BOOL ok3 = LeadInstallSwizzle("MTApiEnvironment",
                                      @selector(initWithDeviceModelName:),
                                      (IMP)LeadSwizzledInitDeviceModel,
                                      (IMP *)&sOrigInitDeviceModelIMP);
        BOOL okSparkle = LeadInstallSparkleNeutralization();

        LeadMacLog(@"LeadMac",
                   [NSString stringWithFormat:@"Hooks installed: MTRequest=%d MTRequestMessageService=%d MTApiEnvironment=%d SPUUpdater=%d",
                    ok1, ok2, ok3, okSparkle],
                   YES);

        if (LeadProbeOnlyEnabled()) {
            LeadMacLog(@"LeadMac", @"Probe complete (LEADMAC_PROBE_ONLY=1), exiting before main()", YES);
            _exit((ok1 && ok2 && ok3) ? 0 : 2);
        }

        [[NSNotificationCenter defaultCenter] addObserverForName:kLeadSettingsDidChangeNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(__unused NSNotification *note) {
            LeadClearPendingReadsIfDisabled();
        }];

        LeadMacUIInstall();
    }
}
