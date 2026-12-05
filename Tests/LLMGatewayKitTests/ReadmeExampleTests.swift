import Foundation
import Testing
import LLMGatewayKit

// The README's code blocks, so the compiler checks them. `readmeBlocksCompile`
// fails when a README block has a line that is not in this file.

// README: Quickstart
private func quickstart(anthropicKey: String, openAIKey: String) async throws {
let gateway = LLMGateway(
    tiers: [
        AnthropicProvider(model: "claude-haiku-5-5", apiKey: anthropicKey),
        OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: openAIKey),
    ],
    dailyBudgetUSD: 1.00
)
let answer = try await gateway.complete("What should I cook tonight?", feature: "recipes")
print(answer.text)
}

// README: Full control
private func fullControl(anthropicKey: String, openAIKey: String) async throws {
let cascade = TieredCascade(
    tiers: [
        CascadeTier(provider: AnthropicProvider(model: "claude-haiku-5-5", apiKey: anthropicKey).retrying()),
        CascadeTier(provider: OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: openAIKey).retrying()),
    ],
    attemptTimeout: 10,
    hedgeAfter: 2
)
let logger = CostAuditLogger()
let gateway = LLMGateway(
    cascade: cascade,
    budget: BudgetEnforcer(identifiedDailyCapUSD: 5, anonymousDailyCapUSD: 0.50),
    auditLogger: logger,
    featureDailyCapsUSD: ["vision": 1.00]
)
_ = try await gateway.complete(LLMRequest(prompt: "Name this dish", taskType: "chat"))
print(await logger.costByFeature())
}

// README: Record your own trace
private func recordTrace(anthropicKey: String) async throws {
let recorder = TraceRecorder()
let haiku = RecordingProvider(AnthropicProvider(model: "claude-haiku-5-5", apiKey: anthropicKey), recorder: recorder)
_ = try await haiku.send(LLMRequest(prompt: "ping"))
try await recorder.csv().write(toFile: "my-trace.csv", atomically: true, encoding: .utf8)
}

@Suite("README")
struct ReadmeExampleTests {
    @Test("every line of each README swift block is in this compiled file")
    func readmeBlocksCompile() throws {
        let here = URL(fileURLWithPath: #filePath)
        let root = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let source = try String(contentsOf: here, encoding: .utf8)
        let sourceLines = Set(source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        var blocks = 0
        for block in readme.components(separatedBy: "```swift\n").dropFirst() {
            guard let body = block.components(separatedBy: "```").first else { continue }
            blocks += 1
            for line in body.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("import ") || trimmed.hasPrefix(".package(") || trimmed.hasPrefix("dependencies:") || trimmed == "]" { continue }
                #expect(sourceLines.contains(trimmed), "README line not compiled by any test: \(trimmed)")
            }
        }
        #expect(blocks >= 3)
    }
}
