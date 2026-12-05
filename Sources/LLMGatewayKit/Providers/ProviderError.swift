import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Errors from the built-in providers. Each says what went wrong in words a
/// person can act on, and whether a retry can help.
public enum ProviderError: Error, Sendable, Equatable {
    /// The vendor answered with a non-2xx status.
    case http(provider: String, status: Int, type: String?, message: String, retryAfter: TimeInterval?)
    /// The request did not complete: no connection, DNS, TLS, a dropped socket.
    case transport(provider: String, code: Int, message: String)
    /// The vendor answered 2xx, but the body was not the expected shape.
    case invalidResponse(String)
    /// The model declined to answer (`stop_reason: "refusal"` or `finish_reason: "content_filter"`).
    case refused(provider: String, reason: String)
    /// No API key and no base URL that could add one.
    case missingAPIKey(provider: String)

    /// Whether the same request can succeed if sent again: 408, 409, 429,
    /// any 5xx (529 overloaded included), and transport failures.
    public var isRetryable: Bool {
        switch self {
        case .http(_, let status, _, _, _):
            return status == 408 || status == 409 || status == 429 || status >= 500
        case .transport:
            return true
        case .invalidResponse, .refused, .missingAPIKey:
            return false
        }
    }

    /// The wait the server asked for, if any.
    public var retryAfter: TimeInterval? {
        if case .http(_, _, _, _, let retryAfter) = self { return retryAfter }
        return nil
    }

    static func from(_ error: Error, provider: String) -> Error {
        if error is CancellationError { return error }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return CancellationError() }
            return ProviderError.transport(provider: provider, code: urlError.errorCode, message: urlError.localizedDescription)
        }
        return error
    }
}

extension ProviderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .http(let provider, let status, let type, let message, let retryAfter):
            var text = "\(provider) returned HTTP \(status)"
            if let type { text += " (\(type))" }
            text += ": \(message)"
            switch status {
            case 401: text += " Check the API key."
            case 403: text += " The key does not have access to this model or feature."
            case 404: text += " Check the model id and the base URL."
            case 429: text += retryAfter.map { " Rate limited; the server asked to wait \($0) s." } ?? " Rate limited."
            case 529: text += " The vendor is overloaded; a retry or another tier can help."
            default: break
            }
            return text
        case .transport(let provider, _, let message):
            return "Could not reach \(provider): \(message)"
        case .invalidResponse(let detail):
            return "The provider's response was not in the expected shape: \(detail)"
        case .refused(let provider, let reason):
            return "\(provider) declined to answer (\(reason))."
        case .missingAPIKey(let provider):
            return "\(provider) has no API key. Pass apiKey, or point baseURL at your own proxy that adds the key. Do not ship a vendor key inside an app."
        }
    }
}
