import Foundation

/// Retries a signed DI call on 5xx and on network errors, with backoff (2 retries: 0.5 s, then 1 s). Each attempt
/// calls the repository again, so it is signed again (fresh nonce and timestamp). 4xx are returned at once, and
/// so are timeouts: the call already waited the full timeout, and retrying would multiply the wait.
internal func withDiRetry<T>(_ block: () async throws -> T) async throws -> T {
    var backoff = BackoffTimer(baseDelayMs: 500, maxAttempts: 2)
    while true {
        do {
            return try await block()
        } catch let error as DIError {
            guard error.isRetryable, let delayMs = backoff.nextDelayMs() else { throw error }
            OTPlessLogger.log("\(error.step.rawValue) failed (\(error.httpCode.map(String.init) ?? "network")), retrying after \(delayMs)ms")
            try await Task.sleep(nanoseconds: delayMs * 1_000_000)
        }
    }
}

internal extension DIError {
    var isRetryable: Bool {
        if let httpCode = httpCode { return httpCode >= 500 }
        guard let urlError = underlying as? URLError else { return false }
        return urlError.code != .timedOut && urlError.code != .cancelled
    }
}
