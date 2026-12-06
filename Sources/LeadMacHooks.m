#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#import "LeadMacGhostLogic.h"

// Minimal forward declarations matching SharedCore.framework MTProtoKit ABI
@interface LeadMTRequestResponseInfo : NSObject
- (instancetype)initWithNetworkType:(int32_t)networkType
                          timestamp:(NSTimeInterval)timestamp
                           duration:(NSTimeInterval)duration;
@end

@interface LeadMTRequest : NSObject
@property (nonatomic, strong, readonly) NSData *payload;
@property (nonatomic, copy) void (^completed)(id boxedResponse, id info, id error);
@property (nonatomic, strong, readonly) id (^responseParser)(NSData *);
- (void)setPayload:(NSData *)payload
          metadata:(id)metadata
     shortMetadata:(id)shortMetadata
    responseParser:(id (^)(NSData *))responseParser;
@end

@interface LeadMTRequestMessageService : NSObject
- (void)addRequest:(id)request;
@end

static const void *kLeadFakeResponseKey = &kLeadFakeResponseKey;
static const void *kLeadDecisionLabelKey = &kLeadDecisionLabelKey;
static atomic_llong sLeadTotalRequests = 0;
static atomic_llong sLeadBlockedRequests = 0;
static atomic_llong sLeadRewrittenRequests = 0;

static NSString *LeadMacLogFilePath(void) {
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
        q = dispatch_queue_create("ru.leadmac.log", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static dispatch_queue_t LeadMacCompletionQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("ru.leadmac.completion", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static void LeadMacLog(NSString *tag, NSString *message, BOOL sync) {
    NSString *line = [NSString stringWithFormat:@"[%@] %@", tag, message];
    NSLog(@"%@", line);

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmBuf;
    localtime_r(&tv.tv_sec, &tmBuf);
    char ts[32];
    snprintf(ts, sizeof(ts), "%04d-%02d-%02d %02d:%02d:%02d.%03d",
             tmBuf.tm_year + 1900, tmBuf.tm_mon + 1, tmBuf.tm_mday,
             tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec, (int)(tv.tv_usec / 1000));
    NSString *stamped = [NSString stringWithFormat:@"%s %@\n", ts, line];
    NSData *data = [stamped dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length == 0) return;

    dispatch_block_t writeBlock = ^{
        const char *cpath = LeadMacLogFilePath().fileSystemRepresentation;
        if (!cpath) return;
        int fd = open(cpath, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd < 0) return;
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t remaining = (size_t)data.length;
        while (remaining > 0) {
            ssize_t written = write(fd, bytes, remaining);
            if (written <= 0) break;
            bytes += written;
            remaining -= (size_t)written;
        }
        close(fd);
    };

    if (sync) {
        dispatch_sync(LeadMacLogQueue(), writeBlock);
    } else {
        dispatch_async(LeadMacLogQueue(), writeBlock);
    }
}

static BOOL LeadStringLooksGhostRelevant(NSString *str) {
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
            @"incrementstoryviews"
        ];
    });
    for (NSString *needle in needles) {
        if ([str rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static BOOL LeadMetadataLooksGhostRelevant(id metadata, id shortMetadata) {
    if ([shortMetadata isKindOfClass:[NSString class]] && LeadStringLooksGhostRelevant((NSString *)shortMetadata)) {
        return YES;
    }
    if ([metadata isKindOfClass:[NSString class]] && LeadStringLooksGhostRelevant((NSString *)metadata)) {
        return YES;
    }
    return NO;
}

// Original IMP storage
static void (*sOrigSetPayloadIMP)(id, SEL, NSData *, id, id, id (^)(NSData *));
static void (*sOrigAddRequestIMP)(id, SEL, id);

static void LeadSwizzledSetPayload(id self, SEL _cmd,
                                   NSData *payload,
                                   id metadata,
                                   id shortMetadata,
                                   id (^responseParser)(NSData *)) {
    NSData *effectivePayload = payload;
    objc_setAssociatedObject(self, kLeadFakeResponseKey, nil, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(self, kLeadDecisionLabelKey, nil, OBJC_ASSOCIATION_COPY);

    if (payload && payload.length >= 4) {
        int32_t functionID = 0;
        [payload getBytes:&functionID length:sizeof(functionID)];

        if (LeadMacKnownMethodName(functionID) != nil) {
            LeadMacGhostConfig cfg = LeadMacLoadGhostConfig(nil);
            LeadMacGhostDecision *decision = LeadMacEvaluateOutgoingPayload(payload, cfg);

            if (decision.action == LeadMacGhostActionRewritePayload && decision.replacementPayload) {
                effectivePayload = decision.replacementPayload;
                long long n = atomic_fetch_add(&sLeadRewrittenRequests, 1) + 1;
                LeadMacLog(@"LeadMacDiag:ghost",
                           [NSString stringWithFormat:@"REWRITE %@ (ctor=0x%08x -> offline) count=%lld",
                            decision.methodName, (uint32_t)decision.functionID, n],
                           NO);
            } else if (decision.action == LeadMacGhostActionFakeResponse && decision.fakeResponseData) {
                objc_setAssociatedObject(self, kLeadFakeResponseKey, decision.fakeResponseData, OBJC_ASSOCIATION_RETAIN);
                objc_setAssociatedObject(self, kLeadDecisionLabelKey,
                                         [NSString stringWithFormat:@"%@ (0x%08x)", decision.methodName, (uint32_t)decision.functionID],
                                         OBJC_ASSOCIATION_COPY);
            }
        } else if (LeadMetadataLooksGhostRelevant(metadata, shortMetadata)) {
            // Diagnostic catch-all: detects any TL constructor ID shift without logging peer/message IDs
            NSString *shortTag = [shortMetadata isKindOfClass:[NSString class]] ? (NSString *)shortMetadata : @"<non-string>";
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"UNMATCHED_META ctor=0x%08x short=%@",
                        (uint32_t)functionID, shortTag],
                       NO);
        }
    }

    sOrigSetPayloadIMP(self, _cmd, effectivePayload, metadata, shortMetadata, responseParser);
}

static void LeadSwizzledAddRequest(id self, SEL _cmd, id request) {
    long long total = atomic_fetch_add(&sLeadTotalRequests, 1) + 1;
    if (total == 1 || total == 5 || total == 20 || (total % 100 == 0)) {
        LeadMacLog(@"LeadMacDiag:ghost",
                   [NSString stringWithFormat:@"TRAFFIC addRequest total=%lld blocked=%lld rewritten=%lld",
                    total,
                    atomic_load(&sLeadBlockedRequests),
                    atomic_load(&sLeadRewrittenRequests)],
                   NO);
    }

    NSData *fakeData = request ? objc_getAssociatedObject(request, kLeadFakeResponseKey) : nil;
    if (fakeData) {
        NSString *label = objc_getAssociatedObject(request, kLeadDecisionLabelKey) ?: @"unknown";
        objc_setAssociatedObject(request, kLeadFakeResponseKey, nil, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(request, kLeadDecisionLabelKey, nil, OBJC_ASSOCIATION_COPY);

        long long blocked = atomic_fetch_add(&sLeadBlockedRequests, 1) + 1;
        LeadMacLog(@"LeadMacDiag:ghost",
                   [NSString stringWithFormat:@"BLOCK %@ (fake=%luB) blocked=%lld",
                    label, (unsigned long)fakeData.length, blocked],
                   NO);

        LeadMTRequest *req = (LeadMTRequest *)request;
        void (^completed)(id, id, id) = [req.completed copy];
        id (^parser)(NSData *) = [req.responseParser copy];

        if (completed) {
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
                                   [NSString stringWithFormat:@"PARSE_NIL %@ (fake=%luB)",
                                    label, (unsigned long)fakeData.length],
                                   NO);
                    }
                    completed(parsed, info, nil);
                } @catch (NSException *ex) {
                    LeadMacLog(@"LeadMac", [NSString stringWithFormat:@"Exception faking response (%@): %@", label, ex], NO);
                }
            });
        }
        return;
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
    *outOrigIMP = method_getImplementation(m);
    IMP prev = method_setImplementation(m, newIMP);
    if (prev) {
        *outOrigIMP = prev;
    }
    return YES;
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

    LeadMacLog(@"LeadMac",
               [NSString stringWithFormat:@"ABI encodings: responseInfoInit=%s setPayload=%s completed=%s",
                infoEnc, setEnc, compEnc],
               YES);
}

__attribute__((constructor))
static void LeadMacInit(void) {
    @autoreleasepool {
        NSBundle *mainBundle = [NSBundle mainBundle];
        NSDictionary *info = mainBundle.infoDictionary;
        LeadMacGhostConfig cfg = LeadMacLoadGhostConfig(nil);

        LeadMacLog(@"LeadMac",
                   [NSString stringWithFormat:@"Loaded pid=%d bundle=%@ ver=%@(%@) ghost=%d log=%@",
                    getpid(), mainBundle.bundleIdentifier,
                    info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"],
                    cfg.ghostEnabled, LeadMacLogFilePath()],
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

        LeadMacLog(@"LeadMac",
                   [NSString stringWithFormat:@"Hooks installed: MTRequest=%d MTRequestMessageService=%d", ok1, ok2],
                   YES);

        const char *probeEnv = getenv("LEADMAC_PROBE_ONLY");
        if (probeEnv && probeEnv[0] != '\0' && probeEnv[0] != '0') {
            LeadMacLog(@"LeadMac", @"Probe complete (LEADMAC_PROBE_ONLY=1), exiting before main()", YES);
            _exit((ok1 && ok2) ? 0 : 2);
        }
    }
}
