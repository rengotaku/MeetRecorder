import Foundation

/// When to retry a capture that failed to start or stopped on its own.
enum ReconnectPolicy {
    /// Seconds to wait after the n-th consecutive failure: 1, 2, 3, 4, then 5 from there on.
    static func delay(afterFailures failures: Int) -> Double {
        Double(min(max(failures, 1), 5))
    }

    /// Permission errors do not clear up by retrying (screen recording needs an app restart),
    /// so they stop the retry loop. Everything else (device switching, Safari not yet listed) is retried.
    static func isRetryable(_ error: Error) -> Bool {
        if case SafariAudioCapture.CaptureError.permissionDenied = error { return false }
        if case MicAudioCapture.MicError.permissionDenied = error { return false }
        return true
    }

    /// Failures after which the error is also shown in the error banner (retrying continues).
    static let failuresBeforeReporting = 5
}
