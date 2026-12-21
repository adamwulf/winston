import AVFoundation
import Foundation
import Logging
import LogSupport
import Observation
import Speech
#if os(iOS)
import UIKit
#endif

/// Hands-free voice loop: listens, detects the end of an utterance, speaks replies,
/// and stops speaking when the user talks over it (barge-in).
///
/// One `AVAudioEngine` does everything. Its input node has voice processing on, so the app's
/// own speech is removed from the microphone signal, and feeds a `SpeechAnalyzer` running
/// `SpeechTranscriber`. If voice processing can't start, the engine runs without it and the
/// microphone is ignored while a reply plays (half-duplex: only `stopSpeaking()`
/// interrupts). Speech is rendered with `AVSpeechSynthesizer.write(_:toBufferCallback:)`, or by
/// Kokoro for a Kokoro voice, and played on an `AVAudioPlayerNode` in the same engine, through
/// a pitch shift (see `SpeechOutput`). Sound cues (`SoundCue`) play on a second player node
/// there, not pitch-shifted: taps when listening starts and stops, low taps once each time
/// `isAgentWorking` turns on (only with echo cancellation on), and whatever `play(_:)` is asked
/// for.
///
/// Push-to-talk uses none of that engine. While its sheet is open, an engine that only plays
/// (`PushToTalkAudio`) runs the whole time, so replies and cues start at once, also in the
/// background and on the lock screen. The microphone runs only while the button is held, on an
/// engine of its own per hold (`HoldCapture`), without voice processing: nothing plays while it
/// records. Between holds the iOS session can't record, so Siri and other apps have the
/// microphone. The start cue plays before a hold's recording begins and the stop cue after it
/// has ended, so the recording holds neither.
@MainActor
@Observable
public final class VoiceLoop {
    nonisolated static let log = Logger(label: "voice.loop")

    public enum State: Sendable, Equatable {
        case off
        /// Listening (or ready for a push-to-talk press). `partial` is the live transcript of the current utterance (may be empty).
        case listening(partial: String)
        /// Speaking a reply. With echo cancellation, listening continues so the user can
        /// interrupt by talking; without it, only `stopSpeaking()` interrupts.
        case speaking
    }

    /// `.off` means voice mode is stopped: before the first successful `start()`, after
    /// `stop()`, after the audio input or output device changes in hands-free mode,
    /// and after an unrecoverable failure
    /// (a failed `start()`, a transcriber failure, an audio interruption iOS doesn't let it
    /// resume from, or the engine stopping itself more than 3 times in 10 seconds). While the
    /// engine is rebuilt after it stopped itself and couldn't start again, and during an audio
    /// interruption, it stays `.listening(partial: "")`. iOS doesn't promise to report an interruption's end, so the
    /// loop also retries when the app next comes to the foreground. That retry may run while
    /// the interruption is still active; if it fails, `state` shows `.off`, but the loop still
    /// resumes if iOS later reports the interruption's end.
    public private(set) var state: State = .off
    /// How long the transcript must stay unchanged before an utterance is finished.
    public var pauseThreshold: Duration = .milliseconds(1200)
    /// The `VoiceOption.id` to speak with; nil picks the best installed system voice. Choosing a
    /// Kokoro voice downloads and loads its model if needed (see `kokoroModelState`), and until
    /// it is ready, the best system voice speaks instead. Choosing any other voice frees the
    /// loaded model's memory; it stays downloaded for a day (see `removeUnusedKokoroModel()`).
    public var voiceIdentifier: String? {
        didSet {
            guard voiceIdentifier != oldValue else { return }
            if isKokoroVoiceChosen {
                loadKokoroModelIfChosen()
            } else {
                kokoroModel.release()
            }
        }
    }
    /// The Kokoro voices' model. It downloads and loads when a Kokoro voice is chosen, and when
    /// voice mode starts with one chosen.
    public var kokoroModelState: KokoroModelState {
        kokoroModel.state
    }
    /// While the Kokoro model is `.loading` or `.downloading`, the stage its load has reached and
    /// when it got there. Nil until the load reports a stage, and while no load is under way.
    public var kokoroLoadStage: (stage: KokoroLoadStage, since: Date)? {
        kokoroModel.loadStage
    }
    /// Which Kokoro model speaks the Kokoro voices, or nil for none: then no download starts, and
    /// the best system voice speaks for a Kokoro voice. Choosing another while a Kokoro voice is
    /// chosen loads it in place of the one loaded, downloading it the first time, and until it is
    /// ready the best system voice speaks. Choosing none frees the loaded one; a download under
    /// way isn't cancelled, and its model is freed once it finishes.
    public var kokoroModelVariant: KokoroModelVariant? {
        get { kokoroModel.variant }
        set { kokoroModel.variant = newValue }
    }
    /// The Kokoro model until another is chosen.
    public static let defaultKokoroModelVariant = KokoroModelVariant.soniqo5s
    /// `AVSpeechUtterance.rate` to speak at, within `speechRates`. The scale isn't linear:
    /// `defaultSpeechRate` (the middle) is normal speed. Applies from the next message spoken.
    public var speechRate: Float = VoiceLoop.defaultSpeechRate
    /// The rates `speechRate` can take.
    public static let speechRates: ClosedRange<Float> = AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate
    /// Normal speaking speed.
    public static let defaultSpeechRate: Float = AVSpeechUtteranceDefaultSpeechRate
    /// How high to speak, as a multiplier of the voice's own pitch, within `speechPitches`: 1 is
    /// the voice's normal pitch, 2 an octave up. The audio is shifted after synthesis, so it
    /// works the same for every voice. Applies from the next message spoken.
    public var speechPitch: Float = VoiceLoop.defaultSpeechPitch
    /// The multipliers `speechPitch` can take.
    public static let speechPitches: ClosedRange<Float> = 0.5...2.0
    /// The voice's normal pitch.
    public static let defaultSpeechPitch: Float = 1.0
    /// Words said differently: each is replaced in a message as it is queued (see
    /// `Pronunciation`), before Kokoro's numbers and acronyms are spelled out. A respelling is
    /// said by every voice. A phonetic pronunciation's word is replaced by placeholders that the
    /// Kokoro voices say with its phonemes, and that the system voices say as the word. Either
    /// way, a message keeps what it was queued with.
    public var pronunciations: [Pronunciation] = [] {
        didSet {
            guard pronunciations != oldValue else { return }
            phoneticPlaceholders.add(pronunciations)
            pronunciationReplacer = PronunciationReplacer(pronunciations, placeholders: phoneticPlaceholders)
        }
    }
    @ObservationIgnored private var pronunciationReplacer = PronunciationReplacer([])
    /// The placeholders of every word and phonemes of a phonetic pronunciation or a
    /// `preview(word:phonemes:)` this run. None is forgotten, so a message queued before its
    /// pronunciation changed still says what it was queued with.
    @ObservationIgnored private var phoneticPlaceholders = PhoneticPlaceholders()
    /// While speaking, transcripts with fewer words than this are ignored instead of
    /// interrupting. Raise it if the app's own voice leaks through echo cancellation. Without
    /// echo cancellation (if it couldn't start), speech never interrupts a reply.
    public var bargeInMinimumWords = 1
    /// In push-to-talk, `start()` checks permissions, starts the engine that plays replies and
    /// cues, and waits for a press. Only a hold runs the microphone. Each release sends one
    /// utterance, even after a long pause. Turning it on while the loop listens hands-free ends
    /// that and gets ready for a press; turning it off while the loop runs stops the loop.
    public var isPushToTalk = false {
        didSet {
            guard isPushToTalk != oldValue else { return }
            pushToTalkChanged()
        }
    }
    /// Whether the push-to-talk button is held: from `beginTalking()` to `endTalking()`.
    public private(set) var isTalking = false
    /// The sheet keeps the last words visible for a pause after they change, even if the
    /// recognizer reports them and the loop sends them in the same update.
    public var pushToTalkTranscript: String? {
        guard isPushToTalk else { return nil }
        if case .listening(let partial) = state, !partial.isEmpty { return partial }
        return sentTranscript?.text
    }
    private var sentTranscript: (text: String, until: ContinuousClock.Instant)?

    /// A press can start recording once the push-to-talk sheet has permission.
    public var canTalk: Bool {
        isPushToTalk && state != .off
    }
    /// A press can fail after the sheet opens, for example if Siri still has the microphone.
    @ObservationIgnored public var onPushToTalkStartFailed: (@MainActor (any Error) -> Void)?
    /// An interrupted loop still displays its listening state while it waits for audio to return.
    /// In push-to-talk, whether a hold is being recorded: its microphone runs, and its start
    /// cue has played.
    public var hasRunningPipeline: Bool {
        access(keyPath: \.hasRunningPipeline)
        return pipeline != nil || isRecordingHold
    }
    /// Whether the microphone is muted, from the AirPods or the app's mute button: while voice
    /// mode runs, a press of the stem (the Digital Crown on AirPods Max) or `toggleInputMute()`
    /// mutes or unmutes it. iOS mutes the input itself, with its own chime for the AirPods; on
    /// macOS the loop mutes it, through `microphoneGate`. Either way the stop cue plays on mute
    /// and the start cue on unmute, and not on a rebuilt engine while muted. What was said
    /// before a mute is sent after the pause, as usual. Stopping voice mode unmutes it.
    ///
    /// The system makes the press a mute only during a call, so voice mode also takes it as a
    /// media remote command (play, pause or play/pause), which mutes or unmutes it the same way.
    /// See `installRemoteCommands()`.
    public private(set) var isInputMuted = false
    /// Follows the AirPods mute while voice mode runs (see `isInputMuted`). Nil while it is off.
    @ObservationIgnored private var inputMuteObserver: Task<Void, Never>?
    /// What the mute and remote command logs count their times from: voice mode's start, set
    /// with `inputMuteObserver`. Nil while it is off.
    @ObservationIgnored private var mediaLogClock: MediaLogClock?
    /// Takes the media remote commands while voice mode runs (see `installRemoteCommands()`).
    /// Nil while it is off, and in tests that don't set `VoiceEnvironment.makeNowPlaying`.
    @ObservationIgnored private var nowPlaying: (any NowPlaying)?
    /// Called when a device change ends hands-free voice mode. In push-to-talk, only the
    /// current hold is cancelled and the sheet stays ready for the next press.
    @ObservationIgnored public var onStoppedForDeviceChange: (@MainActor () -> Void)?
    #if os(macOS)
    /// The default input and output at recording start, kept through rebuilds. Recording
    /// ends when they change. Nil between recordings. iOS has none: each route
    /// change carries its own routes.
    @ObservationIgnored private var deviceBaseline: AudioDevices?
    #endif
    /// Follows the audio session's route changes while voice mode runs. Nil while it is off, so a
    /// start that finds it set is a rebuild.
    @ObservationIgnored private var routeChangeObserver: Task<Void, Never>?
    #if os(iOS)
    /// Log the audio session's secondary audio hint and the media services' loss and reset while
    /// voice mode runs (see `observeAudioSessionForLogs()`). Empty while it is off.
    @ObservationIgnored private var audioSessionLogObservers: [Task<Void, Never>] = []
    #endif
    /// Whether voice mode may pause or turn down other apps' audio, such as music. When false,
    /// the iOS audio session mixes with other audio instead of interrupting it, and voice
    /// processing ducks other audio as little as it can (it has no setting for not at all).
    /// Changing this while the loop is running rebuilds the engine to apply it. In push-to-talk
    /// it decides whether a reply turns music down and pauses spoken audio, and whether a hold
    /// pauses other audio, and a change applies from the next reply or hold.
    public var pausesOtherAudio = true {
        didSet {
            guard pausesOtherAudio != oldValue, pipeline != nil else { return }
            restart(resettingAudioSession: true)
        }
    }
    /// Whether `play(_:)`, the start and stop of listening, and the working cue make a sound.
    /// Most tests turn it off, since they measure what was spoken by how much sound came out.
    @ObservationIgnored package var playsSoundCues = true
    /// Whether the bot is working on a reply, for the app to set while it shows the bot typing.
    /// Each time it turns on, the loop plays `SoundCue.agentWorking`, three low taps, once, so
    /// Adam hears that a reply is on its way without looking. They never sound with a reply: if
    /// one is being said, the taps wait until its sound has ended, and one that starts while they
    /// play cuts them off, to play again in full after it if the bot is still working. They also
    /// wait while the loop is off, starting, or rebuilding its engine. They play through the
    /// loop's engine, so echo cancellation takes them out of what the microphone hears, and only
    /// with echo cancellation on: without it, the microphone would hear them as loud as they
    /// play, and the recognizer and the pause detector would take them for Adam talking. In
    /// push-to-talk they play between holds, when the microphone is off, and wait while the
    /// button is held.
    public var isAgentWorking = false {
        didSet {
            guard isAgentWorking != oldValue else { return }
            if !isAgentWorking {
                hasPlayedWorkingCue = false
            }
            updateWorkingCue()
        }
    }
    /// Whether `SoundCue.agentWorking` has been played since `isAgentWorking` last turned on. It
    /// turns true as soon as the taps are scheduled, even queued behind another cue. Taps cut off
    /// before they finished turn it false again, to play again in full: by a reply, by the engine
    /// stopping, or by a mute that cuts off an unfinished start cue, which stops every cue on the
    /// player.
    @ObservationIgnored package private(set) var hasPlayedWorkingCue = false
    /// Whether a reply was cut off with the pitch shift on, and neither another reply nor the
    /// working cue has played since: see `workingCueLeadIn`.
    @ObservationIgnored private var shiftedReplyWasCutOff = false

    /// How long the working taps would wait before starting if they played now, in seconds. A
    /// reply that has just ended or been cut off can still be on its way out of the pitch shift,
    /// which keeps sounding as it empties, and offline it holds a render pass of it (see
    /// `SpeechOutput.completion`): `SpeechOutput.pitchShiftTail`. A shifted reply cut off
    /// mid-sound runs on longer, so the taps after one wait `SpeechOutput.cutOffPitchShiftTail`.
    package var workingCueLeadIn: Double {
        shiftedReplyWasCutOff ? SpeechOutput.cutOffPitchShiftTail : SpeechOutput.pitchShiftTail
    }

    /// Finished utterances, skipping empty transcripts and lone periods after trimming whitespace.
    /// Iterate it from one long-lived task (for example
    /// the app model): it has a single consumer, and cancelling that iteration ends the
    /// stream for good.
    @ObservationIgnored public let utterances: AsyncStream<Utterance>
    @ObservationIgnored private let utteranceContinuation: AsyncStream<Utterance>.Continuation

    /// The running engine and analyzer. Nil between holds, while off, while starting, during a rebuild
    /// or an interruption (when `state` is still `.listening`).
    @ObservationIgnored private var pipeline: Pipeline? {
        didSet {
            guard (oldValue == nil) != (pipeline == nil) else { return }
            withMutation(keyPath: \.hasRunningPipeline) {}
        }
    }
    /// The pipeline playing the stop cue after `stop()`: it has stopped listening, and its engine
    /// runs only until the cue has played. Nil otherwise.
    @ObservationIgnored private var closingPipeline: Pipeline?
    /// Already capturing input while the speech recognizer's asynchronous start finishes.
    @ObservationIgnored private var startingPipeline: Pipeline?
    /// The run of the `start()` under way. A teardown that overtakes it moves `runID` on.
    @ObservationIgnored private var startingRun: Int?
    private var isStarting: Bool { startingRun == runID }
    /// Bumped by every teardown (stop, rebuild, interruption), so a `start()` that one of
    /// them overtook gives up.
    @ObservationIgnored private var runID = 0
    /// Set when an interruption stopped the loop, so it restarts when the interruption ends
    /// (or, if iOS never says so, when the app becomes active). Cleared by `tearDown(.stop)`,
    /// except that a failed foreground retry sets it again.
    @ObservationIgnored private var resumeAfterInterruption = false
    /// An interruption took push-to-talk's audio session: replies wait until it is back.
    @ObservationIgnored private var repliesInterrupted = false
    /// Only one retry for the head of the queue, even when more replies arrive.
    @ObservationIgnored private var playbackRetry: Task<Void, Never>?
    #if os(iOS)
    /// During the first Siri capture the foreground caller owns retries, including any restart
    /// after an interruption. Once listening, normal interruption handling takes over.
    @ObservationIgnored private var shortcutCanCapture: (@MainActor () -> Bool)?
    @ObservationIgnored private var shortcutInterruption: InterruptionEvent?
    #endif
    /// When the engine stopped on its own, within the last `engineStopWindow`. Cleared when
    /// voice mode stops and when a settings change rebuilds the engine, so each start counts
    /// afresh (on the iPhone, every new engine has stopped once right after starting).
    @ObservationIgnored private var recentEngineStops: [ContinuousClock.Instant] = []

    @ObservationIgnored private var transcript = Transcript()
    @ObservationIgnored private var pauseDetector = PauseDetector(pauseThreshold: .milliseconds(1200))
    /// Push-to-talk's mute on the microphone, shared with each pipeline's tap.
    @ObservationIgnored private let microphoneGate = MicrophoneGate()
    /// The `voice.echo` log, kept across rebuilds so it can say how long since a route change,
    /// a reply or a cue.
    @ObservationIgnored private let echo = EchoLog()

    /// The press being held: when the touch landed, if known, and when the loop heard of it, in
    /// host time. Nil between holds.
    @ObservationIgnored private var press: (pressed: UInt64?, received: UInt64)?

    /// The microphone is stopped. Only the last results from the recorded audio are outstanding.
    private struct Release {
        let started: ContinuousClock.Instant
        let capture: HoldCapture
        let finalizing: Task<Void, Never>
        let timeout: Task<Void, Never>
    }

    @ObservationIgnored private var release: Release?

    /// Push-to-talk's engine for replies and cues and its audio session, from when its sheet
    /// opens until it closes. Nil in hands-free mode, while off, and if the engine couldn't be
    /// made.
    @ObservationIgnored private var pushToTalkAudio: PushToTalkAudio?
    /// The hold being recorded: its microphone and recognizer, from when the microphone runs
    /// until the recording is closed, a moment after the release. The recognizer may still be
    /// starting. Nil between holds.
    @ObservationIgnored private var hold: HoldCapture?
    /// Bumped by each press and by whatever ends a hold, so a hold's start that one of them
    /// overtook gives up.
    @ObservationIgnored private var holdID = 0
    /// The start cue the hold's recording waits for. Nil when it waits for none: sound cues are
    /// off, the cue couldn't play, or it has played.
    @ObservationIgnored private var holdStartCue: Int?
    /// When the hold's recording began, in host time: the microphone gate opened then. Nil
    /// until it has.
    @ObservationIgnored private var holdOpened: UInt64?
    /// Whether a hold is being recorded, for `hasRunningPipeline`.
    @ObservationIgnored private var isRecordingHold = false {
        didSet {
            guard isRecordingHold != oldValue else { return }
            withMutation(keyPath: \.hasRunningPipeline) {}
        }
    }
    /// Waits for a released hold's microphone to deliver the audio up to the release.
    @ObservationIgnored private var holdDrain: Task<Void, Never>?
    /// A recognizer made ahead of the next press, so the press doesn't wait for it.
    @ObservationIgnored private var spareRecognizer: Task<any Recognizer, any Error>?
    /// Returns push-to-talk's session to idle once nothing has played for a moment.
    @ObservationIgnored private var idleSession: Task<Void, Never>?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    /// Renders voice previews when the loop isn't running, for `previewPlayer`. See `preview(_:)`.
    @ObservationIgnored private let previewSynthesizer = AVSpeechSynthesizer()
    /// Plays voice previews when the loop isn't running.
    @ObservationIgnored private let previewPlayer: PreviewPlayer
    /// The synthesizer's delegate (held strongly; `delegate` is weak). Tells the playback
    /// when synthesis has finished.
    @ObservationIgnored private let synthesisObserver = SynthesisObserver()
    /// The same, for `previewSynthesizer`.
    @ObservationIgnored private let previewSynthesisObserver = SynthesisObserver()
    /// The Kokoro voices' model and its state.
    @ObservationIgnored private let kokoroModel: KokoroModel
    /// Renders the message being spoken with Kokoro, a sentence at a time. Nil when the message
    /// is spoken by the system synthesizer, or when not speaking.
    @ObservationIgnored private var kokoroSynthesis: Task<Void, Never>?
    /// The same, for a preview played while the loop is off.
    @ObservationIgnored private var previewKokoroSynthesis: Task<Void, Never>?
    @ObservationIgnored private var speechQueue: [String] = []
    /// The message being rendered and played; nil when not speaking.
    @ObservationIgnored private var currentSpeech: SpeechPlayback?
    /// Set when a result was ignored as too short while speaking (possibly the reply's own
    /// echo). When speaking ends, all audio fed so far is consumed if this is set,
    /// `bargeInMinimumWords` is above 1, or echo cancellation is off (echo is expected then,
    /// and a short reply's echo may only arrive after playback). That also covers the echo of the last words, whose results
    /// lag behind the audio. With echo cancellation at the default of 1 nothing is consumed,
    /// so words spoken right as a reply ends are kept; without it everything fed so far, plus
    /// a short margin, is consumed.
    @ObservationIgnored private var ignoredWhileSpeaking = false
    /// Results ignored while the current reply plays, for the logs.
    @ObservationIgnored private var ignoredResultsThisReply = 0
    /// Cues scheduled on the current pipeline that haven't finished playing, oldest first, with
    /// the ID their completion reports. If the engine stops itself, they play again from the
    /// start once it is running again.
    @ObservationIgnored private var unfinishedCues: [(id: Int, cue: SoundCue)] = []
    /// The ID of the last cue scheduled. IDs only grow, so a late completion for a cue that was
    /// cut off can't mark a newer one finished.
    @ObservationIgnored private var lastCueID = 0
    /// Set once voice processing fails to start, so later starts go straight to an engine
    /// without it (a failed attempt can block the main thread for seconds).
    @ObservationIgnored private var skipVoiceProcessing = false
    /// The permission prompts, the speech recognizer and the audio hardware.
    @ObservationIgnored private let environment: VoiceEnvironment
    /// The system voices of `voices` and the language they were listed for. Listing them blocks
    /// the main thread on the speech service for tens of milliseconds, and a voice picker reads
    /// `chosenVoice` once for every voice it lists, so they are listed once and kept. Emptied
    /// when the system's voices change (a voice installed or removed).
    @ObservationIgnored private var systemVoiceCache: (language: String, voices: [VoiceOption])?

    public convenience init() {
        self.init(environment: .live)
    }

    /// Tests pass a scripted recognizer, an audio engine that renders offline, and a fake Kokoro.
    package init(environment: VoiceEnvironment) {
        self.environment = environment
        previewPlayer = PreviewPlayer(environment: environment)
        kokoroModel = KokoroModel(environment: environment)
        (utterances, utteranceContinuation) = AsyncStream.makeStream(of: Utterance.self)
        synthesizer.delegate = synthesisObserver
        previewSynthesizer.delegate = previewSynthesisObserver
        observeSystem()
    }

    // MARK: - Public API

    /// Starts listening, or gets ready for a push-to-talk press. Asks for microphone and speech permission on first use. With a Kokoro
    /// voice chosen, also loads its model, or tries again if that failed.
    ///
    /// Throws a `VoiceLoopError` when permission is missing or the speech model can't be
    /// installed, and passes audio engine errors through. Does nothing if already running.
    public func start() async throws {
        if pipeline == nil, !isStarting {
            loadKokoroModelIfChosen()
        }
        try await start(isForegroundRetry: false)
    }

    #if os(iOS)
    package static func isAudioHandoffError(_ error: any Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSOSStatusErrorDomain,
              let code = AVAudioSession.ErrorCode(rawValue: error.code) else { return false }
        return code == .siriIsRecording || code == .insufficientPriority
    }

    /// Starts the same loop as a mic tap, allowing a brief handoff if Siri still owns audio.
    package func startForShortcut(whileReady canCapture: @escaping @MainActor () -> Bool) async throws {
        shortcutCanCapture = canCapture
        defer {
            shortcutCanCapture = nil
            shortcutInterruption = nil
        }
        // A late interruption end still gets an activation attempt and its own brief retries.
        var interruptionWaitsLeft = 6
        let activationRetries = 6
        for attempt in 0...activationRetries {
            while let interruption = shortcutInterruption {
                if case .ended(let shouldResume) = interruption {
                    guard shouldResume else { return }
                    if canCapture() { break }
                }
                // A call can make the scene inactive without backgrounding it. Keep the
                // interruption's timeout instead of requeuing a fresh start when the call ends.
                guard interruptionWaitsLeft > 0 else { return }
                interruptionWaitsLeft -= 1
                try await Task.sleep(for: .milliseconds(250))
            }
            guard canCapture() else { throw ShortcutSceneUnavailable() }
            shortcutInterruption = nil
            do {
                try await start()
                if shortcutInterruption == nil { return }
            } catch {
                if shortcutInterruption != nil { continue }
                guard Self.isAudioHandoffError(error), attempt < activationRetries else { throw error }
                Self.log.info("waiting for shortcut audio handoff", error.logCodes())
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }
    #endif

    /// `isForegroundRetry` marks the retry after an interruption iOS never reported ending.
    /// If it fails, the interruption may still be live, so a later end still resumes the loop.
    private func start(isForegroundRetry: Bool) async throws {
        guard pipeline == nil, !isStarting else { return }
        // A preview playing outside the engine would be heard as speech once listening starts.
        if previewPlayer.isPlaying {
            echo.previewStoppedForVoiceMode()
        }
        stopPreviewPlayer()
        let run = runID
        startingRun = run
        defer {
            if startingRun == run { startingRun = nil }
            // speak() queues while starting; if stop() came meanwhile, those replies are stale.
            // They are kept while a resume is still pending.
            if state == .off && !resumeAfterInterruption {
                speechQueue.removeAll()
            }
            // What the echo log noted during the start, now that it is done.
            echo.flush()
        }
        if isPushToTalk {
            try await environment.requestPermissions()
            // Turning push-to-talk off meanwhile abandons the start, as `stop()` does.
            guard run == runID, isPushToTalk else { return }
            if state == .off {
                state = .listening(partial: "")
            }
            openPushToTalk()
            speakNextIfIdle()
            // The agent may have started working before the sheet opened.
            updateWorkingCue()
            return
        }
        // Only hands-free listening follows the mute.
        observeInputMute()
        #if os(iOS)
        observeAudioSessionForLogs()
        #endif
        do {
            try await startPipeline(run: run)
        } catch {
            // A start that stop() or an interruption overtook leaves the state to them.
            guard run == runID else { throw error }
            let queued = speechQueue
            tearDown(.stop)
            if isForegroundRetry {
                // Replies keep queueing for the resume on a later end of the interruption.
                resumeAfterInterruption = true
                speechQueue = queued
            }
            throw error
        }
    }

    /// The body of `start()`. Returns quietly if `runID` moves on while it waits.
    private func startPipeline(run: Int) async throws {
        try await environment.requestPermissions()
        guard run == runID else { return }
        let recognizer = try await environment.makeRecognizer()
        guard run == runID else {
            await recognizer.cancel()
            return
        }
        #if os(iOS)
        if shortcutCanCapture?() == false { throw ShortcutSceneUnavailable() }
        #endif

        let pipeline: Pipeline
        // When `recognizer.start(inputs:)` was called and returned, for the timeline log.
        var recognizerStart = (called: UInt64(0), returned: UInt64(0))
        do {
            pipeline = try makeRunningPipeline(analyzerFormat: recognizer.audioFormat, session: run)
            startingPipeline = pipeline
            // Microphone buffers queue in `pipeline.inputs` until the recognizer starts reading.
            recognizerStart.called = TimelineClock.now()
            try await recognizer.start(inputs: pipeline.inputs)
            recognizerStart.returned = TimelineClock.now()
            #if os(iOS)
            if shortcutCanCapture?() == false { throw ShortcutSceneUnavailable() }
            #endif
        } catch {
            if run == runID {
                startingPipeline?.tearDown()
                startingPipeline = nil
                Self.deactivateAudioSession()
            }
            await recognizer.cancel()
            throw error
        }
        guard run == runID else {
            // The teardown already stopped the engine while the recognizer was starting.
            await recognizer.cancel()
            return
        }

        startingPipeline = nil
        pipeline.recognizer = recognizer
        self.pipeline = pipeline
        resumeAfterInterruption = false
        state = .listening(partial: "")
        // A rebuild (an engine that couldn't restart, a settings change, or an interruption) comes
        // while the route changes are still followed from the first start.
        let isRebuild = routeChangeObserver != nil
        let devices = environment.audioDevices()
        if !isRebuild {
            observeRouteChanges()
            #if os(macOS)
            // What voice mode listens and speaks through until it stops; a rebuild keeps them, so
            // it can't take up new ones. The changes this start made itself are part of it.
            deviceBaseline = devices
            #endif
        }
        // Also after a rebuild, which has no "stopped" before it.
        Self.log.notice(
            "voice mode started",
            pipeline.formatContext.merging([
                "echoCancellation": "\(pipeline.hasVoiceProcessing)",
                "devices": devices.logDescription,
                "rebuild": "\(isRebuild)",
            ]) { $1 }
        )
        pipeline.timeline.started(
            echoCancellation: pipeline.hasVoiceProcessing,
            fastResults: recognizer.reportsFastResults,
            tapFramesRequested: Pipeline.tapBufferSize,
            analyzerRate: recognizer.audioFormat.sampleRate
        )
        pipeline.timeline.recognizerStarted(called: recognizerStart.called, returned: recognizerStart.returned)
        #if os(iOS)
        Self.log.notice("audio session at voice mode start", MediaDiagnostics.sessionContext().merging([
            "rebuild": "\(isRebuild)",
            "appState": MediaDiagnostics.appState,
        ]) { $1 })
        #endif
        #if os(macOS)
        // The rebuild may have come from the default input or output changing, which can show
        // only after the engine's configuration change, with nothing to say so after.
        if isRebuild, stopIfDevicesChanged(source: "rebuild") {
            return
        }
        #endif

        let configurationChanges = NotificationCenter.default.notifications(
            named: .AVAudioEngineConfigurationChange,
            object: pipeline.engine
        )
        pipeline.listener = Task { [weak self] in
            await self?.listen(to: recognizer, in: pipeline)
        }
        pipeline.tasks = [
            Task { [weak self] in
                while true {
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        // The pipeline was torn down. For a rebuild, the new start checks the
                        // devices itself.
                        return
                    }
                    #if os(macOS)
                    // The default input or output can change with no configuration change to
                    // say so, such as between two outputs of the same format.
                    if self?.stopIfDevicesChanged(source: "poll", logsUnchanged: false) == true {
                        return
                    }
                    #endif
                    self?.checkForPause()
                    // After the pause check, so the echo log never delays it.
                    self?.pollEchoLog()
                }
            },
            Task { [weak self, weak pipeline] in
                // The engine stops itself when the audio hardware changes. Start it again so
                // listening carries on (on the iPhone every new engine stops once right after it
                // starts), unless the devices changed: that ends recording.
                for await _ in configurationChanges {
                    guard let self, let pipeline, self.pipeline === pipeline else { return }
                    // Only the time: the echo log writes the change once it has been dealt with.
                    let change = self.echo.noteConfigurationChange()
                    #if os(macOS)
                    // On the Mac a change of the default input or output can show here, in the
                    // 100 ms check above, or at the end of a rebuild. On iOS the route change
                    // says whether a device came or went (`routeChanged(_:)`).
                    if self.stopIfDevicesChanged(source: "configurationChange") {
                        self.echo.logConfigurationChange(change, of: pipeline, handling: "devicesChanged")
                        return
                    }
                    #endif
                    var handling = "none"
                    if !pipeline.engine.isRunning {
                        self.engineStopped(pipeline, source: "configurationChange")
                        handling = self.pipeline === pipeline ? "restarted" : self.state == .off ? "stopped" : "replaced"
                    }
                    self.echo.logConfigurationChange(change, of: pipeline, handling: handling)
                }
            },
        ]
        // The engine started before the analyzer, while nothing watched for configuration
        // changes; if one stopped it in that window, start it again now. A rebuild's new start
        // runs in a Task, after this start has finished and cleared `isStarting`.
        // `startCheck` says what it did, for the echo log.
        var startCheck = "notNeeded"
        if !pipeline.engine.isRunning {
            engineStopped(pipeline, source: "startCheck")
            startCheck = self.pipeline === pipeline ? "restarted" : state == .off ? "stopped" : "replaced"
        }
        // Wait for the new engine's output to settle.
        if !isInputMuted {
            play(.listeningStarted, leadIn: Self.startCueDelay / .seconds(1))
        }
        // Replies carried over a rebuild, or queued while starting. Does nothing if the engine
        // is being rebuilt.
        speakNextIfIdle()
        // The bot may have started working before voice mode started. After the start cue, so
        // the taps follow it, and after the reply above, so one that started makes them wait.
        updateWorkingCue()
        // Last, once the start's work is done. The start's `defer` writes the rest.
        echo.logEngineState(pipeline, reason: isRebuild ? "rebuild" : "start", startCheck: startCheck)
    }

    /// Activates the iOS session and builds and starts the engine with voice processing (echo
    /// cancellation), or without it if voice processing can't start. Without echo cancellation
    /// the loop is half-duplex: replies can't be interrupted by voice.
    private func makeRunningPipeline(analyzerFormat: AVAudioFormat, session: Int) throws -> Pipeline {
        // Only one engine runs at a time, and this start owns the session from here on.
        endClosingPipeline()
        let pausingOtherAudio = pausesOtherAudio
        func started(voiceProcessing: Bool) throws -> Pipeline {
            try startedPipeline(
                analyzerFormat: analyzerFormat,
                voiceProcessing: voiceProcessing,
                ducksOtherAudio: pausingOtherAudio,
                session: session
            )
        }
        if !skipVoiceProcessing {
            // Outside the fallback below: a session that can't activate (a call holds it) is
            // not a voice processing failure.
            try Self.activateAudioSession(voiceProcessing: true, pausingOtherAudio: pausingOtherAudio)
            do {
                return try started(voiceProcessing: true)
            } catch {
                Self.log.warning("voice processing failed to start; trying without echo cancellation", error.logContext())
                try Self.activateAudioSession(voiceProcessing: false, pausingOtherAudio: pausingOtherAudio)
                let pipeline = try started(voiceProcessing: false)
                // Only voice processing failed, and a failed attempt can take seconds, so don't
                // try it again in this session. A start that fails either way (a route change
                // or call mid-start) leaves it on for next time.
                skipVoiceProcessing = true
                return pipeline
            }
        }
        try Self.activateAudioSession(voiceProcessing: false, pausingOtherAudio: pausingOtherAudio)
        return try started(voiceProcessing: false)
    }

    private func startedPipeline(
        analyzerFormat: AVAudioFormat,
        voiceProcessing: Bool,
        ducksOtherAudio: Bool,
        session: Int
    ) throws -> Pipeline {
        let pipeline = try Pipeline(
            analyzerFormat: analyzerFormat,
            voiceProcessing: voiceProcessing,
            ducksOtherAudio: ducksOtherAudio,
            session: session,
            microphoneGate: microphoneGate,
            environment: environment
        )
        do {
            try pipeline.engine.start()
        } catch {
            pipeline.tearDown()
            throw error
        }
        echo.noteEngineStart()
        return pipeline
    }

    /// Stops listening and speaking. `state` is `.off` at once; the stop cue plays out on the
    /// engine for a moment after.
    public func stop() {
        tearDown(.stop)
    }

    /// Stops any reply and starts a new recording for this press. `pressedAt` is the
    /// touch's timestamp in seconds of uptime, when available.
    public func beginTalking(pressedAt: TimeInterval? = nil) {
        guard canTalk, !isTalking else { return }
        // A hold released a moment ago may still be closing its recording.
        if holdDrain != nil, let hold {
            endRecording(of: hold)
        }
        holdStartCue = nil
        holdOpened = nil
        press = (pressedAt.map(Self.hostTime(forUptime:)), TimelineClock.now())
        isTalking = true
        repliesInterrupted = false
        speechQueue.removeAll()
        silence(consumingEcho: true, reason: "pushToTalk")
        yieldHeldUtterance(trigger: "nextPress")
        sentTranscript = nil
        holdID += 1
        let id = holdID
        // In a task, so the button shows the press before the session change, which can take
        // a moment, holds up the main actor.
        Task { [weak self] in
            await self?.startHold(id)
        }
    }

    /// Where a hold pressed at `pressedAt` (host time; nil without a touch) begins when no
    /// start cue plays, on the host clock: at the touch, or `now` without one or for a touch
    /// time still to come (a clock it wasn't read from). With a start cue, the hold begins
    /// once the cue has played (`startCueTail`). Either way the microphone records only once
    /// it runs, which may be later.
    package static func holdStart(pressedAt: UInt64?, now: UInt64) -> UInt64 {
        guard let pressedAt else { return now }
        return min(pressedAt, now)
    }

    /// How long after the touch a hold's start cue sounds, Adam's choice. The session changes
    /// for the hold in that time, and the microphone and the recognizer start in it and while
    /// the cue plays, so the cue doesn't wait for them. Tune it here: shorter brings the cue
    /// sooner, but leaves the microphone less time to be running by the cue's end, when the
    /// recording begins.
    nonisolated package static let pressCueDelay: Duration = .milliseconds(300)

    /// The silence ahead of a hold's start cue on the cue player, in seconds, for a cue
    /// scheduled at `now` for a press touched at `pressedAt`, both in host time (without a
    /// touch time, pass when the press reached the loop): what is left of `pressCueDelay`
    /// since the touch, none once it has gone by, and at least `startCueDelay` on an output
    /// engine that has just started or restarted (`engineRestarted`), whose output takes that
    /// long to reach the speaker. A touch time still to come counts as now.
    package static func startCueLeadIn(pressedAt: UInt64, now: UInt64, engineRestarted: Bool) -> Double {
        let sinceTouch = now > pressedAt ? AVAudioTime.seconds(forHostTime: now - pressedAt) : 0
        let untilDue = max(0, pressCueDelay / .seconds(1) - sinceTouch)
        return engineRestarted ? max(untilDue, startCueDelay / .seconds(1)) : untilDue
    }

    /// The host time (`mach_absolute_time`, the gate's clock) of `uptime`, seconds on the clock
    /// `CACurrentMediaTime()` reads, which `UITouch.timestamp` and `NSEvent.timestamp` count on.
    package static func hostTime(forUptime uptime: TimeInterval) -> UInt64 {
        AVAudioTime.hostTime(forSeconds: max(0, uptime))
    }

    /// Ends the hold at this moment, also while it is still starting. The microphone runs on
    /// for the instant its last audio takes to arrive (`holdDrainLimit` at most), and then the
    /// recognizer finishes with what was captured up to the release, followed by a short
    /// silence. The stop cue plays once the microphone is off.
    public func endTalking() {
        guard isTalking else { return }
        microphoneGate.close(at: TimelineClock.now())
        isTalking = false
        press = nil
        isRecordingHold = false
        // A start still under way gives up.
        holdID += 1
        if holdStartCue != nil {
            // The start cue hasn't finished: it would run on into the stop cue.
            holdStartCue = nil
            cutOffPushToTalkCues()
        }
        guard let capture = hold, holdOpened != nil else {
            // Released before its recording began: nothing was heard.
            discardHoldRecording()
            holdEnded(playingStopCue: true)
            return
        }
        capture.timeline.talkEnded()
        capture.isReleased = true
        updateListeningState()
        drain(capture)
    }

    /// The app's mute button: mutes the microphone, or unmutes it if muted, the same way as a
    /// press of the AirPods stem (see `isInputMuted`), cues included. Does nothing while voice
    /// mode is off.
    public func toggleInputMute() {
        // Voice mode follows the mute from `start()` until `stop()`, which unmutes it.
        guard inputMuteObserver != nil else {
            Self.log.notice("mute button ignored; voice mode is off", ["platform": Self.platform])
            return
        }
        toggleInputMute(source: "button")
    }

    /// Drops the utterance in progress without sending it.
    public func discardCurrentUtterance() {
        listeningTimeline?.utteranceDiscarded(words: transcript.wordCount)
        transcript.discard()
        pauseDetector.reset()
        updateListeningState()
        speakNextIfIdle()
    }

    /// Queues `text` to be spoken after anything already queued. Strips markdown/code first, then
    /// applies `pronunciations`.
    ///
    /// Ignored while the loop is off, except that replies still queue while a resume after an
    /// interruption is pending (a failed foreground retry shows `.off`). Also queued while it is
    /// starting or rebuilding. A message waits while an utterance is in progress, so the reply
    /// doesn't start over the user and get cut off by barge-in, and while a push-to-talk hold is
    /// held or not yet sent.
    public func speak(_ text: String) {
        guard state != .off || isStarting || resumeAfterInterruption else { return }
        enqueue(pronunciationReplacer.replaced(in: SpokenText.speakable(text)))
    }

    /// Queues `spoken`, text ready to say as it is, after anything already queued. Nothing if it
    /// is empty.
    private func enqueue(_ spoken: String) {
        guard !spoken.isEmpty else { return }
        speechQueue.append(spoken)
        speakNextIfIdle()
    }

    /// Stops speaking and clears the queue.
    public func stopSpeaking() {
        speechQueue.removeAll()
        // A push-to-talk reply iOS refused may be waiting to try again.
        let droppedRetry = playbackRetry != nil
        silence(consumingEcho: true, reason: "stopped")
        updateWorkingCue()
        if droppedRetry {
            // Its next try would have set the session up or sent it back to idle. Dropped with
            // the queue, it does neither, and no reply was being said whose end would: the
            // session goes back now, unless a cue still plays, which then does it.
            settlePushToTalkSession()
        }
    }

    /// Says `text` right away in the current voice, speed and pitch, for trying them in settings or
    /// hearing a message again, cutting off an earlier preview. Strips markdown/code first, then
    /// applies `pronunciations`, as `speak(_:)` does. While the loop is running it also stops any
    /// reply being spoken and drops queued ones, and it plays through the loop's engine, so echo
    /// cancellation (or half-duplex) keeps it out of the transcript. Otherwise it plays straight
    /// to the speaker on an engine of its own. Like a reply, it uses the system voice for a Kokoro
    /// voice whose model isn't ready.
    public func preview(_ text: String) {
        preview(spoken: pronunciationReplacer.replaced(in: SpokenText.speakable(text)))
    }

    /// Says `text` exactly as written, as `preview(_:)` otherwise does, for hearing a pronunciation
    /// in settings: neither markdown stripping nor `pronunciations` change it, just as nothing
    /// changes a replacement once it is in place. Otherwise a swap, such as "cat" said as "dog"
    /// and "dog" as "cat", would play the wrong word. Its compound words are still split and its
    /// dashes spaced, as every voice has them (`CompoundWords`, `SpokenDashes`), so it sounds as
    /// it would in a message.
    public func preview(asWritten text: String) {
        preview(spoken: text)
    }

    /// Says `word` with `phonemes`, as a phonetic `Pronunciation` would have it, saved or not, as
    /// `preview(asWritten:)` otherwise does: for hearing a phonetic pronunciation in settings. A
    /// Kokoro voice whose model is ready says the phonemes; any other voice says the word as
    /// written. Both are trimmed; nothing when either is blank.
    public func preview(word: String, phonemes: String) {
        let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let phonemes = phonemes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !phonemes.isEmpty else { return }
        preview(spoken: phoneticPlaceholders.add(word: word, phonemes: phonemes))
    }

    /// Whether `preview(word:phonemes:)` says the phonemes: a Kokoro voice is chosen and its model
    /// is ready. Otherwise it says the word as written, whatever the phonemes.
    public var saysPhonemes: Bool {
        readyKokoroVoice() != nil
    }

    /// The phoneme symbols the Kokoro voices can say now, for checking suggested phonemes: while
    /// the model is ready, those in its vocabulary, read as it loaded; otherwise, or if it couldn't
    /// be read, misaki's American English symbols, which Kokoro's dictionaries use. Observable: it
    /// changes as the model loads and is freed.
    public var kokoroPhonemeSymbols: Set<Character> {
        guard kokoroModel.state == .ready, !kokoroModel.phonemeSymbols.isEmpty else {
            return MisakiPhonemes.usSymbols
        }
        return kokoroModel.phonemeSymbols
    }

    /// Says `text`, ready to say as it is, for `preview(_:)`, `preview(asWritten:)` and
    /// `preview(word:phonemes:)`.
    private func preview(spoken text: String) {
        stopPreviewPlayer()
        // Starting or rebuilding counts as running: speech queues for the engine then, and
        // a preview played outside it would reach the microphone and be sent as speech.
        if state != .off || isStarting {
            logPreviewStarted(throughLoop: true)
            // As `stopSpeaking()` does, except that the working cue waits to see whether the
            // preview plays: if it does, the cue waits for it to end.
            speechQueue.removeAll()
            let droppedRetry = playbackRetry != nil
            silence(consumingEcho: true, reason: "stopped")
            enqueue(text)
            updateWorkingCue()
            if droppedRetry, playbackRetry == nil {
                // As in `stopSpeaking()`. A preview that plays has set the session up, and one
                // that waits to try again will; one with nothing to say does neither.
                settlePushToTalkSession()
            }
            return
        }
        guard !text.isEmpty else { return }
        logIfVoiceModeRuns(source: "previewEngine")
        let playback: SpeechPlayback
        do {
            playback = try previewPlayer.play(pitch: speechPitch)
        } catch {
            Self.log.error("voice preview failed to start", error.logContext())
            return
        }
        logPreviewStarted(throughLoop: false)
        if let voice = readyKokoroVoice() {
            previewKokoroSynthesis = synthesizeWithKokoro(text, voice: voice, into: playback) { [self] rest in
                previewWithSystemVoice(rest, into: playback)
            }
        } else {
            previewWithSystemVoice(text, into: playback)
        }
    }

    /// Logs the voice, speed and pitch a preview is about to play with. `throughLoop` says it
    /// plays through the running loop's engine rather than one of its own. No text: it can
    /// hold the user's words.
    private func logPreviewStarted(throughLoop: Bool) {
        let kokoroVoice = readyKokoroVoice()
        Self.log.info("voice preview started", [
            "voice": voiceIdentifier ?? "default",
            "engine": kokoroVoice == nil ? "system" : "kokoro",
            "kokoroModel": kokoroModelVariant?.rawValue ?? "none",
            "speechRate": speechRate,
            "kokoroSpeed": KokoroSpeed.speed(forRate: speechRate),
            "speechPitch": speechPitch,
            "throughLoop": throughLoop,
        ])
    }

    private func previewWithSystemVoice(_ text: String, into playback: SpeechPlayback) {
        let utterance = makeUtterance(text)
        previewSynthesisObserver.track(utterance, playback: playback)
        previewSynthesizer.write(utterance) { @Sendable buffer in
            playback.receive(buffer)
        }
    }

    /// Cuts off a preview as a new `preview(_:)` would, for when there's nothing new to say: one
    /// playing on its own engine while the loop is off, or, while the loop is running, what it
    /// is saying (dropping the queue, as `stopSpeaking()` does).
    public func stopPreview() {
        stopPreviewPlayer()
        if state != .off || isStarting {
            stopSpeaking()
        }
    }

    /// Logs audio about to play on the preview player's own engine, which voice processing
    /// doesn't hear, if voice mode is running or starting: echo cancellation couldn't take it
    /// out of what the microphone hears. The loop plays previews there only while it is off, so
    /// this line means that has changed.
    private func logIfVoiceModeRuns(source: String) {
        guard pipeline != nil || isStarting else { return }
        echo.audioOutsideVoiceProcessing(source: source, voiceMode: voiceModeLogState)
    }

    /// Stops a preview played while the loop was off. Stopping the player cancels its playback,
    /// so a sentence Kokoro is still rendering is dropped.
    private func stopPreviewPlayer() {
        previewKokoroSynthesis?.cancel()
        previewKokoroSynthesis = nil
        previewSynthesizer.stopSpeaking(at: .immediate)
        previewPlayer.stop()
    }

    /// Plays `cue` through the loop's engine, mixed with any reply being spoken, so echo
    /// cancellation keeps it out of what is heard. It doesn't change `state`. Plays only while
    /// the loop is listening or speaking: does nothing while off, starting, or rebuilding the
    /// engine. A cue still playing finishes first, except that push-to-talk's 👍 sounds, for adding
    /// and removing it, have their own player for immediate feedback. Returns whether it plays.
    ///
    /// In push-to-talk it plays between holds and with a reply, and not while the button is
    /// held: nothing sounds while the microphone is open. This doesn't keep the working taps
    /// from a reply: `updateWorkingCue()` does, which is how the loop plays them.
    @discardableResult
    public func play(_ cue: SoundCue) -> Bool {
        // The working cue starts once the reply before it is out of the pitch shift.
        play(cue, leadIn: cue == .agentWorking ? workingCueLeadIn : 0)
    }

    /// How long the start cue waits, as silence ahead of it on the cue player, when it plays on
    /// an engine that has only just started or restarted. Played the moment a new engine started,
    /// it went unheard on the iPhone, though the stop cue, on an engine that has run a while, was
    /// heard. Nothing says when a new engine's output reaches the speaker, so it waits a fixed
    /// time: a third of a second, Adam's suggestion. Tune it here. Silence on the player rather
    /// than a timer, so a cue the engine stops during the wait is still unfinished, and plays
    /// again once the engine restarts.
    nonisolated package static let startCueDelay: Duration = .milliseconds(330)

    /// `play(_:)`, with `leadIn` seconds of silence ahead of `cue` on the cue player.
    @discardableResult
    private func play(_ cue: SoundCue, leadIn: Double) -> Bool {
        if isPushToTalk {
            guard !isHoldUnderWay else { return false }
            return playOnPushToTalkOutput(cue, leadIn: leadIn) != nil
        }
        guard !cue.isTapFeedback, playsSoundCues, let pipeline, pipeline.engine.isRunning else { return false }
        lastCueID += 1
        let id = lastCueID
        unfinishedCues.append((id, cue))
        if cue == .agentWorking {
            shiftedReplyWasCutOff = false
        }
        pipeline.play(cue, leadIn: leadIn) { [weak self] in
            // When it stopped sounding, before the hop to the main actor, for the echo log.
            let ended = TimelineClock.now()
            Task { @MainActor in self?.cueFinished(id, endedAt: ended) }
        }
        // Once it is scheduled, so logging it never delays it.
        echo.cueScheduled(
            cue,
            id: id,
            leadIn: leadIn,
            queuedBehind: unfinishedCues.count - 1,
            replyPlaying: currentSpeech != nil,
            on: pipeline
        )
        return true
    }

    /// The voices for `language` (the current one by default), for a settings picker: the
    /// installed system voices, then the Kokoro voices (for American and British English only),
    /// best first. System voices are ordered by quality, and within a quality the system's
    /// default voice comes first, then by name. Novelty voices are left out.
    public static func availableVoices(language: String = AVSpeechSynthesisVoice.currentLanguageCode()) -> [VoiceOption] {
        systemVoices(language: language) + KokoroCatalog.voices(forLanguage: language)
    }

    /// `availableVoices()`, the voices on offer: the ones settings lists and the loop speaks with.
    /// The system voices are listed once per language and kept (see `systemVoiceCache`), and
    /// listed again when the system's voices change.
    public var voices: [VoiceOption] {
        access(keyPath: \.voices)
        let language = environment.languageCode()
        return cachedSystemVoices(language: language) + KokoroCatalog.voices(forLanguage: language)
    }

    /// The voice `voiceIdentifier` picks, if it is one of `voices`. Nil otherwise, and then the
    /// best system voice speaks: a voice chosen in another language or region (say, an American
    /// Kokoro voice once the system is in British English) is set aside, not forgotten, and is
    /// used again when it is on offer again.
    public var chosenVoice: VoiceOption? {
        guard let voiceIdentifier else { return nil }
        return voices.first { $0.id == voiceIdentifier }
    }

    /// With a Kokoro voice chosen, downloads and loads its model if it isn't ready or on its way:
    /// a retry after `kokoroModelState` shows `.failed`.
    public func loadKokoroModel() {
        loadKokoroModelIfChosen()
    }

    /// Deletes the Kokoro voices' stored models (both, if both have been used) if no Kokoro voice
    /// has been chosen for a day. Choosing one again downloads the chosen model again. Without a
    /// record of when the last one was unchosen (a model downloaded by an earlier version), the
    /// day starts now. Does nothing while a Kokoro voice is chosen or a model is loading. For the
    /// app to call at launch, once it has set the saved `voiceIdentifier`, and when it returns to
    /// the foreground.
    public func removeUnusedKokoroModel() {
        kokoroModel.removeIfUnused()
    }

    /// Deletes every stored Kokoro model now, for settings. With a Kokoro voice and a model chosen,
    /// that model then downloads again, fresh, and until it is ready the best system voice speaks.
    /// Set `kokoroModelVariant` to nil first for nothing to download.
    public func deleteKokoroModels() {
        kokoroModel.removeStoredModels()
    }

    /// The system voices of `voices`, from `systemVoiceCache` if it holds `language`'s.
    private func cachedSystemVoices(language: String) -> [VoiceOption] {
        if let systemVoiceCache, systemVoiceCache.language == language {
            return systemVoiceCache.voices
        }
        let voices = environment.systemVoices(language)
        systemVoiceCache = (language, voices)
        return voices
    }

    /// The system voices of `availableVoices(language:)`.
    package static func systemVoices(language: String) -> [VoiceOption] {
        let defaultID = AVSpeechSynthesisVoice(language: language)?.identifier
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == language && !$0.voiceTraits.contains(.isNoveltyVoice) }
            .map { VoiceOption(id: $0.identifier, name: $0.name, quality: VoiceOption.Quality($0.quality)) }
            .sorted { lhs, rhs in
                if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
                if (lhs.id == defaultID) != (rhs.id == defaultID) { return lhs.id == defaultID }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    // MARK: - Listening

    /// Feeds the recognizer's results into the transcript until the pipeline is torn down.
    private func listen(to recognizer: any Recognizer, in pipeline: Pipeline) async {
        do {
            for try await piece in recognizer.results {
                guard self.pipeline === pipeline else { return }
                apply(piece)
            }
        } catch {
            // Falls through: an error ends the results just like the stream finishing.
            if self.pipeline === pipeline {
                Self.log.error("transcriber results failed", error.logContext())
            } else {
                // A teardown cancelled this pipeline's analyzer, which can end its results with an error.
                Self.log.debug("transcriber results ended after teardown", error.logContext())
            }
        }
        if self.pipeline === pipeline {
            // Unexpected end while listening.
            tearDown(.stop)
        }
    }

    /// Feeds the recognizer's results for one push-to-talk hold into the transcript, while the
    /// button is held and, after the release, until its last result is in.
    private func listen(to recognizer: any Recognizer, in capture: HoldCapture) async {
        do {
            for try await piece in recognizer.results {
                guard hold === capture || release?.capture === capture else { return }
                if hold === capture, capture.isReleased {
                    // Where the release fell isn't known until the recording closes, and a
                    // result applied before that would keep a word timed after it.
                    capture.resultsSinceRelease.append(piece)
                } else {
                    apply(piece)
                }
            }
        } catch {
            // Falls through: an error ends the results just like the stream finishing.
            if hold === capture {
                Self.log.error("transcriber results failed", error.logContext())
            } else {
                // Ending the hold cancelled its analyzer, which can end its results with an error.
                Self.log.debug("transcriber results ended after the hold", error.logContext())
            }
        }
        if release?.capture === capture {
            sendHeldUtterance(trigger: "finalized")
        } else if hold === capture {
            // The recognizer gave up before the recording was closed.
            capture.resultsEnded = true
            if isTalking {
                cancelHold(reason: "recognizerEnded", playingStopCue: true)
            }
        }
    }

    /// The timeline log of what is listening: the hands-free pipeline, or a push-to-talk hold,
    /// held or released.
    private var listeningTimeline: VoiceTimeline? {
        pipeline?.timeline ?? hold?.timeline ?? release?.capture.timeline
    }

    /// Adds a result to the transcript, interrupting a reply if it is a barge-in.
    private func apply(_ piece: TranscriptPiece) {
        var candidate = transcript
        guard candidate.apply(piece) else {
            // For the echo log: the recognizer heard something during the reply, though the
            // transcript doesn't take it.
            if currentSpeech != nil {
                echo.resultDuringReply(words: transcript.wordCount, outcome: "filtered")
            }
            return
        }
        if currentSpeech != nil {
            // Without echo cancellation the microphone hears the reply itself, so nothing
            // spoken interrupts it (the app's stop button still does).
            let echoCancelled = pipeline?.hasVoiceProcessing ?? false
            // Counted once: the decision and every log line use it.
            let words = candidate.wordCount
            guard echoCancelled, words >= max(1, bargeInMinimumWords) else {
                pipeline?.timeline.resultIgnored(
                    reason: echoCancelled ? "tooFewWords" : "noEchoCancellation",
                    words: words
                )
                echo.resultDuringReply(
                    words: words,
                    outcome: echoCancelled ? "ignoredTooFewWords" : "ignoredNoEchoCancellation"
                )
                ignoredWhileSpeaking = true
                ignoredResultsThisReply += 1
                return
            }
            logResult(piece, applied: candidate)
            // Barge-in: speech over the reply stops it and becomes the next utterance. Results
            // ignored so far may be this utterance's first words, so no audio is consumed.
            Self.log.notice("speech interrupted a reply", ["words": words])
            pipeline?.timeline.bargeInDecided(words: words)
            // Only notes the time and the count: its line is written after the reply has stopped.
            echo.resultDuringReply(words: words, outcome: "bargeIn")
            speechQueue.removeAll()
            silence(consumingEcho: false, reason: "bargeIn")
            updateWorkingCue()
        } else {
            logResult(piece, applied: candidate)
        }
        transcript = candidate
        pauseDetector.update(text: transcript.text, at: .now)
        updateListeningState()
        // An empty or revoked result can end the utterance a held reply was waiting on.
        speakNextIfIdle()
    }

    /// Logs a result on the timeline as the transcript is about to become `candidate`.
    private func logResult(_ piece: TranscriptPiece, applied candidate: Transcript) {
        listeningTimeline?.result(
            piece,
            words: candidate.wordCount,
            isFirst: transcript.isEmpty && !candidate.isEmpty,
            firstWordStart: Transcript.start(of: piece.text, startingAt: transcript.consumedThrough)
        )
    }

    private func checkForPause() {
        // What the audio and synthesizer threads recorded, written here on the main actor.
        pipeline?.timeline.writeRecorded()
        pauseDetector.pauseThreshold = pauseThreshold
        if pipeline?.voiceActivity.takeHeardVoice() == true {
            pauseDetector.heardVoice(at: .now)
        }
        guard pauseDetector.isComplete(at: .now) else { return }
        yieldUtterance()
        pauseDetector.reset()
        updateListeningState()
        speakNextIfIdle()
    }

    /// Consumes the finished transcript. A lone period from the recognizer has no message to send.
    private func yieldUtterance(release: (started: ContinuousClock.Instant, trigger: String)? = nil) {
        let words = transcript.wordCount
        let utterance = transcript.take()
        guard !utterance.text.isEmpty, utterance.text != "." else { return }
        if release != nil, let lastChange = pauseDetector.lastChange {
            let until = lastChange + pauseThreshold
            sentTranscript = (utterance.text, until)
            // The recording's pause checks have stopped. Only clear this hold's words.
            Task { [weak self] in
                try await Task.sleep(until: until, clock: .continuous)
                if self?.sentTranscript?.until == until { self?.sentTranscript = nil }
            }
        }
        listeningTimeline?.utteranceSent(
            words: words,
            lastVoice: pauseDetector.lastVoice,
            lastChange: pauseDetector.lastChange,
            endsSentence: PauseDetector.endsSentence(utterance.text),
            release: release
        )
        utteranceContinuation.yield(utterance)
    }

    /// Lets the echo log take the microphone's readings, and write its level line if one is due.
    private func pollEchoLog() {
        guard let pipeline else { return }
        echo.poll(pipeline)
    }

    private func updateListeningState() {
        guard pipeline != nil || (isPushToTalk && state != .off) else { return }
        state = currentSpeech == nil ? .listening(partial: transcript.text) : .speaking
    }

    // MARK: - Push-to-talk

    /// The longest a released hold waits for the recognizer to report it before it is sent with
    /// what has been heard. The recognizer has been measured to report a word up to 3.8 s after
    /// it was spoken (docs/research/voice-barge-in-latency.md), so a hold's last words are in by
    /// then even if finalizing fails.
    private static let releaseTimeout: Duration = .seconds(4)

    /// Finalizing right at the last word can cut it short. Append silence after the tap
    /// is removed so the recognizer can finish the word without recording more speech.
    private static let trailingSilence: TimeInterval = 0.25

    /// How long after the start cue's last sound a hold's recording begins, in seconds, so the
    /// cue's ring in the room isn't recorded.
    private static let startCueTail = 0.06

    /// The longest a released hold's microphone runs on while its last audio arrives. A tap
    /// buffer reaches the loop about its own length (85 to 100 ms) after its first frame was
    /// captured, so the audio up to the release is in within two of them.
    private static let holdDrainLimit: Duration = .milliseconds(300)

    /// How long after a reply the session stays as it was for speaking before it goes back to
    /// idle, so replies that follow closely turn other apps' audio down once, not once each.
    nonisolated package static let idleSessionDelay: Duration = .milliseconds(500)

    /// How many times a hold's microphone engine is started again after stopping itself, before
    /// the hold is given up.
    private static let maxHoldMicrophoneRestarts = 3

    /// How many times in `engineStopWindow` push-to-talk's output engine is started again
    /// after stopping itself. More than hands-free allows its engine: every press and release
    /// changes the session's category, and each change may stop the engine once.
    private static let maxOutputStopsPerWindow = 8

    private func pushToTalkChanged() {
        Self.log.notice("push to talk changed", ["on": isPushToTalk])
        microphoneGate.setEnabled(isPushToTalk)
        if isPushToTalk && (state != .off || isStarting) {
            // Entering push-to-talk from hands-free must give up the microphone too.
            tearDown(.stop)
            state = .listening(partial: "")
            openPushToTalk()
            updateWorkingCue()
        } else if !isPushToTalk && (state != .off || isStarting) && pipeline == nil {
            // Leaving push-to-talk ends it, also while it is still starting: the start gives up.
            tearDown(.stop)
        }
        sentTranscript = nil
        isTalking = false
        press = nil
    }

    /// Whether a hold is held, starting, or closing its recording: the microphone is open, or
    /// about to be.
    private var isHoldUnderWay: Bool {
        isTalking || hold != nil
    }

    // MARK: Push-to-talk audio

    /// Gets push-to-talk ready as its sheet opens: the engine that plays replies and cues, on
    /// an idle session, a recognizer for the first press, and the observers of the session's
    /// route and services. Audio that can't start isn't an error, since a call may hold it:
    /// the next reply, cue or press, the end of an interruption, and the app coming to the
    /// foreground try again.
    private func openPushToTalk() {
        if closingPipeline != nil {
            // Hands-free listening stopped a moment ago and is still playing its stop cue, on
            // an engine and a session of its own. Both end here: its timer would deactivate
            // the session under push-to-talk, and other apps get back the audio it took before
            // push-to-talk sets the session up as idle.
            endClosingPipeline()
            Self.deactivateAudioSession()
        }
        #if os(iOS)
        observeAudioSessionForLogs()
        #endif
        if routeChangeObserver == nil {
            observeRouteChanges()
        }
        prepareRecognizer()
        restorePushToTalkOutput(reason: "open")
    }

    /// Ends push-to-talk's audio as its sheet closes: stops the engine, gives the session up so
    /// other apps' audio comes back, and drops the recognizer made ahead. Returns whether there
    /// was audio to end.
    private func closePushToTalk() -> Bool {
        idleSession?.cancel()
        idleSession = nil
        if let spare = spareRecognizer {
            spareRecognizer = nil
            Task {
                if let recognizer = try? await spare.value {
                    await recognizer.cancel()
                }
            }
        }
        guard let audio = pushToTalkAudio else { return false }
        pushToTalkAudio = nil
        audio.close()
        return true
    }

    /// Makes push-to-talk's output ready to play if it isn't: builds the engine if there is
    /// none, activates the session as idle if it isn't set up, and starts an engine that has
    /// stopped. A session that is set up stays as it is: a reply being said or a hold being
    /// recorded keeps the Pause Other Audio setting it began with. Returns whether replies and
    /// cues can play, which they can't while iOS refuses the session, as during a call.
    @discardableResult
    private func restorePushToTalkOutput(reason: String) -> Bool {
        guard isPushToTalk, state != .off else { return false }
        do {
            try changePushToTalkSession(to: nil)
            return pushToTalkAudio?.isPlayable == true
        } catch {
            Self.log.warning("push-to-talk audio isn't ready", error.logContext(["reason": reason]))
            return false
        }
    }

    /// Sets push-to-talk's audio session up for something new, a press, a reply or going back
    /// to idle, as Pause Other Audio is set now, and makes sure its engine runs, building the
    /// engine first if there is none. Throws when iOS refuses the session or the engine can't
    /// start.
    private func enterPushToTalkSession(_ state: PushToTalkSessionState) throws {
        try changePushToTalkSession(to: state)
    }

    /// `enterPushToTalkSession(_:)` for `state`, or without one `restorePushToTalkOutput`'s
    /// change, which leaves a session that is set up as it is. Logs what changed, or the
    /// failure.
    private func changePushToTalkSession(to state: PushToTalkSessionState?) throws {
        let audio = try pushToTalkAudio ?? makePushToTalkAudio()
        let from = audio.sessionState
        let pausedInHold = audio.holdPausesOtherAudio
        let started = TimelineClock.now()
        do {
            if let state {
                try audio.enter(state, pausingOtherAudio: pausesOtherAudio)
            } else {
                try audio.restore(pausingOtherAudio: pausesOtherAudio)
            }
            if audio.hasStoppedItself {
                // The category change stopped it, or it had stopped a moment before.
                try restartPushToTalkOutput(audio, source: "sessionChange")
            }
        } catch {
            Self.log.warning("push-to-talk session change failed", error.logContext([
                "from": from?.rawValue ?? "inactive",
                "to": state?.rawValue ?? "restored",
                "ms": "\(TimelineClock.milliseconds(from: started, to: TimelineClock.now()))",
            ]))
            if audio.isEngineStopped {
                // The output stopped itself under its cues a moment ago, and with the session
                // refused nothing starts it again to play them: they never finish. Forgotten,
                // so they don't keep the session from going back to idle, and working taps
                // among them play again later.
                forgetUnfinishedPushToTalkCues()
            }
            throw error
        }
        guard audio.sessionState != from || audio.holdPausesOtherAudio != pausedInHold else { return }
        var fields: [String: CustomStringConvertible] = [
            "from": from?.rawValue ?? "inactive",
            "to": audio.sessionState?.rawValue ?? "inactive",
            "pausesOtherAudio": pausesOtherAudio,
            "ms": TimelineClock.milliseconds(from: started, to: TimelineClock.now()),
        ]
        #if os(iOS)
        fields.merge(MediaDiagnostics.sessionContext()) { $1 }
        fields["appState"] = MediaDiagnostics.appState
        #endif
        Self.log.notice("push-to-talk session changed", fields)
    }

    private func makePushToTalkAudio() throws -> PushToTalkAudio {
        let audio = try PushToTalkAudio(environment: environment)
        audio.onEngineStopped = { [weak self, weak audio] in
            guard let self, let audio, self.pushToTalkAudio === audio else { return }
            self.pushToTalkOutputStopped(audio)
        }
        pushToTalkAudio = audio
        return audio
    }

    /// Push-to-talk's output engine stopped itself because the audio hardware changed, with no
    /// session change of the loop's under way: say AirPods connected. Starts it again, plays
    /// again what it cut off, and carries on. On a session iOS refused to change, it is left
    /// stopped, and the session goes back to idle instead.
    private func pushToTalkOutputStopped(_ audio: PushToTalkAudio) {
        if audio.hasStoppedOnARefusedSession {
            // iOS refused the session's last change, as for a reply, so what it is set up for
            // isn't known, and the engine isn't started again on it. The cues it stopped
            // under, which were playing since before the refusal, never finish. Forgotten
            // here, as when the refusal finds the engine already stopped, so they don't keep
            // the session, which may hold other apps' audio, from going back to idle. Working
            // taps among them play again later, and a refused reply stays queued.
            Self.log.notice("push-to-talk output stopped", audio.logContext.merging(["source": "refusedSession"]) { $1 })
            forgetUnfinishedPushToTalkCues()
            if playbackRetry == nil {
                // Otherwise the reply's next try sets the session up, or settles it.
                settlePushToTalkSession()
            }
            return
        }
        guard audio.hasStoppedItself else { return }
        do {
            try restartPushToTalkOutput(audio, source: "configurationChange")
        } catch {
            Self.log.warning("restarting push-to-talk's output failed", error.logContext(audio.logContext))
            // Nothing plays now, so other apps' audio comes back. A reply cut off stays queued.
            settlePushToTalkSession()
            return
        }
        speakNextIfIdle()
        updateWorkingCue()
        settlePushToTalkSession()
    }

    /// Starts push-to-talk's output engine again after it stopped itself. A reply being said
    /// goes back to the front of the queue, to start over, and the cues that hadn't finished
    /// play again from the start. Throws if the engine won't start or keeps stopping. The
    /// output then stays stopped until the next reply, cue or press, or the app coming to the
    /// foreground, tries again; a hold waiting for its start cue records without it.
    private func restartPushToTalkOutput(_ audio: PushToTalkAudio, source: String) throws {
        Self.log.notice("push-to-talk output stopped", audio.logContext.merging(["source": source]) { $1 })
        if let currentSpeech {
            speechQueue.insert(currentSpeech.text, at: 0)
        }
        silence(consumingEcho: false, reason: "engineStopped")
        let interruptedCues = unfinishedCues
        unfinishedCues = []
        if interruptedCues.contains(where: { $0.cue == .agentWorking }) {
            hasPlayedWorkingCue = false
        }
        let now = ContinuousClock.now
        recentEngineStops = recentEngineStops.filter { $0.duration(to: now) < Self.engineStopWindow } + [now]
        do {
            guard recentEngineStops.count <= Self.maxOutputStopsPerWindow else {
                throw PushToTalkOutputKeepsStopping()
            }
            try audio.restartEngine()
        } catch {
            if holdStartCue != nil {
                openHold(at: TimelineClock.now())
            }
            throw error
        }
        Self.log.notice("push-to-talk output restarted", audio.logContext)
        // Tap feedback only makes sense at the tap. Never repeat it on a restart.
        for (id, cue) in interruptedCues where cue != .agentWorking && !cue.isTapFeedback {
            // A new engine's output takes a moment to reach the speaker.
            let leadIn = cue == .listeningStarted ? Self.startCueDelay / .seconds(1) : 0
            let replayed = playOnPushToTalkOutput(cue, leadIn: leadIn)
            if id == holdStartCue {
                // The hold's recording still waits for its start cue.
                holdStartCue = replayed
                if replayed == nil {
                    openHold(at: TimelineClock.now())
                }
            }
        }
    }

    /// Plays `cue` on push-to-talk's output after `leadIn` seconds of silence,
    /// restoring the output first if it has stopped. Returns the cue's
    /// ID, or nil if it doesn't play: sound cues are off, or the output can't play, as during
    /// a call.
    private func playOnPushToTalkOutput(_ cue: SoundCue, leadIn: Double = 0) -> Int? {
        guard playsSoundCues, !repliesInterrupted, restorePushToTalkOutput(reason: "cue"),
              let audio = pushToTalkAudio else { return nil }
        lastCueID += 1
        let id = lastCueID
        unfinishedCues.append((id, cue))
        if cue == .agentWorking {
            shiftedReplyWasCutOff = false
        }
        audio.play(cue, leadIn: leadIn) { [weak self] in
            // When it stopped sounding, before the hop to the main actor.
            let ended = TimelineClock.now()
            Task { @MainActor in self?.cueFinished(id, endedAt: ended) }
        }
        return id
    }

    /// Stops every cue on push-to-talk's output at once, and forgets them: for a press, whose
    /// recording they would sound in, and a release that overtakes its own start cue.
    private func cutOffPushToTalkCues() {
        guard !unfinishedCues.isEmpty else { return }
        // Forgotten first, so their completions, which stopping the player sends, don't count
        // them as played.
        forgetUnfinishedPushToTalkCues()
        pushToTalkAudio?.stopCues()
    }

    /// Forgets the cues on push-to-talk's output that hadn't finished: a press cut them off,
    /// or an interruption or the audio services restarting stopped the engine under them.
    /// Working taps among them play again in full later, if the agent is still working.
    private func forgetUnfinishedPushToTalkCues() {
        if unfinishedCues.contains(where: { $0.cue == .agentWorking }) {
            hasPlayedWorkingCue = false
        }
        unfinishedCues = []
    }

    /// A cue has played to its end on push-to-talk's output, at `endedAt` (host time): a hold
    /// waiting for its start cue begins recording, a reply waiting for the stop cue starts,
    /// and the session goes back to idle if nothing else needs it.
    private func pushToTalkCuePlayed(_ id: Int, endedAt: UInt64) {
        if id == holdStartCue {
            openHold(at: endedAt + AVAudioTime.hostTime(forSeconds: Self.startCueTail))
        }
        speakNextIfIdle()
        settlePushToTalkSession()
    }

    /// Whether push-to-talk neither records nor plays: no hold, no reply and no cue.
    private var isPushToTalkQuiet: Bool {
        !isHoldUnderWay && currentSpeech == nil && unfinishedCues.isEmpty
    }

    /// Returns push-to-talk's session to idle once nothing is held, said or played: at once
    /// after a hold, which gives the microphone back to Siri and other apps, and
    /// `idleSessionDelay` after a reply. Idle brings other apps' audio back. Call it whenever
    /// a hold, a reply or a cue has ended, and when one couldn't play; it does nothing while
    /// one is still under way. A session iOS refused to change goes back to idle too, at once:
    /// what it is set up for isn't known, and it may still hold other apps' audio. If iOS
    /// refuses idle as well, the session is left inactive.
    private func settlePushToTalkSession() {
        idleSession?.cancel()
        idleSession = nil
        guard let audio = pushToTalkAudio, audio.isAwayFromIdle, isPushToTalkQuiet else { return }
        guard audio.sessionState == .speaking else {
            enterIdlePushToTalkSession()
            return
        }
        idleSession = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.idleSessionDelay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.idleSession = nil
            guard self.isPushToTalkQuiet else { return }
            self.enterIdlePushToTalkSession()
        }
    }

    private func enterIdlePushToTalkSession() {
        do {
            try enterPushToTalkSession(.idle)
        } catch {
            // Logged there. A session that had taken other apps' audio was deactivated first.
            // One changed in place, after a hold that left other audio alone, is still active
            // and may still be set up for the hold, which can record. Nothing plays now, so it
            // is given up: between holds Siri and other apps have the microphone. Either way
            // the session stays inactive until the next reply, cue or press, or the app coming
            // to the foreground, sets it up again.
            if let audio = pushToTalkAudio, audio.giveUpRefusedSession() {
                Self.log.notice("push-to-talk session given up", audio.logContext)
            }
        }
    }

    /// The system's audio services restarted, and every engine and player the app had is dead.
    /// Hands-free listening only logs it. Push-to-talk drops a hold under way and builds its
    /// output afresh, so its sheet keeps working: a reply cut off starts over. iOS reports it
    /// while the session's services are followed (`observeAudioSessionForLogs()`); package
    /// tests call this.
    package func mediaServicesWereReset() {
        guard isPushToTalk, state != .off else { return }
        if let currentSpeech {
            speechQueue.insert(currentSpeech.text, at: 0)
        }
        // The session went with the services, so there is none to give up or change.
        pushToTalkAudio?.interrupted()
        silence(consumingEcho: false, reason: "mediaServicesReset")
        forgetUnfinishedPushToTalkCues()
        pushToTalkAudio?.close()
        pushToTalkAudio = nil
        cancelHold(reason: "mediaServicesReset", playingStopCue: false)
        restorePushToTalkOutput(reason: "mediaServicesReset")
        speakNextIfIdle()
        updateWorkingCue()
    }

    // MARK: Push-to-talk holds

    /// Makes a recognizer ahead of the next press, unless one is ready or being made.
    private func prepareRecognizer() {
        guard isPushToTalk, state != .off, spareRecognizer == nil else { return }
        let makeRecognizer = environment.makeRecognizer
        spareRecognizer = Task { try await makeRecognizer() }
    }

    /// The recognizer for a press: the one made ahead, or a new one if there is none or making
    /// it failed.
    private func takeRecognizer() async throws -> any Recognizer {
        if let spare = spareRecognizer {
            spareRecognizer = nil
            do {
                return try await spare.value
            } catch {
                Self.log.info("the recognizer made ahead failed; making another", error.logContext())
            }
        }
        return try await environment.makeRecognizer()
    }

    /// Keeps `recognizer`, which never started, for the next press, unless one is already
    /// being made.
    private func keepForNextPress(_ recognizer: any Recognizer) {
        guard isPushToTalk, state != .off, spareRecognizer == nil else {
            Task { await recognizer.cancel() }
            return
        }
        spareRecognizer = Task { recognizer }
    }

    /// Starts the hold pressed as `id`: sets the session up to record, and schedules the start
    /// cue at once, to sound `pressCueDelay` after the touch (`startCueLeadIn`). The cue
    /// waits for nothing but the session change, which can stop the output engine under a
    /// sound: with the cue scheduled after it, a change never cuts the cue off. Then, while
    /// the cue is on its way and plays, it takes a recognizer (one is made ahead, so normally
    /// at once) and starts the microphone behind the closed gate. The recording begins once
    /// the cue has played and the microphone runs, whichever is later; without a cue it begins
    /// at the touch, or once the microphone runs. The recognizer starts meanwhile and reads
    /// what the microphone has queued for it, so a hold released before the recognizer has
    /// started is still heard. Gives up quietly if the hold ends first. If it can't start,
    /// push-to-talk stops and `onPushToTalkStartFailed` says why.
    private func startHold(_ id: Int) async {
        guard holdID == id, isTalking, let press else { return }
        do {
            let startsBefore = pushToTalkAudio?.engineStarts ?? 0
            try enterPushToTalkSession(.holding)
            let sessionReady = TimelineClock.now()
            // A cue from before the press would sound in the recording.
            cutOffPushToTalkCues()
            microphoneGate.endHold()
            holdOpened = nil
            // On an engine the session change has just restarted, the cue waits for its output.
            let restarted = (pushToTalkAudio?.engineStarts ?? 0) != startsBefore
            let leadIn = Self.startCueLeadIn(
                pressedAt: press.pressed ?? press.received,
                now: sessionReady,
                engineRestarted: restarted
            )
            holdStartCue = playOnPushToTalkOutput(.listeningStarted, leadIn: leadIn)
            if holdStartCue == nil {
                openHold(at: Self.holdStart(pressedAt: press.pressed, now: TimelineClock.now()))
            }
            let recognizer = try await takeRecognizer()
            guard holdID == id else {
                keepForNextPress(recognizer)
                return
            }
            let recognizerReady = TimelineClock.now()
            #if os(macOS)
            // What the hold records through until it ends, read as its microphone starts: the
            // devices may have changed while the press waited for its recognizer.
            deviceBaseline = environment.audioDevices()
            #endif
            let capture = try startedHoldCapture(for: recognizer, session: id)
            capture.recognizer = recognizer
            hold = capture
            Self.log.notice("push-to-talk microphone started", capture.formatContext.merging([
                "devices": environment.audioDevices().logDescription,
                "sessionMs": "\(TimelineClock.milliseconds(from: press.received, to: sessionReady))",
                "startCueLeadInMs": "\(Int((leadIn * 1000).rounded()))",
                "recognizerMs": "\(TimelineClock.milliseconds(from: press.received, to: recognizerReady))",
                "microphoneMs": "\(TimelineClock.milliseconds(from: press.received, to: capture.startedAt ?? recognizerReady))",
            ]) { $1 })
            capture.timeline.started(
                echoCancellation: false,
                fastResults: recognizer.reportsFastResults,
                tapFramesRequested: Pipeline.tapBufferSize,
                analyzerRate: recognizer.audioFormat.sampleRate
            )
            // The engine started before anything watched it for the loop.
            if !capture.engine.isRunning {
                holdMicrophoneStopped(capture, source: "startCheck")
                // A microphone that won't start again has cancelled the hold.
                guard hold === capture else { return }
            }
            // Watched from when the microphone runs, whatever the recognizer is doing: on the
            // Mac this is what notices the devices changing under the hold.
            capture.tasks = [Task { [weak self, weak capture] in
                while true {
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        // The hold's microphone was stopped.
                        return
                    }
                    guard let self, let capture else { return }
                    self.poll(capture)
                }
            }]
            // The start cue may have played while the microphone started, or there was none:
            // the gate is open, and the recording begins now that the microphone runs.
            holdRecordingBegan()
            // Microphone buffers queue in `capture.inputs` until the recognizer reads them. In
            // a task of its own, which a release meanwhile waits for too (`finishRecording`).
            let called = TimelineClock.now()
            let starting = Task { try await recognizer.start(inputs: capture.inputs) }
            capture.recognizerStart = starting
            do {
                try await starting.value
            } catch {
                // The hold is this start's to answer for while it is the one being recorded,
                // or the one released and waiting for its results: a release has moved
                // `holdID` on, but what was said is still lost. Not once a newer press or a
                // teardown has dropped it.
                guard hold === capture || release?.capture === capture else { return }
                holdStartFailed(error)
                return
            }
            guard hold === capture || release?.capture === capture else {
                // The hold was dropped meanwhile, and its microphone stopped.
                await recognizer.cancel()
                return
            }
            capture.timeline.recognizerStarted(called: called, returned: TimelineClock.now())
            capture.listener = Task { [weak self] in
                await self?.listen(to: recognizer, in: capture)
            }
        } catch {
            // Before the microphone ran. A press overtaken meanwhile gives up quietly.
            guard holdID == id else { return }
            holdStartFailed(error)
        }
    }

    /// A press couldn't start, or the recognizer of a hold couldn't, also one already released,
    /// whose words are then lost. As when hands-free listening can't start: voice mode is off,
    /// and the app says why.
    private func holdStartFailed(_ error: any Error) {
        Self.log.error("starting push-to-talk failed", error.logContext())
        tearDown(.stop)
        onPushToTalkStartFailed?(error)
    }

    /// A hold's microphone for `recognizer`, running behind the gate. Throws if it can't be
    /// made or started; the recognizer, which never started, is then given up.
    private func startedHoldCapture(for recognizer: any Recognizer, session: Int) throws -> HoldCapture {
        do {
            let capture = try HoldCapture(
                analyzerFormat: recognizer.audioFormat,
                session: session,
                microphoneGate: microphoneGate,
                environment: environment
            )
            capture.onEngineStopped = { [weak self, weak capture] in
                guard let self, let capture else { return }
                self.holdMicrophoneStopped(capture, source: "configurationChange")
            }
            do {
                try capture.start()
            } catch {
                capture.stop()
                throw error
            }
            return capture
        } catch {
            Task { await recognizer.cancel() }
            throw error
        }
    }

    /// The hold's recording begins at `hostTime`: the gate lets the microphone through from
    /// then on. The microphone may still be starting, and then the recording begins once it
    /// runs (`holdRecordingBegan()`). Only once per hold.
    private func openHold(at hostTime: UInt64) {
        guard isTalking, holdOpened == nil else { return }
        holdStartCue = nil
        holdOpened = hostTime
        microphoneGate.open(at: hostTime)
        holdRecordingBegan()
    }

    /// The hold is being recorded, once the gate has opened and the microphone runs, whichever
    /// came second: each calls this, and it does nothing until both have.
    private func holdRecordingBegan() {
        guard let hold, let holdOpened, let press, isTalking, !isRecordingHold else { return }
        isRecordingHold = true
        hold.timeline.talkStarted(
            pressedAt: press.pressed,
            receivedAt: press.received,
            audioAtReceipt: .zero,
            holdStart: holdOpened
        )
        // The gate opens at the end of the start cue, or at the touch, which can come before
        // the microphone runs: the recording begins at whichever is later.
        let microphoneStarted = hold.startedAt ?? holdOpened
        let began = max(holdOpened, microphoneStarted)
        Self.log.notice("push-to-talk recording began", [
            "sincePressMs": TimelineClock.milliseconds(from: press.pressed ?? press.received, to: began),
            "sinceReceivedMs": TimelineClock.milliseconds(from: press.received, to: began),
            "microphoneLateMs": max(0, TimelineClock.milliseconds(from: holdOpened, to: microphoneStarted)),
        ])
        updateListeningState()
    }

    /// Every 100 ms while a hold's microphone runs: writes what its tap recorded for the
    /// timeline log, notes voice for the sent utterance's log, and on the Mac checks that the
    /// hold still records through the devices it started with.
    private func poll(_ capture: HoldCapture) {
        guard hold === capture else { return }
        capture.timeline.writeRecorded()
        for holdStart in microphoneGate.takeHoldStarts() {
            capture.timeline.holdAudioStarted(holdStart)
        }
        if capture.voiceActivity.takeHeardVoice() {
            pauseDetector.heardVoice(at: .now)
        }
        #if os(macOS)
        // The default input or output can change with no configuration change to say so.
        _ = stopIfDevicesChanged(source: "poll", logsUnchanged: false)
        #endif
    }

    /// The hold's microphone engine stopped itself because the audio hardware changed, as a new
    /// engine can right after it starts. Starts it again, keeping the recognizer and what it
    /// has heard. If it won't start, or keeps stopping, a hold still held is cancelled, and one
    /// already released is sent with what it has. `source` says what noticed, for the logs.
    private func holdMicrophoneStopped(_ capture: HoldCapture, source: String) {
        guard hold === capture, !capture.isStopped else { return }
        #if os(macOS)
        // On the Mac a change of the default input or output shows here too.
        if stopIfDevicesChanged(source: "configurationChange") {
            return
        }
        #endif
        do {
            guard capture.restarts < Self.maxHoldMicrophoneRestarts else {
                throw HoldMicrophoneKeepsStopping()
            }
            try capture.restart()
            Self.log.notice("push-to-talk microphone restarted", capture.formatContext.merging(["source": source]) { $1 })
        } catch {
            Self.log.warning("restarting push-to-talk's microphone failed", error.logContext(capture.formatContext))
            cancelHold(reason: "microphoneStopped", playingStopCue: true)
        }
    }

    /// Lets a released hold's microphone run on until its tap has handed the analyzer the
    /// audio captured up to the release, which reaches it a buffer or so later, and then closes
    /// the recording. Gives up waiting after `holdDrainLimit`, or if the microphone stops.
    private func drain(_ capture: HoldCapture) {
        let deadline = ContinuousClock.now + Self.holdDrainLimit
        holdDrain = Task { [weak self] in
            while true {
                guard let self, !Task.isCancelled, self.hold === capture else { return }
                if capture.releasedAt == nil {
                    capture.releasedAt = self.microphoneGate.takeHeldThrough()
                }
                // The gate says where the hold ended as the tap reaches that buffer; the
                // analyzer has the buffer a moment later.
                if let releasedAt = capture.releasedAt, capture.deliveredAudio >= releasedAt {
                    break
                }
                if !capture.engine.isRunning || ContinuousClock.now >= deadline {
                    break
                }
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    return
                }
            }
            self?.closeHold(capture)
        }
    }

    /// A released hold's microphone has its last audio: stops it, lets the recognizer finish,
    /// and then, with the microphone off, plays the stop cue.
    private func closeHold(_ capture: HoldCapture) {
        guard hold === capture else { return }
        endRecording(of: capture)
        holdEnded(playingStopCue: true)
    }

    /// Stops a released hold's microphone and lets its recognizer finish with what it
    /// captured, followed by a short silence: the hold is then `release`, waiting for its last
    /// results. The caller ends the hold next (`holdEnded`), or starts another, and only that
    /// lets a reply play, after the stop cue.
    private func endRecording(of capture: HoldCapture) {
        guard hold === capture else { return }
        holdDrain?.cancel()
        holdDrain = nil
        hold = nil
        // To this hold's timeline, before the gate forgets them.
        for holdStart in microphoneGate.takeHoldStarts() {
            capture.timeline.holdAudioStarted(holdStart)
        }
        // Where the release fell, if the tap got that far, also before the gate forgets it.
        let releasedAt = capture.releasedAt ?? microphoneGate.takeHeldThrough()
        capture.stop(trailingSilence: Self.trailingSilence)
        // What its tap recorded since the last poll, now that the tap is gone.
        capture.timeline.writeRecorded()
        microphoneGate.endHold()
        guard let recognizer = capture.recognizer else { return }
        finishRecording(capture, recognizer: recognizer, releasedAt: releasedAt)
        // What the recognizer said since the release, now that the transcript leaves out the
        // words after it.
        let waiting = capture.resultsSinceRelease
        capture.resultsSinceRelease = []
        for piece in waiting {
            apply(piece)
        }
        if capture.resultsEnded {
            // Its results are over already, so no last result is coming. Sent as it is,
            // without starting a reply here, ahead of the stop cue.
            yieldHeldUtterance(trigger: "resultsEnded")
            updateListeningState()
        }
    }

    /// Stops a hold's microphone and recognizer, keeping nothing of what they heard.
    private func discardHoldRecording() {
        holdDrain?.cancel()
        holdDrain = nil
        if let capture = hold {
            hold = nil
            for holdStart in microphoneGate.takeHoldStarts() {
                capture.timeline.holdAudioStarted(holdStart)
            }
            capture.stop()
            capture.timeline.writeRecorded()
            capture.listener?.cancel()
            if let recognizer = capture.recognizer {
                Task { await recognizer.cancel() }
            }
        }
        microphoneGate.endHold()
        isRecordingHold = false
    }

    /// Ends the hold without sending it, leaving push-to-talk ready for the next press: for a
    /// change of audio devices, an interruption, or a microphone or recognizer that failed.
    /// What was recorded is dropped. Replies that queued during the hold are kept. A hold
    /// already released isn't cancelled: its recording is closed, and sent as usual. Does
    /// nothing between holds.
    private func cancelHold(reason: String, playingStopCue: Bool) {
        guard isHoldUnderWay else { return }
        guard isTalking else {
            if let hold {
                endRecording(of: hold)
                holdEnded(playingStopCue: playingStopCue)
            }
            return
        }
        Self.log.notice("push-to-talk hold cancelled", ["reason": reason])
        holdID += 1
        isTalking = false
        press = nil
        if holdStartCue != nil {
            holdStartCue = nil
            cutOffPushToTalkCues()
        }
        discardHoldRecording()
        transcript = Transcript()
        sentTranscript = nil
        pauseDetector.reset()
        holdEnded(playingStopCue: playingStopCue)
    }

    /// A hold is over, however it ended, and its microphone is off: plays the stop cue, makes
    /// the recognizer for the next press, and lets replies, the working cue and the session
    /// carry on.
    private func holdEnded(playingStopCue: Bool) {
        holdStartCue = nil
        holdOpened = nil
        isRecordingHold = false
        #if os(macOS)
        deviceBaseline = nil
        #endif
        prepareRecognizer()
        if playingStopCue {
            _ = playOnPushToTalkOutput(.listeningStopped)
        }
        updateListeningState()
        speakNextIfIdle()
        updateWorkingCue()
        settlePushToTalkSession()
    }

    /// Keep words from the hold only: up to `releasedAt`, where it was released on the
    /// analyzer's timeline, which leaves out the rest of the buffer the release fell in, muted,
    /// and the silence appended as the recording closed. Without it (the microphone never
    /// reached the release), up to the end of what the microphone fed. Read through the last
    /// result, with a timeout if the recognizer stalls.
    private func finishRecording(_ capture: HoldCapture, recognizer: any Recognizer, releasedAt: CMTime?) {
        let fed = capture.fedAudio.time
        transcript.close(at: releasedAt.map { min($0, fed) } ?? fed)
        let finalizing = Task { [weak self] in
            // A hold released while its recognizer was still starting: it finishes once it has
            // started, with the audio that queued for it meanwhile. If it can't start,
            // `startHold` says so, once, for the hold and its release alike.
            if let starting = capture.recognizerStart {
                do {
                    try await starting.value
                } catch {
                    return
                }
            }
            do {
                try Task.checkCancellation()
                try await recognizer.finish()
            } catch {
                guard !Task.isCancelled else { return }
                Self.log.warning("finishing push-to-talk failed", error.logContext())
                self?.sendHeldUtterance(trigger: "failed")
            }
        }
        let timeout = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.releaseTimeout)
            } catch {
                return
            }
            self?.sendHeldUtterance(trigger: "timeout")
        }
        release = Release(started: .now, capture: capture, finalizing: finalizing, timeout: timeout)
    }

    private func sendHeldUtterance(trigger: String) {
        yieldHeldUtterance(trigger: trigger)
        updateListeningState()
        speakNextIfIdle()
    }

    /// A new press or closing the sheet sends what has been heard so far. Results from
    /// this recording can never reach the next hold's fresh timeline.
    private func yieldHeldUtterance(trigger: String) {
        guard let release else { return }
        release.timeout.cancel()
        release.finalizing.cancel()
        release.capture.listener?.cancel()
        if let recognizer = release.capture.recognizer {
            Task { await recognizer.cancel() }
        }
        yieldUtterance(release: (release.started, trigger))
        self.release = nil
        transcript = Transcript()
        pauseDetector.reset()
    }

    private enum Teardown {
        /// Voice mode ends: the queue is cleared, the iOS session deactivated, no resume is
        /// pending after an interruption, and `state` is `.off`. If the engine is running, it
        /// plays the stop cue first, and the session is deactivated after that. Push-to-talk
        /// ends without a cue: a hold still held is dropped, one already released is sent with
        /// what was heard, and its engine stops.
        case stop
        /// The engine is about to be rebuilt: the queue is kept, with the message that was cut
        /// off back at the front, and `state` stays `.listening(partial: "")`. The iOS session
        /// stays active, because a backgrounded app may not be allowed to activate a recording
        /// session again.
        case rebuild
    }

    /// `playingStopCue` false leaves the stop cue out of a stop, for a caller that plays it
    /// another way.
    private func tearDown(_ kind: Teardown, playingStopCue: Bool = true) {
        runID += 1
        startingPipeline?.tearDown()
        startingPipeline = nil
        if kind == .rebuild, let currentSpeech {
            speechQueue.insert(currentSpeech.text, at: 0)
        }
        silence(consumingEcho: true, reason: "teardown")
        // Its engine goes, and with it whatever the shift was still holding.
        shiftedReplyWasCutOff = false
        if kind == .stop {
            speechQueue.removeAll()
            // A push-to-talk hold released a moment ago closes its recording, to be sent with
            // what was heard. One still held, or still starting, is dropped.
            if holdDrain != nil, let hold {
                endRecording(of: hold)
            }
            holdID += 1
            discardHoldRecording()
            holdStartCue = nil
            holdOpened = nil
            yieldHeldUtterance(trigger: "teardown")
            isTalking = false
            press = nil
        }
        transcript = Transcript()
        sentTranscript = nil
        pauseDetector.reset()
        // A cue cut off here isn't played again; the next start plays its own.
        unfinishedCues = []
        // For the echo log, which writes what it still holds for it after the teardown.
        let endedPipeline = pipeline
        if let pipeline {
            self.pipeline = nil
            // No stop cue for a rebuild, for an engine that has stopped (an interruption, or one
            // that keeps stopping), with push-to-talk, or for a change
            // of devices, which plays it on an engine of its own.
            if kind == .stop && playingStopCue && playsSoundCues && pipeline.engine.isRunning && !isPushToTalk {
                close(pipeline)
            } else {
                pipeline.tearDown()
            }
            // What its tap recorded since the last 100 ms poll, now that the tap is gone (both
            // paths remove it).
            pipeline.timeline.writeRecorded()
            pipeline.listener?.cancel()
            if let recognizer = pipeline.recognizer {
                Task { await recognizer.cancel() }
            }
        }
        if kind != .rebuild {
            repliesInterrupted = false
            // Push-to-talk's audio gives its session up itself. Otherwise this also covers a
            // failed restart, whose session was kept active across the rebuild. A pipeline
            // playing the stop cue deactivates it when it's done.
            if !closePushToTalk(), closingPipeline == nil {
                Self.deactivateAudioSession()
            }
            resumeAfterInterruption = false
            recentEngineStops = []
            stopObservingInputMute()
            #if os(iOS)
            stopObservingAudioSessionForLogs()
            #endif
            stopObservingRouteChanges()
            if state != .off {
                Self.log.notice("voice mode stopped")
            }
            // Here, as this session ends, not in the task below, which may run after a new start.
            echo.voiceModeStopped()
        }
        state = kind == .stop ? .off : .listening(partial: transcript.text)
        if let endedPipeline {
            // Once the caller is done too, so writing never delays what follows a teardown,
            // such as the stop cue after the devices changed. The log keeps what it needs.
            Task { [echo] in echo.pipelineEnded(endedPipeline) }
        }
    }

    /// Stops listening on `pipeline` at once, but keeps its engine running to play the stop cue,
    /// then tears it down and deactivates the iOS session. A start that builds a new engine
    /// meanwhile ends it sooner, with `endClosingPipeline()`.
    private func close(_ pipeline: Pipeline) {
        pipeline.stopListening()
        // The stop cue replaces any cue still playing.
        pipeline.cuePlayer.stop()
        pipeline.play(.listeningStopped) {}
        echo.cueScheduled(.listeningStopped, id: nil, leadIn: 0, queuedBehind: 0, replyPlaying: false, on: pipeline)
        closingPipeline = pipeline
        // A timer rather than the cue's completion, which can come early or not at all if the
        // engine stops by itself. It holds the loop until then, so the engine is always stopped.
        let wait = SoundCue.listeningStopped.duration + Self.stopCueMargin
        pipeline.tasks = [Task { [self] in
            do {
                try await Task.sleep(for: wait)
            } catch {
                // A new start ended the pipeline first, and owns the session now.
                return
            }
            guard closingPipeline === pipeline else { return }
            closingPipeline = nil
            pipeline.tearDown()
            Self.deactivateAudioSession()
        }]
    }

    /// Ends the pipeline playing the stop cue now, cutting the cue short. For a start about to
    /// build a new engine, which activates the iOS session itself, so it isn't deactivated.
    private func endClosingPipeline() {
        guard let closingPipeline else { return }
        self.closingPipeline = nil
        closingPipeline.tearDown()
    }

    /// How much longer than the stop cue its engine keeps running. On a device the sound
    /// reaches the speaker, or AirPods, a little after it is rendered.
    private static let stopCueMargin: Duration = .milliseconds(250)

    /// The engine stopped itself because the audio hardware changed. Starts the same engine
    /// again, keeping the analyzer and the utterance in progress, and rebuilds everything if
    /// that fails. A reply being spoken starts over, and so does a cue that hadn't finished.
    ///
    /// If the engine keeps stopping, starting it again won't help, so the loop turns off instead
    /// of trying forever. `source` says what noticed the stop, for the logs.
    private func engineStopped(_ pipeline: Pipeline, source: String) {
        let now = ContinuousClock.now
        recentEngineStops = recentEngineStops.filter { $0.duration(to: now) < Self.engineStopWindow } + [now]
        guard recentEngineStops.count <= Self.maxEngineStopsPerWindow else {
            Self.log.error(
                "audio engine keeps stopping; giving up",
                pipeline.formatContext.merging(["stops": "\(recentEngineStops.count)", "source": source]) { $1 }
            )
            tearDown(.stop)
            return
        }
        Self.log.notice("audio engine stopped", pipeline.formatContext.merging(["source": source]) { $1 })
        if let currentSpeech {
            speechQueue.insert(currentSpeech.text, at: 0)
        }
        silence(consumingEcho: true, reason: "engineStopped")
        // On the iPhone every new engine stops once right after it starts, cutting off the
        // start cue.
        let interruptedCues = unfinishedCues.map(\.cue)
        unfinishedCues = []
        pipeline.cuePlayer.stop()
        // A player the engine stopped under still says it is playing, and never plays what is
        // scheduled on it next: the next reply would be silent, and never finish. `silence`
        // stops the speech player only for a reply in progress, and one that played to its end
        // leaves it playing.
        pipeline.speech.player.stop()
        // Working taps that were cut off play again as the others do, but only once nothing is
        // said: the reply cut off with them starts over first.
        if interruptedCues.contains(.agentWorking) {
            hasPlayedWorkingCue = false
        }
        do {
            try pipeline.restartEngine()
            echo.noteEngineStart()
            Self.log.notice("audio engine restarted", pipeline.formatContext)
            // The start cue waits for the restarted engine's output, as at a start.
            replay(interruptedCues)
            speakNextIfIdle()
            // Taps that waited for the engine, or for the reply it cut off. Not during a start,
            // which plays them itself, after its start cue.
            if !isStarting {
                updateWorkingCue()
            }
            // After the cues and the reply are under way again, so logging never delays them.
            // A start's own check writes its line once the start is done (`startCheck`).
            if !isStarting {
                echo.logEngineState(pipeline, reason: "restart")
            }
        } catch {
            Self.log.warning("restarting the audio engine failed; rebuilding", error.logContext(pipeline.formatContext))
            restart()
        }
    }

    private static let engineStopWindow: Duration = .seconds(10)
    private static let maxEngineStopsPerWindow = 3

    /// Rebuilds everything after the engine stopped and couldn't be started again, or to apply
    /// a changed `pausesOtherAudio`. If starting fails, `start()` turns the loop off.
    ///
    /// `resettingAudioSession` also deactivates the iOS session before the rebuild, so audio it
    /// interrupted can resume and the new start activates it with the new options. Only for a
    /// change made in the app's UI: a backgrounded app may not be allowed to activate a
    /// recording session again.
    private func restart(resettingAudioSession: Bool = false) {
        tearDown(.rebuild)
        if resettingAudioSession {
            // A new engine for a settings change, not one that stopped on its own.
            recentEngineStops = []
            Self.deactivateAudioSession()
        }
        startInTask { error in
            Self.log.error("voice loop rebuild failed", error.logContext())
        }
    }

    /// Calls `start()` from a new task, unless a teardown (such as `stop()`) comes before that
    /// task runs: starting then would undo the stop, leaving the loop running after the app
    /// turned voice mode off.
    private func startInTask(isForegroundRetry: Bool = false, onFailure: @escaping (any Error) -> Void) {
        let run = runID
        Task {
            guard run == runID else { return }
            do {
                try await start(isForegroundRetry: isForegroundRetry)
            } catch {
                onFailure(error)
            }
        }
    }

    // MARK: - Audio session

    /// Sets up and activates the iOS session for an engine with or without voice processing.
    /// Without `pausingOtherAudio` the session mixes with other apps' audio instead of
    /// interrupting it. macOS has no audio session; there only voice processing affects other audio.
    private static func activateAudioSession(voiceProcessing: Bool, pausingOtherAudio: Bool) throws {
        #if os(iOS)
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .defaultToSpeaker]
        if !pausingOtherAudio {
            options.insert(.mixWithOthers)
        }
        let session = AVAudioSession.sharedInstance()
        // Voice processing is meant for a chat mode, and iOS switches the session to voice chat
        // (call volume) once it runs anyway. Without voice processing, voice chat would only
        // lower the playback level.
        let mode: AVAudioSession.Mode = voiceProcessing ? .voiceChat : .default
        try session.setCategory(.playAndRecord, mode: mode, options: options)
        try session.setActive(true)
        #endif
    }

    /// Also used by the preview player once a preview ends.
    static func deactivateAudioSession() {
        #if os(iOS)
        // Lets other apps' audio resume. It fails only if the session is already inactive
        // (after an interruption) or still busy, and there is nothing more to do either way.
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            log.debug("audio session deactivation failed", error.logContext())
        }
        #endif
    }

    /// Follows changes to the system's voices, and on iOS the audio session's interruptions and
    /// the app coming to the foreground.
    private func observeSystem() {
        let voiceChanges = NotificationCenter.default.notifications(named: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
        Task { [weak self] in
            for await _ in voiceChanges {
                guard let self else { return }
                self.withMutation(keyPath: \.voices) {
                    self.systemVoiceCache = nil
                }
            }
        }
        #if os(iOS)
        let interruptions = NotificationCenter.default.notifications(named: AVAudioSession.interruptionNotification)
            .map { InterruptionEvent($0) }
        Task { [weak self] in
            for await event in interruptions {
                guard let self else { return }
                self.handleInterruption(event)
            }
        }
        let activations = NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification)
        Task { [weak self] in
            for await _ in activations {
                guard let self else { return }
                self.resumeIfInterruptionNeverEnded()
            }
        }
        #endif
    }

    #if os(iOS)
    /// Starts logging, while voice mode runs, the audio session's hint that secondary audio
    /// should be silenced, and the media services being lost and reset, unless already started.
    /// Logging only: voice mode doesn't act on them.
    private func observeAudioSessionForLogs() {
        guard audioSessionLogObservers.isEmpty else { return }
        let hints = NotificationCenter.default.notifications(named: AVAudioSession.silenceSecondaryAudioHintNotification)
            .map { notification -> String in
                guard let raw = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
                      let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return "unknown" }
                switch type {
                case .begin: return "begin"
                case .end: return "end"
                @unknown default: return "\(raw)"
                }
            }
        let losses = NotificationCenter.default.notifications(named: AVAudioSession.mediaServicesWereLostNotification)
        let resets = NotificationCenter.default.notifications(named: AVAudioSession.mediaServicesWereResetNotification)
        audioSessionLogObservers = [
            Task { [weak self] in
                for await hint in hints {
                    guard let self, !Task.isCancelled else { return }
                    Self.log.notice("audio session silence secondary audio hint", MediaDiagnostics.sessionContext().merging([
                        "hint": hint,
                        "voiceMode": self.voiceModeLogState,
                        "appState": MediaDiagnostics.appState,
                    ]) { $1 })
                }
            },
            Task { [weak self] in
                for await _ in losses {
                    guard let self, !Task.isCancelled else { return }
                    // Without the session's details: its services are gone until the reset.
                    Self.log.notice("media services were lost", [
                        "voiceMode": self.voiceModeLogState,
                        "appState": MediaDiagnostics.appState,
                    ])
                }
            },
            Task { [weak self] in
                for await _ in resets {
                    guard let self, !Task.isCancelled else { return }
                    Self.log.notice("media services were reset", MediaDiagnostics.sessionContext().merging([
                        "voiceMode": self.voiceModeLogState,
                        "appState": MediaDiagnostics.appState,
                    ]) { $1 })
                    self.mediaServicesWereReset()
                }
            },
        ]
    }

    /// Stops the logging that `observeAudioSessionForLogs()` started, when voice mode stops.
    private func stopObservingAudioSessionForLogs() {
        for observer in audioSessionLogObservers {
            observer.cancel()
        }
        audioSessionLogObservers = []
    }

    /// Another app (a call, FaceTime, Music) can keep the session, and then iOS never sends
    /// the interruption's end. Coming back to the foreground retries instead. The retry may
    /// run while the interruption is still active (Adam returns mid-call, or the call UI
    /// closes just before the end arrives). If it fails, the loop shows `.off` but still
    /// resumes on a later `.ended(shouldResume: true)`.
    private func resumeIfInterruptionNeverEnded() {
        if isPushToTalk {
            // Push-to-talk's output comes back here too: after an interruption that never
            // reported its end, and when a call kept it from starting as the sheet opened.
            guard state != .off else { return }
            repliesInterrupted = false
            restorePushToTalkOutput(reason: "foreground")
            speakNextIfIdle()
            updateWorkingCue()
            return
        }
        guard resumeAfterInterruption else { return }
        resumeAfterInterruption = false
        startInTask(isForegroundRetry: true) { error in
            Self.log.warning("voice loop resume on foreground failed", error.logContext())
        }
    }

    // Package tests can interrupt a single loop without posting to every loop in the process.
    package func handleInterruption(_ event: InterruptionEvent?) {
        let (message, shouldResume): (String, String) = switch event {
        case .began: ("audio session interruption began", "n/a")
        case .ended(let shouldResume): ("audio session interruption ended", "\(shouldResume)")
        case nil: ("audio session interruption unreadable", "n/a")
        }
        Self.log.notice("\(message)", MediaDiagnostics.sessionContext().merging([
            "shouldResume": shouldResume,
            "voiceMode": voiceModeLogState,
            "resumePending": resumeAfterInterruption,
            "appState": MediaDiagnostics.appState,
        ]) { $1 })
        if isPushToTalk {
            // A call, Siri or an alarm took the session from push-to-talk, or gave it back. iOS
            // has stopped the engines and deactivated the session by the time one begins.
            switch event {
            case .began:
                guard state != .off else { return }
                repliesInterrupted = true
                cancelPlaybackRetry()
                // The reply cut off starts over once the session is back.
                if let currentSpeech {
                    speechQueue.insert(currentSpeech.text, at: 0)
                }
                // First, so nothing below takes the session for one it can still change.
                pushToTalkAudio?.interrupted()
                silence(consumingEcho: false, reason: "interrupted")
                forgetUnfinishedPushToTalkCues()
                // A hold never starts recording again by itself: the next press does.
                cancelHold(reason: "interruption", playingStopCue: false)
            case .ended(let shouldResume):
                // A foreground attempt may have exhausted its retries before Siri let go.
                if shouldResume {
                    repliesInterrupted = false
                    cancelPlaybackRetry()
                    restorePushToTalkOutput(reason: "interruptionEnded")
                    speakNextIfIdle()
                    updateWorkingCue()
                } else if repliesInterrupted {
                    // iOS says not to resume playing. The output still comes back, so the next
                    // press and reply find it ready.
                    repliesInterrupted = false
                    speechQueue.removeAll()
                    restorePushToTalkOutput(reason: "interruptionEnded")
                }
            case nil:
                break
            }
            return
        }
        switch event {
        case .began:
            // iOS has already stopped the engine and deactivated the session. Restart from
            // scratch when it's over. A start in progress (say, a restart) is abandoned.
            guard pipeline != nil || isStarting else { return }
            let interruptedShortcutStart = pipeline == nil && shortcutCanCapture != nil
            tearDown(.rebuild)
            if interruptedShortcutStart {
                shortcutInterruption = .began
                return
            }
            resumeAfterInterruption = true
        case .ended(let shouldResume):
            if case .began = shortcutInterruption {
                shortcutInterruption = .ended(shouldResume: shouldResume)
                return
            }
            guard resumeAfterInterruption else { return }
            resumeAfterInterruption = false
            guard shouldResume else {
                // iOS doesn't allow resuming, so voice mode is over.
                tearDown(.stop)
                return
            }
            // If starting fails, `start()` turns the loop off.
            startInTask { error in
                Self.log.error("voice loop resume after interruption failed", error.logContext())
            }
        case nil:
            break
        }
    }
    #endif

    // MARK: - AirPods mute

    /// For the mute logs.
    private nonisolated static var platform: String {
        #if os(macOS)
        "macOS"
        #else
        "iOS"
        #endif
    }

    /// What voice mode is doing, for the logs: `off`, `starting`, `listening`, `speaking`, or
    /// `suspended` while an interruption or a rebuild has taken its engine. In push-to-talk,
    /// `holding` while the button is held and `ready` between holds.
    private var voiceModeLogState: String {
        if isStarting { return "starting" }
        switch state {
        case .off: return "off"
        case .listening:
            if isPushToTalk { return isTalking ? "holding" : "ready" }
            return pipeline == nil ? "suspended" : "listening"
        case .speaking: return "speaking"
        }
    }

    /// Starts following the AirPods mute (see `isInputMuted`), unless it is already followed.
    private func observeInputMute() {
        guard inputMuteObserver == nil else { return }
        let clock = MediaLogClock()
        mediaLogClock = clock
        let changes = NotificationCenter.default.notifications(named: AVAudioApplication.inputMuteStateChangeNotification)
            .map { $0.userInfo?[AVAudioApplication.muteStateKey] as? Bool }
        inputMuteObserver = Task { [weak self] in
            for await isMuted in changes {
                guard let self, !Task.isCancelled else { return }
                guard let isMuted else {
                    Self.log.notice("input mute notification without a mute state", [
                        "sinceVoiceModeStartMs": clock.milliseconds(at: MediaDiagnostics.uptime()),
                        "platform": Self.platform,
                    ])
                    continue
                }
                self.inputMuteChanged(isMuted, source: "notification")
            }
        }
        Self.log.notice("input mute observer installed", ["platform": Self.platform])
        #if os(macOS)
        // On macOS the app does the muting itself. The handler can run on any thread.
        let gate = microphoneGate
        do {
            try AVAudioApplication.shared.setInputMuteStateChangeHandler { @Sendable isMuted in
                VoiceLoop.log.notice("input mute handler called", [
                    "muted": isMuted,
                    "sinceVoiceModeStartMs": clock.milliseconds(at: MediaDiagnostics.uptime()),
                    "platform": VoiceLoop.platform,
                ])
                gate.setMuted(isMuted)
                return true
            }
            Self.log.notice("input mute handler installed", ["platform": Self.platform])
        } catch {
            Self.log.error("input mute handler failed to install", error.logContext())
        }
        #endif
        installRemoteCommands()
    }

    /// Stops following the AirPods mute, and unmutes the microphone, when voice mode stops.
    private func stopObservingInputMute() {
        guard let inputMuteObserver else { return }
        inputMuteObserver.cancel()
        self.inputMuteObserver = nil
        // Before the handler goes, so on macOS it unmutes the gate too.
        if AVAudioApplication.shared.isInputMuted {
            do {
                try AVAudioApplication.shared.setInputMuted(false)
                Self.log.notice("input unmuted as voice mode stops", ["platform": Self.platform])
            } catch {
                Self.log.warning("unmuting the input failed", error.logContext())
            }
        }
        #if os(macOS)
        do {
            try AVAudioApplication.shared.setInputMuteStateChangeHandler(nil)
            Self.log.notice("input mute handler removed", ["platform": Self.platform])
        } catch {
            Self.log.error("input mute handler failed to remove", error.logContext())
        }
        #endif
        microphoneGate.setMuted(false)
        isInputMuted = false
        if let nowPlaying {
            nowPlaying.remove()
            self.nowPlaying = nil
            Self.log.notice("remote commands removed", ["platform": Self.platform])
        }
        mediaLogClock = nil
        Self.log.notice("input mute observer removed", ["platform": Self.platform])
    }

    /// The AirPods mute changed: shows it, and plays the stop cue on mute, cutting off a start cue
    /// that hasn't finished, and the start cue on unmute. On macOS the handler has muted or
    /// unmuted `microphoneGate` already. `source` says
    /// what told the loop, `notification`, `remoteCommand` or `button`, for the logs.
    private func inputMuteChanged(_ isMuted: Bool, source: String) {
        var fields: [String: CustomStringConvertible] = [
            "muted": isMuted,
            "mutedBefore": isInputMuted,
            "source": source,
            "voiceMode": voiceModeLogState,
            "platform": Self.platform,
        ]
        fields["sinceVoiceModeStartMs"] = mediaLogClock?.milliseconds(at: MediaDiagnostics.uptime())
        Self.log.notice("input mute changed", fields)
        guard isMuted != isInputMuted else { return }
        isInputMuted = isMuted
        nowPlaying?.setMuted(isMuted)
        // A start cue that hasn't finished, as one still waiting on a new engine, would say Adam
        // can talk after the mute, and hold up the stop cue.
        let othersCutOff = isMuted ? pipeline.flatMap { cutOffCues(on: $0.cuePlayer) { $0 == .listeningStarted } } : nil
        play(isMuted ? .listeningStopped : .listeningStarted)
        if let othersCutOff {
            // The cues cut off with it, such as a reaction, and any working taps, follow the stop
            // cue.
            replay(othersCutOff)
            updateWorkingCue()
        }
    }

    /// Takes a press of the AirPods stem as a media remote command too, while voice mode runs.
    /// The system makes the press the input mute gesture above only during a call (a CallKit
    /// call on iOS); otherwise a press may come to the Now Playing app as play, pause or
    /// play/pause. Each of them toggles the mute (`toggleInputMute(source:)`). Voice mode shows as
    /// playing, and as paused while muted, so the press after a mute may come as play.
    ///
    /// What can keep the commands from coming (from Apple's guidance; only a device can tell):
    /// - iOS sends them only to the Now Playing app, and a session that mixes with other audio
    ///   can't be it. `activateAudioSession` sets `.mixWithOthers` while `pausesOtherAudio` is
    ///   off ("Pause Other Audio" in the app's settings), so that must be on.
    /// - The Now Playing app is one that has started playing audio; voice mode's start cue does.
    /// - With the microphone in use the AirPods are on HFP, and their press may then go out as
    ///   a call control, which only a CallKit call receives, rather than as a media command.
    /// - On macOS the Now Playing app is chosen by `MPNowPlayingInfoCenter.playbackState`.
    private func installRemoteCommands() {
        guard let nowPlaying = environment.makeNowPlaying?() else { return }
        let registrations = nowPlaying.install(isMuted: isInputMuted) { [weak self] event in
            self?.remoteCommandReceived(event)
        }
        self.nowPlaying = nowPlaying
        Self.log.notice("remote commands installed", Self.registrationContext(registrations).merging([
            "platform": Self.platform,
            "pausesOtherAudio": pausesOtherAudio,
            "appState": MediaDiagnostics.appState,
        ]) { $1 })
    }

    /// Which commands are taken and which only logged, and which of each are enabled, as
    /// `handled=togglePlayPause,play,pause`. `none` for an empty list.
    package static func registrationContext(_ registrations: [RemoteCommandRegistration]) -> [String: CustomStringConvertible] {
        func names(_ isHandled: Bool, enabledOnly: Bool) -> String {
            let names = registrations
                .filter { $0.isHandled == isHandled && (!enabledOnly || $0.isEnabled) }
                .map(\.name)
            return names.isEmpty ? "none" : names.joined(separator: ",")
        }
        return [
            "handled": names(true, enabledOnly: false),
            "handledEnabled": names(true, enabledOnly: true),
            "logOnly": names(false, enabledOnly: false),
            "logOnlyEnabled": names(false, enabledOnly: true),
        ]
    }

    /// A media remote command came, as a press of the AirPods stem may: toggles the mute for
    /// play, pause and play/pause, and only logs any other command.
    private func remoteCommandReceived(_ event: RemoteCommandEvent) {
        let handled = MediaDiagnostics.uptime()
        let mutedBefore = isInputMuted
        // Since voice mode started, how long the hop to the main actor took, and how long after
        // the event's own timestamp MediaPlayer called the handler, if that timestamp is on the
        // uptime clock. Never the uptimes themselves.
        var fields = MediaDiagnostics.remoteCommandTimes(event, handled: handled, clock: mediaLogClock).merging([
            "command": event.name,
            "voiceMode": voiceModeLogState,
            "appState": MediaDiagnostics.appState,
            "mutedBefore": mutedBefore,
            "platform": Self.platform,
        ]) { $1 }
        guard event.command != nil else {
            fields["mutedAfter"] = isInputMuted
            Self.log.notice("remote command received (not handled)", fields)
            return
        }
        Self.log.notice("remote command received", fields)
        // Voice mode may have stopped since the press.
        guard nowPlaying != nil else {
            fields["mutedAfter"] = isInputMuted
            Self.log.notice("remote command ignored; voice mode is off", fields)
            return
        }
        let applied = toggleInputMute(source: "remoteCommand")
        fields["mutedAfter"] = isInputMuted
        if let applied {
            // From receipt, and from the press (by its timestamp) if it can be measured, to
            // `setInputMuted` returning and to `inputMuteChanged` having run.
            fields.merge(MediaDiagnostics.remoteCommandTimes(event, handled: handled, applied: applied, clock: mediaLogClock)) { $1 }
        }
        Self.log.notice("remote command handled", fields)
    }

    /// Mutes the microphone, or unmutes it if muted, as the AirPods mute gesture would: through
    /// `AVAudioApplication`, which mutes the input on iOS and calls the mute handler, which mutes
    /// `microphoneGate`, on macOS. Shows the change and plays its cue at once, since the mute
    /// notification may come late or not at all (iOS sends it only while the session records);
    /// when it comes, it finds nothing changed, so the cue plays once. `source` is for the logs.
    ///
    /// Returns the uptimes at which `setInputMuted` returned and `inputMuteChanged` had run, for
    /// the logs, or nil if muting failed.
    @discardableResult
    private func toggleInputMute(source: String) -> (setMutedReturned: TimeInterval, muteChanged: TimeInterval)? {
        let muted = !isInputMuted
        do {
            try environment.setInputMuted(muted)
        } catch {
            Self.log.warning("toggling the input mute failed", error.logContext([
                "muted": "\(muted)",
                "source": source,
                "platform": Self.platform,
            ]))
            return nil
        }
        let setMutedReturned = MediaDiagnostics.uptime()
        inputMuteChanged(muted, source: source)
        return (setMutedReturned, MediaDiagnostics.uptime())
    }

    // MARK: - Audio devices

    /// Starts following the audio session's route changes for `routeChanged(_:)`.
    private func observeRouteChanges() {
        let changes = environment.audioRouteChanges()
        routeChangeObserver = Task { [weak self] in
            for await change in changes {
                guard let self, !Task.isCancelled else { return }
                self.routeChanged(change)
            }
        }
    }

    /// Stops following the route changes, and on the Mac forgets the devices voice mode started
    /// with, when it stops.
    private func stopObservingRouteChanges() {
        routeChangeObserver?.cancel()
        routeChangeObserver = nil
        #if os(macOS)
        deviceBaseline = nil
        #endif
    }

    private var deviceChangeAction: String {
        isPushToTalk ? "cancelHold" : "stopVoiceMode"
    }

    /// An iOS route change: recording ends if a device came or went and the route's devices
    /// differ on the two sides of the change. Any other reason, such as the app's own category
    /// change or speaker override, or the route settling after the start, is ignored. Each
    /// change carries its own routes, read as it was posted, so one handled late can't hide
    /// another.
    private func routeChanged(_ change: AudioRouteChange) {
        // Between push-to-talk holds nothing records, and the engine that plays follows the
        // route by itself.
        let stops = change.isDeviceChange && change.previous != change.current && (!isPushToTalk || isTalking)
        var fields: [String: CustomStringConvertible] = [
            "reason": change.reason,
            "before": change.previous.logDescription,
            "after": change.current.logDescription,
            "action": stops ? deviceChangeAction : change.isDeviceChange ? "keepListening" : "ignore",
        ]
        #if os(iOS)
        // The session as it is now, which may be a little later than `after`.
        fields.merge(MediaDiagnostics.sessionContext()) { $1 }
        fields["appState"] = MediaDiagnostics.appState
        #endif
        Self.log.notice("audio route changed", fields)
        if stops {
            stopForDeviceChange()
        }
        // Last: a new configuration for the echo log, with the new route's latency.
        echo.routeChanged(pipeline, endedVoiceMode: stops)
    }

    #if os(macOS)
    /// Ends recording if the default input or output is no longer the one in `deviceBaseline`,
    /// and returns whether it did. `source` says what asked, for the logs. A check that finds
    /// nothing changed is logged only with `logsUnchanged`.
    private func stopIfDevicesChanged(source: String, logsUnchanged: Bool = true) -> Bool {
        guard let baseline = deviceBaseline else { return false }
        let current = environment.audioDevices()
        let changed = current != baseline
        if changed || logsUnchanged {
            Self.log.notice("audio devices checked", [
                "source": source,
                "before": baseline.logDescription,
                "after": current.logDescription,
                "action": changed ? deviceChangeAction : "keepListening",
            ])
        }
        guard changed else { return false }
        stopForDeviceChange()
        return true
    }
    #endif

    /// Stop recording before using a different device. Push-to-talk drops the hold and starts a
    /// new recording on the next press; replies wait for its stop cue. Hands-free mode ends.
    /// Both play the cue on the new output.
    private func stopForDeviceChange() {
        if isPushToTalk {
            cancelHold(reason: "deviceChange", playingStopCue: true)
            return
        }
        tearDown(.stop, playingStopCue: false)
        onStoppedForDeviceChange?()
        if playsSoundCues {
            logIfVoiceModeRuns(source: "previewEngineStopCue")
            do {
                try previewPlayer.play(.listeningStopped)
            } catch {
                Self.log.warning("the stop cue failed to play after the audio devices changed", error.logContext())
            }
        }
    }

    // MARK: - Speaking

    /// Starts the next reply in the queue, unless one is playing, an utterance is in progress, or
    /// a push-to-talk hold is held or not yet sent.
    private func speakNextIfIdle(playbackRetries: Int = 3) {
        guard currentSpeech == nil, transcript.isEmpty, !isTalking, release == nil, !speechQueue.isEmpty else { return }
        if isPushToTalk {
            speakNextInPushToTalk(playbackRetries: playbackRetries)
            return
        }
        guard let pipeline, pipeline.engine.isRunning else { return }
        let text = speechQueue.removeFirst()
        // For the echo log, before a working cue among them is cut off. A copy, not a new array.
        let cuesUnfinished = unfinishedCues
        cutOffWorkingCue(on: pipeline.cuePlayer)
        // Each message takes the pitch as it is now, also on a new or restarted engine.
        pipeline.speech.setPitch(speechPitch)
        let playback = pipeline.speech.makePlayback(text: text) { [weak self] playback in
            Task { @MainActor in self?.speechFinished(playback) }
        }
        currentSpeech = playback
        // Taps after this reply follow how it ends, not how the one before did.
        shiftedReplyWasCutOff = false
        state = .speaking
        // The reply's log reports what the microphone heard while it played.
        _ = pipeline.voiceActivity.takePeakDecibels()
        ignoredResultsThisReply = 0
        // Right before synthesis starts: the timeline measures the reply from here, whichever
        // voice renders it.
        let started = TimelineClock.now()
        synthesize(text, into: playback)
        pipeline.speech.player.play()
        pipeline.timeline.speechStarted(at: started, chars: text.count, queued: speechQueue.count) {
            playback.firstAudioHostTime
        }
        echo.replyStarted(
            pipeline,
            at: started,
            firstAudio: { playback.firstAudioHostTime },
            micGate: micGateState,
            cuesUnfinished: cuesUnfinished,
            previewPlaying: previewPlayer.isPlaying
        )
    }

    /// Starts the next reply on push-to-talk's output, with the session set up for speaking,
    /// once no hold is under way, the stop cue of the last one has played, and no interruption
    /// has the session. The session changes before the reply is rendered: a reply never starts
    /// on a session that might then refuse it. With Pause Other Audio on it changes in place
    /// from what it is: a reply ready to start as a hold's stop cue ends starts on the hold's
    /// session, with no idle between. With the setting off a reply plays on the idle session,
    /// which the hold's session is then changed to.
    private func speakNextInPushToTalk(playbackRetries: Int) {
        guard state != .off, !isHoldUnderWay, !repliesInterrupted, playbackRetry == nil,
              !unfinishedCues.contains(where: { $0.cue == .listeningStopped }) else { return }
        let started = TimelineClock.now()
        do {
            try enterPushToTalkSession(.speaking)
        } catch {
            Self.log.error("push-to-talk reply failed to start", error.logContext())
            #if os(iOS)
            // Siri may still own audio, in which case no interruption end is promised.
            if Self.isAudioHandoffError(error) {
                retryReplyPlayback(remaining: playbackRetries)
            }
            #endif
            if playbackRetry == nil {
                // No retry is coming. The reply stays queued until the next reply, a cue that
                // has played, or the app coming to the foreground tries again; a press drops
                // it with the rest of the queue. Meanwhile other apps get back the audio a hold
                // or an earlier reply took.
                settlePushToTalkSession()
            }
            return
        }
        guard let audio = pushToTalkAudio, audio.isPlayable, !speechQueue.isEmpty else {
            settlePushToTalkSession()
            return
        }
        idleSession?.cancel()
        idleSession = nil
        let text = speechQueue.removeFirst()
        cutOffWorkingCue(on: audio.cuePlayer)
        // Each message takes the pitch as it is now.
        audio.speech.setPitch(speechPitch)
        let playback = audio.speech.makePlayback(text: text) { [weak self] playback in
            Task { @MainActor in self?.pushToTalkSpeechFinished(playback) }
        }
        currentSpeech = playback
        // Taps after this reply follow how it ends, not how the one before did.
        shiftedReplyWasCutOff = false
        state = .speaking
        ignoredResultsThisReply = 0
        synthesize(text, into: playback)
        audio.speech.player.play()
        Self.log.info("push-to-talk reply started", [
            "chars": text.count,
            "queued": speechQueue.count,
            "sessionMs": TimelineClock.milliseconds(from: started, to: TimelineClock.now()),
        ])
    }

    /// A push-to-talk reply's last sound has played, or its player was stopped under it.
    private func pushToTalkSpeechFinished(_ playback: SpeechPlayback) {
        guard currentSpeech === playback else { return }
        // An engine that stopped itself hands back what it was playing before the loop hears
        // of the stop. The reply isn't over: it starts over once the engine runs again.
        guard pushToTalkAudio?.engine.isRunning == true else { return }
        if let firstAudio = playback.firstAudioHostTime {
            // How long the reply took to reach the player: its whole time less the time since
            // its first buffer was scheduled.
            let total = Int(playback.started.duration(to: .now) / .milliseconds(1))
            let sinceFirstAudio = TimelineClock.milliseconds(from: firstAudio, to: TimelineClock.now())
            Self.log.info("push-to-talk reply played", ["firstAudioMs": total - sinceFirstAudio])
        }
        speechFinished(playback)
    }

    /// Siri can hold the session a moment after she is done, with no interruption end to say
    /// when she lets go. Allow a brief handoff. A notified interruption waits for iOS to allow
    /// resumption.
    private func retryReplyPlayback(remaining: Int) {
        guard remaining > 0, !repliesInterrupted else { return }
        playbackRetry = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.playbackRetry = nil
            self.speakNextIfIdle(playbackRetries: remaining - 1)
        }
    }

    private func cancelPlaybackRetry() {
        playbackRetry?.cancel()
        playbackRetry = nil
    }

    /// Push-to-talk's and the AirPods mute's state, for the echo log.
    private var micGateState: EchoLog.MicGate {
        EchoLog.MicGate(pushToTalk: isPushToTalk, talking: isTalking, inputMuted: isInputMuted)
    }

    /// Notes for the echo log that the reply has stopped, for `reason`. Cheap: its line is
    /// written later.
    private func noteReplyEnded(reason: String) {
        echo.replyEnded(
            reason: reason,
            micGate: micGateState,
            voiceStarts: pipeline?.timeline.voiceStartsDuringReply ?? 0,
            voiceActive: pipeline?.timeline.isVoiceActive ?? false
        )
    }

    /// Renders `text` into `playback` in the chosen voice and speed: with Kokoro when a Kokoro
    /// voice is chosen and its model is ready, otherwise with the system synthesizer.
    private func synthesize(_ text: String, into playback: SpeechPlayback) {
        if let voice = readyKokoroVoice() {
            kokoroSynthesis = synthesizeWithKokoro(text, voice: voice, into: playback) { [self] rest in
                synthesizeWithSystemVoice(rest, into: playback)
            }
        } else {
            synthesizeWithSystemVoice(text, into: playback)
        }
    }

    private func synthesizeWithSystemVoice(_ text: String, into playback: SpeechPlayback) {
        let utterance = makeUtterance(text)
        synthesisObserver.track(utterance, playback: playback)
        synthesizer.write(utterance) { @Sendable buffer in
            playback.receive(buffer)
        }
    }

    /// The chosen Kokoro voice's id, if a Kokoro voice is chosen and its model is ready.
    private func readyKokoroVoice() -> String? {
        guard kokoroModel.state == .ready, let chosen = chosenVoice, chosen.engine == .kokoro else { return nil }
        return KokoroCatalog.kokoroVoice(forOptionID: chosen.id)
    }

    /// Kokoro doesn't stream, so `text` is rendered a sentence at a time off the main actor, and
    /// each sentence is fed to `playback` once it's ready. Each sentence's placeholders go to
    /// Kokoro with their phonemes. Cancelling the returned task stops it: no further sentence is
    /// rendered, and the caller cancels `playback` too, so the one rendering then is dropped. If
    /// rendering fails, or the model is freed because another voice was chosen, `systemVoice` is
    /// handed the rest of the text to say, placeholders and all.
    private func synthesizeWithKokoro(
        _ text: String,
        voice: String,
        into playback: SpeechPlayback,
        systemVoice: @escaping @MainActor (String) -> Void
    ) -> Task<Void, Never> {
        let sentences = KokoroText.sentences(in: text)
        let speed = KokoroSpeed.speed(forRate: speechRate)
        let engine = kokoroModel.engine
        let dictionaryWords = kokoroModel.dictionaryWords
        return Task {
            // Kokoro can't pronounce digits, or acronyms its dictionary doesn't have. Only its
            // text is changed: the system voice gets the sentences as written, and splits their
            // compound words and spaces their dashes itself.
            let kokoroText = KokoroText(dictionaryWords: dictionaryWords)
            for (index, sentence) in sentences.enumerated() {
                guard !Task.isCancelled else { return }
                guard kokoroModel.state == .ready else {
                    // Another voice was chosen, which freed the model.
                    systemVoice(sentences[index...].joined(separator: " "))
                    return
                }
                let samples: [Float]
                do {
                    let spoken = kokoroText.spoken(sentence)
                    // Read as the sentence starts: placeholders are only ever added, never
                    // changed, so those queued with it are all there.
                    samples = try await engine.synthesize(
                        spoken,
                        voice: voice,
                        speed: speed,
                        pronunciations: phoneticPlaceholders.phonemes(in: spoken)
                    )
                } catch {
                    guard !Task.isCancelled else { return }
                    // Codes only: KokoroTTS's messages can list voices and paths.
                    Self.log.error(
                        "kokoro synthesis failed; speaking with the system voice",
                        error.logCodes(["sentence": "\(index)", "sentences": "\(sentences.count)"])
                    )
                    systemVoice(sentences[index...].joined(separator: " "))
                    return
                }
                guard !Task.isCancelled else { return }
                for buffer in KokoroAudio.buffers(samples) {
                    playback.receive(buffer)
                }
            }
            guard !Task.isCancelled else { return }
            playback.synthesisFinished()
        }
    }

    /// Starts loading the Kokoro model if a Kokoro voice is chosen.
    private func loadKokoroModelIfChosen() {
        guard isKokoroVoiceChosen, let voiceIdentifier,
              let voice = KokoroCatalog.kokoroVoice(forOptionID: voiceIdentifier) else { return }
        kokoroModel.voice = voice
        kokoroModel.load()
    }

    private var isKokoroVoiceChosen: Bool {
        chosenVoice?.engine == .kokoro
    }

    private func speechFinished(_ playback: SpeechPlayback) {
        guard currentSpeech === playback else { return }
        let replyEnded = logReplyEnded(playback, reason: "finished")
        pipeline?.timeline.speechFinished(replyEnded)
        currentSpeech = nil
        kokoroSynthesis = nil
        consumeEcho()
        updateListeningState()
        // After the echo is consumed, and before a next reply starts.
        noteReplyEnded(reason: "finished")
        speakNextIfIdle()
        // With no reply after it, taps that waited for this one play now.
        updateWorkingCue()
        // In push-to-talk, other apps' audio comes back once nothing follows.
        settlePushToTalkSession()
    }

    /// The cue `play(_:)` gave `id` has played, or its player was stopped, at `endedAt` (host
    /// time). An engine that stops itself stops its players too, before the loop hears of it; a
    /// cue cut off that way stays unfinished, to play again once the engine is running again.
    private func cueFinished(_ id: Int, endedAt: UInt64) {
        echo.cueEnded(id: id, at: endedAt)
        guard (pipeline?.engine ?? pushToTalkAudio?.engine)?.isRunning == true else { return }
        // A cue the loop cut off, or gave up on, is forgotten before its completion comes.
        let played = unfinishedCues.contains { $0.id == id }
        unfinishedCues.removeAll { $0.id == id }
        if played, isPushToTalk {
            pushToTalkCuePlayed(id, endedAt: endedAt)
        }
    }

    /// Stops the message being spoken, leaving the queue alone. A barge-in passes
    /// `consumingEcho: false`, since the audio heard while speaking is the user's. `reason`
    /// says why, for the logs.
    private func silence(consumingEcho: Bool, reason: String) {
        cancelPlaybackRetry()
        guard let currentSpeech else { return }
        shiftedReplyWasCutOff = (pipeline?.speech ?? pushToTalkAudio?.speech).map { !$0.pitchShift.bypass } ?? false
        pipeline?.timeline.speechStopRequested(reason: reason)
        logReplyEnded(currentSpeech, reason: reason)
        self.currentSpeech = nil
        currentSpeech.cancel()
        kokoroSynthesis?.cancel()
        kokoroSynthesis = nil
        synthesizer.stopSpeaking(at: .immediate)
        if let pipeline {
            pipeline.speech.player.stop()
            pipeline.timeline.speechStopped(outputLatency: pipeline.engine.outputNode.presentationLatency)
        } else {
            pushToTalkAudio?.speech.player.stop()
        }
        if consumingEcho {
            consumeEcho()
        }
        ignoredWhileSpeaking = false
        updateListeningState()
        // Last, after the echo is consumed.
        noteReplyEnded(reason: reason)
        // In push-to-talk, other apps' audio comes back if no reply follows.
        settlePushToTalkSession()
    }

    /// Logs how a reply ended and the loudest microphone level while it played, after echo
    /// cancellation. That level includes the user talking and room noise as well as any of the
    /// reply that got through, so it only measures leakage for a reply that played to the end
    /// in a quiet room. Counts and levels only. `kokoro` says whether Kokoro rendered the reply
    /// (or its start, if it failed partway) rather than the system voice. Returns the line's
    /// fields, which "speech finished" on the timeline repeats: taking the peak level resets it.
    @discardableResult
    private func logReplyEnded(_ playback: SpeechPlayback, reason: String) -> [String: CustomStringConvertible] {
        let fields: [String: CustomStringConvertible] = [
            "reason": reason,
            "kokoro": kokoroSynthesis != nil,
            "ms": Int(playback.started.duration(to: .now) / .milliseconds(1)),
            "ignoredResults": ignoredResultsThisReply,
            "micPeakDb": pipeline?.voiceActivity.takePeakDecibels() ?? -120,
            "echoCancellation": pipeline?.hasVoiceProcessing ?? false,
        ]
        Self.log.info("reply ended", fields)
        return fields
    }

    /// Once speaking ends, its echo must not be sent later. See `ignoredWhileSpeaking` for
    /// when the audio fed so far is consumed.
    private func consumeEcho() {
        guard let pipeline else { return }
        if !pipeline.hasVoiceProcessing {
            // The fed audio lags the speaker by a tap buffer plus device latency, and without
            // echo cancellation the reply's last moment reaches the microphone at full volume.
            // Consume a little past it, so a reply cut off mid-word isn't heard as a word.
            transcript.consume(through: pipeline.fedAudio.time + Self.halfDuplexEchoMargin)
        } else if ignoredWhileSpeaking || bargeInMinimumWords > 1 {
            transcript.consume(through: pipeline.fedAudio.time)
        }
        ignoredWhileSpeaking = false
    }

    /// Words starting this soon after a reply ends are dropped when there is no echo cancellation.
    private static let halfDuplexEchoMargin = CMTime(value: 3, timescale: 10)

    /// `text` in the chosen voice and speed, for the system voice: every system voice utterance is
    /// made here. Phonetic pronunciations are for Kokoro, so each placeholder is said as its word,
    /// and then compound words are split and dashes spaced, that word's too.
    private func makeUtterance(_ text: String) -> AVSpeechUtterance {
        let written = SpokenDashes.spaced(CompoundWords.split(phoneticPlaceholders.written(text)))
        environment.systemVoiceWillSay(written)
        let utterance = AVSpeechUtterance(string: written)
        utterance.voice = voice()
        utterance.rate = speechRate
        return utterance
    }

    /// The chosen system voice, or the best one on offer when none is chosen, a Kokoro voice is
    /// chosen, or the chosen voice isn't on offer (see `chosenVoice`).
    private func voice() -> AVSpeechSynthesisVoice? {
        let voices = voices
        let chosen = voices.first { $0.id == voiceIdentifier && $0.engine == .system }
        let system = chosen ?? voices.first { $0.engine == .system }
        return system.flatMap { AVSpeechSynthesisVoice(identifier: $0.id) }
    }

    // MARK: - Working cue

    /// Plays `SoundCue.agentWorking` if `isAgentWorking` and it hasn't played since that turned
    /// on, once nothing is being said, on a running engine with echo cancellation, and with sound
    /// cues on. Call it whenever one of those may have changed while the loop listens on. Not from
    /// `silence`, which a teardown uses too: it would play the cue just before the teardown cuts
    /// it off.
    ///
    /// The taps never sound with a reply: they wait while one is said, start a moment after it
    /// ends (see `play(_:)`), and a reply that starts cuts them off (`cutOffWorkingCue(on:)`).
    private func updateWorkingCue() {
        guard isAgentWorking, !hasPlayedWorkingCue else { return }
        let reason: String?
        if isPushToTalk {
            guard state != .off else { return }
            reason = reasonWorkingCueWaitsInPushToTalk
        } else if let pipeline {
            reason = reasonWorkingCueWaits(on: pipeline)
        } else {
            return
        }
        if let reason {
            Self.log.info("working cue waits", ["reason": reason])
        } else if play(.agentWorking) {
            hasPlayedWorkingCue = true
            Self.log.info("working cue played")
        }
    }

    /// Why the working cue can't play in push-to-talk now, for the logs. Nil when it can. It
    /// needs no echo cancellation there: the microphone is off whenever it may play.
    private var reasonWorkingCueWaitsInPushToTalk: String? {
        if currentSpeech != nil { return "speaking" }
        // Nothing sounds while the microphone is open, or about to be.
        if isHoldUnderWay { return "holding" }
        if repliesInterrupted { return "interrupted" }
        if !playsSoundCues { return "soundCuesOff" }
        return nil
    }

    /// Why the working cue can't play on `pipeline` now, for the logs. Nil when it can.
    private func reasonWorkingCueWaits(on pipeline: Pipeline) -> String? {
        if currentSpeech != nil { return "speaking" }
        // A player can't play in a stopped engine.
        if !pipeline.engine.isRunning { return "engineStopped" }
        // Without echo cancellation the microphone hears it as loud as it plays, and the
        // recognizer and the pause detector would take it for Adam talking.
        if !pipeline.hasVoiceProcessing { return "noEchoCancellation" }
        if !playsSoundCues { return "soundCuesOff" }
        return nil
    }

    /// For a reply about to start: stops `SoundCue.agentWorking` at once if it is playing or
    /// waiting on the cue player, so the taps never sound with a reply. Stopping the player
    /// stops every cue on it, so the others that hadn't finished play again from the start, as
    /// after the engine stops by itself. The taps wait to play again in full once nothing is
    /// said, if the agent is still working.
    private func cutOffWorkingCue(on cuePlayer: AVAudioPlayerNode) {
        guard let otherCues = cutOffCues(on: cuePlayer, where: { $0 == .agentWorking }) else { return }
        Self.log.info("working cue cut off", ["reason": "speaking"])
        replay(otherCues)
    }

    /// Stops the cue player at once if an unfinished cue is one `isCutOff` picks. Stopping the
    /// player stops every cue on it: returns the others that hadn't finished, for the caller to
    /// play again from the start (`replay(_:)`), or nil if it didn't stop the player. Working taps
    /// cut off wait to play again in full through `updateWorkingCue()`.
    private func cutOffCues(on cuePlayer: AVAudioPlayerNode, where isCutOff: (SoundCue) -> Bool) -> [SoundCue]? {
        guard unfinishedCues.contains(where: { isCutOff($0.cue) }) else { return nil }
        // The separate 👍 player keeps going when a reply cuts off the working taps.
        let cutOff = unfinishedCues.filter { !$0.cue.isTapFeedback }
        unfinishedCues.removeAll { !$0.cue.isTapFeedback }
        let otherCues = cutOff.map(\.cue).filter { !isCutOff($0) }
        let stopStarted = TimelineClock.now()
        cuePlayer.stop()
        echo.cuesCutOff(cutOff, stopStarted: stopStarted, stopEnded: TimelineClock.now())
        if cutOff.contains(where: { $0.cue == .agentWorking }) {
            hasPlayedWorkingCue = false
        }
        return otherCues
    }

    /// Plays `cues`, cut off before they finished, again from the start, in order. Not the
    /// working cue, which plays again through `updateWorkingCue()`. A start cue waits
    /// `startCueDelay` again: it may have been cut off while it waited for a new engine's output,
    /// and how much of that wait was left isn't kept.
    private func replay(_ cues: [SoundCue]) {
        for cue in cues where cue != .agentWorking {
            play(cue, leadIn: cue == .listeningStarted ? Self.startCueDelay / .seconds(1) : 0)
        }
    }
}

/// A text-to-speech voice the user can pick.
public struct VoiceOption: Identifiable, Hashable, Sendable {
    /// `AVSpeechSynthesisVoice.identifier` for a system voice. For a Kokoro voice, `kokoro.`
    /// and its Kokoro voice id, such as `kokoro.af_heart`.
    public let id: String
    public let name: String
    /// A system voice's quality. Kokoro voices have no quality levels, and are `.standard`.
    public let quality: Quality
    public let engine: Engine

    public enum Quality: Int, Comparable, Sendable {
        case standard, enhanced, premium
        public static func < (lhs: Quality, rhs: Quality) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// What speaks with the voice.
    public enum Engine: Sendable {
        /// `AVSpeechSynthesizer`.
        case system
        /// The Kokoro-82M neural model, which runs on the device and is downloaded the first
        /// time a Kokoro voice is used.
        case kokoro
    }

    public init(id: String, name: String, quality: Quality, engine: Engine = .system) {
        self.id = id
        self.name = name
        self.quality = quality
        self.engine = engine
    }
}

extension VoiceOption.Quality {
    init(_ quality: AVSpeechSynthesisVoiceQuality) {
        switch quality {
        case .premium: self = .premium
        case .enhanced: self = .enhanced
        default: self = .standard
        }
    }
}

public enum VoiceLoopError: Error, Sendable, Equatable {
    case microphonePermissionDenied
    case speechPermissionDenied
    case speechModelUnavailable
}

/// Push-to-talk's output engine stopped itself too often to be started yet again.
struct PushToTalkOutputKeepsStopping: Error {}

/// A hold's microphone engine stopped itself too often to be started yet again.
struct HoldMicrophoneKeepsStopping: Error {}

#if os(iOS)
package struct ShortcutSceneUnavailable: Error {}

/// The parts of an `AVAudioSession` interruption notification the loop and the preview player
/// act on.
package enum InterruptionEvent: Sendable {
    case began
    case ended(shouldResume: Bool)

    init?(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return nil }
        switch type {
        case .began:
            self = .began
        case .ended:
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            self = .ended(shouldResume: AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume))
        @unknown default:
            return nil
        }
    }
}
#endif
