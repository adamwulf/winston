@preconcurrency import AVFoundation

/// What push-to-talk plays through while its sheet is open: one engine that only plays, running
/// from when the sheet opens until it closes, so a reply or a cue starts at once, and the iOS
/// audio session behind it (`PushToTalkSession`). It never touches the microphone: a hold
/// records on an engine of its own (`HoldCapture`), so between holds nothing of the app's
/// records.
///
/// The session follows what push-to-talk is doing (`PushToTalkSessionState`). A reply, and a
/// hold with `pausingOtherAudio`, turn down or pause other apps' audio, and iOS brings that
/// audio back only when the session is deactivated, which it refuses while audio is running. So
/// going back to idle after one pauses the engine, deactivates the session, activates it again
/// as idle and starts the engine again. Every other change is made in place.
@MainActor
final class PushToTalkAudio {
    let engine: AVAudioEngine
    /// The player for replies and its pitch shift.
    let speech: SpeechOutput
    /// Plays sound cues, mixed with a reply, not behind the pitch shift.
    let cuePlayer = AVAudioPlayerNode()
    private let session: PushToTalkSession
    /// What the session is set up for. Nil while it isn't active, and after iOS refused a
    /// change: before the first `enter`, after an interruption, and once closed.
    private(set) var sessionState: PushToTalkSessionState?
    /// Whether the session may be active: from its first activation until it is deactivated or
    /// interrupted. It still is after iOS refused a change to it, though `sessionState` is nil.
    private var isSessionActive = false
    /// Whether the session, as it is set up, has paused or turned down other apps' audio.
    private var takesOtherAudio = false
    /// The pause setting a hold's session was set up with.
    private var holdPausesOtherAudio = false
    /// Whether `enter` paused the engine to deactivate the session, and hasn't started it since.
    private var isPausedForDeactivation = false
    /// How many times the engine has been started or started again. A cue played right after
    /// one waits for the new engine's output (`VoiceLoop.startCueDelay`).
    private(set) var engineStarts = 0
    private var configurationWatcher: Task<Void, Never>?
    /// Called when the engine has stopped itself because the audio hardware changed, as it can
    /// when the session's category changes. `restartEngine()` starts it again.
    var onEngineStopped: (@MainActor () -> Void)?

    /// Builds the engine, without starting it or touching the session. Throws when the engine
    /// can't be made.
    init(environment: VoiceEnvironment) throws {
        engine = try environment.makeEngine()
        session = environment.pushToTalkSession
        speech = try SpeechOutput(engine: engine)
        speech.connect()
        engine.attach(cuePlayer)
        // Mono into the mixer, which spreads it to every output channel.
        engine.connect(cuePlayer, to: engine.mainMixerNode, format: speech.format)
        engine.prepare()
        // Watching from before the first start, so a change while starting isn't missed.
        let configurationChanges = NotificationCenter.default.notifications(
            named: .AVAudioEngineConfigurationChange,
            object: engine
        )
        configurationWatcher = Task { [weak self] in
            for await _ in configurationChanges {
                guard let self else { return }
                if self.hasStoppedItself {
                    self.onEngineStopped?()
                }
            }
        }
    }

    /// Whether a reply or a cue can play now: the session is active and the engine runs.
    var isPlayable: Bool {
        sessionState != nil && engine.isRunning
    }

    /// Whether the engine stopped on its own while the session is active, rather than being
    /// paused by `enter` or stopped by an interruption or `close()`.
    var hasStoppedItself: Bool {
        sessionState != nil && !engine.isRunning && !isPausedForDeactivation
    }

    /// Sets the session up for `state`, activating it if it isn't active, and starts the engine
    /// if it has yet to start, an interruption stopped it, or this paused it. Without
    /// `pausingOtherAudio` a reply leaves other apps' audio alone, so speaking is the same
    /// session as idle. Does nothing for the state the session is in.
    ///
    /// Throws when iOS refuses the session, as during a call, or the engine can't start; the
    /// session then counts as not set up, nothing plays, and the next call sets it up afresh.
    /// An engine that stopped itself is left stopped, for the caller to restart
    /// (`hasStoppedItself`).
    func enter(_ requested: PushToTalkSessionState, pausingOtherAudio: Bool) throws {
        let state = requested == .speaking && !pausingOtherAudio ? .idle : requested
        let isCurrent = state == sessionState && (state != .holding || pausingOtherAudio == holdPausesOtherAudio)
        let wasInactive = sessionState == nil
        if !isCurrent {
            if state == .idle, takesOtherAudio {
                engine.pause()
                isPausedForDeactivation = true
                session.deactivate()
                isSessionActive = false
                sessionState = nil
                takesOtherAudio = false
            }
            do {
                try session.activate(state, pausingOtherAudio)
            } catch {
                // Whatever it was set up for, it may not be now. Other apps' audio it took is
                // still taken, until a deactivation brings it back.
                sessionState = nil
                throw error
            }
            isSessionActive = true
            sessionState = state
            switch state {
            case .idle:
                takesOtherAudio = false
            case .speaking:
                takesOtherAudio = true
            case .holding:
                takesOtherAudio = pausingOtherAudio
                holdPausesOtherAudio = pausingOtherAudio
            }
        }
        if isPausedForDeactivation {
            try startEngine()
        } else if wasInactive, !engine.isRunning {
            // The first start, or the first since an interruption stopped the engine.
            try restartEngine()
        }
    }

    /// Starts the engine again after it stopped itself, or after an interruption or a failed
    /// start left it stopped. A player the engine stopped under still says it is playing, and
    /// never plays what is scheduled on it next, so both players are stopped first: the caller
    /// plays again what they were playing.
    func restartEngine() throws {
        cuePlayer.stop()
        speech.player.stop()
        try startEngine()
    }

    private func startEngine() throws {
        engine.prepare()
        try engine.start()
        isPausedForDeactivation = false
        engineStarts += 1
    }

    /// iOS interrupted the session, as for a call or Siri: it has deactivated it and stopped the
    /// engine. The next `enter` activates it again; `restartEngine()` then starts the engine.
    func interrupted() {
        sessionState = nil
        isSessionActive = false
        takesOtherAudio = false
        isPausedForDeactivation = false
        cuePlayer.stop()
        speech.player.stop()
        engine.stop()
    }

    /// Plays `cue` on the cue player, after any cue it is still playing and `leadIn` seconds of
    /// silence. `onPlayed` is called, on an arbitrary thread, once the cue has played or the
    /// player was stopped. Only while `isPlayable`: a player can't play in a stopped engine.
    func play(_ cue: SoundCue, leadIn: Double = 0, onPlayed: @escaping @Sendable () -> Void) {
        // Making the buffers only fails for a format the engine doesn't use.
        guard let buffer = cue.buffer(in: speech.format) else { return }
        let leadInFrames = AVAudioFrameCount(leadIn * speech.format.sampleRate)
        if let silence = silentBuffer(frames: leadInFrames, in: speech.format) {
            cuePlayer.scheduleBuffer(silence)
        }
        cuePlayer.scheduleBuffer(buffer, completionCallbackType: speech.completion) { _ in onPlayed() }
        cuePlayer.play()
    }

    /// Stops playing and gives the session up, telling other apps so their audio comes back.
    /// The object is done after this.
    func close() {
        configurationWatcher?.cancel()
        configurationWatcher = nil
        onEngineStopped = nil
        cuePlayer.stop()
        speech.player.stop()
        engine.stop()
        isPausedForDeactivation = false
        if isSessionActive {
            session.deactivate()
        }
        isSessionActive = false
        sessionState = nil
        takesOtherAudio = false
    }

    /// The engine's output format and the session's state, for logs.
    var logContext: [String: String] {
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        return [
            "outputFormat": "\(outputFormat.sampleRate)/\(outputFormat.channelCount)",
            "session": sessionState?.rawValue ?? "inactive",
            "engineRunning": "\(engine.isRunning)",
        ]
    }
}
