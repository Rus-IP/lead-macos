#import "LeadMacGhostLogic.h"
#include <stdlib.h>

NSString *const kLeadSettingsDidChangeNotification = @"LeadSettingsDidChangeNotification";

// Ghost Mode master & presence (100% matching iOS Lead keys)
NSString *const kLeadGhostModeEnabledKey          = @"LeadGhostModeEnabled";
NSString *const kLeadDisableOnlineStatusKey       = @"disableOnlineStatus";
NSString *const kLeadDisableMessageReadReceiptKey = @"disableMessageReadReceipt";
NSString *const kLeadDisableStoriesReadReceiptKey = @"disableStoriesReadReceipt";
NSString *const kLeadGhostReadOnReplyKey          = @"LeadGhostReadOnReply";
NSString *const kLeadGhostKeepVoiceUnreadKey      = @"LeadGhostKeepVoiceUnread";

// Ghost Mode 16 activity toggles (100% matching iOS Lead keys)
NSString *const kLeadDisableTypingStatusKey               = @"disableTypingStatus";
NSString *const kLeadDisableRecordingVoiceStatusKey       = @"disableRecordingVoiceStatus";
NSString *const kLeadDisableUploadingVoiceStatusKey       = @"disableUploadingVoiceStatus";
NSString *const kLeadDisableRecordingVideoStatusKey       = @"disableRecordingVideoStatus";
NSString *const kLeadDisableUploadingVideoStatusKey       = @"disableUploadingVideoStatus";
NSString *const kLeadDisableRecordingRoundVideoStatusKey  = @"disableRecordingRoundVideoStatus";
NSString *const kLeadDisableUploadingRoundVideoStatusKey  = @"disableUploadingRoundVideoStatus";
NSString *const kLeadDisableUploadingPhotoStatusKey       = @"disableUploadingPhotoStatus";
NSString *const kLeadDisableUploadingFileStatusKey        = @"disableUploadingFileStatus";
NSString *const kLeadDisableChoosingLocationStatusKey     = @"disableChoosingLocationStatus";
NSString *const kLeadDisableChoosingContactStatusKey      = @"disableChoosingContactStatus";
NSString *const kLeadDisableChoosingStickerStatusKey      = @"disableChoosingStickerStatus";
NSString *const kLeadDisableEmojiInteractionStatusKey     = @"disableEmojiInteractionStatus";
NSString *const kLeadDisableEmojiAcknowledgementStatusKey = @"disableEmojiAcknowledgementStatus";
NSString *const kLeadDisablePlayingGameStatusKey          = @"disablePlayingGameStatus";
NSString *const kLeadDisableSpeakingInGroupCallStatusKey  = @"disableSpeakingInGroupCallStatus";

// Network extras
NSString *const kLeadDisableAllAdsKey                = @"disableAllAds";
NSString *const kLeadForwardDropAuthorKey            = @"LeadForwardDropAuthor";
NSString *const kLeadDisableScreenshotNotificationKey = @"disableScreenshotNotification";
NSString *const kLeadFakeDeviceEnabledKey            = @"LeadFakeDeviceEnabled";
NSString *const kLeadFakeDeviceNameKey               = @"LeadFakeDeviceName";

static NSString *const kLeadDefaultsInitializedKey = @"LeadMacDefaultsInitializedV1";
static NSString *const kLeadSettingsMarker = @"lead-settings";
static NSString *const kLeadMacVersion = @"0.2.0-macos";

// InputPeer / InputChannel constructors
static const int32_t kTLInputPeerEmpty              = 2134579434;  // 0x7f3b18ea
static const int32_t kTLInputPeerSelf               = 2107670217;  // 0x7da07ec9
static const int32_t kTLInputPeerChat               = 900291769;   // 0x35a95cb9
static const int32_t kTLInputPeerUser               = -571955892;  // 0xdde8a54c
static const int32_t kTLInputPeerChannel            = 666680316;   // 0x27bcbbfc
static const int32_t kTLInputPeerUserFromMessage    = -1468331492; // 0xa87b0a1c
static const int32_t kTLInputPeerChannelFromMessage = -1121318848; // 0xbd2a0840

static const int32_t kTLInputChannel                = -212145112;  // 0xf35aec28
static const int32_t kTLInputChannelEmpty           = -292807034;  // 0xee8c1e86
static const int32_t kTLInputChannelFromMessage     = 1536380829;  // 0x5b934f9d

@interface LeadMacDecision ()
@property (nonatomic, assign, readwrite) LeadMacAction action;
@property (nonatomic, assign, readwrite) int32_t functionID;
@property (nonatomic, copy, readwrite) NSString *methodName;
@property (nonatomic, strong, readwrite, nullable) NSData *replacementPayload;
@property (nonatomic, strong, readwrite, nullable) NSData *fakeResponseData;
@property (nonatomic, copy, readwrite, nullable) NSString *pendingReadPeerKey;
@property (nonatomic, assign, readwrite) BOOL unmatchedTypingPayload;
@end

@implementation LeadMacDecision

+ (instancetype)passWithFunctionID:(int32_t)functionID name:(NSString *)name {
    LeadMacDecision *d = [[self alloc] init];
    d.action = LeadMacActionPass;
    d.functionID = functionID;
    d.methodName = name;
    return d;
}

+ (instancetype)rewriteWithFunctionID:(int32_t)functionID name:(NSString *)name payload:(NSData *)payload {
    LeadMacDecision *d = [[self alloc] init];
    d.action = LeadMacActionRewritePayload;
    d.functionID = functionID;
    d.methodName = name;
    d.replacementPayload = payload;
    return d;
}

+ (instancetype)fakeWithFunctionID:(int32_t)functionID
                              name:(NSString *)name
                          response:(NSData *)response
                    pendingPeerKey:(NSString * _Nullable)peerKey {
    LeadMacDecision *d = [[self alloc] init];
    d.action = LeadMacActionFakeResponse;
    d.functionID = functionID;
    d.methodName = name;
    d.fakeResponseData = response;
    d.pendingReadPeerKey = peerKey;
    return d;
}

@end

#pragma mark - Static TL Response Payloads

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

static NSData *LeadTLSponsoredMessagesEmptyData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint32_t ctor = kLeadTLSponsoredMessagesEmpty;
        data = [NSData dataWithBytes:&ctor length:sizeof(ctor)];
    });
    return data;
}

static NSData *LeadTLSponsoredPeersEmptyData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint32_t ctor = kLeadTLSponsoredPeersEmpty;
        data = [NSData dataWithBytes:&ctor length:sizeof(ctor)];
    });
    return data;
}

static NSData *LeadTLEmptyUpdatesData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // updates#74ae4240 updates:Vector<Update> users:Vector<User> chats:Vector<Chat> date:int seq:int
        uint32_t words[9] = {
            kLeadTLUpdates,
            kLeadTLVector, 0u,
            kLeadTLVector, 0u,
            kLeadTLVector, 0u,
            0u, 0u
        };
        data = [NSData dataWithBytes:words length:sizeof(words)];
    });
    return data;
}

NSString *LeadMacTruncateString(NSString *input, NSUInteger maxLen) {
    if (input.length <= maxLen) return input;
    NSRange range = [input rangeOfComposedCharacterSequenceAtIndex:maxLen];
    NSUInteger cut = (range.location < maxLen) ? range.location : maxLen;
    return [input substringToIndex:cut];
}

#pragma mark - Bounds-Checked TL Readers

static BOOL readInt32At(NSData *data, NSUInteger *offset, int32_t *outValue) {
    if (!data || *offset > data.length || data.length - *offset < 4) return NO;
    [data getBytes:outValue range:NSMakeRange(*offset, 4)];
    *offset += 4;
    return YES;
}

static BOOL readInt64At(NSData *data, NSUInteger *offset, int64_t *outValue) {
    if (!data || *offset > data.length || data.length - *offset < 8) return NO;
    [data getBytes:outValue range:NSMakeRange(*offset, 8)];
    *offset += 8;
    return YES;
}

static BOOL skipBytesAt(NSData *data, NSUInteger *offset, NSUInteger count) {
    if (!data || *offset > data.length || data.length - *offset < count) return NO;
    *offset += count;
    return YES;
}

static BOOL parseInputPeerKey(NSData *data, NSUInteger *offset, int depth, NSString * _Nullable *outKey) {
    if (depth > 4) return NO;
    int32_t ctor = 0;
    if (!readInt32At(data, offset, &ctor)) return NO;

    int64_t peerId = 0;
    switch (ctor) {
        case kTLInputPeerEmpty:
        case kTLInputPeerSelf:
            if (outKey) *outKey = nil;
            return YES;

        case kTLInputPeerChat:
            if (!readInt64At(data, offset, &peerId)) return NO;
            if (outKey) *outKey = peerId != 0 ? [NSString stringWithFormat:@"chat:%lld", peerId] : nil;
            return YES;

        case kTLInputPeerUser:
            if (!readInt64At(data, offset, &peerId) || !skipBytesAt(data, offset, 8)) return NO;
            if (outKey) *outKey = peerId != 0 ? [NSString stringWithFormat:@"user:%lld", peerId] : nil;
            return YES;

        case kTLInputPeerChannel:
            if (!readInt64At(data, offset, &peerId) || !skipBytesAt(data, offset, 8)) return NO;
            if (outKey) *outKey = peerId != 0 ? [NSString stringWithFormat:@"channel:%lld", peerId] : nil;
            return YES;

        case kTLInputPeerUserFromMessage: {
            if (!parseInputPeerKey(data, offset, depth + 1, NULL)) return NO;
            if (!skipBytesAt(data, offset, 4) || !readInt64At(data, offset, &peerId)) return NO;
            if (outKey) *outKey = peerId != 0 ? [NSString stringWithFormat:@"user:%lld", peerId] : nil;
            return YES;
        }

        case kTLInputPeerChannelFromMessage: {
            if (!parseInputPeerKey(data, offset, depth + 1, NULL)) return NO;
            if (!skipBytesAt(data, offset, 4) || !readInt64At(data, offset, &peerId)) return NO;
            if (outKey) *outKey = peerId != 0 ? [NSString stringWithFormat:@"channel:%lld", peerId] : nil;
            return YES;
        }

        default:
            return NO;
    }
}

static BOOL parseInputChannelKey(NSData *data, NSUInteger *offset, NSString * _Nullable *outKey) {
    int32_t ctor = 0;
    if (!readInt32At(data, offset, &ctor)) return NO;

    int64_t channelId = 0;
    switch (ctor) {
        case kTLInputChannel:
            if (!readInt64At(data, offset, &channelId) || !skipBytesAt(data, offset, 8)) return NO;
            if (outKey) *outKey = channelId != 0 ? [NSString stringWithFormat:@"channel:%lld", channelId] : nil;
            return YES;

        case kTLInputChannelFromMessage:
            if (!parseInputPeerKey(data, offset, 0, NULL)) return NO;
            if (!skipBytesAt(data, offset, 4) || !readInt64At(data, offset, &channelId)) return NO;
            if (outKey) *outKey = channelId != 0 ? [NSString stringWithFormat:@"channel:%lld", channelId] : nil;
            return YES;

        case kTLInputChannelEmpty:
            if (outKey) *outKey = nil;
            return YES;

        default:
            return NO;
    }
}

#pragma mark - Settings & Keys

static BOOL LeadBoolDefault(NSUserDefaults *defaults, NSString *key, BOOL fallback) {
    id val = [defaults objectForKey:key];
    if (val && [val respondsToSelector:@selector(boolValue)]) {
        return [val boolValue];
    }
    return fallback;
}

NSArray<NSString *> *LeadMacActivityKeys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keys = @[
            kLeadDisableTypingStatusKey,
            kLeadDisableRecordingVoiceStatusKey,
            kLeadDisableUploadingVoiceStatusKey,
            kLeadDisableRecordingVideoStatusKey,
            kLeadDisableUploadingVideoStatusKey,
            kLeadDisableRecordingRoundVideoStatusKey,
            kLeadDisableUploadingRoundVideoStatusKey,
            kLeadDisableUploadingPhotoStatusKey,
            kLeadDisableUploadingFileStatusKey,
            kLeadDisableChoosingLocationStatusKey,
            kLeadDisableChoosingContactStatusKey,
            kLeadDisableChoosingStickerStatusKey,
            kLeadDisableEmojiInteractionStatusKey,
            kLeadDisableEmojiAcknowledgementStatusKey,
            kLeadDisablePlayingGameStatusKey,
            kLeadDisableSpeakingInGroupCallStatusKey,
        ];
    });
    return keys;
}

NSArray<NSString *> *LeadMacGhostFeatureKeys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObjects:
            kLeadDisableOnlineStatusKey,
            kLeadDisableMessageReadReceiptKey,
            kLeadDisableStoriesReadReceiptKey,
            kLeadGhostReadOnReplyKey,
            kLeadGhostKeepVoiceUnreadKey,
            nil];
        [all addObjectsFromArray:LeadMacActivityKeys()];
        keys = [all copy];
    });
    return keys;
}

NSArray<NSString *> *LeadMacTransferableKeys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObject:kLeadGhostModeEnabledKey];
        [all addObjectsFromArray:LeadMacGhostFeatureKeys()];
        [all addObjectsFromArray:@[
            kLeadDisableAllAdsKey,
            kLeadForwardDropAuthorKey,
            kLeadDisableScreenshotNotificationKey,
            kLeadFakeDeviceEnabledKey,
            kLeadFakeDeviceNameKey,
        ]];
        keys = [all copy];
    });
    return keys;
}

void LeadMacEnsureDefaultSettings(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    if ([d boolForKey:kLeadDefaultsInitializedKey]) {
        return;
    }
    // Only seed defaults if the user has not already configured LeadGhostModeEnabled
    if ([d objectForKey:kLeadGhostModeEnabledKey] == nil) {
        [d setBool:YES forKey:kLeadGhostModeEnabledKey];
        [d setBool:YES forKey:kLeadDisableOnlineStatusKey];
        [d setBool:YES forKey:kLeadDisableMessageReadReceiptKey];
        [d setBool:YES forKey:kLeadDisableStoriesReadReceiptKey];
        [d setBool:YES forKey:kLeadGhostKeepVoiceUnreadKey];
        [d setBool:YES forKey:kLeadDisableTypingStatusKey];
    }
    [d setBool:YES forKey:kLeadDefaultsInitializedKey];
}

NSInteger LeadMacEnabledGhostFeatureCount(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    NSInteger count = 0;
    for (NSString *key in LeadMacGhostFeatureKeys()) {
        if (LeadBoolDefault(d, key, NO)) count++;
    }
    return count;
}

BOOL LeadMacEnableGhostMode(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    BOOL pickedDefaults = NO;
    if (LeadMacEnabledGhostFeatureCount(d) == 0) {
        for (NSString *key in @[
            kLeadDisableOnlineStatusKey,
            kLeadDisableTypingStatusKey,
            kLeadDisableMessageReadReceiptKey,
            kLeadDisableStoriesReadReceiptKey
        ]) {
            [d setBool:YES forKey:key];
        }
        pickedDefaults = YES;
    }
    [d setBool:YES forKey:kLeadGhostModeEnabledKey];
    return pickedDefaults;
}

LeadMacConfig LeadMacLoadConfig(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    LeadMacConfig cfg;
    cfg.ghostEnabled                  = LeadBoolDefault(d, kLeadGhostModeEnabledKey, NO);
    cfg.hideOnline                    = LeadBoolDefault(d, kLeadDisableOnlineStatusKey, NO);
    cfg.hideReadMessages              = LeadBoolDefault(d, kLeadDisableMessageReadReceiptKey, NO);
    cfg.hideReadStories               = LeadBoolDefault(d, kLeadDisableStoriesReadReceiptKey, NO);
    cfg.readOnReply                   = LeadBoolDefault(d, kLeadGhostReadOnReplyKey, NO);
    cfg.keepVoiceUnread               = LeadBoolDefault(d, kLeadGhostKeepVoiceUnreadKey, NO);

    cfg.hideTyping                    = LeadBoolDefault(d, kLeadDisableTypingStatusKey, NO);
    cfg.hideRecordingVoice            = LeadBoolDefault(d, kLeadDisableRecordingVoiceStatusKey, NO);
    cfg.hideUploadingVoice            = LeadBoolDefault(d, kLeadDisableUploadingVoiceStatusKey, NO);
    cfg.hideRecordingVideo            = LeadBoolDefault(d, kLeadDisableRecordingVideoStatusKey, NO);
    cfg.hideUploadingVideo            = LeadBoolDefault(d, kLeadDisableUploadingVideoStatusKey, NO);
    cfg.hideRecordingRoundVideo       = LeadBoolDefault(d, kLeadDisableRecordingRoundVideoStatusKey, NO);
    cfg.hideUploadingRoundVideo       = LeadBoolDefault(d, kLeadDisableUploadingRoundVideoStatusKey, NO);
    cfg.hideUploadingPhoto            = LeadBoolDefault(d, kLeadDisableUploadingPhotoStatusKey, NO);
    cfg.hideUploadingFile             = LeadBoolDefault(d, kLeadDisableUploadingFileStatusKey, NO);
    cfg.hideChoosingLocation          = LeadBoolDefault(d, kLeadDisableChoosingLocationStatusKey, NO);
    cfg.hideChoosingContact           = LeadBoolDefault(d, kLeadDisableChoosingContactStatusKey, NO);
    cfg.hideChoosingSticker           = LeadBoolDefault(d, kLeadDisableChoosingStickerStatusKey, NO);
    cfg.hideEmojiInteraction          = LeadBoolDefault(d, kLeadDisableEmojiInteractionStatusKey, NO);
    cfg.hideEmojiAcknowledgement      = LeadBoolDefault(d, kLeadDisableEmojiAcknowledgementStatusKey, NO);
    cfg.hidePlayingGame               = LeadBoolDefault(d, kLeadDisablePlayingGameStatusKey, NO);
    cfg.hideSpeakingInGroupCall       = LeadBoolDefault(d, kLeadDisableSpeakingInGroupCallStatusKey, NO);

    cfg.disableAllAds                 = LeadBoolDefault(d, kLeadDisableAllAdsKey, NO);
    cfg.forwardDropAuthor             = LeadBoolDefault(d, kLeadForwardDropAuthorKey, NO);
    cfg.disableScreenshotNotification = LeadBoolDefault(d, kLeadDisableScreenshotNotificationKey, NO);

    const char *envOverride = getenv("LEADMAC_GHOST");
    if (envOverride && envOverride[0] == '0') {
        cfg.ghostEnabled = NO;
    } else if (envOverride && envOverride[0] == '1') {
        cfg.ghostEnabled = YES;
    }
    return cfg;
}

#pragma mark - Method Classification & Peer Extraction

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
        case kLeadTLGetSponsoredMessages:         return @"messages.getSponsoredMessages";
        case kLeadTLGetSponsoredMessagesLegacy:   return @"messages.getSponsoredMessages.legacy";
        case kLeadTLGetSponsoredPeers:            return @"contacts.getSponsoredPeers";
        case kLeadTLSendScreenshotNotification:   return @"messages.sendScreenshotNotification";
        case kLeadTLMessagesForwardMessages:      return @"messages.forwardMessages";
        case kLeadTLMessagesSendMessage:          return @"messages.sendMessage";
        case kLeadTLMessagesSendMedia:            return @"messages.sendMedia";
        case kLeadTLMessagesSendMultiMedia:       return @"messages.sendMultiMedia";
        case kLeadTLMessagesSendInlineBotResult:  return @"messages.sendInlineBotResult";
        default: return nil;
    }
}

BOOL LeadMacIsSendMethod(int32_t functionID) {
    return functionID == kLeadTLMessagesSendMessage ||
           functionID == kLeadTLMessagesSendMedia ||
           functionID == kLeadTLMessagesSendMultiMedia ||
           functionID == kLeadTLMessagesSendInlineBotResult ||
           functionID == kLeadTLMessagesForwardMessages;
}

BOOL LeadMacIsHandledMethod(int32_t functionID) {
    return LeadMacKnownMethodName(functionID) != nil;
}

NSString * _Nullable LeadMacExtractReadPeerKey(NSData * _Nullable payload) {
    if (!payload || payload.length < 8) return nil;
    int32_t functionID = 0;
    [payload getBytes:&functionID length:4];
    NSUInteger offset = 4;
    NSString *key = nil;
    if (functionID == kLeadTLChannelsReadHistory) {
        return parseInputChannelKey(payload, &offset, &key) ? key : nil;
    }
    if (functionID == kLeadTLMessagesReadHistory || functionID == kLeadTLMessagesReadDiscussion) {
        return parseInputPeerKey(payload, &offset, 0, &key) ? key : nil;
    }
    return nil;
}

NSString * _Nullable LeadMacExtractSendTargetPeerKey(NSData * _Nullable payload) {
    if (!payload || payload.length < 12) return nil;
    int32_t functionID = 0;
    [payload getBytes:&functionID length:4];
    if (!LeadMacIsSendMethod(functionID)) return nil;

    NSUInteger offset = 8; // skip ctor (4) + flags (4)
    NSString *key = nil;
    if (functionID != kLeadTLMessagesForwardMessages) {
        return parseInputPeerKey(payload, &offset, 0, &key) ? key : nil;
    }
    // forwardMessages: flags:# from_peer:InputPeer id:Vector<int> random_id:Vector<long> to_peer:InputPeer
    if (!parseInputPeerKey(payload, &offset, 0, NULL)) return nil;
    for (int vec = 0; vec < 2; vec++) {
        int32_t ctor = 0, count = 0;
        if (!readInt32At(payload, &offset, &ctor) || !readInt32At(payload, &offset, &count)) return nil;
        if ((uint32_t)ctor != kLeadTLVector || count < 0 || count > 1000) return nil;
        NSUInteger elemSize = (vec == 0) ? 4u : 8u;
        if (!skipBytesAt(payload, &offset, (NSUInteger)count * elemSize)) return nil;
    }
    return parseInputPeerKey(payload, &offset, 0, &key) ? key : nil;
}

#pragma mark - Activity Action Evaluation

static BOOL shouldBlockTypingAction(int32_t actionID, LeadMacConfig cfg) {
    switch (actionID) {
        case kLeadTLActionTyping:               return cfg.hideTyping;
        case kLeadTLActionRecordingAudio:       return cfg.hideRecordingVoice;
        case kLeadTLActionUploadingVoice:       return cfg.hideUploadingVoice;
        case kLeadTLActionRecordingVideo:       return cfg.hideRecordingVideo;
        case kLeadTLActionUploadingVideo:       return cfg.hideUploadingVideo;
        case kLeadTLActionRecordingRoundVideo:  return cfg.hideRecordingRoundVideo;
        case kLeadTLActionUploadingRoundVideo:  return cfg.hideUploadingRoundVideo;
        case kLeadTLActionUploadingPhoto:       return cfg.hideUploadingPhoto;
        case kLeadTLActionUploadingFile:        return cfg.hideUploadingFile;
        case kLeadTLActionChoosingLocation:     return cfg.hideChoosingLocation;
        case kLeadTLActionChoosingContact:      return cfg.hideChoosingContact;
        case kLeadTLActionChoosingSticker:      return cfg.hideChoosingSticker;
        case kLeadTLActionEmojiInteraction:     return cfg.hideEmojiInteraction;
        case kLeadTLActionEmojiAcknowledgement: return cfg.hideEmojiAcknowledgement;
        case kLeadTLActionPlayingGame:          return cfg.hidePlayingGame;
        case kLeadTLActionSpeakingInGroupCall:  return cfg.hideSpeakingInGroupCall;
        default:                                return NO;
    }
}

#pragma mark - Outgoing Payload Evaluator

LeadMacDecision *LeadMacEvaluateOutgoingPayload(NSData * _Nullable payload, LeadMacConfig config) {
    if (!payload || payload.length < 4) {
        return [LeadMacDecision passWithFunctionID:0 name:@"short"];
    }

    int32_t functionID = 0;
    [payload getBytes:&functionID length:sizeof(functionID)];
    NSString *name = LeadMacKnownMethodName(functionID) ?: @"other";

    // 1. Non-Ghost network extras (independent of ghostEnabled)
    switch (functionID) {
        case kLeadTLGetSponsoredMessages:
        case kLeadTLGetSponsoredMessagesLegacy:
            if (config.disableAllAds) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLSponsoredMessagesEmptyData()
                                            pendingPeerKey:nil];
            }
            return [LeadMacDecision passWithFunctionID:functionID name:name];

        case kLeadTLGetSponsoredPeers:
            if (config.disableAllAds) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLSponsoredPeersEmptyData()
                                            pendingPeerKey:nil];
            }
            return [LeadMacDecision passWithFunctionID:functionID name:name];

        case kLeadTLSendScreenshotNotification:
            if (config.disableScreenshotNotification) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLEmptyUpdatesData()
                                            pendingPeerKey:nil];
            }
            return [LeadMacDecision passWithFunctionID:functionID name:name];

        case kLeadTLMessagesForwardMessages:
            if (config.forwardDropAuthor && payload.length >= 8) {
                uint32_t flags = 0;
                [payload getBytes:&flags range:NSMakeRange(4, 4)];
                if ((flags & (1u << 11)) == 0) {
                    flags |= (1u << 11);
                    NSMutableData *patched = [payload mutableCopy];
                    [patched replaceBytesInRange:NSMakeRange(4, 4) withBytes:&flags length:4];
                    return [LeadMacDecision rewriteWithFunctionID:functionID name:name payload:patched];
                }
            }
            return [LeadMacDecision passWithFunctionID:functionID name:name];

        default:
            break;
    }

    // 2. Ghost Mode features
    if (!config.ghostEnabled) {
        return [LeadMacDecision passWithFunctionID:functionID name:name];
    }

    switch (functionID) {
        case kLeadTLAccountUpdateStatus: {
            if (!config.hideOnline || payload.length != 8) break;
            uint32_t offlineFlag = 0;
            [payload getBytes:&offlineFlag range:NSMakeRange(4, 4)];
            if (offlineFlag == kLeadTLBoolFalse) {
                NSMutableData *patched = [payload mutableCopy];
                uint32_t trueCtor = kLeadTLBoolTrue;
                [patched replaceBytesInRange:NSMakeRange(4, 4) withBytes:&trueCtor length:4];
                return [LeadMacDecision rewriteWithFunctionID:functionID name:name payload:patched];
            }
            break;
        }

        case kLeadTLMessagesSetTyping: {
            NSUInteger offset = 4;
            int32_t flags = 0;
            if (!readInt32At(payload, &offset, &flags) ||
                !parseInputPeerKey(payload, &offset, 0, NULL)) {
                LeadMacDecision *d = [LeadMacDecision passWithFunctionID:functionID name:name];
                d.unmatchedTypingPayload = YES;
                return d;
            }
            if ((flags & (1 << 0)) != 0) {
                if (!skipBytesAt(payload, &offset, 4)) {
                    LeadMacDecision *d = [LeadMacDecision passWithFunctionID:functionID name:name];
                    d.unmatchedTypingPayload = YES;
                    return d;
                }
            }
            int32_t actionID = 0;
            if (!readInt32At(payload, &offset, &actionID)) {
                LeadMacDecision *d = [LeadMacDecision passWithFunctionID:functionID name:name];
                d.unmatchedTypingPayload = YES;
                return d;
            }
            if (shouldBlockTypingAction(actionID, config)) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLBoolTrueData()
                                            pendingPeerKey:nil];
            }
            break;
        }

        case kLeadTLMessagesSetEncryptedTyping:
            if (config.hideTyping) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLBoolTrueData()
                                            pendingPeerKey:nil];
            }
            break;

        case kLeadTLMessagesReadHistory:
            if (config.hideReadMessages) {
                NSString *peerKey = config.readOnReply ? LeadMacExtractReadPeerKey(payload) : nil;
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLAffectedMessagesEmptyData()
                                            pendingPeerKey:peerKey];
            }
            break;

        case kLeadTLChannelsReadHistory:
        case kLeadTLMessagesReadDiscussion:
            if (config.hideReadMessages) {
                NSString *peerKey = config.readOnReply ? LeadMacExtractReadPeerKey(payload) : nil;
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLBoolTrueData()
                                            pendingPeerKey:peerKey];
            }
            break;

        case kLeadTLMessagesReadEncryptedHistory:
            if (config.hideReadMessages) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLBoolTrueData()
                                            pendingPeerKey:nil];
            }
            break;

        case kLeadTLMessagesReadMessageContents:
            if (config.keepVoiceUnread) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLAffectedMessagesEmptyData()
                                            pendingPeerKey:nil];
            }
            break;

        case kLeadTLChannelsReadMessageContents:
            if (config.keepVoiceUnread) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLBoolTrueData()
                                            pendingPeerKey:nil];
            }
            break;

        case kLeadTLStoriesReadStories:
            if (config.hideReadStories) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLEmptyVectorData()
                                            pendingPeerKey:nil];
            }
            break;

        case kLeadTLStoriesIncrementViews:
            if (config.hideReadStories) {
                return [LeadMacDecision fakeWithFunctionID:functionID
                                                      name:name
                                                  response:LeadTLBoolTrueData()
                                            pendingPeerKey:nil];
            }
            break;

        default:
            break;
    }

    return [LeadMacDecision passWithFunctionID:functionID name:name];
}

#pragma mark - Settings Export / Import (iOS Lead JSON compatible)

NSString * _Nullable LeadMacExportSettingsJSON(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSString *key in LeadMacTransferableKeys()) {
        id val = [d objectForKey:key];
        if (val && [NSJSONSerialization isValidJSONObject:@{ key : val }]) {
            values[key] = val;
        }
    }
    NSDictionary *payload = @{
        @"lead" : kLeadSettingsMarker,
        @"v" : @1,
        @"version" : kLeadMacVersion,
        @"values" : values,
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload
                                                   options:NSJSONWritingSortedKeys
                                                     error:nil];
    if (!json) return nil;
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

NSInteger LeadMacImportSettingsJSON(NSString * _Nullable rawJSON, NSUserDefaults * _Nullable defaults) {
    if (!rawJSON.length) return 0;
    NSRange start = [rawJSON rangeOfString:@"{"];
    NSRange end = [rawJSON rangeOfString:@"}" options:NSBackwardsSearch];
    if (start.location == NSNotFound || end.location == NSNotFound || end.location <= start.location) {
        return 0;
    }
    NSString *slice = [rawJSON substringWithRange:NSMakeRange(start.location, end.location - start.location + 1)];
    NSData *data = [slice dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return 0;

    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![parsed isKindOfClass:[NSDictionary class]]) return 0;
    NSDictionary *payload = (NSDictionary *)parsed;
    if (![payload[@"lead"] isEqual:kLeadSettingsMarker]) return 0;

    id rawValues = payload[@"values"];
    if (![rawValues isKindOfClass:[NSDictionary class]]) return 0;
    NSDictionary *values = (NSDictionary *)rawValues;

    NSSet<NSString *> *allowed = [NSSet setWithArray:LeadMacTransferableKeys()];
    NSUserDefaults *d = defaults ?: [NSUserDefaults standardUserDefaults];
    NSInteger applied = 0;

    for (id keyObj in values) {
        if (![keyObj isKindOfClass:[NSString class]]) continue;
        NSString *key = (NSString *)keyObj;
        if (![allowed containsObject:key]) continue;

        id val = values[key];
        if ([key isEqualToString:kLeadFakeDeviceNameKey]) {
            if ([val isKindOfClass:[NSString class]]) {
                NSString *trimmed = [(NSString *)val stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                trimmed = LeadMacTruncateString(trimmed, 64);
                if (trimmed.length > 0) {
                    [d setObject:trimmed forKey:key];
                    applied++;
                }
            }
        } else if ([val isKindOfClass:[NSNumber class]]) {
            [d setBool:[(NSNumber *)val boolValue] forKey:key];
            applied++;
        }
    }

    if (applied > 0) {
        [d setBool:YES forKey:kLeadDefaultsInitializedKey];
    }
    return applied;
}
