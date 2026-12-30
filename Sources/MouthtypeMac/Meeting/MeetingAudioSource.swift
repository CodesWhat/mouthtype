import Foundation

/// Why a meeting's audio can't continue.
enum MeetingSourceFailure: Error, Equatable {
    /// The microphone went away, stopped being the chosen one, or changed its format.
    case microphoneChanged
    /// Nothing has arrived for a while.
    case noAudio
    /// What arrived couldn't be converted.
    case conversionFailed
}

/// Where a meeting's audio comes from: the microphone and the Mac's own sound, mixed.
protocol MeetingAudioSource: AnyObject, Sendable {
    /// `onSamples` gets 16 kHz mono as it arrives, with the loudest sample the computer side alone had in that stretch.
    /// `onFailure` is called at most once, and the caller then stops. Both are called off the main actor, so build them
    /// outside any actor. Setup runs off the main actor and can take as long as a permission prompt. A throw leaves nothing
    /// running.
    func start(
        onSamples: @escaping @Sendable (_ samples: [Float], _ computerPeak: Float) -> Void,
        onFailure: @escaping @Sendable (MeetingSourceFailure) -> Void
    ) async throws

    /// Delivers what is still held, and returns once nothing more will be. Safe to call again.
    func stop()

    /// How much audio the last recording dropped on the way. Read after `stop`.
    var lostSeconds: TimeInterval { get }
}
