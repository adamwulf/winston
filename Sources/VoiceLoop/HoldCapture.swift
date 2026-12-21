@preconcurrency import AVFoundation
import Speech
import Synchronization

/// The microphone for one push-to-talk hold: an engine with nothing but a tap on its input,
/// feeding converted buffers to the analyzer. It has no player and no voice processing, so it
/// starts quickly, and the microphone is in use only while it runs: from the press to a moment
/// after the release. Replies and cues play on `PushToTalkAudio`'s engine, which never records.
///
/// The microphone runs before the recognizer has started: what it records meanwhile queues in
/// `inputs`, so a hold released that early still has all of its audio.
@MainActor
final class HoldCapture {
    let engine: AVAudioEngine
    /// Microphone audio in the analyzer's format, for `Recognizer.start(inputs:)`.
    let inputs: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    /// How far the microphone audio reaches, excluding the silence appended at the release.
    let fedAudio: FedAudioClock
    /// `fedAudio` as of the last buffer the tap has handed to `inputs`.
    private let delivered = DeliveredAudio()
    /// Whether the microphone has heard someone talking, from its loudness.
    let voiceActivity = VoiceActivity()
    /// The `voice.timeline` log for this hold.
    let timeline: VoiceTimeline
    /// The recognizer reading `inputs`, from before it has started.
    var recognizer: (any Recognizer)?
    /// The recognizer starting: over once it reads `inputs`, or with the error it failed with.
    /// A hold released meanwhile waits for it before it lets the recognizer finish.
    var recognizerStart: Task<Void, any Error>?
    /// Whether the button has been let go: the microphone runs on a moment for its last audio.
    var isReleased = false
    /// Where the hold was released on the analyzer's timeline, once the tap has reached that
    /// moment. The buffer it fell in runs on past it, muted.
    var releasedAt: CMTime?
    /// The results that came between the release and the recording closing, oldest first. They
    /// wait for the transcript to be closed at the release, which is known only then, so a word
    /// timed after it is left out however early its result came.
    var resultsSinceRelease: [TranscriptPiece] = []
    /// Reads the recognizer's results, also after the release has stopped the engine.
    var listener: Task<Void, Never>?
    var tasks: [Task<Void, Never>] = []
    /// Whether the recognizer's results ended before the hold was released.
    var resultsEnded = false
    /// How many times the engine was started again after stopping itself.
    private(set) var restarts = 0
    private(set) var isStopped = false
    /// Called when the engine has stopped itself because the audio hardware changed, as a new
    /// engine can right after it starts. `restart()` starts it again.
    var onEngineStopped: (@MainActor () -> Void)?
    private var configurationWatcher: Task<Void, Never>?
    /// Decides which microphone audio the analyzer hears: the voice loop's own gate.
    private let microphoneGate: MicrophoneGate
    /// The tap writes its levels here for the echo log, which a hold doesn't keep.
    private let micLevels = MicrophoneLevels()
    private let analyzerFormat: AVAudioFormat

    /// `session` names the hold in the timeline log. Throws when there is no microphone to tap,
    /// as when the iOS session can't record.
    init(
        analyzerFormat: AVAudioFormat,
        session: Int,
        microphoneGate: MicrophoneGate,
        environment: VoiceEnvironment
    ) throws {
        engine = try environment.makeEngine()
        (inputs, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        fedAudio = FedAudioClock(sampleRate: analyzerFormat.sampleRate)
        self.microphoneGate = microphoneGate
        timeline = VoiceTimeline(session: session, fedAudio: fedAudio)
        self.analyzerFormat = analyzerFormat
        try installMicrophoneTap()
        engine.prepare()
        // Watching from before the start, so a change while starting isn't missed.
        let configurationChanges = NotificationCenter.default.notifications(
            named: .AVAudioEngineConfigurationChange,
            object: engine
        )
        configurationWatcher = Task { [weak self] in
            for await _ in configurationChanges {
                guard let self, !self.isStopped else { return }
                if !self.engine.isRunning {
                    self.onEngineStopped?()
                }
            }
        }
    }

    /// Taps the microphone in its current format, replacing any earlier tap. The format can
    /// change with the audio hardware, so `restart()` taps it again.
    private func installMicrophoneTap() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        // A session that can't record has no input format, and tapping it would raise.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: analyzerFormat) else {
            throw AudioFormatError()
        }
        converter.primeMethod = .none
        if inputFormat.channelCount > 1 {
            converter.channelMap = [0]
        }
        input.removeTap(onBus: 0)
        input.installTap(
            onBus: 0,
            bufferSize: Pipeline.tapBufferSize,
            format: inputFormat,
            block: Self.tap(
                Pipeline.microphoneTap(
                    converter: converter,
                    continuation: inputContinuation,
                    clock: fedAudio,
                    gate: microphoneGate,
                    voiceActivity: voiceActivity,
                    levels: micLevels,
                    timeline: timeline.microphone
                ),
                fedAudio: fedAudio,
                delivered: delivered
            )
        )
    }

    /// Runs on the audio thread: `microphoneTap`, and then notes how far the audio it has
    /// handed over reaches.
    private nonisolated static func tap(
        _ microphoneTap: @escaping AVAudioNodeTapBlock,
        fedAudio: FedAudioClock,
        delivered: DeliveredAudio
    ) -> AVAudioNodeTapBlock {
        { buffer, when in
            microphoneTap(buffer, when)
            delivered.set(fedAudio.time)
        }
    }

    /// How far the audio in `inputs` reaches: like `fedAudio.time`, but only once the buffer
    /// that brought it there is in `inputs`. The gate says where a hold ended before that
    /// buffer is converted and handed over, so the release waits for this to get there.
    var deliveredAudio: CMTime {
        delivered.time(timescale: fedAudio.time.timescale)
    }

    /// When the microphone first ran, in host time: as `start()` returned. Nil before.
    private(set) var startedAt: UInt64?

    func start() throws {
        try engine.start()
        startedAt = TimelineClock.now()
    }

    /// Starts the engine again after it stopped itself because the audio hardware changed,
    /// keeping the analyzer's input stream.
    func restart() throws {
        restarts += 1
        timeline.willReinstallTap()
        try installMicrophoneTap()
        engine.prepare()
        try engine.start()
    }

    /// Stops the microphone and ends the analyzer's input, after `trailingSilence` seconds of
    /// silence that only the analyzer gets, so it can finish the last word. Does nothing the
    /// second time.
    func stop(trailingSilence: TimeInterval = 0) {
        guard !isStopped else { return }
        isStopped = true
        configurationWatcher?.cancel()
        configurationWatcher = nil
        onEngineStopped = nil
        for task in tasks { task.cancel() }
        tasks = []
        engine.inputNode.removeTap(onBus: 0)
        let frames = AVAudioFrameCount(trailingSilence * analyzerFormat.sampleRate)
        if let silence = silentBuffer(frames: frames, in: analyzerFormat) {
            inputContinuation.yield(AnalyzerInput(buffer: silence))
        }
        inputContinuation.finish()
        engine.stop()
    }

    /// The microphone's formats, for logs.
    var formatContext: [String: String] {
        let micFormat = engine.inputNode.inputFormat(forBus: 0)
        let tapFormat = engine.inputNode.outputFormat(forBus: 0)
        return [
            "micFormat": "\(micFormat.sampleRate)/\(micFormat.channelCount)",
            "tapFormat": "\(tapFormat.sampleRate)/\(tapFormat.channelCount)",
        ]
    }
}

/// How far the audio a hold's tap has handed to the analyzer's input reaches, in frames of the
/// analyzer's format. Written on the audio thread, read on the main actor.
private final class DeliveredAudio: Sendable {
    private let frames = Atomic<Int64>(0)

    func set(_ time: CMTime) {
        frames.store(time.value, ordering: .relaxed)
    }

    func time(timescale: CMTimeScale) -> CMTime {
        CMTime(value: frames.load(ordering: .relaxed), timescale: timescale)
    }
}
