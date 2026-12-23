import Testing
import Foundation
@testable import AskBar

@MainActor
struct ProviderNetworkingTests {
    @Test func rateLimitHintComesFromHeaderOrBody() {
        #expect(RateLimitRetry.hint(retryAfterHeader: "2", body: "") == 2)
        #expect(RateLimitRetry.hint(retryAfterHeader: nil,
                                    body: "Rate limit reached. Please try again in 1.13s.") == 1.13)
        #expect(RateLimitRetry.hint(retryAfterHeader: nil,
                                    body: "Please try again in 850ms") == 0.85)
        #expect(RateLimitRetry.hint(retryAfterHeader: nil, body: "quota exceeded") == nil)
    }

    @Test func rateLimitRetriesBackOffAndGiveUp() {
        #expect(RateLimitRetry.delay(retryAfterHeader: nil, body: "", attempt: 0) == 0.5)
        #expect(RateLimitRetry.delay(retryAfterHeader: nil, body: "", attempt: 1) == 1)
        #expect(RateLimitRetry.delay(retryAfterHeader: nil, body: "", attempt: 2) == 2)
        #expect(RateLimitRetry.delay(retryAfterHeader: nil, body: "", attempt: RateLimitRetry.maxAttempts) == nil)
        // A long wait is a real quota error: surface it instead of hanging.
        #expect(RateLimitRetry.delay(retryAfterHeader: "3600", body: "", attempt: 0) == nil)
    }

    @Test func groqReasoningEffortOnlyForGptOss() {
        let body = GroqService.extraBody(model: "openai/gpt-oss-120b", reasoningEffort: "low")
        #expect(body["reasoning_effort"] as? String == "low")
        #expect(body["include_reasoning"] as? Bool == false)
        #expect(GroqService.extraBody(model: "qwen/qwen3.8-27b", reasoningEffort: "low").isEmpty)
    }

    @Test func deepSeekDisablesThinkingForLiveReplies() {
        let thinking = DeepSeekService.liveReplyBody["thinking"] as? [String: String]
        #expect(thinking?["type"] == "disabled")
        #expect(DeepSeekService.solveScreenBody["reasoning_effort"] as? String == "low")
        #expect(AIProvider.deepseek.supportsImages("deepseek-flash"))
        #expect(!AIProvider.deepseek.supportsImages("deepseek-v4-pro"))
    }

    @Test func everyProviderHasAPrewarmEndpoint() {
        for provider in AIProvider.allCases {
            #expect(AIServiceFactory.endpoint(for: provider)?.scheme == "https")
        }
    }
}
