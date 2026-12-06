#import "LeadMacGhostLogic.h"
#include <stdlib.h>

NSString *const kLeadMacGhostEnabledKey      = @"LeadMacGhostEnabled";
NSString *const kLeadMacHideOnlineKey        = @"LeadMacHideOnline";
NSString *const kLeadMacHideTypingKey        = @"LeadMacHideTyping";
NSString *const kLeadMacHideReadMessagesKey  = @"LeadMacHideReadMessages";
NSString *const kLeadMacHideReadContentsKey  = @"LeadMacHideReadContents";
NSString *const kLeadMacHideReadStoriesKey   = @"LeadMacHideReadStories";

@interface LeadMacGhostDecision ()
@property (nonatomic, assign, readwrite) LeadMacGhostAction action;
@property (nonatomic, assign, readwrite) int32_t functionID;
@property (nonatomic, copy, readwrite) NSString *methodName;
@property (nonatomic, strong, readwrite, nullable) NSData *replacementPayload;
@property (nonatomic, strong, readwrite, nullable) NSData *fakeResponseData;
@end

@implementation LeadMacGhostDecision

+ (instancetype)passWithFunctionID:(int32_t)functionID name:(NSString *)name {
    LeadMacGhostDecision *d = [[self alloc] init];
    d.action = LeadMacGhostActionPass;
    d.functionID = functionID;
    d.methodName = name;
    return d;
}

+ (instancetype)rewriteWithFunctionID:(int32_t)functionID name:(NSString *)name payload:(NSData *)payload {
    LeadMacGhostDecision *d = [[self alloc] init];
    d.action = LeadMacGhostActionRewritePayload;
    d.functionID = functionID;
    d.methodName = name;
    d.replacementPayload = payload;
    return d;
}

+ (instancetype)fakeWithFunctionID:(int32_t)functionID name:(NSString *)name response:(NSData *)response {
    LeadMacGhostDecision *d = [[self alloc] init];
    d.action = LeadMacGhostActionFakeResponse;
    d.functionID = functionID;
    d.methodName = name;
    d.fakeResponseData = response;
    return d;
}

@end

static NSData *LeadTLBoolTrueData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint32_t ctor = kLeadTLBoolTrue;
        data = [NSData dataWithBytes:&ctor length:sizeof(ctor)];
    });
    return data;
}

static NSData *LeadTLAffectedMessagesEmptyData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint32_t words[3] = { kLeadTLAffectedMessages, 0u, 0u };
        data = [NSData dataWithBytes:words length:sizeof(words)];
    });
    return data;
}

static NSData *LeadTLEmptyVectorData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint32_t words[2] = { kLeadTLVector, 0u };
        data = [NSData dataWithBytes:words length:sizeof(words)];
    });
    return data;
}

static BOOL LeadBoolDefault(NSUserDefaults *defaults, NSString *key, BOOL fallback) {
    id val = [defaults objectForKey:key];
    if (val && [val respondsToSelector:@selector(boolValue)]) {
        return [val boolValue];
    }
    return fallback;
}

LeadMacGhostConfig LeadMacLoadGhostConfig(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    LeadMacGhostConfig cfg;
    cfg.ghostEnabled     = LeadBoolDefault(d, kLeadMacGhostEnabledKey, YES);
    cfg.hideOnline       = LeadBoolDefault(d, kLeadMacHideOnlineKey, YES);
    cfg.hideTyping       = LeadBoolDefault(d, kLeadMacHideTypingKey, YES);
    cfg.hideReadMessages = LeadBoolDefault(d, kLeadMacHideReadMessagesKey, YES);
    cfg.hideReadContents = LeadBoolDefault(d, kLeadMacHideReadContentsKey, YES);
    cfg.hideReadStories  = LeadBoolDefault(d, kLeadMacHideReadStoriesKey, YES);

    const char *envOverride = getenv("LEADMAC_GHOST");
    if (envOverride && envOverride[0] == '0') {
        cfg.ghostEnabled = NO;
    } else if (envOverride && envOverride[0] == '1') {
        cfg.ghostEnabled = YES;
    }
    return cfg;
}

NSString * _Nullable LeadMacKnownMethodName(int32_t functionID) {
    switch (functionID) {
        case kLeadTLAccountUpdateStatus:          return @"account.updateStatus";
        case kLeadTLMessagesSetTyping:            return @"messages.setTyping";
        case kLeadTLMessagesSetEncryptedTyping:   return @"messages.setEncryptedTyping";
        case kLeadTLMessagesReadHistory:          return @"messages.readHistory";
        case kLeadTLChannelsReadHistory:          return @"channels.readHistory";
        case kLeadTLMessagesReadDiscussion:       return @"messages.readDiscussion";
        case kLeadTLMessagesReadEncryptedHistory: return @"messages.readEncryptedHistory";
        case kLeadTLMessagesReadMessageContents:  return @"messages.readMessageContents";
        case kLeadTLChannelsReadMessageContents:  return @"channels.readMessageContents";
        case kLeadTLStoriesReadStories:           return @"stories.readStories";
        case kLeadTLStoriesIncrementViews:        return @"stories.incrementStoryViews";
        default: return nil;
    }
}

LeadMacGhostDecision *LeadMacEvaluateOutgoingPayload(NSData * _Nullable payload,
                                                     LeadMacGhostConfig config) {
    if (!payload || payload.length < 4) {
        return [LeadMacGhostDecision passWithFunctionID:0 name:@"short"];
    }

    int32_t functionID = 0;
    [payload getBytes:&functionID length:sizeof(functionID)];
    NSString *name = LeadMacKnownMethodName(functionID) ?: @"other";

    if (!config.ghostEnabled) {
        return [LeadMacGhostDecision passWithFunctionID:functionID name:name];
    }

    switch (functionID) {
        case kLeadTLAccountUpdateStatus: {
            if (!config.hideOnline || payload.length != 8) break;
            uint32_t offlineFlag = 0;
            [payload getBytes:&offlineFlag range:NSMakeRange(4, 4)];
            if (offlineFlag == kLeadTLBoolFalse) {
                NSMutableData *patched = [payload mutableCopy];
                uint32_t trueCtor = kLeadTLBoolTrue;
                [patched replaceBytesInRange:NSMakeRange(4, 4)
                                   withBytes:&trueCtor
                                      length:sizeof(trueCtor)];
                return [LeadMacGhostDecision rewriteWithFunctionID:functionID name:name payload:patched];
            }
            break;
        }
        case kLeadTLMessagesSetTyping:
        case kLeadTLMessagesSetEncryptedTyping:
            if (config.hideTyping) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLBoolTrueData()];
            }
            break;

        case kLeadTLMessagesReadHistory:
            if (config.hideReadMessages) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLAffectedMessagesEmptyData()];
            }
            break;

        case kLeadTLChannelsReadHistory:
        case kLeadTLMessagesReadDiscussion:
        case kLeadTLMessagesReadEncryptedHistory:
            if (config.hideReadMessages) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLBoolTrueData()];
            }
            break;

        case kLeadTLMessagesReadMessageContents:
            if (config.hideReadContents) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLAffectedMessagesEmptyData()];
            }
            break;

        case kLeadTLChannelsReadMessageContents:
            if (config.hideReadContents) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLBoolTrueData()];
            }
            break;

        case kLeadTLStoriesReadStories:
            if (config.hideReadStories) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLEmptyVectorData()];
            }
            break;

        case kLeadTLStoriesIncrementViews:
            if (config.hideReadStories) {
                return [LeadMacGhostDecision fakeWithFunctionID:functionID name:name response:LeadTLBoolTrueData()];
            }
            break;

        default:
            break;
    }

    return [LeadMacGhostDecision passWithFunctionID:functionID name:name];
}
