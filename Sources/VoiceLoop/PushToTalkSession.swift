@preconcurrency import AVFoundation

/// What push-to-talk needs of the iOS audio session while its sheet is open. Only a hold records,
/// so between holds the session is one that can't: Siri and other apps have the microphone, and
/// no microphone indicator shows.
package enum PushToTalkSessionState: String, Sendable, Equatable, CaseIterable {
    /// Nothing is said or recorded. The session only plays, mixed with other apps' audio, which
    /// carries on untouched. It stays active so a reply or a cue starts at once.
    case idle
    /// A reply is being said. Still playback only and still mixed, so it can start while the app
    /// is in the background, with other apps' music turned down and their spoken audio paused.
    case speaking
    /// The button is held: playback and recording.
    case holding
}

/// The iOS audio session as push-to-talk drives it. In the app it is `AVAudioSession`
/// (`PushToTalkSession.live`, in `LiveVoiceEnvironment.swift`); tests record what it was asked
/// for. The Mac has no audio session, so there `live` does nothing.
package struct PushToTalkSession: Sendable {
    /// Sets the session up for a state and activates it, or changes an active session in place.
    /// With `pausingOtherAudio` false, speaking is set up as idle and a hold mixes with other
    /// apps' audio. Throws when iOS refuses, as while a call or Siri has the audio.
    package var activate: @MainActor @Sendable (_ state: PushToTalkSessionState, _ pausingOtherAudio: Bool) throws -> Void
    /// Deactivates the session and tells other apps, so audio it paused or turned down comes
    /// back. iOS brings that audio back only at a deactivation. Throws when iOS reports a
    /// failure: the session was already inactive, as after an interruption, or audio was still
    /// running.
    package var deactivate: @MainActor @Sendable () throws -> Void

    package init(
        activate: @escaping @MainActor @Sendable (_ state: PushToTalkSessionState, _ pausingOtherAudio: Bool) throws -> Void,
        deactivate: @escaping @MainActor @Sendable () throws -> Void
    ) {
        self.activate = activate
        self.deactivate = deactivate
    }

    /// No audio session: every call succeeds and does nothing.
    package static let none = PushToTalkSession(activate: { _, _ in }, deactivate: {})
}

#if os(iOS)
extension PushToTalkSessionState {
    /// The category, mode and options of the iOS session in this state.
    ///
    /// Idle and speaking differ only in their options, so going from one to the other changes
    /// neither the route nor the hardware format. A hold records from the iPhone's own
    /// microphone even with AirPods connected: `.allowBluetoothA2DP` without the hands-free
    /// profile keeps their output in A2DP, where switching them to their microphone would take
    /// about two seconds on every press.
    package func configuration(
        pausingOtherAudio: Bool
    ) -> (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) {
        switch self {
        case .idle:
            return (.playback, .spokenAudio, [.mixWithOthers])
        case .speaking:
            let options: AVAudioSession.CategoryOptions = pausingOtherAudio
                ? [.duckOthers, .interruptSpokenAudioAndMixWithOthers]
                : [.mixWithOthers]
            return (.playback, .spokenAudio, options)
        case .holding:
            var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
            if !pausingOtherAudio {
                options.insert(.mixWithOthers)
            }
            return (.playAndRecord, .default, options)
        }
    }
}
#endif
