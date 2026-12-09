import Foundation

/// Keeps a mixed sample inside (-1, 1) without a jump at the threshold.
///
/// Below `threshold` the sample passes through unchanged. Above it, the excess is
/// compressed with tanh so the curve stays continuous and monotonic.
enum SoftClipper {
    static let defaultThreshold: Float = 0.95

    static func apply(_ x: Float, threshold: Float = defaultThreshold) -> Float {
        let magnitude = abs(x)
        guard magnitude > threshold else { return x }
        let headroom = 1 - threshold
        let compressed = threshold + headroom * tanhf((magnitude - threshold) / headroom)
        return copysignf(compressed, x)
    }
}
