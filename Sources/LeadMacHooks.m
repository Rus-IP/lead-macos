#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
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
    if (!data) return;

    dispatch_block_t writeBlock = ^{
        NSString *filePath = LeadMacLogFilePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:filePath]) {
            [data writeToFile:filePath atomically:YES];
            return;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:filePath];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        }
    };

    if (sync) {
        dispatch_sync(LeadMacLogQueue(), writeBlock);
    } else {
        dispatch_async(LeadMacLogQueue(), writeBlock);
    }
}

static BOOL LeadMetadataLooksGhostRelevant(id metadata, id shortMetadata) {
    NSString *desc = [shortMetadata isKindOfClass:[NSString class]] ? (NSString *)shortMetadata :
                     ([metadata isKindOfClass:[NSString class]] ? (NSString *)metadata : nil);
    if (!desc.length) return NO;
    NSString *low = desc.lowercaseString;
    return [low containsString:@"updatestatus"] ||
           [low containsString:@"typing"] ||
           [low containsString:@"readhistory"] ||
           [low containsString:@"readdiscussion"] ||
           [low containsString:@"readmessagecontents"] ||
           [low containsString:@"readstories"] ||
           [low containsString:@"incrementstoryviews"];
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
    objc_setAssociatedObject(self, kLeadFakeResponseKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kLeadDecisionLabelKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);

    if (payload && payload.length >= 4) {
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
            objc_setAssociatedObject(self, kLeadFakeResponseKey, decision.fakeResponseData, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(self, kLeadDecisionLabelKey,
                                     [NSString stringWithFormat:@"%@ (0x%08x)", decision.methodName, (uint32_t)decision.functionID],
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
        } else if (!LeadMacKnownMethodName(decision.functionID) && LeadMetadataLooksGhostRelevant(metadata, shortMetadata)) {
            // Diagnostic catch-all: detects any TL constructor ID shift on macOS 13.4.0
            LeadMacLog(@"LeadMacDiag:ghost",
                       [NSString stringWithFormat:@"UNMATCHED_META ctor=0x%08x meta=%@ short=%@",
                        (uint32_t)decision.functionID, metadata, shortMetadata],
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
        long long blocked = atomic_fetch_add(&sLeadBlockedRequests, 1) + 1;
        LeadMacLog(@"LeadMacDiag:ghost",
                   [NSString stringWithFormat:@"BLOCK %@ (fake=%luB) blocked=%lld",
                    label, (unsigned long)fakeData.length, blocked],
                   NO);

        @try {
            LeadMTRequest *req = (LeadMTRequest *)request;
            void (^completed)(id, id, id) = req.completed;
            id (^parser)(NSData *) = req.responseParser;
            if (completed) {
                Class infoClass = objc_getClass("MTRequestResponseInfo");
                id info = nil;
                if (infoClass) {
                    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                    info = [(LeadMTRequestResponseInfo *)[infoClass alloc] initWithNetworkType:1
                                                                                     timestamp:now
                                                                                      duration:0.045];
                }
                id parsed = parser ? parser(fakeData) : fakeData;
                completed(parsed, info, nil);
            }
        } @catch (NSException *ex) {
            LeadMacLog(@"LeadMac", [NSString stringWithFormat:@"Exception faking response: %@", ex], NO);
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
    *outOrigIMP = method_setImplementation(m, newIMP);
    return YES;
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

        if (getenv("LEADMAC_PROBE_ONLY")) {
            LeadMacLog(@"LeadMac", @"Probe complete (LEADMAC_PROBE_ONLY=1), exiting before main()", YES);
            _exit((ok1 && ok2) ? 0 : 2);
        }
    }
}
