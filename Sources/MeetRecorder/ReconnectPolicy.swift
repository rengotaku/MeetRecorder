import Foundation
import ScreenCaptureKit

/// When to retry a capture that failed to start or stopped on its own.
enum ReconnectPolicy {
    /// Seconds to wait after the n-th consecutive failure: 1, 2, 3, 4, then 5 from there on.
    static func delay(afterFailures failures: Int) -> Double {
        Double(min(max(failures, 1), 5))
    }

    /// ScreenCaptureKit stops that retrying must not undo: the user stopped the capture from the OS,
    /// declined permission, or the app lacks the entitlement.
    private static let nonRetryableStreamCodes: Set<Int> = [
        SCStreamError.Code.userStopped.rawValue,
        SCStreamError.Code.userDeclined.rawValue,
        SCStreamError.Code.missingEntitlements.rawValue
    ]

    /// Permission errors and user-initiated stops do not clear up by retrying (screen recording needs an
    /// app restart), so they stop the retry loop. Everything else (device switching, Safari not yet listed,
    /// a dropped stream) is retried.
    static func isRetryable(_ error: Error) -> Bool {
        if case SafariAudioCapture.CaptureError.permissionDenied = error { return false }
        if case MicAudioCapture.MicError.permissionDenied = error { return false }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain, nonRetryableStreamCodes.contains(nsError.code) {
            return false
        }
        return true
    }

    /// Failures after which the error is also shown in the error banner (retrying continues).
    static let failuresBeforeReporting = 5
}
