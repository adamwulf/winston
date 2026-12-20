@preconcurrency import AVFoundation
import Logging
import LogSupport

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
/// as idle and starts the engine again. Every other change is made in place; a change back to
/// idle that iOS refuses in place ends with the session given up (`giveUpRefusedSession()`).
@MainActor
final class PushToTalkAudio {
    let engine: AVAudioEngine
    /// The player for replies and its pitch shift.
    let speech: SpeechOutput
    /// Plays sound cues, mixed with a reply, not behind the pitch shift.
    let cuePlayer = AVAudioPlayerNode()
    /// Tap feedback plays immediately, even during another cue or a reply.
    private let thumbsUpPlayer = AVAudioPlayerNode()
    private let session: PushToTalkSession
    /// What the session is set up for. Nil while it isn't active, and after iOS refused a
    /// change: before the first `enter`, after an interruption, and once closed.
    private(set) var sessionState: PushToTalkSessionState?
    /// Whether the session, set up for a hold, pauses other apps' audio rather than mixing with
    /// it. False in every other state.
    private(set) var holdPausesOtherAudio = false
    /// Whether the session may be active: from its first activation until it is deactivated or
    /// interrupted. It still is after iOS refused a change to it, though `sessionState` is nil.
    private var isSessionActive = false
    /// Whether the session has, or may have, paused or turned down other apps' audio since it
    /// was last deactivated. A change made in place doesn't give that audio back, so this stays
    /// set through every change until the deactivation that does.
    private var takesOtherAudio = false
    /// Whether `enter` paused the engine to deactivate the session, and hasn't started it since.
    private var isPausedForDeactivation = false
    /// How many times the engine has been started or started again. A cue played right after
    /// one waits for the new engine's output (`VoiceLoop.startCueDelay`).
    private(set) var engineStarts = 0
    private var configurationWatcher: Task<Void, Never>?
    /// Called when the engine has stopped itself because the audio hardware changed, as it can
    /// when the session's category changes. `restartEngine()` starts it again, unless iOS
    /// refused the session's last change (`hasStoppedOnARefusedSession`).
    var onEngineStopped: (@MainActor () -> Void)?

    /// Builds the engine, without starting it or touching the session. Throws when the engine
    /// can't be made.
    init(environment: VoiceEnvironment) throws {
        engine = try environment.makeEngine()
        session = environment.pushToTalkSession
        speech = try SpeechOutput(engine: engine)
        speech.connect()
        // Mono into the mixer, which spreads it to every output channel.
        for player in [cuePlayer, thumbsUpPlayer] {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: speech.format)
        }
        engine.prepare()
        // Watching from before the first start, so a change while starting isn't missed.
        let configurationChanges = NotificationCenter.default.notifications(
            named: .AVAudioEngineConfigurationChange,
            object: engine
        )
        configurationWatcher = Task { [weak self] in
            for await _ in configurationChanges {
                guard let self else { return }
                if self.hasStoppedItself || self.hasStoppedOnARefusedSession {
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
        sessionState != nil && isEngineStopped
    }

    /// Whether the engine stopped on its own while the session may be active but isn't set up
    /// for anything known, because iOS refused its last change. It isn't started again on a
    /// session like that: the next `enter` sets the session up first. What it was playing is
    /// lost, and the session may still hold other apps' audio.
    var hasStoppedOnARefusedSession: Bool {
        sessionState == nil && isSessionActive && isEngineStopped
    }

    /// Whether the engine is stopped rather than running or paused by `enter`: it stopped
    /// itself, an interruption stopped it, or it never started. What its players were playing
    /// is cut off for good, where a paused engine plays on once it starts again.
    var isEngineStopped: Bool {
        !engine.isRunning && !isPausedForDeactivation
    }

    /// Whether the session is, or may be, set up for something other than idle, so going back
    /// to idle has something to undo. After iOS refused a change, what it is set up for isn't
    /// known, and it counts until it is deactivated or set up as idle.
    var isAwayFromIdle: Bool {
        isSessionActive && sessionState != .idle
    }

    /// Sets the session up for something new, a press, a reply or going back to idle, as
    /// `pausingOtherAudio` has it now, activating it if it isn't active, and starts the engine
    /// if it has yet to start, an interruption stopped it, or this paused it. Without
    /// `pausingOtherAudio` a reply leaves other apps' audio alone, so speaking is the same
    /// session as idle. Does nothing to a session already set up that way. A press right after
    /// a hold begun under the other setting finds the session still set up for that hold, and
    /// changes it in place; other apps' audio the earlier hold paused comes back when this one
    /// has ended. To make ready again what is under way, use `restore(pausingOtherAudio:)`.
    ///
    /// Throws when iOS refuses the session, as during a call, or the engine can't start; the
    /// session then counts as not set up, nothing plays, and the next call sets it up afresh.
    /// An engine that stopped itself is left stopped, for the caller to restart
    /// (`hasStoppedItself`).
    func enter(_ requested: PushToTalkSessionState, pausingOtherAudio: Bool) throws {
        let state = requested == .speaking && !pausingOtherAudio ? .idle : requested
        let wasInactive = sessionState == nil
        let pausesInHold = state == .holding && pausingOtherAudio
        if state != sessionState || pausesInHold != holdPausesOtherAudio {
            if state == .idle, takesOtherAudio, isSessionActive {
                pauseAndDeactivate()
            }
            // Whether this change pauses or turns down other apps' audio.
            let takes = state == .speaking || (state == .holding && pausingOtherAudio)
            do {
                try session.activate(state, pausingOtherAudio)
            } catch {
                // Whatever it was set up for, it may not be now. Other apps' audio it took is
                // still taken, and a refused change may have taken it too, until a
                // deactivation brings it back.
                sessionState = nil
                holdPausesOtherAudio = false
                if takes, isSessionActive {
                    takesOtherAudio = true
                }
                throw error
            }
            isSessionActive = true
            sessionState = state
            holdPausesOtherAudio = pausesInHold
            if takes {
                takesOtherAudio = true
            }
        }
        if isPausedForDeactivation {
            try startEngine()
        } else if wasInactive, !engine.isRunning {
            // The first start, or the first since an interruption stopped the engine, or since
            // iOS refused a change while the engine had stopped itself.
            try restartEngine()
        }
    }

    /// Pauses the engine and gives the session up, telling other apps, so their audio comes
    /// back. `enter` starts the engine again once it has set the session up.
    private func pauseAndDeactivate() {
        if isEngineStopped {
            // The engine stopped itself under its players, which still say they are playing
            // and would never play again (see `restartEngine()`).
            stopCues()
            speech.player.stop()
        }
        engine.pause()
        isPausedForDeactivation = true
        deactivateSession()
        sessionState = nil
        holdPausesOtherAudio = false
    }

    /// Gives up a session iOS refused to change, which may still be active and set up for what
    /// it was before: after a hold that left other apps' audio alone, going back to idle is a
    /// change in place, and refused it leaves the hold's session, which can record. Pauses the
    /// engine and deactivates the session, which then stays inactive until the next `enter`
    /// sets it up. For when nothing plays: what the engine was playing would wait, paused.
    /// Returns whether there was such a session; one that is set up, or isn't active, is left
    /// alone.
    func giveUpRefusedSession() -> Bool {
        guard sessionState == nil, isSessionActive else { return false }
        pauseAndDeactivate()
        return true
    }

    /// Makes what is under way playable again, for a cue, the end of an interruption or the
    /// app coming to the foreground, without changing what the session is set up for: a reply
    /// being said or a hold being recorded keeps the setting it began with, whatever
    /// `pausingOtherAudio` is now. Only a session that isn't set up, never activated,
    /// interrupted or refused, is set up afresh, as idle. Starts an engine that `enter` paused
    /// and couldn't start. Throws, and leaves a stopped engine, as `enter` does.
    func restore(pausingOtherAudio: Bool) throws {
        guard sessionState != nil else {
            try enter(.idle, pausingOtherAudio: pausingOtherAudio)
            return
        }
        if isPausedForDeactivation {
            try startEngine()
        }
    }

    /// Starts the engine again after it stopped itself, or after an interruption or a failed
    /// start left it stopped. A player the engine stopped under still says it is playing, and
    /// never plays what is scheduled on it next, so all players are stopped first: the caller
    /// plays again what they were playing.
    func restartEngine() throws {
        stopCues()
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
        holdPausesOtherAudio = false
        isSessionActive = false
        takesOtherAudio = false
        isPausedForDeactivation = false
        stopCues()
        speech.player.stop()
        engine.stop()
    }

    func stopCues() {
        cuePlayer.stop()
        thumbsUpPlayer.stop()
    }

    /// Plays `cue` on its player, after any cue it is still playing and `leadIn` seconds of
    /// silence. `onPlayed` is called, on an arbitrary thread, once the cue has played or the
    /// player was stopped. Only while `isPlayable`: a player can't play in a stopped engine.
    func play(_ cue: SoundCue, leadIn: Double = 0, onPlayed: @escaping @Sendable () -> Void) {
        // Making the buffers only fails for a format the engine doesn't use.
        guard let buffer = cue.buffer(in: speech.format) else { return }
        let player = cue == .pushToTalkThumbsUp ? thumbsUpPlayer : cuePlayer
        let leadInFrames = AVAudioFrameCount(leadIn * speech.format.sampleRate)
        if let silence = silentBuffer(frames: leadInFrames, in: speech.format) {
            player.scheduleBuffer(silence)
        }
        player.scheduleBuffer(buffer, completionCallbackType: speech.completion) { _ in onPlayed() }
        player.play()
    }

    /// Stops playing and gives the session up, telling other apps so their audio comes back.
    /// The object is done after this.
    func close() {
        configurationWatcher?.cancel()
        configurationWatcher = nil
        onEngineStopped = nil
        stopCues()
        speech.player.stop()
        engine.stop()
        isPausedForDeactivation = false
        if isSessionActive {
            deactivateSession()
        }
        sessionState = nil
        holdPausesOtherAudio = false
        takesOtherAudio = false
    }

    /// Gives the session up. A failure is only logged, since there is nothing more to do: iOS
    /// reports one when it finds audio still running, and then other apps' audio may not have
    /// come back.
    private func deactivateSession() {
        // For the log, as the session was before it was given up.
        let context = logContext
        do {
            try session.deactivate()
        } catch {
            VoiceLoop.log.warning("push-to-talk session deactivation failed", error.logContext(context))
        }
        isSessionActive = false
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
