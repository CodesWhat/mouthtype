import Foundation

struct CapturedAudio: Sendable, Equatable {
    /// 16 kHz mono Float32, untrimmed.
    var samples: [Float]
    var sampleRate: Double
    var deviceUID: String?
    var deviceName: String?
    var deviceTransport: String
    /// Ms from the key press to the first captured sample. Anything said before it is lost. Nil if no audio arrived.
    var firstSampleMs: Double?
    /// Ms from the key press to the first sample that is not exactly zero.
    var firstNonzeroMs: Double?
    /// Ms from the key press until the input was running.
    var captureStartMs: Double
    var audioMs: Double
    /// The input went away or failed mid-recording, so this is a salvaged partial capture.
    var wasInterrupted = false
}
