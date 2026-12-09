import Testing
@testable import MeetRecorder

struct SoftClipperTests {
    @Test func passesThroughBelowThreshold() {
        for x: Float in [0, 0.3, -0.5, 0.95, -0.95] {
            #expect(SoftClipper.apply(x) == x)
        }
    }

    @Test func isContinuousAtThreshold() {
        let below = SoftClipper.apply(0.95)
        let above = SoftClipper.apply(0.9501)
        #expect(abs(above - below) < 0.001)
    }

    @Test func isMonotonicAndBounded() {
        var previous = SoftClipper.apply(-4)
        var x: Float = -4
        while x <= 4 {
            let y = SoftClipper.apply(x)
            #expect(y >= previous)
            #expect(abs(y) <= 1)
            previous = y
            x += 0.001
        }
    }

    @Test func isOddSymmetric() {
        for x: Float in [0.97, 1.2, 2.5] {
            #expect(SoftClipper.apply(-x) == -SoftClipper.apply(x))
        }
    }
}
