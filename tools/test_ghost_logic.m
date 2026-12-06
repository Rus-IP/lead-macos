#import <Foundation/Foundation.h>
#import "../Sources/LeadMacGhostLogic.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void appendU32(NSMutableData *d, uint32_t v) { [d appendBytes:&v length:4]; }
static void appendI32(NSMutableData *d, int32_t v)  { [d appendBytes:&v length:4]; }
static void appendI64(NSMutableData *d, int64_t v)  { [d appendBytes:&v length:8]; }

static uint32_t readWord(NSData *data, NSUInteger offset) {
    uint32_t w = 0;
    [data getBytes:&w range:NSMakeRange(offset, 4)];
    return w;
}

static LeadMacConfig allOnConfig(void) {
    LeadMacConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.ghostEnabled = YES;
    cfg.hideOnline = YES;
    cfg.hideReadMessages = YES;
    cfg.hideReadStories = YES;
    cfg.readOnReply = YES;
    cfg.keepVoiceUnread = YES;
    cfg.hideTyping = YES;
    cfg.hideRecordingVoice = YES;
    cfg.hideUploadingVoice = YES;
    cfg.hideRecordingVideo = YES;
    cfg.hideUploadingVideo = YES;
    cfg.hideRecordingRoundVideo = YES;
    cfg.hideUploadingRoundVideo = YES;
    cfg.hideUploadingPhoto = YES;
    cfg.hideUploadingFile = YES;
    cfg.hideChoosingLocation = YES;
    cfg.hideChoosingContact = YES;
    cfg.hideChoosingSticker = YES;
    cfg.hideEmojiInteraction = YES;
    cfg.hideEmojiAcknowledgement = YES;
    cfg.hidePlayingGame = YES;
    cfg.hideSpeakingInGroupCall = YES;
    cfg.disableAllAds = YES;
    cfg.forwardDropAuthor = YES;
    cfg.disableScreenshotNotification = YES;
    return cfg;
}

static NSData *makeTypingPayload(int32_t flags, int64_t userId, BOOL hasTopic, int32_t actionID) {
    NSMutableData *d = [NSMutableData data];
    appendI32(d, kLeadTLMessagesSetTyping);
    appendI32(d, flags);
    appendI32(d, -571955892); // inputPeerUser
    appendI64(d, userId);
    appendI64(d, 0x1122334455667788LL); // access_hash
    if (hasTopic) appendI32(d, 42);
    appendI32(d, actionID);
    return d;
}

int main(void) {
    @autoreleasepool {
        LeadMacConfig on = allOnConfig();
        LeadMacConfig ghostOff = on;
        ghostOff.ghostEnabled = NO;

        // 1. account.updateStatus rewrite & pass
        {
            NSMutableData *req = [NSMutableData data];
            appendI32(req, kLeadTLAccountUpdateStatus);
            appendU32(req, kLeadTLBoolFalse);
            LeadMacDecision *d = LeadMacEvaluateOutgoingPayload(req, on);
            assert(d.action == LeadMacActionRewritePayload);
            assert(d.replacementPayload.length == 8);
            assert(readWord(d.replacementPayload, 4) == kLeadTLBoolTrue);

            assert(LeadMacEvaluateOutgoingPayload(req, ghostOff).action == LeadMacActionPass);

            NSMutableData *alreadyOffline = [NSMutableData data];
            appendI32(alreadyOffline, kLeadTLAccountUpdateStatus);
            appendU32(alreadyOffline, kLeadTLBoolTrue);
            assert(LeadMacEvaluateOutgoingPayload(alreadyOffline, on).action == LeadMacActionPass);
        }

        // 2. messages.setTyping granular parsing (with/without topic, specific action toggle, cancel action, malformed)
        {
            NSData *typing = makeTypingPayload(0, 12345, NO, kLeadTLActionTyping);
            LeadMacDecision *d1 = LeadMacEvaluateOutgoingPayload(typing, on);
            assert(d1.action == LeadMacActionFakeResponse && readWord(d1.fakeResponseData, 0) == kLeadTLBoolTrue);

            NSData *voiceTopic = makeTypingPayload(1, 12345, YES, kLeadTLActionRecordingAudio);
            LeadMacDecision *d2 = LeadMacEvaluateOutgoingPayload(voiceTopic, on);
            assert(d2.action == LeadMacActionFakeResponse);

            LeadMacConfig onlyTypingOff = on;
            onlyTypingOff.hideRecordingVoice = NO;
            assert(LeadMacEvaluateOutgoingPayload(voiceTopic, onlyTypingOff).action == LeadMacActionPass);
            assert(LeadMacEvaluateOutgoingPayload(typing, onlyTypingOff).action == LeadMacActionFakeResponse);

            // sendMessageCancelAction#fd5ec8f5 should pass untouched
            NSData *cancel = makeTypingPayload(0, 12345, NO, (int32_t)0xfd5ec8f5u);
            LeadMacDecision *dc = LeadMacEvaluateOutgoingPayload(cancel, on);
            assert(dc.action == LeadMacActionPass && !dc.unmatchedTypingPayload);

            // Malformed typing payload must pass and flag unmatchedTypingPayload
            NSMutableData *bad = [NSMutableData data];
            appendI32(bad, kLeadTLMessagesSetTyping);
            appendI32(bad, 0);
            appendI32(bad, 0x01020304); // unknown InputPeer ctor
            LeadMacDecision *db = LeadMacEvaluateOutgoingPayload(bad, on);
            assert(db.action == LeadMacActionPass && db.unmatchedTypingPayload);
        }

        // 3. messages.readHistory + channels.readHistory + Read on Reply peer key extraction
        {
            NSMutableData *readUser = [NSMutableData data];
            appendI32(readUser, kLeadTLMessagesReadHistory);
            appendI32(readUser, -571955892); // inputPeerUser
            appendI64(readUser, 777001);
            appendI64(readUser, 99);
            appendI32(readUser, 500); // max_id

            LeadMacDecision *dr = LeadMacEvaluateOutgoingPayload(readUser, on);
            assert(dr.action == LeadMacActionFakeResponse);
            assert(dr.fakeResponseData.length == 12);
            assert(readWord(dr.fakeResponseData, 0) == kLeadTLAffectedMessages);
            assert([dr.pendingReadPeerKey isEqualToString:@"user:777001"]);

            LeadMacConfig noRor = on;
            noRor.readOnReply = NO;
            assert(LeadMacEvaluateOutgoingPayload(readUser, noRor).pendingReadPeerKey == nil);

            NSMutableData *readChan = [NSMutableData data];
            appendI32(readChan, kLeadTLChannelsReadHistory);
            appendI32(readChan, -212145112); // inputChannel
            appendI64(readChan, 888002);
            appendI64(readChan, 55);
            appendI32(readChan, 100);
            LeadMacDecision *dc = LeadMacEvaluateOutgoingPayload(readChan, on);
            assert(dc.action == LeadMacActionFakeResponse && dc.fakeResponseData.length == 4);
            assert([dc.pendingReadPeerKey isEqualToString:@"channel:888002"]);
        }

        // 4. Send target peer key extraction (sendMessage & forwardMessages)
        {
            NSMutableData *sendMsg = [NSMutableData data];
            appendI32(sendMsg, kLeadTLMessagesSendMessage);
            appendI32(sendMsg, 0);
            appendI32(sendMsg, -571955892); // inputPeerUser
            appendI64(sendMsg, 777001);
            appendI64(sendMsg, 99);
            assert([LeadMacExtractSendTargetPeerKey(sendMsg) isEqualToString:@"user:777001"]);

            NSMutableData *fwd = [NSMutableData data];
            appendI32(fwd, kLeadTLMessagesForwardMessages);
            appendI32(fwd, 0); // flags without drop_author
            appendI32(fwd, 900291769); // from_peer: inputPeerChat
            appendI64(fwd, 100);
            appendU32(fwd, kLeadTLVector);
            appendI32(fwd, 1);
            appendI32(fwd, 555); // id[0]
            appendU32(fwd, kLeadTLVector);
            appendI32(fwd, 1);
            appendI64(fwd, 999999); // random_id[0]
            appendI32(fwd, 666680316); // to_peer: inputPeerChannel
            appendI64(fwd, 888002);
            appendI64(fwd, 44);
            assert([LeadMacExtractSendTargetPeerKey(fwd) isEqualToString:@"channel:888002"]);

            // Forward drop_author sets bit 11 EVEN when ghostEnabled == NO
            LeadMacDecision *df = LeadMacEvaluateOutgoingPayload(fwd, ghostOff);
            assert(df.action == LeadMacActionRewritePayload);
            assert((readWord(df.replacementPayload, 4) & (1u << 11)) != 0);
            // Already has bit 11 -> pass
            assert(LeadMacEvaluateOutgoingPayload(df.replacementPayload, ghostOff).action == LeadMacActionPass);
        }

        // 5. Ads & Screenshot notification work independently of ghostEnabled
        {
            NSMutableData *ads = [NSMutableData data];
            appendI32(ads, kLeadTLGetSponsoredMessages);
            LeadMacDecision *da = LeadMacEvaluateOutgoingPayload(ads, ghostOff);
            assert(da.action == LeadMacActionFakeResponse && readWord(da.fakeResponseData, 0) == kLeadTLSponsoredMessagesEmpty);

            NSMutableData *peers = [NSMutableData data];
            appendI32(peers, kLeadTLGetSponsoredPeers);
            LeadMacDecision *dp = LeadMacEvaluateOutgoingPayload(peers, ghostOff);
            assert(dp.action == LeadMacActionFakeResponse && readWord(dp.fakeResponseData, 0) == kLeadTLSponsoredPeersEmpty);

            NSMutableData *shot = [NSMutableData data];
            appendI32(shot, kLeadTLSendScreenshotNotification);
            LeadMacDecision *ds = LeadMacEvaluateOutgoingPayload(shot, ghostOff);
            assert(ds.action == LeadMacActionFakeResponse && ds.fakeResponseData.length == 36);
            assert(readWord(ds.fakeResponseData, 0) == kLeadTLUpdates);
            assert(readWord(ds.fakeResponseData, 4) == kLeadTLVector && readWord(ds.fakeResponseData, 8) == 0u);
            assert(readWord(ds.fakeResponseData, 12) == kLeadTLVector && readWord(ds.fakeResponseData, 16) == 0u);
            assert(readWord(ds.fakeResponseData, 20) == kLeadTLVector && readWord(ds.fakeResponseData, 24) == 0u);
            assert(readWord(ds.fakeResponseData, 28) == 0u && readWord(ds.fakeResponseData, 32) == 0u);
        }

        // 6. Stories & readMessageContents
        {
            NSMutableData *sr = [NSMutableData data];
            appendI32(sr, kLeadTLStoriesReadStories);
            LeadMacDecision *d = LeadMacEvaluateOutgoingPayload(sr, on);
            assert(d.action == LeadMacActionFakeResponse && d.fakeResponseData.length == 8);
            assert(readWord(d.fakeResponseData, 0) == kLeadTLVector && readWord(d.fakeResponseData, 4) == 0u);

            NSMutableData *rc = [NSMutableData data];
            appendI32(rc, kLeadTLMessagesReadMessageContents);
            LeadMacDecision *dm = LeadMacEvaluateOutgoingPayload(rc, on);
            assert(dm.action == LeadMacActionFakeResponse && dm.fakeResponseData.length == 12);
        }

        // 7. Defaults, EnableGhostMode, JSON Export & Import (iOS Lead compatibility)
        {
            NSString *suite = @"ru.leadmac.test.full";
            NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:suite];
            [ud removePersistentDomainForName:suite];
            unsetenv("LEADMAC_GHOST");

            LeadMacEnsureDefaultSettings(ud);
            assert([ud boolForKey:kLeadGhostModeEnabledKey] == YES);
            assert(LeadMacEnabledGhostFeatureCount(ud) == 5);

            // Turn all sub-toggles off, then re-enable via LeadMacEnableGhostMode -> picks 4 Lead defaults
            for (NSString *k in LeadMacGhostFeatureKeys()) [ud setBool:NO forKey:k];
            [ud setBool:NO forKey:kLeadGhostModeEnabledKey];
            assert(LeadMacEnableGhostMode(ud) == YES);
            assert(LeadMacEnabledGhostFeatureCount(ud) == 4);

            // Set extra keys and export JSON
            [ud setBool:YES forKey:kLeadDisableAllAdsKey];
            [ud setBool:YES forKey:kLeadDisableChoosingStickerStatusKey];
            [ud setObject:@"My Mac Studio" forKey:kLeadFakeDeviceNameKey];
            NSString *json = LeadMacExportSettingsJSON(ud);
            assert(json.length > 0 && [json containsString:@"lead-settings"]);

            // Import into a fresh suite (wrapped in chat text)
            NSString *suite2 = @"ru.leadmac.test.import";
            NSUserDefaults *ud2 = [[NSUserDefaults alloc] initWithSuiteName:suite2];
            [ud2 removePersistentDomainForName:suite2];
            NSString *wrapped = [NSString stringWithFormat:@"Check my Lead config:\n%@\nthanks!", json];
            NSInteger imported = LeadMacImportSettingsJSON(wrapped, ud2);
            assert(imported > 5);
            assert([ud2 boolForKey:kLeadDisableAllAdsKey] == YES);
            assert([ud2 boolForKey:kLeadDisableChoosingStickerStatusKey] == YES);
            assert([[ud2 stringForKey:kLeadFakeDeviceNameKey] isEqualToString:@"My Mac Studio"]);

            // Reject invalid JSON
            assert(LeadMacImportSettingsJSON(@"{\"lead\":\"other\",\"values\":{\"disableAllAds\":true}}", ud2) == 0);

            [ud removePersistentDomainForName:suite];
            [ud2 removePersistentDomainForName:suite2];
        }

        // 8. Activity keys count == 16, Ghost feature keys count == 21, and all 16 actions blocked when enabled
        {
            assert(LeadMacActivityKeys().count == 16);
            assert(LeadMacGhostFeatureKeys().count == 21);
            int32_t allActions[16] = {
                kLeadTLActionTyping, kLeadTLActionRecordingAudio, kLeadTLActionUploadingVoice,
                kLeadTLActionRecordingVideo, kLeadTLActionUploadingVideo, kLeadTLActionRecordingRoundVideo,
                kLeadTLActionUploadingRoundVideo, kLeadTLActionUploadingPhoto, kLeadTLActionUploadingFile,
                kLeadTLActionChoosingLocation, kLeadTLActionChoosingContact, kLeadTLActionChoosingSticker,
                kLeadTLActionEmojiInteraction, kLeadTLActionEmojiAcknowledgement, kLeadTLActionPlayingGame,
                kLeadTLActionSpeakingInGroupCall
            };
            for (int i = 0; i < 16; i++) {
                NSData *p = makeTypingPayload(0, 123, NO, allActions[i]);
                assert(LeadMacEvaluateOutgoingPayload(p, on).action == LeadMacActionFakeResponse);
            }

            // Emoji-safe truncation
            NSString *emojiStr = @"😀😀😀😀😀"; // length 10 UTF-16 units
            NSString *trunc = LeadMacTruncateString(emojiStr, 5);
            assert(trunc.length == 4);
        }

        // 9. LeadMacIsHandledMethod excludes pure send methods; lock-free LeadMacLoadConfig(nil) cache & invalidation
        {
            assert(LeadMacIsHandledMethod(kLeadTLMessagesSendMessage) == NO);
            assert(LeadMacIsHandledMethod(kLeadTLMessagesSendMedia) == NO);
            assert(LeadMacIsHandledMethod(kLeadTLMessagesSendMultiMedia) == NO);
            assert(LeadMacIsHandledMethod(kLeadTLMessagesSendInlineBotResult) == NO);
            // forwardMessages IS handled (for forwardDropAuthor) and IS a send method
            assert(LeadMacIsHandledMethod(kLeadTLMessagesForwardMessages) == YES);
            assert(LeadMacIsSendMethod(kLeadTLMessagesSendMessage) == YES);
            assert(LeadMacIsSendMethod(kLeadTLMessagesSendMedia) == YES);
            assert(LeadMacIsSendMethod(kLeadTLMessagesSendMultiMedia) == YES);
            assert(LeadMacIsSendMethod(kLeadTLMessagesSendInlineBotResult) == YES);
            assert(LeadMacIsSendMethod(kLeadTLMessagesForwardMessages) == YES);
            assert(LeadMacIsHandledMethod(kLeadTLAccountUpdateStatus) == YES);
            assert(LeadMacIsHandledMethod(kLeadTLMessagesSetTyping) == YES);
            assert(LeadMacIsHandledMethod(kLeadTLMessagesReadHistory) == YES);
            assert(LeadMacIsHandledMethod(kLeadTLGetSponsoredMessages) == YES);
            assert(LeadMacIsHandledMethod(0x12345678) == NO);

            // Test LeadMacLoadConfig(nil) atomic cache + LeadMacInvalidateConfigCache() + notification invalidation
            NSUserDefaults *std = [NSUserDefaults standardUserDefaults];
            NSArray<NSString *> *testKeys = @[
                kLeadGhostModeEnabledKey,
                kLeadDisableOnlineStatusKey,
                kLeadDisableSpeakingInGroupCallStatusKey,
                kLeadDisableAllAdsKey,
                kLeadDisableScreenshotNotificationKey
            ];
            NSMutableDictionary<NSString *, id> *saved = [NSMutableDictionary dictionary];
            for (NSString *k in testKeys) {
                id existing = [std objectForKey:k];
                if (existing) saved[k] = existing;
            }

            [std setBool:YES forKey:kLeadGhostModeEnabledKey];
            [std setBool:YES forKey:kLeadDisableOnlineStatusKey];
            [std setBool:YES forKey:kLeadDisableSpeakingInGroupCallStatusKey];
            [std setBool:NO  forKey:kLeadDisableAllAdsKey];
            [std setBool:YES forKey:kLeadDisableScreenshotNotificationKey];
            LeadMacInvalidateConfigCache();

            LeadMacConfig c1 = LeadMacLoadConfig(nil);
            assert(c1.ghostEnabled == YES);
            assert(c1.hideOnline == YES);
            assert(c1.hideSpeakingInGroupCall == YES);
            assert(c1.disableAllAds == NO);
            assert(c1.disableScreenshotNotification == YES);

            // Second read hits lock-free cache and returns identical values
            LeadMacConfig c1Cached = LeadMacLoadConfig(nil);
            assert(c1Cached.ghostEnabled == YES && c1Cached.hideOnline == YES &&
                   c1Cached.hideSpeakingInGroupCall == YES && c1Cached.disableAllAds == NO &&
                   c1Cached.disableScreenshotNotification == YES);

            // Mutate defaults and invalidate explicitly
            [std setBool:NO  forKey:kLeadGhostModeEnabledKey];
            [std setBool:NO  forKey:kLeadDisableOnlineStatusKey];
            [std setBool:NO  forKey:kLeadDisableSpeakingInGroupCallStatusKey];
            [std setBool:YES forKey:kLeadDisableAllAdsKey];
            [std setBool:NO  forKey:kLeadDisableScreenshotNotificationKey];
            LeadMacInvalidateConfigCache();

            LeadMacConfig c2 = LeadMacLoadConfig(nil);
            assert(c2.ghostEnabled == NO);
            assert(c2.hideOnline == NO);
            assert(c2.hideSpeakingInGroupCall == NO);
            assert(c2.disableAllAds == YES);
            assert(c2.disableScreenshotNotification == NO);

            // Mutate and invalidate via kLeadSettingsDidChangeNotification
            [std setBool:YES forKey:kLeadGhostModeEnabledKey];
            [std setBool:NO  forKey:kLeadDisableAllAdsKey];
            [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:nil];

            LeadMacConfig c3 = LeadMacLoadConfig(nil);
            assert(c3.ghostEnabled == YES);
            assert(c3.disableAllAds == NO);

            // Non-nil defaults bypasses the nil cache
            NSString *isoSuite = @"ru.leadmac.test.cache.isolated";
            NSUserDefaults *iso = [[NSUserDefaults alloc] initWithSuiteName:isoSuite];
            [iso removePersistentDomainForName:isoSuite];
            [iso setBool:NO  forKey:kLeadGhostModeEnabledKey];
            [iso setBool:YES forKey:kLeadDisableAllAdsKey];
            LeadMacConfig cIso = LeadMacLoadConfig(iso);
            assert(cIso.ghostEnabled == NO && cIso.disableAllAds == YES);
            [iso removePersistentDomainForName:isoSuite];

            // Restore standardUserDefaults keys
            for (NSString *k in testKeys) {
                id orig = saved[k];
                if (orig) {
                    [std setObject:orig forKey:k];
                } else {
                    [std removeObjectForKey:k];
                }
            }
            LeadMacInvalidateConfigCache();
        }

        printf("test_ghost_logic: ALL 9 SUITES PASSED\n");
    }
    return 0;
}
