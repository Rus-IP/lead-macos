#import "LeadMacHooks.h"
#import "LeadMacGhostLogic.h"
#import "LeadMacUI.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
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

static NSString *const kLeadReadOnReplyMarker = @"LeadReadOnReply";
static const void *kLeadFakeResponseKey = &kLeadFakeResponseKey;
static const void *kLeadDecisionLabelKey = &kLeadDecisionLabelKey;
static const void *kLeadFunctionIDKey = &kLeadFunctionIDKey;

static atomic_llong sLeadTotalRequests = 0;
static atomic_llong sLeadBlockedRequests = 0;
static atomic_llong sLeadRewrittenRequests = 0;
static atomic_long sLeadMarkCounter = 0;
static atomic_int sLeadPendingReadCount = 0;

// Pending blocked read payloads per peerKey for Read on Reply
static NSMutableDictionary<NSString *, NSMutableArray<NSData *> *> *sPendingReads = nil;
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
    if (cfg.ghostEnabled && cfg.readOnReply) return;
    @synchronized (LeadPendingReadsLock()) {
        [sPendingReads removeAllObjects];
        atomic_store(&sLeadPendingReadCount, 0);
    }
}

static void LeadRememberPendingRead(NSString *peerKey, NSData *payload, int32_t functionID) {
    if (!peerKey.length || payload.length < 8) return;
    @synchronized (LeadPendingReadsLock()) {
        if (!sPendingReads) {
            sPendingReads = [NSMutableDictionary dictionary];
        }
        // Cap distinct chats to avoid unbounded growth in long sessions
        if (!sPendingReads[peerKey] && sPendingReads.count >= 256) {
            NSString *evictKey = sPendingReads.allKeys.firstObject;
            if (evictKey) [sPendingReads removeObjectForKey:evictKey];
        }
        NSMutableArray<NSData *> *list = sPendingReads[peerKey];
        if (!list) {
            list = [NSMutableArray array];
            sPendingReads[peerKey] = list;
        }
        for (NSInteger i = (NSInteger)list.count - 1; i >= 0; i--) {
            int32_t existing = 0;
            [list[i] getBytes:&existing length:4];
            if (existing == functionID) {
                [list removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [list addObject:[payload copy]];
        atomic_store(&sLeadPendingReadCount, (int)sPendingReads.count);
    }
}

static NSArray<NSData *> *LeadTakePendingReads(NSString *peerKey) {
    if (!peerKey.length || atomic_load(&sLeadPendingReadCount) == 0) return @[];
    @synchronized (LeadPendingReadsLock()) {
        NSArray<NSData *> *list = [sPendingReads[peerKey] copy];
        if (list.count > 0) {
            [sPendingReads removeObjectForKey:peerKey];
            atomic_store(&sLeadPendingReadCount, (int)sPendingReads.count);
            return list;
        }
    }
    return @[];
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

void LeadMacLog(NSString *tag, NSString *message, BOOL sync) {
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
    objc_setAssociatedObject(self, kLeadFakeResponseKey, nil, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(self, kLeadDecisionLabelKey, nil, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(self, kLeadFunctionIDKey, nil, OBJC_ASSOCIATION_RETAIN);

    if (!payload || payload.length < 4 || [metadata isEqual:kLeadReadOnReplyMarker]) {
        sOrigSetPayloadIMP(self, _cmd, effectivePayload, metadata, shortMetadata, responseParser);
        return;
    }

    int32_t functionID = 0;
    [payload getBytes:&functionID length:sizeof(functionID)];
    if (LeadMacIsSendMethod(functionID)) {
        objc_setAssociatedObject(self, kLeadFunctionIDKey, @(functionID), OBJC_ASSOCIATION_RETAIN);
    }

    if (LeadMacIsHandledMethod(functionID)) {
        LeadMacConfig cfg = LeadMacLoadConfig(nil);
        LeadMacDecision *decision = LeadMacEvaluateOutgoingPayload(payload, cfg);

        if (decision.action == LeadMacActionRewritePayload && decision.replacementPayload) {
            effectivePayload = decision.replacementPayload;
            long long n = atomic_fetch_add(&sLeadRewrittenRequests, 1) + 1;
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"REWRITE %@ (ctor=0x%08x) count=%lld",
                        decision.methodName, (uint32_t)decision.functionID, n],
                       NO);
        } else if (decision.action == LeadMacActionFakeResponse && decision.fakeResponseData) {
            if (decision.pendingReadPeerKey.length > 0) {
                LeadRememberPendingRead(decision.pendingReadPeerKey, payload, functionID);
            }
            objc_setAssociatedObject(self, kLeadFakeResponseKey, decision.fakeResponseData, OBJC_ASSOCIATION_RETAIN);
            objc_setAssociatedObject(self, kLeadDecisionLabelKey,
                                     [NSString stringWithFormat:@"%@ (0x%08x)", decision.methodName, (uint32_t)decision.functionID],
                                     OBJC_ASSOCIATION_COPY);
        } else if (decision.unmatchedTypingPayload) {
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"UNMATCHED_TYPING len=%lu", (unsigned long)payload.length],
                       NO);
        }
    } else if (LeadMetadataLooksRelevant(metadata, shortMetadata)) {
        NSString *shortTag = [shortMetadata isKindOfClass:[NSString class]] ? (NSString *)shortMetadata : @"<non-string>";
        LeadMacLog(@"LeadMacDiag:ghost",
                   [NSString stringWithFormat:@"UNMATCHED_META ctor=0x%08x short=%@",
                    (uint32_t)functionID, shortTag],
                   NO);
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

    // Read on Reply: when sending to a peer, release any held read receipts for that peer.
    if (atomic_load(&sLeadPendingReadCount) > 0 && request) {
        NSNumber *fnNum = objc_getAssociatedObject(request, kLeadFunctionIDKey);
        if (fnNum && LeadMacIsSendMethod(fnNum.intValue)) {
            LeadMacConfig cfg = LeadMacLoadConfig(nil);
            if (cfg.ghostEnabled && cfg.readOnReply) {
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
                    LeadMacLog(@"LeadMacDiag:ghost",
                               [NSString stringWithFormat:@"READ_ON_REPLY flushed=%lu", (unsigned long)pending.count],
                               NO);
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

        LeadMacLog(@"LeadMac",
                   [NSString stringWithFormat:@"Hooks installed: MTRequest=%d MTRequestMessageService=%d MTApiEnvironment=%d",
                    ok1, ok2, ok3],
                   YES);

        const char *probeEnv = getenv("LEADMAC_PROBE_ONLY");
        if (probeEnv && probeEnv[0] != '\0' && probeEnv[0] != '0') {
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
