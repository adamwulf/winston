@preconcurrency import AVFoundation
import Speech

/// The microphone for one push-to-talk hold: an engine with nothing but a tap on its input,
/// feeding converted buffers to the analyzer. It has no player and no voice processing, so it
/// starts quickly, and the microphone is in use only while it runs: from the press to a moment
/// after the release. Replies and cues play on `PushToTalkAudio`'s engine, which never records.
@MainActor
final class HoldCapture {
    let engine: AVAudioEngine
    /// Microphone audio in the analyzer's format, for `Recognizer.start(inputs:)`.
    let inputs: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    /// How far the microphone audio reaches, excluding the silence appended at the release.
    let fedAudio: FedAudioClock
    /// Whether the microphone has heard someone talking, from its loudness.
    let voiceActivity = VoiceActivity()
    /// The `voice.timeline` log for this hold.
    let timeline: VoiceTimeline
    var recognizer: (any Recognizer)?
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
            block: Pipeline.microphoneTap(
                converter: converter,
                continuation: inputContinuation,
                clock: fedAudio,
                gate: microphoneGate,
                voiceActivity: voiceActivity,
                levels: micLevels,
                timeline: timeline.microphone
            )
        )
    }

    func start() throws {
        try engine.start()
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
