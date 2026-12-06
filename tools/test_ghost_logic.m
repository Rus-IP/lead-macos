#import <Foundation/Foundation.h>
#import "../Sources/LeadMacGhostLogic.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

static NSData *makeWords(const uint32_t *words, size_t count) {
    return [NSData dataWithBytes:words length:count * sizeof(uint32_t)];
}

static LeadMacGhostConfig allOnConfig(void) {
    LeadMacGhostConfig cfg = { YES, YES, YES, YES, YES, YES };
    return cfg;
}

static uint32_t readWord(NSData *data, NSUInteger offset) {
    uint32_t w = 0;
    [data getBytes:&w range:NSMakeRange(offset, 4)];
    return w;
}

int main(void) {
    @autoreleasepool {
        LeadMacGhostConfig on = allOnConfig();
        LeadMacGhostConfig off = { NO, YES, YES, YES, YES, YES };

        // 1. account.updateStatus(offline: false) -> rewritten to boolTrue at offset 4
        {
            uint32_t onlineReq[2] = { (uint32_t)kLeadTLAccountUpdateStatus, kLeadTLBoolFalse };
            LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(onlineReq, 2), on);
            assert(d.action == LeadMacGhostActionRewritePayload);
            assert(d.replacementPayload.length == 8);
            assert(readWord(d.replacementPayload, 0) == (uint32_t)kLeadTLAccountUpdateStatus);
            assert(readWord(d.replacementPayload, 4) == kLeadTLBoolTrue);
        }

        // 2. account.updateStatus(offline: true) and malformed 4-byte payload -> pass untouched
        {
            uint32_t offlineReq[2] = { (uint32_t)kLeadTLAccountUpdateStatus, kLeadTLBoolTrue };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(offlineReq, 2), on).action == LeadMacGhostActionPass);

            uint32_t shortReq[1] = { (uint32_t)kLeadTLAccountUpdateStatus };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(shortReq, 1), on).action == LeadMacGhostActionPass);
        }

        // 3. messages.setTyping & messages.setEncryptedTyping -> fake boolTrue
        {
            uint32_t typingReq[2] = { (uint32_t)kLeadTLMessagesSetTyping, 0u };
            LeadMacGhostDecision *d1 = LeadMacEvaluateOutgoingPayload(makeWords(typingReq, 2), on);
            assert(d1.action == LeadMacGhostActionFakeResponse);
            assert(d1.fakeResponseData.length == 4);
            assert(readWord(d1.fakeResponseData, 0) == kLeadTLBoolTrue);

            uint32_t encTyping[1] = { (uint32_t)kLeadTLMessagesSetEncryptedTyping };
            LeadMacGhostDecision *d2 = LeadMacEvaluateOutgoingPayload(makeWords(encTyping, 1), on);
            assert(d2.action == LeadMacGhostActionFakeResponse);
            assert(d2.fakeResponseData.length == 4);
            assert(readWord(d2.fakeResponseData, 0) == kLeadTLBoolTrue);
        }

        // 4. messages.readHistory -> fake messages.affectedMessages(0, 0)
        {
            uint32_t readReq[1] = { (uint32_t)kLeadTLMessagesReadHistory };
            LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(readReq, 1), on);
            assert(d.action == LeadMacGhostActionFakeResponse);
            assert(d.fakeResponseData.length == 12);
            assert(readWord(d.fakeResponseData, 0) == kLeadTLAffectedMessages);
            assert(readWord(d.fakeResponseData, 4) == 0u);
            assert(readWord(d.fakeResponseData, 8) == 0u);
        }

        // 5. channels.readHistory & messages.readDiscussion & readEncryptedHistory -> boolTrue
        {
            int32_t methods[3] = {
                kLeadTLChannelsReadHistory,
                kLeadTLMessagesReadDiscussion,
                kLeadTLMessagesReadEncryptedHistory
            };
            for (int i = 0; i < 3; i++) {
                uint32_t req[1] = { (uint32_t)methods[i] };
                LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(req, 1), on);
                assert(d.action == LeadMacGhostActionFakeResponse);
                assert(d.fakeResponseData.length == 4);
                assert(readWord(d.fakeResponseData, 0) == kLeadTLBoolTrue);
            }
        }

        // 6. messages.readMessageContents -> affectedMessages, channels.readMessageContents -> boolTrue
        {
            uint32_t mReq[1] = { (uint32_t)kLeadTLMessagesReadMessageContents };
            LeadMacGhostDecision *md = LeadMacEvaluateOutgoingPayload(makeWords(mReq, 1), on);
            assert(md.action == LeadMacGhostActionFakeResponse);
            assert(md.fakeResponseData.length == 12);
            assert(readWord(md.fakeResponseData, 0) == kLeadTLAffectedMessages);

            uint32_t cReq[1] = { (uint32_t)kLeadTLChannelsReadMessageContents };
            LeadMacGhostDecision *cd = LeadMacEvaluateOutgoingPayload(makeWords(cReq, 1), on);
            assert(cd.action == LeadMacGhostActionFakeResponse);
            assert(cd.fakeResponseData.length == 4);
            assert(readWord(cd.fakeResponseData, 0) == kLeadTLBoolTrue);
        }

        // 7. stories.readStories -> empty vector, stories.incrementStoryViews -> boolTrue
        {
            uint32_t sReq[1] = { (uint32_t)kLeadTLStoriesReadStories };
            LeadMacGhostDecision *sd = LeadMacEvaluateOutgoingPayload(makeWords(sReq, 1), on);
            assert(sd.action == LeadMacGhostActionFakeResponse);
            assert(sd.fakeResponseData.length == 8);
            assert(readWord(sd.fakeResponseData, 0) == kLeadTLVector);
            assert(readWord(sd.fakeResponseData, 4) == 0u);

            uint32_t vReq[1] = { (uint32_t)kLeadTLStoriesIncrementViews };
            LeadMacGhostDecision *vd = LeadMacEvaluateOutgoingPayload(makeWords(vReq, 1), on);
            assert(vd.action == LeadMacGhostActionFakeResponse);
            assert(vd.fakeResponseData.length == 4);
            assert(readWord(vd.fakeResponseData, 0) == kLeadTLBoolTrue);
        }

        // 8. Master toggle OFF & granular sub-toggles
        {
            uint32_t onlineReq[2] = { (uint32_t)kLeadTLAccountUpdateStatus, kLeadTLBoolFalse };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(onlineReq, 2), off).action == LeadMacGhostActionPass);

            LeadMacGhostConfig noOnline = on;
            noOnline.hideOnline = NO;
            assert(LeadMacEvaluateOutgoingPayload(makeWords(onlineReq, 2), noOnline).action == LeadMacGhostActionPass);

            uint32_t typingReq[1] = { (uint32_t)kLeadTLMessagesSetTyping };
            LeadMacGhostConfig noTyping = on;
            noTyping.hideTyping = NO;
            assert(LeadMacEvaluateOutgoingPayload(makeWords(typingReq, 1), noTyping).action == LeadMacGhostActionPass);
        }

        // 9. LeadMacLoadGhostConfig defaults, invalid NSUserDefaults type safety, and env override
        {
            NSString *suite = @"ru.leadmac.test.ghostlogic";
            NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:suite];
            [ud removePersistentDomainForName:suite];
            unsetenv("LEADMAC_GHOST");

            LeadMacGhostConfig def = LeadMacLoadGhostConfig(ud);
            assert(def.ghostEnabled == YES && def.hideOnline == YES && def.hideReadStories == YES);

            // Non-boolValue object must not crash and must fall back safely
            [ud setObject:@[@"unexpected"] forKey:kLeadMacHideOnlineKey];
            [ud setBool:NO forKey:kLeadMacHideTypingKey];
            LeadMacGhostConfig custom = LeadMacLoadGhostConfig(ud);
            assert(custom.hideOnline == YES);
            assert(custom.hideTyping == NO);

            setenv("LEADMAC_GHOST", "0", 1);
            assert(LeadMacLoadGhostConfig(ud).ghostEnabled == NO);
            setenv("LEADMAC_GHOST", "1", 1);
            assert(LeadMacLoadGhostConfig(ud).ghostEnabled == YES);
            unsetenv("LEADMAC_GHOST");
            [ud removePersistentDomainForName:suite];
        }

        // 10. LeadMacKnownMethodName & unknown/nil payloads
        {
            assert([LeadMacKnownMethodName(kLeadTLAccountUpdateStatus) isEqualToString:@"account.updateStatus"]);
            assert(LeadMacKnownMethodName(0x12345678) == nil);

            uint32_t unk[1] = { 0x12345678u };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(unk, 1), on).action == LeadMacGhostActionPass);
            assert(LeadMacEvaluateOutgoingPayload(nil, on).action == LeadMacGhostActionPass);
            assert(LeadMacEvaluateOutgoingPayload([NSData dataWithBytes:"ab" length:2], on).action == LeadMacGhostActionPass);
        }

        printf("test_ghost_logic: ALL 10 CHECKS PASSED\n");
    }
    return 0;
}
