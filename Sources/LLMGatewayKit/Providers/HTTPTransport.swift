import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The network seam under the built-in providers. `URLSessionTransport` is the
/// real one; tests pass a scripted transport, so no test needs a network or a key.
public protocol HTTPTransport: Sendable {
    /// Sends `request` and returns the whole body. Non-2xx statuses are
    /// returned, not thrown: the provider decides what they mean.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Sends `request` and returns the body as lines, for server-sent events.
    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>)
}

/// `HTTPTransport` over `URLSession`.
public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse("not an HTTP response") }
        return (data, http)
    }

    public func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse("not an HTTP response") }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http, stream)
        #else
        // swift-corelibs-foundation has no URLSession.bytes: read the whole
        // body, then replay it line by line. Events arrive at the end, not live.
        let (data, http) = try await self.data(for: request)
        return (http, Self.replay(data))
        #endif
    }

    static func replay(_ data: Data) -> AsyncThrowingStream<String, Error> {
        let text = String(decoding: data, as: UTF8.self)
        return AsyncThrowingStream { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                continuation.yield(String(line.hasSuffix("\r") ? line.dropLast() : line))
            }
            continuation.finish()
        }
    }
}

extension HTTPURLResponse {
    /// Seconds the server asks the client to wait: `retry-after-ms`, then
    /// `retry-after` as seconds or as an HTTP date.
    func retryAfterSeconds(now: Date = Date()) -> TimeInterval? {
        if let ms = value(forHTTPHeaderField: "retry-after-ms").flatMap(Double.init), ms >= 0 {
            return ms / 1_000
        }
        guard let raw = value(forHTTPHeaderField: "retry-after")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Double(raw), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}
