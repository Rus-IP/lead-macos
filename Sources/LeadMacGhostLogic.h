#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// ============================================================
// TL Method Constructor IDs (little-endian int32 at offset 0)
// ============================================================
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

// Send methods (used for Read on Reply & Forward drop_author)
static const int32_t kLeadTLMessagesSendMessage          = -17526942;   // 0xfef48f62
static const int32_t kLeadTLMessagesSendMedia            = 53536639;    // 0x0330e77f
static const int32_t kLeadTLMessagesSendMultiMedia       = 469278068;   // 0x1bf89d74
static const int32_t kLeadTLMessagesSendInlineBotResult  = -1060145594; // 0xc0cf7646
static const int32_t kLeadTLMessagesForwardMessages      = 326126204;   // 0x13704a7c

// Network extras
static const int32_t kLeadTLGetSponsoredMessages         = 1030547536;  // 0x3d6ce850
static const int32_t kLeadTLGetSponsoredMessagesLegacy   = -1680673735; // 0x9bd2f439
static const int32_t kLeadTLGetSponsoredPeers            = -1228356717; // 0xb6c8c393
static const int32_t kLeadTLSendScreenshotNotification   = -1589618665; // 0xa1405817

// SendMessageAction constructors (for messages.setTyping)
static const int32_t kLeadTLActionTyping                 = 381645902;
static const int32_t kLeadTLActionRecordingVideo         = -1584933265;
static const int32_t kLeadTLActionUploadingVideo         = -378127636;
static const int32_t kLeadTLActionRecordingAudio         = -718310409;
static const int32_t kLeadTLActionUploadingVoice         = -212740181;
static const int32_t kLeadTLActionUploadingPhoto         = -774682074;
static const int32_t kLeadTLActionUploadingFile          = -1441998364;
static const int32_t kLeadTLActionChoosingLocation       = 393186209;
static const int32_t kLeadTLActionChoosingContact        = 1653390447;
static const int32_t kLeadTLActionPlayingGame            = -580219064;
static const int32_t kLeadTLActionRecordingRoundVideo    = -1997373508;
static const int32_t kLeadTLActionUploadingRoundVideo    = 608050278;
static const int32_t kLeadTLActionSpeakingInGroupCall    = -651419003;
static const int32_t kLeadTLActionChoosingSticker        = -1336228175;
static const int32_t kLeadTLActionEmojiInteraction       = 630664139;
static const int32_t kLeadTLActionEmojiAcknowledgement   = -1234857938;

// TL primitive / response constructor IDs
static const uint32_t kLeadTLBoolTrue                    = 0x997275b5u;
static const uint32_t kLeadTLBoolFalse                   = 0xbc799737u;
static const uint32_t kLeadTLAffectedMessages            = 0x84d19185u;
static const uint32_t kLeadTLVector                      = 0x1cb5c415u;
static const uint32_t kLeadTLSponsoredMessagesEmpty      = 0x1839490fu;
static const uint32_t kLeadTLSponsoredPeersEmpty         = 0xea32b4b1u;
static const uint32_t kLeadTLUpdates                     = 0x74ae4240u;

// ============================================================
// NSUserDefaults Keys (100% compatible with iOS Lead)
// ============================================================
extern NSString *const kLeadSettingsDidChangeNotification;

// Ghost Mode master & presence
extern NSString *const kLeadGhostModeEnabledKey;
extern NSString *const kLeadDisableOnlineStatusKey;
extern NSString *const kLeadDisableMessageReadReceiptKey;
extern NSString *const kLeadDisableStoriesReadReceiptKey;
extern NSString *const kLeadGhostReadOnReplyKey;
extern NSString *const kLeadGhostKeepVoiceUnreadKey;

// Ghost Mode 16 activity toggles
extern NSString *const kLeadDisableTypingStatusKey;
extern NSString *const kLeadDisableRecordingVoiceStatusKey;
extern NSString *const kLeadDisableUploadingVoiceStatusKey;
extern NSString *const kLeadDisableRecordingVideoStatusKey;
extern NSString *const kLeadDisableUploadingVideoStatusKey;
extern NSString *const kLeadDisableRecordingRoundVideoStatusKey;
extern NSString *const kLeadDisableUploadingRoundVideoStatusKey;
extern NSString *const kLeadDisableUploadingPhotoStatusKey;
extern NSString *const kLeadDisableUploadingFileStatusKey;
extern NSString *const kLeadDisableChoosingLocationStatusKey;
extern NSString *const kLeadDisableChoosingContactStatusKey;
extern NSString *const kLeadDisableChoosingStickerStatusKey;
extern NSString *const kLeadDisableEmojiInteractionStatusKey;
extern NSString *const kLeadDisableEmojiAcknowledgementStatusKey;
extern NSString *const kLeadDisablePlayingGameStatusKey;
extern NSString *const kLeadDisableSpeakingInGroupCallStatusKey;

// Network extras
extern NSString *const kLeadDisableAllAdsKey;
extern NSString *const kLeadForwardDropAuthorKey;
extern NSString *const kLeadDisableScreenshotNotificationKey;
extern NSString *const kLeadFakeDeviceEnabledKey;
extern NSString *const kLeadFakeDeviceNameKey;

typedef struct {
    BOOL ghostEnabled;
    // Presence (5)
    BOOL hideOnline;
    BOOL hideReadMessages;
    BOOL hideReadStories;
    BOOL readOnReply;
    BOOL keepVoiceUnread;
    // Activity (16)
    BOOL hideTyping;
    BOOL hideRecordingVoice;
    BOOL hideUploadingVoice;
    BOOL hideRecordingVideo;
    BOOL hideUploadingVideo;
    BOOL hideRecordingRoundVideo;
    BOOL hideUploadingRoundVideo;
    BOOL hideUploadingPhoto;
    BOOL hideUploadingFile;
    BOOL hideChoosingLocation;
    BOOL hideChoosingContact;
    BOOL hideChoosingSticker;
    BOOL hideEmojiInteraction;
    BOOL hideEmojiAcknowledgement;
    BOOL hidePlayingGame;
    BOOL hideSpeakingInGroupCall;
    // Extras (3 network switches; fakeDevice is handled in MTApiEnvironment)
    BOOL disableAllAds;
    BOOL forwardDropAuthor;
    BOOL disableScreenshotNotification;
} LeadMacConfig;

typedef NS_ENUM(NSInteger, LeadMacAction) {
    LeadMacActionPass = 0,
    LeadMacActionRewritePayload = 1,
    LeadMacActionFakeResponse = 2,
};

@interface LeadMacDecision : NSObject
@property (nonatomic, assign, readonly) LeadMacAction action;
@property (nonatomic, assign, readonly) int32_t functionID;
@property (nonatomic, copy, readonly) NSString *methodName;
@property (nonatomic, strong, readonly, nullable) NSData *replacementPayload;
@property (nonatomic, strong, readonly, nullable) NSData *fakeResponseData;
/// Non-nil when a read receipt was blocked and should be remembered for Read on Reply.
@property (nonatomic, copy, readonly, nullable) NSString *pendingReadPeerKey;
/// YES when messages.setTyping could not parse InputPeer/actionID (for diagnostic logging).
@property (nonatomic, assign, readonly) BOOL unmatchedTypingPayload;
@end

/// Ensures sensible first-run defaults exist (idempotent; respects user changes).
void LeadMacEnsureDefaultSettings(NSUserDefaults * _Nullable defaults);

/// Reads all Lead switches from NSUserDefaults (with optional LEADMAC_GHOST=0/1 override).
/// Uses a lock-free atomic cache when defaults is nil; reads directly when a custom defaults is passed.
LeadMacConfig LeadMacLoadConfig(NSUserDefaults * _Nullable defaults);

/// Invalidates the lock-free config cache used by LeadMacLoadConfig(nil).
void LeadMacInvalidateConfigCache(void);

/// Returns all 16 activity NSUserDefaults keys (in UI display order).
NSArray<NSString *> *LeadMacActivityKeys(void);

/// Returns all 21 Ghost Mode feature keys (5 presence + 16 activity).
NSArray<NSString *> *LeadMacGhostFeatureKeys(void);

/// Returns all keys transferable via Lead JSON export/import.
NSArray<NSString *> *LeadMacTransferableKeys(void);

/// Returns count of currently enabled Ghost Mode sub-switches (0..21).
NSInteger LeadMacEnabledGhostFeatureCount(NSUserDefaults * _Nullable defaults);

/// Enables Ghost Mode; if 0 sub-switches are on, activates the 4 Lead defaults.
BOOL LeadMacEnableGhostMode(NSUserDefaults * _Nullable defaults);

/// Pure TL payload evaluator for Ghost Mode + network extras.
LeadMacDecision *LeadMacEvaluateOutgoingPayload(NSData * _Nullable payload,
                                                LeadMacConfig config);

/// Returns YES if functionID is any outgoing method Lead handles (for zero-overhead fast path).
BOOL LeadMacIsHandledMethod(int32_t functionID);

/// Returns YES if functionID is an outgoing send method (for Read on Reply).
BOOL LeadMacIsSendMethod(int32_t functionID);

/// Extracts target peer key ("user:<id>", "chat:<id>", "channel:<id>") from a send payload.
NSString * _Nullable LeadMacExtractSendTargetPeerKey(NSData * _Nullable payload);

/// Extracts peer key from readHistory / channels.readHistory / readDiscussion payloads.
NSString * _Nullable LeadMacExtractReadPeerKey(NSData * _Nullable payload);

/// Returns short method name for handled TL constructors, or nil.
NSString * _Nullable LeadMacKnownMethodName(int32_t functionID);

/// Safely truncates a string to at most maxLen UTF-16 code units without splitting emoji pairs.
NSString *LeadMacTruncateString(NSString *input, NSUInteger maxLen);

/// Exports settings in iOS Lead compatible JSON format.
NSString * _Nullable LeadMacExportSettingsJSON(NSUserDefaults * _Nullable defaults);

/// Imports iOS/macOS Lead JSON string; returns count of applied keys (0 if invalid).
NSInteger LeadMacImportSettingsJSON(NSString * _Nullable rawJSON, NSUserDefaults * _Nullable defaults);

NS_ASSUME_NONNULL_END
