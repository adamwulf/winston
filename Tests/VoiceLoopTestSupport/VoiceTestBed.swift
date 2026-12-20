@preconcurrency import AVFoundation
import VoiceLoop

/// Everything a `VoiceLoop` needs from the system, for tests: offline audio hardware, scripted
/// recognizers, permission prompts that answer at once, a fake Kokoro, a clock that moves only
/// when the test moves it, and user defaults kept in memory. The loop built on it is the real
/// `VoiceLoop`, with its real pipeline and its real speech synthesizer.
@MainActor
package final class VoiceTestBed {
    package let audio = OfflineAudio()
    package let kokoro = FakeKokoro()
    /// Every recognizer the loop has asked for, newest last. Each listening session gets one.
    package private(set) var recognizers: [ScriptedRecognizer] = []

    /// When set, the permission request fails with it.
    package var permissionError: VoiceLoopError?
    /// When set, there is no speech model: making a recognizer fails with it.
    package var recognizerError: (any Error)?
    /// When set, the next recognizer fails to start with it.
    package var recognizerStartError: (any Error)?
    /// When set, creating an audio engine fails with it.
    package var engineError: (any Error)?
    package private(set) var engineAttempts = 0
    /// Whether the microphone can do voice processing (echo cancellation).
    package var hasVoiceProcessing = true
    /// How many times the loop has tried to turn voice processing on.
    package private(set) var voiceProcessingAttempts = 0
    /// The audio devices in use: the built-in microphone and speaker unless a test changes them.
    /// On the Mac voice mode checks them every 100 ms; on iOS it goes by the routes that
    /// `reportRouteChange(isDeviceChange:from:to:)` reports.
    package var audioDevices = VoiceTestBed.builtInDevices
    /// The built-in microphone and speaker.
    package nonisolated static let builtInDevices = AudioDevices(
        inputs: [.init(id: "built-in-microphone", kind: "MicrophoneBuiltIn")],
        outputs: [.init(id: "built-in-speaker", kind: "Speaker")]
    )
    /// Each stream of route changes a loop asked for.
    private var routeChanges: [AsyncStream<AudioRouteChange>.Continuation] = []
    /// The system's language. American English unless a test changes it, so the American Kokoro
    /// voices (`af_heart` and the like) are on offer whatever the Mac running the tests uses.
    package var languageCode = "en-US"
    /// The installed system voices, whatever the language. The Mac's own unless a test sets them.
    package var systemVoices: [VoiceOption]?
    /// The language of each time the loop listed the system voices, oldest first.
    package private(set) var systemVoiceListings: [String] = []
    /// The wall clock. It stands still until a test moves it, as by a day.
    package var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    /// When the loop recorded that the last Kokoro voice was unchosen, as the app keeps it in its
    /// user defaults. A loop made later on the same bed sees it, as after a relaunch.
    package var kokoroUnchosenSince: Date?
    /// The text of each utterance the system voice was given, oldest first, by every loop on
    /// this bed: replies and previews.
    package private(set) var systemVoiceTexts: [String] = []

    /// Runs while the loop waits for permission, for tests of what happens meanwhile.
    package var whenRequestingPermissions: @MainActor () async -> Void = {}
    /// Runs while the loop waits for a recognizer to be made, as it does for the speech model
    /// to install.
    package var whenMakingRecognizer: @MainActor () async -> Void = {}
    /// Runs while the loop waits for a recognizer to start.
    package var whenRecognizerStarts: @MainActor () async -> Void = {}

    /// One thing push-to-talk asked of the iOS audio session.
    package enum SessionCall: Equatable, Sendable {
        case activate(PushToTalkSessionState, pausingOtherAudio: Bool)
        case deactivate
    }

    /// Everything push-to-talk asked of the audio session, oldest first. A refused activation
    /// is not among them.
    package private(set) var sessionCalls: [SessionCall] = []
    /// What the audio session is set up for; nil while it isn't active.
    package private(set) var sessionState: PushToTalkSessionState?
    /// When set, the session refuses to activate with it, as iOS does during a call.
    package var sessionActivationError: (any Error)?
    /// How many activations the session refused.
    package private(set) var refusedSessionActivations = 0
    /// When set, the session reports each deactivation as failed with it, after deactivating,
    /// as iOS does when it finds audio still running.
    package var sessionDeactivationError: (any Error)?
    /// How many times the session was deactivated while an engine was running. iOS refuses
    /// that, and other apps' audio then never comes back, so it must stay 0.
    package private(set) var sessionDeactivationsWhileRunning = 0
    /// Runs as the session is set up for a state, before the loop carries on: for a test of
    /// what the change does to the engines, as when a new category stops them.
    package var whenSessionActivates: @MainActor (PushToTalkSessionState) -> Void = { _ in }

    package init() {}

    package var environment: VoiceEnvironment {
        VoiceEnvironment(
            requestPermissions: { [self] in
                await whenRequestingPermissions()
                if let permissionError {
                    throw permissionError
                }
            },
            makeRecognizer: { [self] in
                await whenMakingRecognizer()
                if let recognizerError {
                    throw recognizerError
                }
                let recognizer = ScriptedRecognizer(startError: recognizerStartError) { [self] in
                    await whenRecognizerStarts()
                }
                recognizerStartError = nil
                recognizers.append(recognizer)
                return recognizer
            },
            makeEngine: { [self] in
                engineAttempts += 1
                if let engineError {
                    throw engineError
                }
                return try audio.makeEngine()
            },
            enableVoiceProcessing: { [self] _ in
                voiceProcessingAttempts += 1
                if !hasVoiceProcessing {
                    throw VoiceTestBedError.noVoiceProcessing
                }
            },
            audioDevices: { [self] in audioDevices },
            audioRouteChanges: { [self] in
                let (stream, continuation) = AsyncStream.makeStream(of: AudioRouteChange.self)
                routeChanges.append(continuation)
                return stream
            },
            kokoro: kokoro,
            languageCode: { [self] in languageCode },
            systemVoices: { [self] language in
                systemVoiceListings.append(language)
                return systemVoices ?? VoiceLoop.systemVoices(language: language)
            },
            now: { [self] in now },
            kokoroUnchosenSince: { [self] in kokoroUnchosenSince },
            setKokoroUnchosenSince: { [self] in kokoroUnchosenSince = $0 },
            systemVoiceWillSay: { [self] in systemVoiceTexts.append($0) },
            pushToTalkSession: PushToTalkSession(
                activate: { [self] state, pausingOtherAudio in
                    if let sessionActivationError {
                        refusedSessionActivations += 1
                        throw sessionActivationError
                    }
                    sessionCalls.append(.activate(state, pausingOtherAudio: pausingOtherAudio))
                    sessionState = state
                    whenSessionActivates(state)
                },
                deactivate: { [self] in
                    if audio.engines.contains(where: \.isRunning) {
                        sessionDeactivationsWhileRunning += 1
                    }
                    sessionCalls.append(.deactivate)
                    sessionState = nil
                    if let sessionDeactivationError {
                        throw sessionDeactivationError
                    }
                }
            )
        )
    }

    /// A voice loop on this test bed. Its sound cues are off unless `soundCues` is true, so the
    /// only sound it makes is what it says.
    package func makeLoop(soundCues: Bool = false) -> VoiceLoop {
        let loop = VoiceLoop(environment: environment)
        loop.playsSoundCues = soundCues
        return loop
    }

    /// Tells every loop on this bed that the iOS audio session's route changed from `previous` to
    /// `current`: with `isDeviceChange`, because a device came or went (`.newDeviceAvailable`),
    /// otherwise for another reason (`.override`). It leaves `audioDevices` alone.
    package func reportRouteChange(isDeviceChange: Bool, from previous: AudioDevices, to current: AudioDevices) {
        let change = AudioRouteChange(
            isDeviceChange: isDeviceChange,
            reason: isDeviceChange ? "newDeviceAvailable" : "override",
            previous: previous,
            current: current
        )
        for continuation in routeChanges {
            continuation.yield(change)
        }
    }

    /// The current listening session's recognizer.
    package var recognizer: ScriptedRecognizer {
        guard let recognizer = recognizers.last else {
            preconditionFailure("the loop hasn't asked for a recognizer yet")
        }
        return recognizer
    }

    /// The newest recognizer that has started: in push-to-talk, the one of the hold under way
    /// or of the last hold. `recognizer` is no use there, because push-to-talk makes the next
    /// press's recognizer ahead of time, and that one hasn't started.
    package var startedRecognizer: ScriptedRecognizer? {
        recognizers.last { $0.isStarted }
    }

    /// Whether this process can build audio engines with player nodes, which every test on a
    /// test bed needs. A sandbox that hides the system's audio components can't: there
    /// `AVAudioPlayerNode()` ends the process, so suites check this first
    /// (`.enabled(if: VoiceTestBed.canBuildAudioEngines)`) and are skipped instead.
    package nonisolated static let canBuildAudioEngines: Bool = {
        // The component `AVAudioPlayerNode` is built on.
        var player = AudioComponentDescription(
            componentType: kAudioUnitType_Generator,
            componentSubType: kAudioUnitSubType_ScheduledSoundPlayer,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        return AudioComponentFindNext(nil, &player) != nil
    }()
}

package enum VoiceTestBedError: Error {
    /// The pretend microphone can't do voice processing.
    case noVoiceProcessing
}

/// Waits until `condition` holds, letting the main actor run in between. Returns false if it
/// still doesn't hold after `timeout`.
@MainActor
package func eventually(
    timeout: Duration = .seconds(10),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline {
            return false
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// Waits while the offline engines render `passes` more passes, however long the machine takes
/// to get round to them. Whether they did. Each pass is `OfflineAudio.framesPerPass` frames,
/// 4096 (about 85 ms of audio) unless the test changed it: the engines' clock, for a wait on how
/// much audio has played rather than how much time has passed.
@MainActor
package func renderPassesGoBy(_ passes: Int, on bed: VoiceTestBed) async -> Bool {
    let start = bed.audio.renderPasses
    return await eventually { bed.audio.renderPasses >= start + passes }
}

/// Waits while the last render pass of speech that has just finished reaches the speaker.
/// Offline, a reply or preview counts as played once its player has rendered its last buffer,
/// and the pitch shift after the player pulls it a pass ahead of the output (see
/// `SpeechOutput.completion`), so that pass comes out one pass later. Waits for twice that.
/// Whether it did.
@MainActor
package func lastPassPlays(on bed: VoiceTestBed) async -> Bool {
    await renderPassesGoBy(2, on: bed)
}

/// Waits while the sound cues the loop has started play out, with any queued behind them: 65,536
/// frames (1.37 s), sixteen passes of 4096 frames, in as many passes as that takes. That covers the
/// start cue with the working taps after it, 900 ms with the start cue's wait on a new engine
/// (`VoiceLoop.startCueDelay`) and the taps' lead-in, and a reaction chime queued between them,
/// 1.31 s. Whether they were rendered.
@MainActor
package func cuesPlayOut(on bed: VoiceTestBed) async -> Bool {
    let frames = 16 * 4096
    let framesPerPass = Int(bed.audio.framesPerPass)
    return await renderPassesGoBy((frames + framesPerPass - 1) / framesPerPass, on: bed)
}
