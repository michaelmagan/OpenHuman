import Foundation
import OpenHumanCore
import Synchronization

extension RetryPolicy {
    public static let maximumJitter: Duration = .seconds(1)
    private static let maxDelaySeconds: Double = Double(Int64.max / 2000)

    public func delay(beforeRetry n: Int, retryAfter: Duration?, jitter: Double) -> Duration {
        let exponent = max(0, min(n - 1, 30))
        let backoff = baseDelay.timeInterval * pow(2, Double(exponent))
        let jittered = min(maxDelay.timeInterval, backoff + Self.maximumJitter.timeInterval * min(max(jitter, 0), 1))
        let floor = retryAfter?.timeInterval ?? 0
        let chosen = max(0, min(max(jittered, floor), Self.maxDelaySeconds))
        return .milliseconds(Int64((chosen * 1000).rounded()))
    }
}

enum RetryRules {
    static func isRetryable(_ error: GmailError, idempotent: Bool) -> Bool {
        switch error {
        case .rateLimited:
            return true
        case .server:
            return idempotent
        case .transport(let t):
            switch t {
            case .timedOut, .connectionLost: return idempotent
            case .cannotConnect, .notConnected: return true
            case .refusedByGuard, .cancelled, .tls, .other: return false
            }
        default:
            return false
        }
    }
}

public enum RetryAfter {
    private static let maxSeconds: Double = Double(Int64.max / 2000)
    private static let dateFormatters: Mutex<[DateFormatter]> = {
        let locale = Locale(identifier: "en_US_POSIX")
        let gmt = TimeZone(identifier: "GMT")
        let formats = ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"]
        return Mutex(formats.map { format in
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = gmt
            f.dateFormat = format
            return f
        })
    }()

    public static func parse(_ value: String, now: Date) -> Duration? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        if text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber) {
            guard let seconds = Int64(text) else { return nil }
            return .seconds(seconds)
        }
        let normalized = text.contains("  ") ? text.replacingOccurrences(of: "  ", with: " ") : text
        let parsedDate: Date? = dateFormatters.withLock { formatters in
            for formatter in formatters {
                if let date = formatter.date(from: normalized) { return date }
            }
            return nil
        }
        guard let date = parsedDate else { return nil }
        let seconds = max(0, min(date.timeIntervalSince(now), Self.maxSeconds))
        return .milliseconds(Int64((seconds * 1000).rounded()))
    }
}
