#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// TL method constructor IDs (little-endian int32 at payload offset 0)
static const int32_t kLeadTLAccountUpdateStatus          = 1713919532;  // 0x6628562c
static const int32_t kLeadTLMessagesSetTyping            = 1486110434;  // 0x58943ee2
static const int32_t kLeadTLMessagesSetEncryptedTyping   = 2031374829;  // 0x791451ed
static const int32_t kLeadTLMessagesReadHistory          = 238054714;   // 0x0e306d3a
static const int32_t kLeadTLChannelsReadHistory          = -871347913;  // 0xcc104937
static const int32_t kLeadTLMessagesReadDiscussion       = -147740172;  // 0xf731a9f4
static const int32_t kLeadTLMessagesReadEncryptedHistory = 2135648522;  // 0x7f4b690a
static const int32_t kLeadTLMessagesReadMessageContents  = 916930423;   // 0x36a73f77
static const int32_t kLeadTLChannelsReadMessageContents  = -357180360;  // 0xeab5dc38
static const int32_t kLeadTLStoriesReadStories           = -1521034552; // 0xa556dac8
static const int32_t kLeadTLStoriesIncrementViews        = -1308456197; // 0xb2028afb

// TL primitive / response constructor IDs
static const uint32_t kLeadTLBoolTrue                    = 0x997275b5u;
static const uint32_t kLeadTLBoolFalse                   = 0xbc799737u;
static const uint32_t kLeadTLAffectedMessages            = 0x84d19185u;
static const uint32_t kLeadTLVector                      = 0x1cb5c415u;

// NSUserDefaults keys
extern NSString *const kLeadMacGhostEnabledKey;
extern NSString *const kLeadMacHideOnlineKey;
extern NSString *const kLeadMacHideTypingKey;
extern NSString *const kLeadMacHideReadMessagesKey;
extern NSString *const kLeadMacHideReadContentsKey;
extern NSString *const kLeadMacHideReadStoriesKey;

typedef struct {
    BOOL ghostEnabled;
    BOOL hideOnline;
    BOOL hideTyping;
    BOOL hideReadMessages;
    BOOL hideReadContents;
    BOOL hideReadStories;
} LeadMacGhostConfig;

typedef NS_ENUM(NSInteger, LeadMacGhostAction) {
    LeadMacGhostActionPass = 0,
    LeadMacGhostActionRewritePayload = 1,
    LeadMacGhostActionFakeResponse = 2,
};

@interface LeadMacGhostDecision : NSObject
@property (nonatomic, assign, readonly) LeadMacGhostAction action;
@property (nonatomic, assign, readonly) int32_t functionID;
@property (nonatomic, copy, readonly) NSString *methodName;
@property (nonatomic, strong, readonly, nullable) NSData *replacementPayload;
@property (nonatomic, strong, readonly, nullable) NSData *fakeResponseData;
@end

/// Reads current Ghost Mode switches from NSUserDefaults (enabled by default in prototype).
LeadMacGhostConfig LeadMacLoadGhostConfig(NSUserDefaults * _Nullable defaults);

/// Pure TL payload evaluator for Ghost Mode.
LeadMacGhostDecision *LeadMacEvaluateOutgoingPayload(NSData * _Nullable payload,
                                                     LeadMacGhostConfig config);

/// Returns a short readable name for known Ghost-relevant TL constructors, or nil.
NSString * _Nullable LeadMacKnownMethodName(int32_t functionID);

NS_ASSUME_NONNULL_END
