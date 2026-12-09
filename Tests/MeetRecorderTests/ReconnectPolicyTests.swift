import Foundation
import Testing
@testable import MeetRecorder

struct ReconnectPolicyTests {
    @Test func backsOffUpToFiveSeconds() {
        #expect((1...7).map { ReconnectPolicy.delay(afterFailures: $0) } == [1, 2, 3, 4, 5, 5, 5])
    }

    @Test func permissionErrorsStopRetrying() {
        #expect(!ReconnectPolicy.isRetryable(SafariAudioCapture.CaptureError.permissionDenied("x")))
        #expect(!ReconnectPolicy.isRetryable(MicAudioCapture.MicError.permissionDenied))
    }

    @Test func transientErrorsAreRetried() {
        #expect(ReconnectPolicy.isRetryable(SafariAudioCapture.CaptureError.safariNotRunning))
        #expect(ReconnectPolicy.isRetryable(SafariAudioCapture.CaptureError.noDisplay))
        #expect(ReconnectPolicy.isRetryable(MicAudioCapture.MicError.noMicrophone))
        #expect(ReconnectPolicy.isRetryable(NSError(domain: "SCStreamErrorDomain", code: -3805)))
    }
}
