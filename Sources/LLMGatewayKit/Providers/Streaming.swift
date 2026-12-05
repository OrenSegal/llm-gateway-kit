import Foundation

/// One piece of a streamed answer.
public enum LLMStreamEvent: Sendable, Equatable {
    /// More text, in order.
    case text(String)
    /// The stream is complete. The response holds the whole text and the usage.
    case finished(LLMResponse)
}

/// A provider that can stream its answer as it is generated.
public protocol StreamingLLMProvider: LLMProvider {
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
}

/// Reads the `data:` payloads of a server-sent event stream. Both Anthropic
/// and OpenAI put one JSON object on each `data:` line, so a payload is one line.
enum SSE {
    static func payload(_ line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let value = line.dropFirst(5)
        return String(value.first == " " ? value.dropFirst() : value)
    }
}
