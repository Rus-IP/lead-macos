#import <Foundation/Foundation.h>
#import "../Sources/LeadMacGhostLogic.h"
#include <assert.h>
#include <stdio.h>

static NSData *makeWords(const uint32_t *words, size_t count) {
    return [NSData dataWithBytes:words length:count * sizeof(uint32_t)];
}

static LeadMacGhostConfig allOnConfig(void) {
    LeadMacGhostConfig cfg = { YES, YES, YES, YES, YES, YES };
    return cfg;
}

int main(void) {
    @autoreleasepool {
        LeadMacGhostConfig on = allOnConfig();
        LeadMacGhostConfig off = { NO, YES, YES, YES, YES, YES };

        // 1. account.updateStatus(offline: false) -> rewritten to boolTrue
        {
            uint32_t onlineReq[2] = { (uint32_t)kLeadTLAccountUpdateStatus, kLeadTLBoolFalse };
            LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(onlineReq, 2), on);
            assert(d.action == LeadMacGhostActionRewritePayload);
            assert(d.replacementPayload.length == 8);
            uint32_t out[2] = {0, 0};
            [d.replacementPayload getBytes:out length:8];
            assert(out[0] == (uint32_t)kLeadTLAccountUpdateStatus);
            assert(out[1] == kLeadTLBoolTrue);
        }

        // 2. account.updateStatus(offline: true) -> pass untouched
        {
            uint32_t offlineReq[2] = { (uint32_t)kLeadTLAccountUpdateStatus, kLeadTLBoolTrue };
            LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(offlineReq, 2), on);
            assert(d.action == LeadMacGhostActionPass);
        }

        // 3. messages.setTyping -> fake boolTrue
        {
            uint32_t typingReq[2] = { (uint32_t)kLeadTLMessagesSetTyping, 0u };
            LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(typingReq, 2), on);
            assert(d.action == LeadMacGhostActionFakeResponse);
            assert(d.fakeResponseData.length == 4);
            uint32_t resp = 0;
            [d.fakeResponseData getBytes:&resp length:4];
            assert(resp == kLeadTLBoolTrue);
        }

        // 4. messages.readHistory -> fake messages.affectedMessages(0, 0)
        {
            uint32_t readReq[1] = { (uint32_t)kLeadTLMessagesReadHistory };
            LeadMacGhostDecision *d = LeadMacEvaluateOutgoingPayload(makeWords(readReq, 1), on);
            assert(d.action == LeadMacGhostActionFakeResponse);
            assert(d.fakeResponseData.length == 12);
            uint32_t resp[3] = {0, 1, 1};
            [d.fakeResponseData getBytes:resp length:12];
            assert(resp[0] == kLeadTLAffectedMessages);
            assert(resp[1] == 0u && resp[2] == 0u);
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
            }
        }

        // 6. messages.readMessageContents -> affectedMessages, channels.readMessageContents -> boolTrue
        {
            uint32_t mReq[1] = { (uint32_t)kLeadTLMessagesReadMessageContents };
            LeadMacGhostDecision *md = LeadMacEvaluateOutgoingPayload(makeWords(mReq, 1), on);
            assert(md.action == LeadMacGhostActionFakeResponse);
            assert(md.fakeResponseData.length == 12);

            uint32_t cReq[1] = { (uint32_t)kLeadTLChannelsReadMessageContents };
            LeadMacGhostDecision *cd = LeadMacEvaluateOutgoingPayload(makeWords(cReq, 1), on);
            assert(cd.action == LeadMacGhostActionFakeResponse);
            assert(cd.fakeResponseData.length == 4);
        }

        // 7. stories.readStories -> empty vector, stories.incrementStoryViews -> boolTrue
        {
            uint32_t sReq[1] = { (uint32_t)kLeadTLStoriesReadStories };
            LeadMacGhostDecision *sd = LeadMacEvaluateOutgoingPayload(makeWords(sReq, 1), on);
            assert(sd.action == LeadMacGhostActionFakeResponse);
            assert(sd.fakeResponseData.length == 8);
            uint32_t resp[2] = {0, 99};
            [sd.fakeResponseData getBytes:resp length:8];
            assert(resp[0] == kLeadTLVector && resp[1] == 0u);

            uint32_t vReq[1] = { (uint32_t)kLeadTLStoriesIncrementViews };
            LeadMacGhostDecision *vd = LeadMacEvaluateOutgoingPayload(makeWords(vReq, 1), on);
            assert(vd.action == LeadMacGhostActionFakeResponse);
            assert(vd.fakeResponseData.length == 4);
        }

        // 8. Master toggle OFF -> everything passes
        {
            uint32_t onlineReq[2] = { (uint32_t)kLeadTLAccountUpdateStatus, kLeadTLBoolFalse };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(onlineReq, 2), off).action == LeadMacGhostActionPass);

            uint32_t typingReq[2] = { (uint32_t)kLeadTLMessagesSetTyping, 0u };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(typingReq, 2), off).action == LeadMacGhostActionPass);
        }

        // 9. Unknown method & short/nil payload -> pass safely
        {
            uint32_t unk[1] = { 0x12345678u };
            assert(LeadMacEvaluateOutgoingPayload(makeWords(unk, 1), on).action == LeadMacGhostActionPass);
            assert(LeadMacEvaluateOutgoingPayload(nil, on).action == LeadMacGhostActionPass);
            assert(LeadMacEvaluateOutgoingPayload([NSData dataWithBytes:"ab" length:2], on).action == LeadMacGhostActionPass);
        }

        printf("test_ghost_logic: ALL 9 CHECKS PASSED\n");
    }
    return 0;
}
