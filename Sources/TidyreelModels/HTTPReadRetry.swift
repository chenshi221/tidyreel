import Foundation

/// Only call for a replayable read. The caller retains its session and redirect policy.
package enum HTTPReadRetry {
    package static func transient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
            return true
        default:
            return false
        }
    }

    package static func retryable(status: Int) -> Bool {
        [429, 500, 502, 503, 504].contains(status)
    }

    package static func serverDelay(_ raw: String?) -> Double? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.utf8.allSatisfy({ (48...57).contains($0) }) {
            return Double(text) ?? .infinity
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text).map { max(0, $0.timeIntervalSinceNow) }
    }

    package static func backoff(attempt: Int) -> Double {
        Double.random(in: 0.25...0.5) * Double(1 << attempt)
    }

    package static func perform<Response: URLResponse>(
        maxRetries: Int = 2,
        onRateLimit: (Double) async -> Void = { _ in },
        sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        operation: () async throws -> (Data, Response)
    ) async throws -> (Data, Response) {
        try await perform(maxRetries: maxRetries, onRateLimit: onRateLimit, sleep: sleep, status: { result in
            guard let http = result.1 as? HTTPURLResponse else { return nil }
            return (http.statusCode, http.value(forHTTPHeaderField: "Retry-After"))
        }) { try await operation() }
    }

    package static func perform<Value>(
        isolation: isolated (any Actor)? = #isolation,
        maxRetries: Int = 2,
        onRateLimit: (Double) async -> Void = { _ in },
        sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        status: (Value) -> (Int, String?)?,
        operation: () async throws -> sending Value
    ) async throws -> Value {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let delay: Double
            do {
                let result = try await operation()
                try Task.checkCancellation()
                guard let (code, retryAfter) = status(result), retryable(status: code) else { return result }
                let header = serverDelay(retryAfter)
                delay = code == 429 ? max(1, header ?? backoff(attempt: attempt)) : header ?? backoff(attempt: attempt)
                if code == 429 { await onRateLimit(min(30, delay)) }
                // Surface prolonged outages without retrying earlier than the server requested.
                guard attempt < maxRetries, delay <= 30 else { return result }
            } catch {
                try Task.checkCancellation()
                guard attempt < maxRetries, transient(error) else { throw error }
                delay = backoff(attempt: attempt)
            }
            attempt += 1
            try await sleep(delay)
        }
    }
}
