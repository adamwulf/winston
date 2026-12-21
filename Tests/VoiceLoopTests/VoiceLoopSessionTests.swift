import AVFoundation
import Foundation
import Observation
import Testing
import VoiceLoop
import VoiceLoopTestSupport

// These tests run the real `VoiceLoop` on a `VoiceTestBed`: the audio engine renders offline,
// the recognizer reports what the test scripts, and replies are spoken by the real
// `AVSpeechSynthesizer` into the engine. `bed.audio.playedFrames` is how much sound came out
// of the speaker.
//
// Audio times: the offline engine runs far faster than real time, so a result "over 0...1" is
// old audio by the time anything has been spoken, and `later` is audio that is always new.

/// A reply long enough to still be playing when a test interrupts it.
private let longReply = "This is a long reply, with enough words to still be playing when the test interrupts it."

/// Audio far enough along the timeline to be new, whatever has been consumed.
private let later: ClosedRange<Double> = 1_000_000...1_000_001

private struct TestFailure: Error, Equatable {}

/// The next utterance the loop finishes. Waits for it.
@MainActor
private func nextUtterance(of loop: VoiceLoop) async -> Utterance? {
    for await utterance in loop.utterances {
        return utterance
    }
    return nil
}

/// Every utterance the loop finishes, for tests that check none was sent.
@MainActor
private final class UtteranceLog {
    private(set) var texts: [String] = []

    init(_ loop: VoiceLoop) {
        // The stream, not the loop, so the log doesn't keep the loop alive.
        let utterances = loop.utterances
        Task { [weak self] in
            for await utterance in utterances {
                self?.texts.append(utterance.text)
            }
        }
    }
}

/// A started loop with a short pause threshold, so utterances finish quickly.
@MainActor
private func startedLoop(on bed: VoiceTestBed) async throws -> VoiceLoop {
    let loop = bed.makeLoop()
    loop.pauseThreshold = .milliseconds(50)
    try await loop.start()
    return loop
}

/// The pitch shift that speech plays through in `engine`.
@MainActor
private func pitchShift(in engine: AVAudioEngine?) throws -> AVAudioUnitTimePitch {
    let shifts = try #require(engine).attachedNodes.compactMap { $0 as? AVAudioUnitTimePitch }
    #expect(shifts.count == 1)
    return try #require(shifts.first)
}

/// Lets queued main-actor work and the audio engine run for a moment, before checking that
/// something did NOT happen.
private func settle(_ duration: Duration = .milliseconds(250)) async throws {
    try await Task.sleep(for: duration)
}

/// Waits while the sound of speech that was just cut off dies away. A stopped player's sound runs
/// on for two render passes: the pitch shift holds one pass of it, then the engine fades it out.
/// Waits for twice that, counted in passes, not time. Whether they were rendered.
@MainActor
private func cutOffSpeechDiesAway(on bed: VoiceTestBed) async -> Bool {
    await renderPassesGoBy(4, on: bed)
}

/// Whether the loop kept `engine` running for at least the whole stop cue after `stopped`, when
/// the test called `stop()`. By the clock, which the loop's teardown timer runs on and which never
/// runs fast; the tests render the cue themselves, so its frames can't show how long it was kept.
@MainActor
private func keptRunningThroughTheStopCue(_ engine: AVAudioEngine, since stopped: ContinuousClock.Instant) -> Bool {
    let cue = Duration.seconds(Double(SoundCue.listeningStopped.samples(sampleRate: 48_000).count) / 48_000)
    guard let engineStopped = (engine as? OfflineEngine)?.lastStopped else { return false }
    return engineStopped - stopped >= cue
}

/// Tells the loop its engine's hardware configuration changed, as AVAudioEngine does.
@MainActor
private func postConfigurationChange(for engine: AVAudioEngine) {
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
}

// MARK: - Starting

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct StartingTests {
    @Test func startingTwiceKeepsOneListeningSession() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        try await loop.start()

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.recognizers.count == 1)
        #expect(bed.audio.engines.count == 1)
    }

    @Test func withoutMicrophonePermissionTheStartFailsAndTheLoopStaysOff() async throws {
        let bed = VoiceTestBed()
        bed.permissionError = .microphonePermissionDenied
        let loop = bed.makeLoop()

        await #expect(throws: VoiceLoopError.microphonePermissionDenied) {
            try await loop.start()
        }

        #expect(loop.state == .off)
        #expect(bed.recognizers.isEmpty)
        #expect(bed.audio.engines.isEmpty)
    }

    @Test func withoutASpeechModelTheStartFails() async throws {
        let bed = VoiceTestBed()
        bed.recognizerError = VoiceLoopError.speechModelUnavailable
        let loop = bed.makeLoop()

        await #expect(throws: VoiceLoopError.speechModelUnavailable) {
            try await loop.start()
        }

        #expect(loop.state == .off)
        #expect(bed.audio.engines.isEmpty)
    }

    @Test func aRecognizerThatCannotStartTakesTheEngineDownWithIt() async throws {
        let bed = VoiceTestBed()
        bed.recognizerStartError = TestFailure()
        let loop = bed.makeLoop()

        await #expect(throws: TestFailure.self) {
            try await loop.start()
        }

        #expect(loop.state == .off)
        #expect(bed.recognizer.isCancelled)
        #expect(bed.audio.engines.last?.isRunning == false)

        // The failure was one-off: the next start works.
        try await loop.start()
        #expect(loop.state == .listening(partial: ""))
        loop.stop()
    }

    @Test func whenNoEngineCanBeBuiltTheStartFails() async throws {
        let bed = VoiceTestBed()
        bed.engineError = TestFailure()
        let loop = bed.makeLoop()

        await #expect(throws: TestFailure.self) {
            try await loop.start()
        }

        #expect(loop.state == .off)
        #expect(bed.recognizer.isCancelled)
    }

    @Test func whenVoiceProcessingIsUnavailableTheLoopListensWithoutItAndStopsTrying() async throws {
        let bed = VoiceTestBed()
        bed.hasVoiceProcessing = false
        let loop = bed.makeLoop()

        try await loop.start()
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.voiceProcessingAttempts == 1)
        // The engine that failed with voice processing was replaced.
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.last?.isRunning == true)

        loop.stop()
        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.voiceProcessingAttempts == 1)
    }

    @Test func anEngineThatWillNotStartWithVoiceProcessingIsReplacedByOneWithout() async throws {
        let bed = VoiceTestBed()
        bed.audio.nextEngineCannotStart = true
        let loop = bed.makeLoop()

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.first?.isRunning == false)
        #expect(bed.audio.engines.last?.isRunning == true)
    }

    @Test func stoppingWhileWaitingForPermissionAbandonsTheStart() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        bed.whenRequestingPermissions = { loop.stop() }

        try await loop.start()

        #expect(loop.state == .off)
        #expect(bed.audio.engines.isEmpty)
        #expect(bed.recognizers.allSatisfy { !$0.isStarted })
    }

    @Test func stoppingWhileTheRecognizerStartsAbandonsTheStart() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        bed.whenRecognizerStarts = { loop.stop() }

        try await loop.start()

        #expect(loop.state == .off)
        #expect(bed.recognizer.isCancelled)
        #expect(bed.audio.engines.last?.isRunning == false)
    }

    @Test func aStartThatFailsAfterStopStillReportsItsError() async throws {
        let bed = VoiceTestBed()
        bed.permissionError = .speechPermissionDenied
        let loop = bed.makeLoop()
        bed.whenRequestingPermissions = { loop.stop() }

        await #expect(throws: VoiceLoopError.speechPermissionDenied) {
            try await loop.start()
        }

        #expect(loop.state == .off)
    }

    @Test func aReplyThatArrivesWhileStartingIsSpokenOnceListening() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        bed.whenRequestingPermissions = { loop.speak("Hi.") }

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func aReplyQueuedDuringAnAbandonedStartIsNotSpokenLater() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        bed.whenRequestingPermissions = {
            loop.stop()
            loop.speak("Hi.")
        }
        try await loop.start()
        #expect(loop.state == .off)

        bed.whenRequestingPermissions = {}
        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .listening(partial: ""))
        try await settle()
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.playedFrames == 0)
    }

    @Test func anEngineThatStopsWhileTheRecognizerStartsIsStartedAgain() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        // The hardware changes before anything is watching for it.
        bed.whenRecognizerStarts = { bed.audio.engines.last?.stop() }

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.count == 1)
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(bed.recognizers.count == 1)
        #expect(bed.recognizer.isStarted && !bed.recognizer.isCancelled)
    }
}

// MARK: - Listening

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ListeningTests {
    @Test func whatIsHeardShowsAsTheLiveTranscriptAndIsSentAfterAPause() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        // Long until the final result is in: a short pause could end the utterance at the
        // partial "Mark that" before the final arrives.
        loop.pauseThreshold = .seconds(30)
        try await loop.start()
        defer { loop.stop() }
        #expect(loop.state == .listening(partial: ""))

        bed.recognizer.hear("Mark that", over: 0...0.5)
        #expect(await eventually { loop.state == .listening(partial: "Mark that") })
        bed.recognizer.hear("Mark that read.", over: 0...1, isFinal: true, alternatives: ["Mark that red."])
        #expect(await eventually { loop.state == .listening(partial: "Mark that read.") })
        loop.pauseThreshold = .milliseconds(50)

        let utterance = await nextUtterance(of: loop)
        #expect(utterance?.text == "Mark that read.")
        #expect(utterance?.alternatives == ["Mark that red."])
        #expect(await eventually { loop.state == .listening(partial: "") })
    }

    @Test func theMicrophoneReachesTheRecognizerInItsOwnFormat() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        // 16 kHz audio for the recognizer, converted from the microphone's format.
        #expect(bed.recognizer.audioFormat.sampleRate == 16_000)
        #expect(await eventually { bed.recognizer.heardFrames > 16_000 })
    }

    @Test func stopTurnsTheLoopOffAndReleasesTheEngineAndRecognizer() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)

        loop.stop()

        #expect(loop.state == .off)
        #expect(bed.audio.engines.last?.isRunning == false)
        #expect(await eventually { bed.recognizer.isCancelled })
    }

    @Test func discardingDropsTheUtteranceInProgressAndItsLateResults() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)

        bed.recognizer.hear("Never mind", over: 0...1)
        #expect(await eventually { loop.state == .listening(partial: "Never mind") })
        loop.discardCurrentUtterance()
        #expect(loop.state == .listening(partial: ""))

        // The transcriber's final result for the discarded audio arrives afterwards.
        bed.recognizer.hear("Never mind.", over: 0...1, isFinal: true)
        try await settle()
        #expect(loop.state == .listening(partial: ""))
        #expect(sent.texts.isEmpty)

        bed.recognizer.hear("Hello.", over: later, isFinal: true)
        #expect(await eventually { sent.texts == ["Hello."] })
    }

    @Test func discardingWhileOffDoesNothing() {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()

        loop.discardCurrentUtterance()

        #expect(loop.state == .off)
    }

    @Test func aVoiceStillTalkingKeepsTheUtteranceOpen() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        // Long enough to tell "kept open by the voice" from "the pause ran out": without the
        // voice this utterance would be sent after 0.5 s, and with it after 2 s at most.
        loop.pauseThreshold = .milliseconds(500)
        try await loop.start()
        defer { loop.stop() }
        let sent = UtteranceLog(loop)

        bed.audio.isVoicePresent = true
        bed.recognizer.hear("Hello there.", over: 0...1)
        try await settle(.milliseconds(1100))
        #expect(sent.texts.isEmpty)
        #expect(loop.state == .listening(partial: "Hello there."))

        bed.audio.isVoicePresent = false
        #expect(await eventually { sent.texts == ["Hello there."] })
    }

    @Test func whenTheRecognizerStopsByItselfTheLoopTurnsOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)

        bed.recognizer.endResults()

        #expect(await eventually { loop.state == .off })
        #expect(bed.audio.engines.last?.isRunning == false)
    }

    @Test func whenTheRecognizerFailsTheLoopTurnsOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)

        bed.recognizer.fail(TestFailure())

        #expect(await eventually { loop.state == .off })
        #expect(bed.audio.engines.last?.isRunning == false)
    }

    @Test func resultsAndFailuresFromAStoppedSessionAreIgnored() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        let stopped = bed.recognizer

        // Both reach the loop after it has stopped, before the recognizer is cancelled.
        loop.stop()
        stopped.hear("Too late.", over: 0...1, isFinal: true)
        stopped.fail(TestFailure())
        try await settle()
        #expect(loop.state == .off)

        // A new session is unaffected by the old one.
        try await loop.start()
        defer { loop.stop() }
        try await settle()
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.recognizers.count == 2)
    }

    @Test func aFailureAfterStopLeavesANewSessionRunning() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        let stopped = bed.recognizer

        loop.stop()
        stopped.fail(TestFailure())
        try await loop.start()
        defer { loop.stop() }
        try await settle()

        #expect(loop.state == .listening(partial: ""))
    }
}

// MARK: - Speaking

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SpeakingTests {
    /// Speaks `texts` and waits until the loop has finished them. Returns how much sound
    /// came out of the speaker.
    private func framesPlayed(saying texts: [String], by loop: VoiceLoop, on bed: VoiceTestBed) async -> Int {
        let before = bed.audio.playedFrames
        for text in texts {
            loop.speak(text)
        }
        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await lastPassPlays(on: bed))
        return bed.audio.playedFrames - before
    }

    @Test func aReplyIsSpokenThenTheLoopListensAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak("Hi.")

        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func aReplyWhileOffIsNotSpokenLater() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()

        loop.speak("Hi.")
        try await loop.start()
        defer { loop.stop() }
        try await settle()

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.playedFrames == 0)
    }

    @Test func aReplyThatIsOnlyCodeHasNothingToSay() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak("```\nlet x = 1\n```")
        try await settle()

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.playedFrames == 0)
    }

    @Test func queuedRepliesAreEachSpokenInFull() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let first = "One."
        let second = "Two, three, four, five, six."

        let firstAlone = await framesPlayed(saying: [first], by: loop, on: bed)
        let secondAlone = await framesPlayed(saying: [second], by: loop, on: bed)
        let together = await framesPlayed(saying: [first, second], by: loop, on: bed)

        // The same words make the same sound each time, give or take the synthesizer.
        #expect(firstAlone > 0)
        #expect(secondAlone > firstAlone)
        #expect(abs(together - (firstAlone + secondAlone)) <= (firstAlone + secondAlone) / 20)
    }

    @Test func aReplyWaitsForTheUtteranceInProgress() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        bed.recognizer.hear("Hold on", over: 0...1)
        #expect(await eventually { loop.state == .listening(partial: "Hold on") })
        loop.speak("Hi.")
        // Not spoken over the user.
        #expect(loop.state == .listening(partial: "Hold on"))
        #expect(bed.audio.playedFrames == 0)

        // Once the utterance is sent, the reply plays.
        #expect(await nextUtterance(of: loop)?.text == "Hold on")
        #expect(await eventually { loop.state == .speaking })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func stopSpeakingCutsTheReplyOffAndDropsTheQueue() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak(longReply)
        loop.speak("Two.")
        #expect(await eventually { bed.audio.playedFrames > 0 })
        loop.stopSpeaking()

        #expect(loop.state == .listening(partial: ""))
        #expect(await cutOffSpeechDiesAway(on: bed))
        let playedWhenStopped = bed.audio.playedFrames
        // Nothing more plays, neither the rest of the reply nor the queued one, through many
        // more passes.
        try await settle()
        #expect(await renderPassesGoBy(20, on: bed))
        #expect(bed.audio.playedFrames == playedWhenStopped)
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func stoppingTheLoopSilencesAReplyBeingSpoken() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)

        loop.speak(longReply)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        loop.stop()

        #expect(loop.state == .off)
        let playedWhenStopped = bed.audio.playedFrames
        try await settle()
        #expect(bed.audio.playedFrames == playedWhenStopped)
    }

    @Test func aVoicePreviewWhileListeningPlaysThroughTheEngine() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.preview("Hello.")

        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func aVoicePreviewReplacesTheReplyBeingSpokenAndTheQueue() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let previewAlone = await framesPlayed(saying: ["Hi."], by: loop, on: bed)

        loop.speak(longReply)
        loop.speak(longReply)
        #expect(await eventually { loop.state == .speaking && bed.audio.playedFrames > previewAlone })
        let playedBeforePreview = bed.audio.playedFrames
        loop.preview("Hi.")

        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await lastPassPlays(on: bed))
        // Only the preview played after that: neither long reply carried on.
        #expect(abs(bed.audio.playedFrames - playedBeforePreview - previewAlone) <= previewAlone / 4)
    }

    /// Previews `text` while the loop is off and waits until it has played. Returns how much
    /// sound came out of the speaker.
    private func framesPlayed(previewing text: String, by loop: VoiceLoop, on bed: VoiceTestBed) async throws -> Int {
        let before = bed.audio.playedFrames
        loop.preview(text)
        let engine = try #require(bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        return bed.audio.playedFrames - before
    }

    @Test func aVoicePreviewWhileOffPlaysOnAnEngineOfItsOwnAtTheChosenPitch() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.speechPitch = VoiceLoop.speechPitches.upperBound

        loop.preview("Hi.")

        #expect(loop.state == .off)
        #expect(bed.audio.engines.count == 1)
        let engine = try #require(bed.audio.engines.first)
        let shift = try pitchShift(in: engine)
        #expect(shift.pitch == 1200)
        #expect(!shift.bypass)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        // Its engine stops once it has played.
        #expect(await eventually { !engine.isRunning })
        #expect(loop.state == .off)
    }

    @Test func aNewVoicePreviewCutsOffTheOneBefore() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        let previewAlone = try await framesPlayed(previewing: "Hi.", by: loop, on: bed)

        loop.preview(longReply)
        #expect(await eventually { bed.audio.playedFrames > previewAlone })
        let first = try #require(bed.audio.engines.last)
        let playedBeforeSecond = bed.audio.playedFrames
        let second = try await framesPlayed(previewing: "Hi.", by: loop, on: bed)

        #expect(!first.isRunning)
        // Only the second preview played after that: the long one didn't carry on.
        #expect(previewAlone > 0)
        #expect(abs(bed.audio.playedFrames - playedBeforeSecond - previewAlone) <= previewAlone / 4)
        #expect(abs(second - previewAlone) <= previewAlone / 4)
    }

    @Test func startingStopsAVoicePreviewAndListensAsUsual() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.preview(longReply)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        let previewEngine = try #require(bed.audio.engines.last)
        // Starting stops the preview's engine before anything more renders, so none of the
        // preview plays from here on.
        let playedWhenStarted = bed.audio.playedFrames

        try await loop.start()
        defer { loop.stop() }

        #expect(!previewEngine.isRunning)
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.count == 2)
        // Nothing more of the preview plays, through many passes of the new engine.
        try await settle()
        #expect(await renderPassesGoBy(20, on: bed))
        #expect(bed.audio.playedFrames == playedWhenStarted)
    }

    @Test func anUnknownVoiceFallsBackToAnInstalledOne() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.voiceIdentifier = "com.example.no-such-voice"
        #expect(await framesPlayed(saying: ["Hi."], by: loop, on: bed) > 0)

        loop.voiceIdentifier = try #require(loop.voices.last { $0.engine == .system }?.id)
        #expect(await framesPlayed(saying: ["Hi."], by: loop, on: bed) > 0)
    }
}

// MARK: - Barge-in and echo

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct BargeInTests {
    @Test func talkingOverAReplyStopsItAndBecomesTheNextUtterance() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak(longReply)
        loop.speak("Two.")
        #expect(await eventually { bed.audio.playedFrames > 0 })
        bed.recognizer.hear("Wait.", over: later, isFinal: true)

        // The reply is cut off as the words show, so its sound dies away from there.
        #expect(await eventually { loop.state == .listening(partial: "Wait.") })
        #expect(await cutOffSpeechDiesAway(on: bed))
        let playedWhenInterrupted = bed.audio.playedFrames
        #expect(await nextUtterance(of: loop)?.text == "Wait.")

        // The interrupted reply and the queued one are both gone, through many passes.
        try await settle()
        #expect(await renderPassesGoBy(20, on: bed))
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.playedFrames == playedWhenInterrupted)
    }

    @Test func soundsShorterThanTheMinimumDoNotInterrupt() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        loop.bargeInMinimumWords = 3

        loop.speak(longReply)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        bed.recognizer.hear("uh", over: later)
        try await settle(.milliseconds(100))
        #expect(loop.state == .speaking)

        bed.recognizer.hear("no stop that", over: later)
        #expect(await eventually { loop.state == .listening(partial: "no stop that") })
    }

    @Test func aSoundIgnoredDuringAReplyIsNotSentAfterwards() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        loop.bargeInMinimumWords = 3
        let sent = UtteranceLog(loop)

        loop.speak("Hi there.")
        bed.recognizer.hear("hi", over: 0...0.2)
        #expect(await eventually { loop.state == .listening(partial: "") })

        // The transcriber finalizes the reply's echo after the reply has ended.
        bed.recognizer.hear("Hi.", over: 0...0.2, isFinal: true)
        try await settle()
        #expect(loop.state == .listening(partial: ""))
        #expect(sent.texts.isEmpty)

        bed.recognizer.hear("Thanks a lot.", over: later, isFinal: true)
        #expect(await eventually { sent.texts == ["Thanks a lot."] })
    }

    @Test func wordsSpokenAsAReplyEndsAreKept() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak("Hi.")
        #expect(await eventually { loop.state == .listening(partial: "") })
        // With echo cancellation and nothing ignored, audio from during the reply is the user's.
        bed.recognizer.hear("Thanks.", over: 0...0.5, isFinal: true)

        #expect(await nextUtterance(of: loop)?.text == "Thanks.")
    }

    @Test func withoutEchoCancellationTalkingOverAReplyDoesNotInterruptIt() async throws {
        let bed = VoiceTestBed()
        bed.hasVoiceProcessing = false
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak(longReply)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        // It could be the user, or the reply itself reaching the microphone: there is no telling.
        bed.recognizer.hear("Wait stop that", over: later)
        try await settle(.milliseconds(100))

        #expect(loop.state == .speaking)
        let playedSoFar = bed.audio.playedFrames
        #expect(await eventually { bed.audio.playedFrames > playedSoFar })

        // Only the stop button interrupts.
        loop.stopSpeaking()
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func withoutEchoCancellationAReplysEchoIsNotSentAfterwards() async throws {
        let bed = VoiceTestBed()
        bed.hasVoiceProcessing = false
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)

        loop.speak("Hi there.")
        // The microphone hears the reply itself.
        bed.recognizer.hear("Hi there", over: 0...0.5)
        #expect(await eventually { loop.state == .listening(partial: "") })

        // The echo's final result arrives after the reply has ended.
        bed.recognizer.hear("Hi there.", over: 0...0.5, isFinal: true)
        try await settle()
        #expect(loop.state == .listening(partial: ""))
        #expect(sent.texts.isEmpty)

        bed.recognizer.hear("Hello.", over: later, isFinal: true)
        #expect(await eventually { sent.texts == ["Hello."] })
    }
}

// MARK: - The engine stopping itself

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct EngineStopTests {
    /// The audio hardware's configuration changed while the devices stayed the same, as on the
    /// iPhone right after a new engine starts: the engine stops itself and says so.
    private func stopByItself(_ engine: AVAudioEngine) {
        engine.stop()
        postConfigurationChange(for: engine)
    }

    @Test func anEngineThatStopsByItselfIsStartedAgainWithTheUtteranceInProgressKept() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        // Long enough that the utterance is still open after the engine is back.
        loop.pauseThreshold = .seconds(30)
        try await loop.start()
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)
        bed.recognizer.hear("Mark that", over: 0...0.5)
        #expect(await eventually { loop.state == .listening(partial: "Mark that") })

        stopByItself(engine)

        // The same engine and the same recognizer carry on.
        #expect(await eventually { engine.isRunning })
        #expect(bed.audio.engines.count == 1)
        #expect(bed.recognizers.count == 1)
        #expect(!bed.recognizer.isCancelled)
        #expect(loop.state == .listening(partial: "Mark that"))

        bed.recognizer.hear("Mark that read.", over: 0...1, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Mark that read.") })
        // Shortened only now: before the final arrives, "Mark that" has long been unchanged,
        // so a short pause could end the utterance there.
        loop.pauseThreshold = .milliseconds(50)
        #expect(await nextUtterance(of: loop)?.text == "Mark that read.")
    }

    @Test func aReplyBeingSpokenStartsOverWhenTheEngineIsStartedAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)
        let reply = "Hi there, how are you doing today?"
        loop.speak(reply)
        #expect(await eventually { loop.state == .listening(partial: "") })
        let wholeReply = bed.audio.playedFrames

        loop.speak(reply)
        #expect(await eventually { bed.audio.playedFrames > wholeReply + wholeReply / 5 })
        stopByItself(engine)

        #expect(await eventually { engine.isRunning && loop.state == .speaking })
        #expect(await eventually { loop.state == .listening(partial: "") })
        // The part played before the stop, then the whole reply again.
        let secondTime = bed.audio.playedFrames - wholeReply
        #expect(secondTime > wholeReply + wholeReply / 10)
        #expect(bed.audio.engines.count == 1)
    }

    @Test func aReplyAfterTheEngineIsStartedAgainFollowingOneThatPlayedToItsEndIsSpoken() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)
        let reply = "Hi there, how are you doing today?"
        loop.speak(reply)
        #expect(await eventually { loop.state == .listening(partial: "") })
        let wholeReply = bed.audio.playedFrames

        // Nothing is being said when the engine stops.
        stopByItself(engine)
        #expect(await eventually { engine.isRunning })

        loop.speak(reply)
        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > wholeReply + wholeReply / 2)
        #expect(bed.audio.engines.count == 1)
    }

    @Test func aConfigurationChangeThatLeavesTheEngineRunningChangesNothing() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)

        postConfigurationChange(for: engine)
        try await settle()

        #expect(bed.recognizers.count == 1)
        #expect(bed.audio.engines.count == 1)
        #expect(engine.isRunning)
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func anEngineThatKeepsStoppingTurnsTheLoopOffAndTheNextStartCountsAfresh() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        let engine = try #require(bed.audio.engines.last)

        // Three stops in a row are each recovered from.
        for _ in 0..<3 {
            stopByItself(engine)
            #expect(await eventually { engine.isRunning })
            #expect(loop.state == .listening(partial: ""))
        }
        // A fourth within ten seconds isn't: starting it again won't help.
        stopByItself(engine)

        #expect(await eventually { loop.state == .off })
        #expect(!engine.isRunning)
        #expect(await eventually { bed.recognizer.isCancelled })

        try await loop.start()
        defer { loop.stop() }
        let next = try #require(bed.audio.engines.last)
        stopByItself(next)
        #expect(await eventually { next.isRunning })
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func anEngineThatCannotBeStartedAgainIsReplacedAndListeningCarriesOn() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let first = try #require(bed.audio.engines.last)

        try bed.audio.breakEngine(first)
        postConfigurationChange(for: first)

        #expect(await eventually { bed.recognizers.count == 2 && bed.recognizer.isStarted })
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(bed.recognizers.first?.isCancelled == true)

        bed.recognizer.hear("Still here.", over: 0...1, isFinal: true)
        #expect(await nextUtterance(of: loop)?.text == "Still here.")
    }

    @Test func aReplyCutOffWhenTheEngineIsReplacedIsSpokenAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let first = try #require(bed.audio.engines.last)

        loop.speak("Hi there, how are you doing today?")
        #expect(await eventually { bed.audio.playedFrames > 0 })
        try bed.audio.breakEngine(first)
        postConfigurationChange(for: first)

        // The new engine says it again.
        #expect(await eventually { bed.audio.engines.count == 2 && loop.state == .speaking })
        let playedBeforeRebuild = bed.audio.playedFrames
        #expect(await eventually { bed.audio.playedFrames > playedBeforeRebuild })
        #expect(bed.audio.engines.last?.isRunning == true)
    }

    @Test func whenTheEngineCannotBeReplacedTheLoopTurnsOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        let first = try #require(bed.audio.engines.last)

        bed.permissionError = .microphonePermissionDenied
        try bed.audio.breakEngine(first)
        postConfigurationChange(for: first)

        #expect(await eventually { loop.state == .off })
        #expect(bed.audio.engines.count == 1)
    }
}

// MARK: - Speaking speed and other apps' audio

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct VoiceSettingsTests {
    /// How much sound the loop makes saying `text` at `rate`.
    private func framesPlayed(saying text: String, atRate rate: Float, by loop: VoiceLoop, on bed: VoiceTestBed) async -> Int {
        let before = bed.audio.playedFrames
        loop.speechRate = rate
        loop.speak(text)
        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await lastPassPlays(on: bed))
        return bed.audio.playedFrames - before
    }

    @Test func aFasterSpeechRateSaysTheSameWordsInLessTime() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        #expect(loop.speechRate == VoiceLoop.defaultSpeechRate)
        #expect(VoiceLoop.speechRates.contains(VoiceLoop.defaultSpeechRate))
        let text = "One, two, three."

        let slow = await framesPlayed(saying: text, atRate: VoiceLoop.speechRates.lowerBound, by: loop, on: bed)
        let normal = await framesPlayed(saying: text, atRate: VoiceLoop.defaultSpeechRate, by: loop, on: bed)
        let fast = await framesPlayed(saying: text, atRate: VoiceLoop.speechRates.upperBound, by: loop, on: bed)

        #expect(fast > 0)
        #expect(fast < normal)
        #expect(normal < slow)
    }

    /// How much sound the loop makes saying `text` at `pitch`.
    private func framesPlayed(saying text: String, atPitch pitch: Float, by loop: VoiceLoop, on bed: VoiceTestBed) async -> Int {
        let before = bed.audio.playedFrames
        loop.speechPitch = pitch
        loop.speak(text)
        #expect(loop.state == .speaking)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await lastPassPlays(on: bed))
        return bed.audio.playedFrames - before
    }

    @Test func eachReplyIsShiftedToThePitchSetWhenItStarts() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let shift = try pitchShift(in: bed.audio.engines.last)
        #expect(loop.speechPitch == VoiceLoop.defaultSpeechPitch)
        #expect(VoiceLoop.speechPitches.contains(VoiceLoop.defaultSpeechPitch))
        // At normal pitch the voice plays as the synthesizer made it.
        #expect(shift.bypass)

        // Not right away: the next reply takes it.
        loop.speechPitch = VoiceLoop.speechPitches.upperBound
        #expect(shift.bypass)

        #expect(await framesPlayed(saying: "Hi.", atPitch: VoiceLoop.speechPitches.upperBound, by: loop, on: bed) > 0)
        #expect(shift.pitch == 1200)
        #expect(!shift.bypass)

        #expect(await framesPlayed(saying: "Hi.", atPitch: VoiceLoop.speechPitches.lowerBound, by: loop, on: bed) > 0)
        #expect(shift.pitch == -1200)
        #expect(!shift.bypass)

        #expect(await framesPlayed(saying: "Hi.", atPitch: VoiceLoop.defaultSpeechPitch, by: loop, on: bed) > 0)
        #expect(shift.bypass)
    }

    @Test func aShiftedReplyTakesAsLongAsAnUnshiftedOne() async throws {
        let bed = VoiceTestBed()
        // Pulled 512 frames a pass, nearer what a device's audio hardware pulls, not 4096. At 4096
        // frames every 2 ms the engine outruns the synthesizer: the player runs dry mid-reply and
        // the shift smears sound into each gap, so a shifted reply's count jumped by up to 4,650
        // frames from one run to the next. At 512 it stays within 1,400 of the unshifted one.
        bed.audio.framesPerPass = 512
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let text = "One, two, three."

        let normal = await framesPlayed(saying: text, atPitch: VoiceLoop.defaultSpeechPitch, by: loop, on: bed)
        let high = await framesPlayed(saying: text, atPitch: VoiceLoop.speechPitches.upperBound, by: loop, on: bed)
        let low = await framesPlayed(saying: text, atPitch: VoiceLoop.speechPitches.lowerBound, by: loop, on: bed)

        // The shift keeps the speed, and every word is played. Its overlapping windows smear a
        // little sound into the gaps between words (about 1-3% more here).
        #expect(normal > 0)
        #expect(abs(high - normal) <= normal / 20)
        #expect(abs(low - normal) <= normal / 20)
    }

    @Test func aRebuiltEngineShiftsRepliesToo() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        loop.speechPitch = VoiceLoop.speechPitches.upperBound

        loop.pausesOtherAudio = false
        #expect(await eventually { bed.recognizers.count == 2 && bed.recognizer.isStarted })
        let before = bed.audio.playedFrames
        loop.speak("Hi.")

        // Spoken on the new engine: the reply waits in the queue if that is still starting.
        #expect(await eventually { bed.audio.playedFrames > before })
        #expect(bed.audio.engines.count == 2)
        #expect(try pitchShift(in: bed.audio.engines.last).pitch == 1200)
    }

    // What the setting does to other apps' audio can't be seen here: the offline engine has no
    // voice processing to duck with, and macOS has no audio session. The iOS half (the session
    // mixing with others) is checked in VoiceLoopInterruptionTests. These check when it applies.

    @Test func changingPauseOtherAudioWhileOffRebuildsNothing() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        #expect(loop.pausesOtherAudio)

        loop.pausesOtherAudio = false
        try await settle()
        #expect(loop.state == .off)
        #expect(bed.audio.engines.isEmpty)

        // The next start is an ordinary one.
        try await loop.start()
        defer { loop.stop() }
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.count == 1)
        #expect(bed.recognizers.count == 1)
    }

    @Test func changingPauseOtherAudioWhileListeningRebuildsTheEngineToApplyIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let first = try #require(bed.audio.engines.last)

        loop.pausesOtherAudio = false

        // Voice mode stays on through the rebuild.
        #expect(loop.state == .listening(partial: ""))
        #expect(!first.isRunning)
        #expect(await eventually { bed.recognizers.count == 2 && bed.recognizer.isStarted })
        let second = try #require(bed.audio.engines.last)
        #expect(bed.audio.engines.count == 2)
        #expect(second.isRunning)
        #expect(bed.recognizers.first?.isCancelled == true)

        // The same value again changes nothing.
        loop.pausesOtherAudio = false
        try await settle()
        #expect(bed.audio.engines.count == 2)
        #expect(bed.recognizers.count == 2)
    }

    @Test func aReplyBeingSpokenWhenPauseOtherAudioChangesIsSpokenAgainAfterTheRebuild() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak("Hi there, how are you doing today?")
        #expect(await eventually { bed.audio.playedFrames > 0 })
        loop.pausesOtherAudio = false

        // Cut off by the rebuild, then said again on the new engine.
        #expect(loop.state == .listening(partial: ""))
        #expect(await eventually { bed.audio.engines.count == 2 && loop.state == .speaking })
        let playedBeforeRebuild = bed.audio.playedFrames
        #expect(await eventually { bed.audio.playedFrames > playedBeforeRebuild })
    }

    @Test func stoppingRightAfterASettingsRebuildBeginsLeavesTheLoopOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)

        // The rebuild's new start is queued; the stop comes before it runs.
        loop.pausesOtherAudio = false
        loop.stop()
        try await settle()

        #expect(loop.state == .off)
        #expect(bed.recognizers.count == 1)
        #expect(bed.audio.engines.count == 1)
    }

    @Test func theSystemVoicesAreListedOnceAndAgainWhenTheyOrTheLanguageChange() async throws {
        let bed = VoiceTestBed()
        let samantha = VoiceOption(id: "voice.samantha", name: "Samantha", quality: .standard)
        let ava = VoiceOption(id: "voice.ava", name: "Ava", quality: .premium)
        bed.systemVoices = [samantha]
        let loop = bed.makeLoop()
        loop.voiceIdentifier = samantha.id

        // A voice picker reads the choice once for every voice it lists.
        for _ in 0..<50 {
            #expect(loop.chosenVoice == samantha)
        }
        #expect(loop.voices.filter { $0.engine == .system } == [samantha])
        #expect(bed.systemVoiceListings == ["en-US"])

        // A voice is installed: settings is told, and the new list is read.
        let changed = ChangeFlag()
        withObservationTracking {
            _ = loop.voices
        } onChange: {
            MainActor.assumeIsolated { changed.isSet = true }
        }
        bed.systemVoices = [ava, samantha]
        NotificationCenter.default.post(name: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil)
        #expect(await eventually { changed.isSet })
        #expect(loop.voices.filter { $0.engine == .system } == [ava, samantha])
        #expect(bed.systemVoiceListings == ["en-US", "en-US"])

        // Another language has voices of its own.
        bed.languageCode = "en-GB"
        _ = loop.voices
        #expect(bed.systemVoiceListings == ["en-US", "en-US", "en-GB"])
    }
}

/// Set when an observed value changes.
@MainActor
private final class ChangeFlag {
    var isSet = false
}

// MARK: - Sound cues

// The other suites leave the cues off, so that what plays is only what is said. These turn
// them on. `cuesPlayOut(on:)` lets a cue finish, however long the machine takes to render it.

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SoundCueTests {
    @Test func startingPlaysTheStartCueWithoutSpeaking() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .listening(partial: ""))
        #expect(await eventually { bed.audio.playedFrames > 0 })
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func theStartCueWaitsForTheNewEngineToSettleThenPlaysOnce() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = bed.makeLoop(soundCues: true)

        try await loop.start()
        defer { loop.stop() }
        let scheduledAt = bed.audio.output.count
        #expect(await cuesPlayOut(on: bed))

        #expect(startCueSounds(on: bed, waitingFrom: scheduledAt))
        #expect(abs(bed.audio.playedFrames - soundingFrames(of: .listeningStarted)) <= soundingFrames(of: .listeningStarted) / 10)
    }

    @Test func aStartCueCutOffAsTheNewEngineStopsWaitsForTheRestartedEngineToo() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)

        // As on the iPhone, the new engine stops by itself right after it starts: here two
        // passes (170 ms) into the start cue's wait. A stopped engine renders nothing, so the
        // restarted one goes on from here.
        bed.audio.render(passes: 2)
        engine.stop()
        let stoppedAt = bed.audio.output.count
        try await settle(.milliseconds(50))
        postConfigurationChange(for: engine)
        #expect(await eventually { engine.isRunning })
        #expect(await cuesPlayOut(on: bed))

        #expect(startCueSounds(on: bed, waitingFrom: stoppedAt))
        #expect(abs(bed.audio.playedFrames - soundingFrames(of: .listeningStarted)) <= soundingFrames(of: .listeningStarted) / 10)
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func aReplyThatCutsOffTheWorkingTapsLeavesTheStartCueItsWait() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        // The reply makes no sound: Kokoro holds its first sentence.
        bed.kokoro.holdsSynthesis = true
        defer { bed.kokoro.releaseSyntheses() }
        let loop = bed.makeLoop(soundCues: true)
        loop.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { loop.kokoroModelState == .ready })
        // The bot was already typing, so the working taps are queued behind the start cue.
        loop.isAgentWorking = true
        try await loop.start()
        defer { loop.stop() }

        // Its reply comes two passes (170 ms) into the start cue's wait, and cuts off the taps.
        bed.audio.render(passes: 2)
        let cutAt = bed.audio.output.count
        loop.speak("Done.")
        #expect(loop.state == .speaking)
        #expect(await cuesPlayOut(on: bed))

        // The start cue waits all over again from the cut, not from when it was first scheduled.
        #expect(startCueSounds(on: bed, waitingFrom: cutAt))
        #expect(abs(bed.audio.playedFrames - soundingFrames(of: .listeningStarted)) <= soundingFrames(of: .listeningStarted) / 10)
    }

    @Test func aMuteDuringTheStartCuesWaitCutsItOffAndPlaysTheStopCueFirst() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        defer { loop.stop() }
        // A reaction chime, queued behind the start cue.
        loop.play(.reaction)

        let mutedAt = bed.audio.output.count
        loop.toggleInputMute()
        #expect(loop.isInputMuted)
        #expect(await audioGoesBy(on: bed))

        // The falling taps at once, then the chime, and never the rising taps.
        let onset = try #require(bed.audio.output[mutedAt...].firstIndex { abs($0) >= 0.001 })
        #expect(onset - mutedAt <= 48)
        #expect(fallsInPitch(bed.audio.output, from: onset))
        let expected = soundingFrames(of: .listeningStopped) + soundingFrames(of: .reaction)
        #expect(abs(bed.audio.playedFrames - expected) <= expected / 10)
    }

    @Test func aMuteDuringTheStartCuesWaitKeepsTheWorkingTapsForAfterTheStopCue() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = bed.makeLoop(soundCues: true)
        loop.isAgentWorking = true
        try await loop.start()
        defer { loop.stop() }

        let mutedAt = bed.audio.output.count
        loop.toggleInputMute()
        #expect(await audioGoesBy(on: bed))

        // The falling taps first, then the working taps whole, with nothing loud after them.
        let output = Array(bed.audio.output[mutedAt...])
        let onset = try #require(output.firstIndex { abs($0) >= 0.001 })
        #expect(fallsInPitch(output, from: onset))
        let taps = tapsAlone(in: output)
        #expect(taps.count == 1)
        let tapsStart = try #require(taps.first)
        #expect(tapsStart > onset)
        #expect(loudness(of: output[tapsStart...]).frames == 0)
        let expected = soundingFrames(of: .listeningStopped) + soundingFrames(of: .agentWorking)
        #expect(abs(bed.audio.playedFrames - expected) <= expected / 10)
        // Played again, so a reply ending later doesn't play them a third time.
        #expect(loop.hasPlayedWorkingCue)
    }

    @Test func aReactionCuePlaysWhileListeningAndNotWhileOff() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)

        loop.play(.reaction)
        try await settle()
        #expect(loop.state == .off)
        #expect(bed.audio.engines.isEmpty)
        #expect(bed.audio.playedFrames == 0)

        try await loop.start()
        defer { loop.stop() }
        #expect(await cuesPlayOut(on: bed))
        let played = bed.audio.playedFrames
        loop.play(.reaction)

        #expect(loop.state == .listening(partial: ""))
        #expect(await eventually { bed.audio.playedFrames > played })
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func stoppingTurnsTheLoopOffAtOnceThenPlaysTheStopCueAndReleasesTheEngine() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        let engine = try #require(bed.audio.engines.last)
        #expect(await cuesPlayOut(on: bed))
        let startCue = bed.audio.playedFrames
        #expect(startCue > 0)

        let stopped = ContinuousClock.now
        loop.stop()

        // Listening ends at once; the engine runs on only to play the stop cue.
        #expect(loop.state == .off)
        #expect(engine.isRunning)
        // The stop cue (170 ms, two passes) renders now, before an await lets the engine's
        // teardown timer run: however slow the machine, the cue has played before the engine stops.
        bed.audio.render(passes: 4)
        #expect(await eventually { bed.recognizer.isCancelled })
        #expect(await eventually { !engine.isRunning })
        #expect(keptRunningThroughTheStopCue(engine, since: stopped))
        // The whole stop cue played: the same taps as the start cue, in the other order.
        let played = bed.audio.playedFrames
        #expect(abs(played - 2 * startCue) <= startCue / 10)
        try await settle()
        #expect(bed.audio.playedFrames == played)
        #expect(loop.state == .off)
    }

    @Test func startingWhileTheStopCuePlaysEndsItAndLeavesOneEngineRunning() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        let first = try #require(bed.audio.engines.last)
        loop.stop()
        #expect(first.isRunning)

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.state == .listening(partial: ""))
        #expect(!first.isRunning)
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.filter(\.isRunning).count == 1)
        // Well after the stop cue would have ended: its timer leaves the new engine alone.
        try await settle(.milliseconds(600))
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(bed.audio.engines.filter(\.isRunning).count == 1)
    }

    @Test func aCueCutOffWhenTheEngineStopsByItselfPlaysAgainInFull() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)

        // As on the iPhone, the new engine stops by itself before the start cue has finished.
        engine.stop()
        let playedBeforeStop = bed.audio.playedFrames
        // Lets the loop start watching for configuration changes; the stopped engine plays nothing meanwhile.
        try await settle(.milliseconds(50))
        postConfigurationChange(for: engine)

        #expect(await eventually { engine.isRunning })
        #expect(await eventually { bed.audio.playedFrames > playedBeforeStop })
        #expect(await cuesPlayOut(on: bed))
        let playedAfterRestart = bed.audio.playedFrames - playedBeforeStop
        // One whole start cue, for comparison.
        let playedBeforeAnother = bed.audio.playedFrames
        loop.play(.listeningStarted)
        #expect(await eventually { bed.audio.playedFrames > playedBeforeAnother })
        #expect(await cuesPlayOut(on: bed))
        let wholeCue = bed.audio.playedFrames - playedBeforeAnother

        #expect(abs(playedAfterRestart - wholeCue) <= wholeCue / 10)
        #expect(bed.audio.engines.count == 1)
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func aRebuiltEngineEndsTheOldOneAtOnceAndPlaysTheStartCueAgain() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        defer { loop.stop() }
        let first = try #require(bed.audio.engines.last)
        #expect(await cuesPlayOut(on: bed))
        let played = bed.audio.playedFrames

        loop.pausesOtherAudio = false

        // A rebuild isn't a stop: the old engine plays no stop cue.
        #expect(!first.isRunning)
        #expect(loop.state == .listening(partial: ""))
        #expect(await eventually { bed.audio.engines.count == 2 && bed.recognizer.isStarted })
        #expect(await eventually { bed.audio.playedFrames > played })
    }

    @Test func aMuteDuringARebuildLastsThroughItAndKeepsTheStartCueForTheUnmute() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        let played = bed.audio.playedFrames

        // The settings change tears the engine down at once and builds the new one in a task.
        loop.pausesOtherAudio = false
        loop.toggleInputMute()
        #expect(loop.isInputMuted)

        #expect(await eventually { bed.audio.engines.count == 2 && bed.recognizer.isStarted })
        #expect(loop.isInputMuted)
        // No cue for the mute, with no engine to play it, and no start cue while muted.
        #expect(await audioGoesBy(on: bed))
        #expect(bed.audio.playedFrames == played)

        loop.toggleInputMute()
        #expect(!loop.isInputMuted)
        #expect(await playsOnce(.listeningStarted, on: bed))
    }
}

// The cue tests above tell the cues apart by pitch. These check that the measure does, on the
// cues' own samples, with no engine.
@Suite struct CuePitchMeasureTests {
    private func onset(of samples: [Float]) throws -> Int {
        try #require(samples.firstIndex { abs($0) >= 0.001 })
    }

    /// `cue` with 100 ms of silence after it, as the speaker plays it.
    private func played(_ cue: SoundCue) -> [Float] {
        cue.samples(sampleRate: 48_000) + [Float](repeating: 0, count: 4_800)
    }

    @Test func theStartTapsRiseAndTheStopTapsFall() throws {
        let started = played(.listeningStarted)
        let stopped = played(.listeningStopped)

        #expect(try risesInPitch(started, from: onset(of: started)))
        #expect(try !fallsInPitch(started, from: onset(of: started)))
        #expect(try fallsInPitch(stopped, from: onset(of: stopped)))
        #expect(try !risesInPitch(stopped, from: onset(of: stopped)))
    }

    @Test func theChimeAndAStopCueMissingATapAreNeither() throws {
        let chime = played(.reaction)
        #expect(try !fallsInPitch(chime, from: onset(of: chime)))
        #expect(try !risesInPitch(chime, from: onset(of: chime)))

        // The stop cue without its third tap, and without its second (70 ms, 30 ms long).
        let stopped = played(.listeningStopped)
        let noThirdTap = Array(stopped.prefix(6_720)) + [Float](repeating: 0, count: stopped.count - 6_720)
        #expect(try !fallsInPitch(noThirdTap, from: onset(of: noThirdTap)))
        var noSecondTap = stopped
        noSecondTap.replaceSubrange(3_360..<4_800, with: repeatElement(0, count: 1_440))
        #expect(try !fallsInPitch(noSecondTap, from: onset(of: noSecondTap)))
        #expect(try !risesInPitch(noSecondTap, from: onset(of: noSecondTap)))
    }
}

// MARK: - Audio devices changing

/// The built-in microphone and speaker, the test bed's devices unless a test changes them.
private let builtIn = VoiceTestBed.builtInDevices

/// AirPods, as the iOS route names them during a call: microphone and output both.
private let airPods = AudioDevices(
    inputs: [.init(id: "airpods-hfp", kind: "BluetoothHFP")],
    outputs: [.init(id: "airpods-hfp", kind: "BluetoothHFP")]
)

/// Whether as much sound as one whole stop cue has come out since `played`.
@MainActor
private func playedOneStopCue(on bed: VoiceTestBed, since played: Int) -> Bool {
    let expected = soundingFrames(of: .listeningStopped)
    return abs(bed.audio.playedFrames - played - expected) <= expected / 10
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AudioDeviceChangeTests {
    @Test func aDeviceComingEndsVoiceModeAndTheStopCuePlaysOnAnEngineOfItsOwn() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        let engine = try #require(bed.audio.engines.last)
        let played = bed.audio.playedFrames

        // AirPods connect.
        bed.reportRouteChange(isDeviceChange: true, from: builtIn, to: airPods)

        #expect(await eventually { loop.state == .off })
        // The loop's engine stops at once, without its stop cue; another, which only plays,
        // plays it and then stops.
        #expect(!engine.isRunning)
        #expect(bed.audio.engines.count == 2)
        #expect(await eventually { bed.audio.engines.allSatisfy { !$0.isRunning } })
        #expect(await eventually { bed.recognizer.isCancelled })
        #expect(playedOneStopCue(on: bed, since: played))
        // It doesn't start again.
        try await settle()
        #expect(loop.state == .off)
        #expect(bed.recognizers.count == 1)
        #expect(bed.audio.engines.count == 2)
    }

    @Test func anOverrideThenADeviceArrivingBackToBackEndsVoiceMode() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let receiver = AudioDevices(
            inputs: builtIn.inputs,
            outputs: [.init(id: "built-in-receiver", kind: "Receiver")]
        )

        // Both before the loop handles either: the speaker override, then AirPods connecting.
        bed.reportRouteChange(isDeviceChange: false, from: receiver, to: builtIn)
        bed.reportRouteChange(isDeviceChange: true, from: builtIn, to: airPods)

        #expect(await eventually { loop.state == .off })
    }

    @Test func aRouteChangeThatIsNotADeviceOrLeavesTheDevicesAloneKeepsListening() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)
        let airPodsForMusic = AudioDevices(
            inputs: builtIn.inputs,
            outputs: [.init(id: "airpods-a2dp", kind: "BluetoothA2DPOutput")]
        )

        // The AirPods move to their call profile after the start, with ports of their own: not
        // a device coming or going.
        bed.reportRouteChange(isDeviceChange: false, from: airPodsForMusic, to: airPods)
        // A device came or went, but the route's devices are the same on both sides.
        bed.reportRouteChange(isDeviceChange: true, from: airPods, to: airPods)
        postConfigurationChange(for: engine)

        #expect(await staysSilent(on: bed))
        #expect(loop.state == .listening(partial: ""))
        #expect(engine.isRunning)
        #expect(!bed.recognizer.isCancelled)
        #expect(bed.audio.engines.count == 1)
    }

    #if os(macOS)
    @Test func newDefaultDevicesEndVoiceModeWhenTheEngineSaysItsConfigurationChanged() async throws {
        let bed = VoiceTestBed()
        bed.audioDevices = airPods
        let loop = try await listeningLoopWithCues(on: bed)
        let engine = try #require(bed.audio.engines.last)
        let played = bed.audio.playedFrames

        // AirPods are taken out, as on the Mac: the engine stops by itself and says so, with no
        // route change to say why.
        bed.audioDevices = builtIn
        engine.stop()
        postConfigurationChange(for: engine)

        #expect(await eventually { loop.state == .off })
        #expect(await eventually { bed.audio.engines.allSatisfy { !$0.isRunning } })
        #expect(await eventually { bed.recognizer.isCancelled })
        #expect(playedOneStopCue(on: bed, since: played))
        // The loop's engine wasn't started again: the stop cue played on another.
        #expect(bed.audio.engines.count == 2)
    }

    @Test func newDefaultDevicesEndVoiceModeWithNoNotificationAtAll() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        let engine = try #require(bed.audio.engines.last)
        let played = bed.audio.playedFrames

        // The default output moves to AirPods of the same format: the engine carries on, and
        // nothing says so.
        bed.audioDevices = airPods

        #expect(await eventually { loop.state == .off })
        #expect(!engine.isRunning)
        #expect(await eventually { bed.audio.engines.allSatisfy { !$0.isRunning } })
        #expect(playedOneStopCue(on: bed, since: played))
    }

    @Test func aRebuildDoesNotTakeUpNewDevices() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        let first = try #require(bed.audio.engines.last)

        // The default output changes. The engine says its configuration changed while the old
        // devices still show, and can't start again; the new ones show while it is rebuilt.
        bed.whenRecognizerStarts = { bed.audioDevices = airPods }
        try bed.audio.breakEngine(first)
        postConfigurationChange(for: first)

        #expect(await eventually { loop.state == .off })
        #expect(bed.recognizers.count == 2)
        #expect(await eventually { bed.recognizer.isCancelled })
        #expect(await eventually { bed.audio.engines.allSatisfy { !$0.isRunning } })
        try await settle()
        #expect(loop.state == .off)
        #expect(bed.recognizers.count == 2)
    }
    #endif

    #if os(iOS)
    @Test func onIOSAConfigurationChangeAloneKeepsListeningAndOnlyADeviceRouteChangeStops() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)

        // AirPods connect: the engine stops by itself and says so before the route change comes.
        bed.audioDevices = airPods
        engine.stop()
        postConfigurationChange(for: engine)

        // Started again: on iOS only the route change can end voice mode.
        #expect(await eventually { engine.isRunning })
        try await settle()
        #expect(loop.state == .listening(partial: ""))

        bed.reportRouteChange(isDeviceChange: true, from: builtIn, to: airPods)

        #expect(await eventually { loop.state == .off })
    }
    #endif
}

// MARK: - Working cue

// The low taps that play once when the bot starts working on a reply. These tests check that
// they don't repeat by letting seconds of audio go by, measured by the microphone audio the
// recognizer has been fed: the offline engine renders far faster than real time.

/// Seconds of microphone audio the current recognizer has been fed: how far the engine has run.
@MainActor
private func heardSeconds(_ bed: VoiceTestBed) -> Double {
    Double(bed.recognizer.heardFrames) / bed.recognizer.audioFormat.sampleRate
}

/// How much sound one whole `cue` adds to `OfflineAudio.playedFrames`: the engine renders at the
/// cues' own 48 kHz.
private func soundingFrames(of cue: SoundCue) -> Int {
    cue.samples(sampleRate: 48_000).count { abs($0) >= 0.001 }
}

/// Whether the first sound in `OfflineAudio.output` from `scheduledAt` on is taps rising in pitch
/// that start `VoiceLoop.startCueDelay` after it, give or take 1 ms: the start cue, waiting on an
/// engine that has just started or restarted. `scheduledAt` is how far the output had got as the cue was
/// scheduled. A test reads it right after the call that schedules the cue: the loop schedules it
/// with no await after it, and the offline engines render on the main actor too, so no pass
/// renders in between.
@MainActor
private func startCueSounds(on bed: VoiceTestBed, waitingFrom scheduledAt: Int) -> Bool {
    startCueSounds(in: bed.audio.output, waitingFrom: scheduledAt)
}

/// The same, in `output`: what came out of one engine (`OfflineAudio.output(of:)`), for when
/// more than one is running.
private func startCueSounds(in output: [Float], waitingFrom scheduledAt: Int) -> Bool {
    let delay = Int(VoiceLoop.startCueDelay / .seconds(1) * 48_000)
    guard let firstSound = output[scheduledAt...].firstIndex(where: { abs($0) >= 0.001 }) else { return false }
    return abs(firstSound - scheduledAt - delay) <= 48 && risesInPitch(output, from: firstSound)
}

/// How many times `samples` cross zero while sounding: twice per cycle of a tone, so it says how
/// high the sound is.
private func zeroCrossings(in samples: ArraySlice<Float>) -> Int {
    zip(samples, samples.dropFirst()).count { sample, next in
        (sample < 0) != (next < 0) && max(abs(sample), abs(next)) >= 0.001
    }
}

/// How many times each of the three taps of a listening cue that starts sounding at `onset` in
/// `output` crosses zero: each tap lasts 30 ms, 70 ms after the one before. Nil if `output` ends
/// before the last tap would.
private func tapCrossings(in output: [Float], from onset: Int) -> [Int]? {
    let tap = 1_440
    let starts = (0..<3).map { onset + $0 * 3_360 }
    guard let last = starts.last, last + tap <= output.count else { return nil }
    return starts.map { zeroCrossings(in: output[$0..<$0 + tap]) }
}

/// How many times the start cue's taps, at A5, C♯6 and E6, cross zero (`tapCrossings`) at
/// 48 kHz. The stop cue's are the same, the other way round. The reaction chime's are 62, 63 and
/// 94.
private let risingTapCrossings = [42, 56, 68]

/// Whether `output` has the taps whose crossings are `expected`, each within 4, starting to sound
/// at `onset`. A tap that doesn't sound crosses zero not at all.
private func hasTaps(_ expected: [Int], in output: [Float], from onset: Int) -> Bool {
    guard let crossings = tapCrossings(in: output, from: onset) else { return false }
    return zip(crossings, expected).allSatisfy { abs($0 - $1) <= 4 }
}

/// Whether the taps of the stop cue, falling in pitch, start sounding at `onset` in `output`.
private func fallsInPitch(_ output: [Float], from onset: Int) -> Bool {
    hasTaps(risingTapCrossings.reversed(), in: output, from: onset)
}

/// Whether the taps of the start cue, rising in pitch, start sounding at `onset` in `output`.
private func risesInPitch(_ output: [Float], from onset: Int) -> Bool {
    hasTaps(risingTapCrossings, in: output, from: onset)
}

/// Waits while `seconds` of audio go by, long after a cue would have ended. Whether they did.
@MainActor
private func audioGoesBy(_ seconds: Double = 2, on bed: VoiceTestBed) async -> Bool {
    let start = heardSeconds(bed)
    return await eventually { heardSeconds(bed) > start + seconds }
}

/// Whether the loop makes as much sound as `cue` once, and no more, while `seconds` of audio go
/// by.
@MainActor
private func playsOnce(_ cue: SoundCue, on bed: VoiceTestBed, within seconds: Double = 3) async -> Bool {
    let played = bed.audio.playedFrames
    guard await audioGoesBy(seconds, on: bed) else { return false }
    let expected = soundingFrames(of: cue)
    return abs(bed.audio.playedFrames - played - expected) <= expected / 10
}

/// Whether the loop makes no sound while `seconds` of audio go by.
@MainActor
private func staysSilent(on bed: VoiceTestBed, for seconds: Double = 2) async -> Bool {
    let played = bed.audio.playedFrames
    guard await audioGoesBy(seconds, on: bed) else { return false }
    return bed.audio.playedFrames == played
}

/// A loop with the sound cues on, listening, once its start cue has played.
@MainActor
private func listeningLoopWithCues(on bed: VoiceTestBed) async throws -> VoiceLoop {
    let loop = bed.makeLoop(soundCues: true)
    try await loop.start()
    #expect(await cuesPlayOut(on: bed))
    return loop
}

/// A loop as `listeningLoopWithCues(on:)` gives, speaking with a Kokoro voice, with what comes out
/// of the speaker recorded in `OfflineAudio.output`. `FakeKokoro` renders every sentence as the
/// same tone, so a reply sounds the same each time it is said, and a test can find it there.
@MainActor
private func recordingKokoroLoopWithCues(on bed: VoiceTestBed) async throws -> VoiceLoop {
    bed.audio.recordsOutput = true
    let loop = try await listeningLoopWithCues(on: bed)
    loop.voiceIdentifier = "kokoro.af_heart"
    #expect(await eventually { loop.kokoroModelState == .ready })
    return loop
}

/// A stretch of sound out of the speaker, in `OfflineAudio.output`, with no silence longer than
/// 5 ms in it.
private struct Sound {
    /// Where its first and last sounding samples are, in the output looked at.
    var first: Int
    var last: Int
    /// How many of its samples the speaker's meter counts as sound (`OfflineAudio.playedFrames`).
    var frames: Int
    /// Its loudest sample.
    var peak: Float

    /// Whether it is no louder than the working taps, which peak at about 0.03. Everything else
    /// these tests play is far louder: `FakeKokoro`'s tone at 0.25, the other cues at about 0.11 and
    /// up.
    /// So a quiet sound is the taps, or part of them, alone.
    var isQuiet: Bool { peak <= 0.05 }
}

/// The sounds in `output`, oldest first.
private func sounds(in output: some Collection<Float>) -> [Sound] {
    let gap = 240
    var found: [Sound] = []
    var current: Sound?
    for (index, sample) in output.enumerated() {
        let level = abs(sample)
        guard level >= 0.001 else { continue }
        if let sound = current, index - sound.last <= gap {
            current?.last = index
            current?.frames += 1
            current?.peak = max(sound.peak, level)
        } else {
            if let sound = current {
                found.append(sound)
            }
            current = Sound(first: index, last: index, frames: 1, peak: level)
        }
    }
    if let current {
        found.append(current)
    }
    return found
}

/// The taps as `sounds(in:)` finds them: one sound per tap.
private let soundOfTheTaps = sounds(in: SoundCue.agentWorking.samples(sampleRate: 48_000))

/// Where the taps came out whole in `output`, with nothing else sounding over them: the first
/// sample of each run of quiet sounds, one per tap, together as much sound as the taps make.
private func tapsAlone(in output: [Float]) -> [Int] {
    let all = sounds(in: output)
    let taps = soundOfTheTaps.count
    let tapFrames = soundOfTheTaps.reduce(0) { $0 + $1.frames }
    guard all.count >= taps else { return [] }
    return (0...(all.count - taps)).compactMap { index in
        let run = all[index..<(index + taps)]
        let frames = run.reduce(0) { $0 + $1.frames }
        guard run.allSatisfy(\.isQuiet), abs(frames - tapFrames) <= tapFrames / 20 else { return nil }
        return run.first?.first
    }
}

/// How much sound the loud sounds in `output` make together, and the loudest of them: what a
/// reply said in `FakeKokoro`'s tone sounds like.
private func loudness(of output: some Collection<Float>) -> (frames: Int, peak: Float) {
    let loud = sounds(in: output).filter { !$0.isQuiet }
    return (loud.reduce(0) { $0 + $1.frames }, loud.map(\.peak).max() ?? 0)
}

/// Where the last loud sound in `output` ends, before `index`. Nil if there is none.
private func endOfLastLoudSound(in output: [Float], before index: Int) -> Int? {
    sounds(in: output[..<index]).last { !$0.isQuiet }?.last
}

/// How loud `text` is said on its own by `loop` now, as `loudness(of:)` measures it. Waits until
/// it has been said, and a moment after.
@MainActor
private func loudnessAlone(of text: String, by loop: VoiceLoop, on bed: VoiceTestBed) async -> (frames: Int, peak: Float) {
    let start = bed.audio.output.count
    loop.speak(text)
    #expect(await eventually { loop.state == .listening(partial: "") })
    #expect(await audioGoesBy(0.5, on: bed))
    return loudness(of: bed.audio.output[start...])
}

/// Whether `output` holds a reply said as loud as `alone`, with nothing over it: as much loud
/// sound, within a hundredth, and no louder.
private func holdsReplyAlone(_ output: [Float], saidAlone alone: (frames: Int, peak: Float)) -> Bool {
    let heard = loudness(of: output)
    return abs(heard.frames - alone.frames) <= alone.frames / 100 && heard.peak <= alone.peak * 1.02
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct WorkingCueTests {
    @Test func whenTheAgentStartsWorkingTheTapsPlayOnceAndAgainOnlyWhenItStartsAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        #expect(await staysSilent(on: bed))

        loop.isAgentWorking = true

        #expect(loop.hasPlayedWorkingCue)
        // Seconds later, it has played once and not again.
        #expect(await playsOnce(.agentWorking, on: bed))
        #expect(loop.state == .listening(partial: ""))

        loop.isAgentWorking = false

        #expect(!loop.hasPlayedWorkingCue)
        #expect(await staysSilent(on: bed))

        loop.isAgentWorking = true

        #expect(await playsOnce(.agentWorking, on: bed))
    }

    @Test func nothingPlaysWhileTheLoopIsOffAndTheTapsFollowTheStartCue() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)

        loop.isAgentWorking = true
        try await settle()

        #expect(!loop.hasPlayedWorkingCue)
        #expect(bed.audio.engines.isEmpty)
        #expect(bed.audio.playedFrames == 0)

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.hasPlayedWorkingCue)
        #expect(await audioGoesBy(on: bed))
        let expected = soundingFrames(of: .listeningStarted) + soundingFrames(of: .agentWorking)
        #expect(abs(bed.audio.playedFrames - expected) <= expected / 10)
    }

    @Test func theTapsWaitForTheReplyBeingSaidAndDoNotFollowLaterReplies() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        // How much sound the reply makes alone, for comparison.
        let beforeAlone = bed.audio.playedFrames
        loop.speak("Done.")
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await lastPassPlays(on: bed))
        #expect(await staysSilent(on: bed))
        let reply = bed.audio.playedFrames - beforeAlone
        let taps = soundingFrames(of: .agentWorking)

        let beforeWorking = bed.audio.playedFrames
        loop.speak("Done.")
        loop.isAgentWorking = true

        #expect(!loop.hasPlayedWorkingCue)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(loop.hasPlayedWorkingCue)
        #expect(await audioGoesBy(on: bed))
        #expect(abs(bed.audio.playedFrames - beforeWorking - reply - taps) <= taps / 4)

        // Still working, as on a reply that comes in parts: no taps after the next one.
        let beforeNext = bed.audio.playedFrames
        loop.speak("Done.")
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await audioGoesBy(on: bed))
        #expect(abs(bed.audio.playedFrames - beforeNext - reply) <= taps / 4)
    }

    @Test func aReplyCutOffLetsTheTapsPlayAtOnce() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        loop.speak(longReply)
        loop.isAgentWorking = true
        #expect(!loop.hasPlayedWorkingCue)

        loop.stopSpeaking()

        #expect(loop.state == .listening(partial: ""))
        #expect(loop.hasPlayedWorkingCue)
        let played = bed.audio.playedFrames
        #expect(await eventually { bed.audio.playedFrames > played })
    }

    @Test func withoutEchoCancellationTheyNeverPlay() async throws {
        let bed = VoiceTestBed()
        bed.hasVoiceProcessing = false
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }

        loop.isAgentWorking = true

        // The microphone would hear them as loud as they play.
        #expect(!loop.hasPlayedWorkingCue)
        #expect(await staysSilent(on: bed))
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func withTheSoundCuesOffTheyNeverPlay() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.isAgentWorking = true

        #expect(!loop.hasPlayedWorkingCue)
        #expect(await staysSilent(on: bed))
    }

    @Test func tapsCutOffWhenTheEngineStopsByItselfPlayAgainInFullOnce() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)
        loop.isAgentWorking = true

        // As on the iPhone, the engine stops by itself before the taps have played: at once, and
        // the engine renders on the main actor, so none of them have.
        engine.stop()
        let played = bed.audio.playedFrames
        postConfigurationChange(for: engine)

        #expect(await eventually { engine.isRunning })
        // Played again as a cut-off cue is, and not a second time for still working.
        #expect(await audioGoesBy(on: bed))
        let taps = soundingFrames(of: .agentWorking)
        #expect(abs(bed.audio.playedFrames - played - taps) <= taps / 10)
        #expect(loop.hasPlayedWorkingCue)
    }

    @Test func theyDoNotPlayAgainWhenTheEngineRestartsOrIsRebuilt() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        defer { loop.stop() }
        let first = try #require(bed.audio.engines.last)
        loop.isAgentWorking = true
        #expect(await playsOnce(.agentWorking, on: bed))

        // The audio hardware changed: the engine stops itself, and is started again.
        first.stop()
        postConfigurationChange(for: first)

        #expect(await eventually { first.isRunning })
        #expect(await staysSilent(on: bed))
        #expect(bed.audio.engines.count == 1)

        // A settings change builds a new engine, which plays only its start cue.
        let played = bed.audio.playedFrames
        loop.pausesOtherAudio = false

        #expect(!first.isRunning)
        #expect(await eventually { bed.audio.engines.count == 2 && bed.recognizer.isStarted })
        #expect(await audioGoesBy(on: bed))
        let startCue = soundingFrames(of: .listeningStarted)
        #expect(abs(bed.audio.playedFrames - played - startCue) <= startCue / 10)
        #expect(loop.hasPlayedWorkingCue)
    }

    @Test func tapsAskedForDuringAReplyPlayOnlyOnceItsSoundHasEnded() async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        let alone = await loudnessAlone(of: "Done.", by: loop, on: bed)
        let start = bed.audio.output.count

        loop.speak("Done.")
        loop.isAgentWorking = true

        #expect(!loop.hasPlayedWorkingCue)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await audioGoesBy(on: bed))
        // Each whole, with nothing sounding over it, the taps after the reply's last sound.
        let output = Array(bed.audio.output[start...])
        #expect(holdsReplyAlone(output, saidAlone: alone))
        let taps = tapsAlone(in: output)
        #expect(taps.count == 1)
        #expect(taps.first.flatMap { endOfLastLoudSound(in: output, before: $0) } != nil)
    }

    @Test(arguments: [Float(1), 2])
    func tapsAfterAReplyIsCutOffDoNotSoundOverItsLastSound(pitch: Float) async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        // A shifted reply runs on after its player stops, as the pitch shift empties.
        loop.speechPitch = pitch
        let start = bed.audio.output.count
        let before = bed.audio.playedFrames
        loop.speak("One. Two. Three. Four.")
        loop.isAgentWorking = true
        #expect(await eventually { bed.audio.playedFrames > before })

        loop.stopSpeaking()

        #expect(loop.state == .listening(partial: ""))
        #expect(await audioGoesBy(on: bed))
        // Whole and alone, after the cut-off reply's last sound.
        let output = Array(bed.audio.output[start...])
        let taps = tapsAlone(in: output)
        #expect(taps.count == 1)
        #expect(taps.first.flatMap { endOfLastLoudSound(in: output, before: $0) } != nil)
    }

    @Test func tapsWaitLongerOnlyAfterAShiftedReplyIsCutOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        loop.speechPitch = 2

        // A shifted reply that plays to its end leaves the usual 0.1 s lead-in.
        loop.speak("Done.")
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(loop.workingCueLeadIn == 0.1)

        // One cut off mid-sound runs on out of the shift: the next taps wait 0.13 s.
        let before = bed.audio.playedFrames
        loop.speak("One. Two. Three. Four.")
        #expect(await eventually { bed.audio.playedFrames > before })
        loop.stopSpeaking()
        #expect(loop.workingCueLeadIn == 0.13)

        // Those taps take it, and the ones after them are back to 0.1 s.
        loop.isAgentWorking = true
        #expect(loop.hasPlayedWorkingCue)
        #expect(loop.workingCueLeadIn == 0.1)
    }

    @Test func aReplyThatStartsWhileTheTapsPlayCutsThemOffAndTheyPlayAfterIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        let alone = await loudnessAlone(of: "One. Two. Three.", by: loop, on: bed)
        let start = bed.audio.output.count

        loop.isAgentWorking = true
        #expect(loop.hasPlayedWorkingCue)
        loop.speak("One. Two. Three.")

        #expect(loop.state == .speaking)
        #expect(!loop.hasPlayedWorkingCue)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await audioGoesBy(on: bed))
        // The reply with nothing over it, then, the agent still working, the taps again in full.
        let output = Array(bed.audio.output[start...])
        #expect(holdsReplyAlone(output, saidAlone: alone))
        let taps = tapsAlone(in: output)
        #expect(taps.count == 1)
        #expect(taps.first.flatMap { endOfLastLoudSound(in: output, before: $0) } != nil)
        #expect(loop.hasPlayedWorkingCue)
    }

    @Test func aReplyThatStartsPartWayThroughTheTapsCutsOffTheRest() async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        let alone = await loudnessAlone(of: "One. Two. Three.", by: loop, on: bed)
        let start = bed.audio.output.count

        loop.isAgentWorking = true
        // Two render passes, with no await before the reply: the lead-in and most of the first
        // tap play, and the rest is still to come when the reply starts.
        bed.audio.render(passes: 2)
        let partial = sounds(in: bed.audio.output[start...])
        #expect(!partial.isEmpty && partial.allSatisfy(\.isQuiet))
        #expect(tapsAlone(in: Array(bed.audio.output[start...])).isEmpty)
        loop.speak("One. Two. Three.")

        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await audioGoesBy(on: bed))
        // Nothing of the taps sounds with the reply, and they play in full after it.
        let output = Array(bed.audio.output[start...])
        #expect(holdsReplyAlone(output, saidAlone: alone))
        let replyStart = try #require(sounds(in: output).first { !$0.isQuiet }?.first)
        let replyEnd = try #require(endOfLastLoudSound(in: output, before: output.count))
        #expect(!sounds(in: output).contains { $0.isQuiet && $0.last >= replyStart && $0.first <= replyEnd })
        #expect(tapsAlone(in: Array(output[replyEnd...])).count == 1)
    }

    @Test func tapsWaitingBehindAnotherCueDoNotPlayWithAReplyThatStarts() async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        let start = bed.audio.output.count

        // The taps would start once the chime has played, with the reply well under way.
        loop.play(.reaction)
        loop.isAgentWorking = true
        loop.speak("One. Two. Three. Four.")

        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await audioGoesBy(on: bed))
        // The chime plays with the reply, as cues do, but the taps wait until it has ended.
        let output = Array(bed.audio.output[start...])
        let taps = tapsAlone(in: output)
        #expect(taps.count == 1)
        let replyEnd = taps.first.flatMap { endOfLastLoudSound(in: output, before: $0) }
        let replyLength = Int(4 * FakeKokoro.secondsPerSentence * 48_000)
        #expect((replyEnd ?? 0) >= replyLength)
    }

    @Test func tapsCutOffWhenTheEngineStopsByItselfWaitForTheReplyItStartsAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await recordingKokoroLoopWithCues(on: bed)
        defer { loop.stop() }
        let engine = try #require(bed.audio.engines.last)
        let start = bed.audio.output.count
        loop.isAgentWorking = true

        // The engine stops by itself before the taps have played, and a reply arrives before the
        // loop hears of it: it waits for the engine.
        engine.stop()
        loop.speak("One. Two. Three.")
        postConfigurationChange(for: engine)

        #expect(await eventually { engine.isRunning })
        #expect(await eventually { bed.kokoro.requests.count == 3 })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await audioGoesBy(on: bed))
        let output = Array(bed.audio.output[start...])
        // The same reply said alone afterwards, for comparison.
        let alone = await loudnessAlone(of: "One. Two. Three.", by: loop, on: bed)
        #expect(holdsReplyAlone(output, saidAlone: alone))
        let taps = tapsAlone(in: output)
        #expect(taps.count == 1)
        #expect(taps.first.flatMap { endOfLastLoudSound(in: output, before: $0) } != nil)
    }

    @Test func stoppingCutsTheTapsOffAndTheStopCuePlaysAlone() async throws {
        let bed = VoiceTestBed()
        let loop = try await listeningLoopWithCues(on: bed)
        let engine = try #require(bed.audio.engines.last)
        let played = bed.audio.playedFrames
        loop.isAgentWorking = true
        #expect(loop.hasPlayedWorkingCue)

        // At once: the engine renders on the main actor, so none of the taps have played yet.
        let stopped = ContinuousClock.now
        loop.stop()

        #expect(loop.state == .off)
        #expect(engine.isRunning)
        // The stop cue (170 ms, two passes) renders now, before an await lets the engine's
        // teardown timer run: however slow the machine, the cue has played before the engine stops.
        bed.audio.render(passes: 4)
        #expect(await eventually { !engine.isRunning })
        #expect(keptRunningThroughTheStopCue(engine, since: stopped))
        let stopCue = soundingFrames(of: .listeningStopped)
        #expect(abs(bed.audio.playedFrames - played - stopCue) <= stopCue / 10)
    }
}

// MARK: - Push-to-talk

// Push-to-talk plays replies and cues on one engine, the first the test bed makes, which runs
// from `start()` to `stop()`. Each hold records on an engine of its own, made at the press and
// stopped a moment after the release. `bed.sessionCalls` is what the loop asked of the iOS
// audio session, which the test bed stands in for.
//
// The pretend microphone talks (`isVoicePresent`) for whole tests here: push-to-talk decides
// what the analyzer hears of it. `ScriptedRecognizer.soundHeard` is where it was loud on the
// analyzer's timeline, so words scripted over it were said during a hold.

/// A loop in push-to-talk, started, with a pause threshold short enough that any utterance
/// sent at a pause would be sent at once.
@MainActor
private func pushToTalkLoop(
    on bed: VoiceTestBed,
    soundCues: Bool = false,
    pausingOtherAudio: Bool = true
) async throws -> VoiceLoop {
    let loop = bed.makeLoop(soundCues: soundCues)
    loop.pauseThreshold = .milliseconds(50)
    loop.pausesOtherAudio = pausingOtherAudio
    loop.isPushToTalk = true
    try await loop.start()
    #expect(loop.canTalk)
    // Its engine plays from the start, on a session that can't record, and nothing records.
    #expect(bed.audio.engines.count == 1)
    #expect(bed.audio.engines.first?.isRunning == true)
    #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: pausingOtherAudio)])
    #expect(bed.startedRecognizer == nil)
    #expect(!loop.hasRunningPipeline)
    return loop
}

/// The engine push-to-talk plays replies and cues on: the first one made.
@MainActor
private func outputEngine(on bed: VoiceTestBed) throws -> AVAudioEngine {
    try #require(bed.audio.engines.first)
}

/// The engines holds recorded on: every one after the first.
@MainActor
private func microphoneEngines(on bed: VoiceTestBed) -> [AVAudioEngine] {
    Array(bed.audio.engines.dropFirst())
}

/// Presses the button with the pretend microphone talking, and waits until the hold is being
/// recorded and its recognizer has been fed some of the talking. Returns that recognizer, and
/// where the talking was loud, for words said during the hold.
@MainActor
private func press(
    _ loop: VoiceLoop,
    talkingOn bed: VoiceTestBed
) async throws -> (recognizer: ScriptedRecognizer, held: ClosedRange<Double>) {
    let earlier = bed.startedRecognizer
    bed.audio.isVoicePresent = true
    loop.beginTalking()
    #expect(loop.isTalking)
    try #require(await eventually {
        guard loop.hasRunningPipeline, let recognizer = bed.startedRecognizer else { return false }
        return recognizer !== earlier && recognizer.soundHeard != nil
    })
    let recognizer = try #require(bed.startedRecognizer)
    return (recognizer, try #require(recognizer.soundHeard))
}

/// A touch's timestamp (`UITouch.timestamp`), `seconds` ago: seconds on the host clock.
private func uptime(secondsAgo seconds: TimeInterval) -> TimeInterval {
    AVAudioTime.seconds(forHostTime: mach_absolute_time()) - seconds
}

/// When something happened, for a test that compares two moments by the clock.
@MainActor
private final class Moment {
    var at: ContinuousClock.Instant?
}

// What a hold hears and sends.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: VoiceTestBed.canBuildAudioEngines))
struct PushToTalkTests {
    @Test func releasingAHoldWithOnlyAPeriodSendsNothing() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let first = try await press(loop, talkingOn: bed)
        first.recognizer.hear(" . ", over: first.held, isFinal: true)
        try #require(await eventually { loop.state == .listening(partial: ".") })

        loop.endTalking()

        try #require(await eventually { loop.state == .listening(partial: "") })
        // The next hold confirms the consumer has read past the released hold.
        let second = try await press(loop, talkingOn: bed)
        second.recognizer.hear("Version 2.1 is ready.", over: second.held, isFinal: true)
        loop.endTalking()
        #expect(await eventually { sent.texts == ["Version 2.1 is ready."] })
    }

    @Test func aPressBeforeTheLoopIsListeningDoesNothing() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        #expect(!loop.canTalk)
        loop.beginTalking()
        #expect(!loop.isTalking)
        // A view showing whether it can talk is told when that changes.
        let changed = ChangeFlag()
        withObservationTracking {
            _ = loop.canTalk
        } onChange: {
            MainActor.assumeIsolated { changed.isSet = true }
        }
        bed.whenRequestingPermissions = {
            loop.beginTalking()
            #expect(!loop.canTalk)
            #expect(!loop.isTalking)
        }

        try await loop.start()
        defer { loop.stop() }

        #expect(!loop.isTalking)
        #expect(loop.canTalk)
        #expect(changed.isSet)
        // Without push-to-talk there is nothing to hold.
        loop.isPushToTalk = false
        #expect(!loop.canTalk)
    }

    @Test func eachHoldRecordsOnAnEngineOfItsOwnThatStopsAfterTheRelease() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let output = try outputEngine(on: bed)

        for count in 1...2 {
            let hold = try await press(loop, talkingOn: bed)
            let microphone = try #require(bed.audio.engines.last)
            #expect(bed.audio.engines.count == 1 + count)
            #expect(microphone !== output)
            #expect(microphone.isRunning)
            #expect(bed.recognizers.filter(\.isStarted).count == count)

            loop.endTalking()

            #expect(!loop.isTalking)
            #expect(!loop.hasRunningPipeline)
            #expect(loop.canTalk)
            // The microphone runs on only until its last audio is in.
            #expect(await eventually { !microphone.isRunning })
            #expect(await eventually { hold.recognizer.isCancelled })
            #expect(hold.recognizer.finalizations.count == 1)
            #expect(output.isRunning)
        }
        // A hold never turns voice processing on: nothing plays while it records.
        #expect(bed.voiceProcessingAttempts == 0)
    }

    @Test func aReplyArrivingAsTheLoopStartsPlaysWithoutRecording() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        bed.whenRequestingPermissions = { loop.speak("Hello.") }

        try await loop.start()
        defer { loop.stop() }

        #expect(bed.systemVoiceTexts == ["Hello."])
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
        #expect(bed.audio.engines.count == 1)
        #expect(bed.startedRecognizer == nil)
    }

    @Test func aPressBeforeItsRecognizerIsReadyPlaysTheStartCueAnywayAndRecordsOnceTheMicrophoneRuns() async throws {
        let bed = VoiceTestBed()
        // The speech model is still installing: the recognizer made as the sheet opens isn't
        // ready when the button is pressed.
        let ready = ChangeFlag()
        defer { ready.isSet = true }
        bed.whenMakingRecognizer = {
            _ = await eventually(timeout: .seconds(30)) { ready.isSet }
        }
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        bed.audio.isVoicePresent = true

        loop.beginTalking()

        // The cue doesn't wait for the recognizer or the microphone: it plays in full, on a
        // session that can record, while there is no microphone yet.
        #expect(await cuesPlayOut(on: bed))
        let cue = soundingFrames(of: .listeningStarted)
        #expect(abs(bed.audio.playedFrames - cue) <= cue / 10)
        #expect(loop.isTalking)
        #expect(bed.sessionState == .holding)
        #expect(microphoneEngines(on: bed).isEmpty)
        // Nothing is recorded until the microphone runs.
        #expect(!loop.hasRunningPipeline)

        ready.isSet = true

        // The microphone starts, and the recording begins with it, before its recognizer has
        // started: the cue has played already, and doesn't play again.
        try #require(await eventually { bed.startedRecognizer != nil })
        #expect(loop.hasRunningPipeline)
        #expect(microphoneEngines(on: bed).count == 1)
        try #require(await eventually { bed.startedRecognizer?.soundHeard != nil })
        #expect(abs(bed.audio.playedFrames - cue) <= cue / 10)
        loop.endTalking()
    }

    @Test func aReleaseAfterTheStartCueButBeforeTheMicrophoneRunsRecordsNothing() async throws {
        let bed = VoiceTestBed()
        // The recognizer the press waits for, and so its microphone, isn't ready until the
        // button has been let go.
        let ready = ChangeFlag()
        defer { ready.isSet = true }
        bed.whenMakingRecognizer = {
            _ = await eventually(timeout: .seconds(30)) { ready.isSet }
        }
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        bed.audio.isVoicePresent = true
        loop.beginTalking()
        #expect(await cuesPlayOut(on: bed))
        let played = bed.audio.playedFrames

        loop.endTalking()

        // As for any release before its recording began: the stop cue, nothing recorded, and
        // other apps get their audio back.
        #expect(await cuesPlayOut(on: bed))
        #expect(playedOneStopCue(on: bed, since: played))
        #expect(await eventually { bed.sessionState == .idle })
        ready.isSet = true
        try await settle()
        #expect(microphoneEngines(on: bed).isEmpty)
        #expect(bed.startedRecognizer == nil)
        #expect(sent.texts.isEmpty)
        #expect(loop.canTalk)

        // The next press records as usual.
        let hold = try await press(loop, talkingOn: bed)
        hold.recognizer.hear("Hello.", over: hold.held, isFinal: true)
        loop.endTalking()
        #expect(await eventually { sent.texts == ["Hello."] })
    }

    @Test func aHoldReleasedWhileItsRecognizerStartsIsStillHeard() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        bed.audio.voiceNeverPauses = true
        bed.audio.isVoicePresent = true
        // The recognizer made as the sheet opened, which the press takes.
        try #require(await eventually { bed.recognizers.count == 1 })
        let recognizer = try #require(bed.recognizers.first)
        recognizer.whenFinalizing = { _ in
            guard let heard = recognizer.soundHeard else { return }
            recognizer.hear("Hello.", over: heard, isFinal: true)
        }
        // The microphone records while the recognizer starts, and the button is let go before
        // it has.
        bed.whenRecognizerStarts = {
            bed.whenRecognizerStarts = {}
            #expect(await renderPassesGoBy(6, on: bed))
            loop.endTalking()
            #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
            #expect(!recognizer.isStarted)
        }

        loop.beginTalking()

        // Once it has started, the recognizer reads what queued for it and finishes with it.
        #expect(await eventually { sent.texts == ["Hello."] })
        #expect(recognizer.finalizations.count == 1)
        #expect(bed.recognizers.filter(\.isStarted).count == 1)
    }

    @Test func aPressRightAfterAReleaseWhileTheRecognizerStartsClosesThatRecordingAndRecordsAfresh() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        bed.whenRecognizerStarts = {
            bed.whenRecognizerStarts = {}
            loop.endTalking()
            loop.beginTalking()
            // The first press's microphone is off before the second one's starts.
            #expect(bed.audio.engines.last?.isRunning == false)
        }
        loop.beginTalking()

        try #require(await eventually { bed.recognizers.filter(\.isStarted).count == 2 && loop.hasRunningPipeline })
        // The recognizer of the press that was let go is dropped.
        #expect(await eventually { bed.recognizers.first?.isCancelled == true })
        #expect(bed.startedRecognizer !== bed.recognizers.first)
        #expect(loop.isTalking)
        loop.endTalking()
        #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        #expect(try outputEngine(on: bed).isRunning)
    }

    @Test func whatIsSaidDuringAHoldIsSentOnceAfterTheReleaseAndNotAtAPause() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)

        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello", over: held)
        #expect(await eventually { loop.state == .listening(partial: "Hello") })
        recognizer.hear("Hello there.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Hello there.") })
        // Many times the pause threshold, with nothing more heard: still held, so not sent.
        try await settle(.milliseconds(500))
        #expect(sent.texts.isEmpty)

        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there."] })
        #expect(loop.state == .listening(partial: ""))
        // Sent once the recognizer finalized the audio through the release, after the words.
        #expect(recognizer.finalizations.count == 1)
        #expect(try #require(recognizer.finalizations.first) >= held.upperBound)
        try await settle()
        #expect(sent.texts == ["Hello there."])
    }

    @Test func finalizingIncludesSilenceAfterTheLastHeldWordButTheTranscriptDoesNot() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello", over: held, isFinal: true)
        try #require(await eventually { loop.state == .listening(partial: "Hello") })
        try #require(await eventually { (recognizer.soundHeard?.upperBound ?? 0) > held.upperBound + 0.5 })

        // The recording should end 250 ms before the finalization target. Put words on either
        // side of it: one over the last of the talking, one in the silence after the
        // recording. Without the trailing silence both would be sent.
        recognizer.whenFinalizing = { through in
            let recorded = through.seconds - 0.25
            let talked = recognizer.soundHeard?.upperBound ?? 0
            #expect(talked <= recorded)
            recognizer.hear("there.", over: (talked - 0.1)...(talked - 0.01), isFinal: true)
            recognizer.hear("Mhm.", over: (recorded + 0.01)...(recorded + 0.1), isFinal: true)
        }
        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there."] })
    }

    @Test func wordsTimedInTheRestOfTheBufferTheReleaseFellInAreLeftOut() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        // Loud in every frame, so the last loud frame the recognizer was fed is where the
        // hold was released.
        bed.audio.voiceNeverPauses = true
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello", over: held, isFinal: true)
        try #require(await eventually { loop.state == .listening(partial: "Hello") })

        // The microphone's buffer runs on past the release, muted, and the recognizer is fed
        // all of it. A word it times in that stretch wasn't said during the hold.
        recognizer.whenFinalizing = { through in
            let released = recognizer.soundHeard?.upperBound ?? 0
            let recorded = through.seconds - 0.25
            #expect(recorded - released > 0.04)
            recognizer.hear("there.", over: (released - 0.1)...(released - 0.01), isFinal: true)
            recognizer.hear("Mhm.", over: (released + 0.02)...(recorded - 0.01), isFinal: true)
        }
        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there."] })
        try await settle()
        #expect(sent.texts == ["Hello there."])
    }

    @Test func aResultThatComesBeforeAReleasedHoldsRecordingHasClosedStillLeavesOutWordsAfterTheRelease() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        // Loud in every frame, so the last loud frame the recognizer was fed is where the
        // hold was released.
        bed.audio.voiceNeverPauses = true
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello", over: held, isFinal: true)
        try #require(await eventually { loop.state == .listening(partial: "Hello") })
        // The test renders from here: a released hold waits for the microphone's last audio
        // until it does.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        // The recognizer reads the last of what was rendered.
        try await settle(.milliseconds(50))
        let released = try #require(recognizer.soundHeard).upperBound

        loop.endTalking()
        // A quick recognizer: its results come while the recording is still open, one for a
        // word said before the release and one for a word it times after it.
        recognizer.hear("there.", over: (released - 0.1)...(released - 0.01), isFinal: true)
        recognizer.hear("Mhm.", over: (released + 0.02)...(released + 0.05), isFinal: true)
        try await settle(.milliseconds(50))
        // The microphone's last audio arrives, and the recording closes.
        bed.audio.render(passes: 1)

        #expect(await eventually { sent.texts == ["Hello there."] })
        try await settle()
        #expect(sent.texts == ["Hello there."])
    }

    @Test func aVolatileResultReachingTheReleaseDoesNotFinishTheHoldAtTheFirstFinalWord() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        try #require(await eventually { (recognizer.soundHeard?.upperBound ?? 0) > held.upperBound + 0.2 })

        // One volatile phrase is replaced by two final results.
        recognizer.whenFinalizing = { through in
            recognizer.hear("Hello their", over: held.lowerBound...through.seconds)
            recognizer.hear("Hello", over: held, isFinal: true)
            recognizer.hear("there.", over: held.upperBound...through.seconds, isFinal: true)
        }
        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there."] })
    }

    @Test func heldWordsReportedSecondsAfterReleaseAreSentImmediatelyAndStayVisibleForAPause() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        loop.pauseThreshold = .milliseconds(1500)
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        // The recognizer is slow to finalize.
        var reportedAt: ContinuousClock.Instant?
        recognizer.whenFinalizing = { through in
            try? await Task.sleep(for: .seconds(2))
            reportedAt = .now
            recognizer.hear("Hello there.", over: held.lowerBound...through.seconds, isFinal: true)
        }

        loop.endTalking()
        #expect(!loop.hasRunningPipeline)
        #expect(await eventually { !recognizer.finalizations.isEmpty })
        try await settle()
        #expect(sent.texts.isEmpty)
        // The microphone is off while the recognizer finishes.
        #expect(microphoneEngines(on: bed).allSatisfy { !$0.isRunning })

        try #require(await eventually { sent.texts == ["Hello there."] })
        let reported = try #require(reportedAt)
        #expect(reported.duration(to: .now) < loop.pauseThreshold)

        // The sheet must be told when the words go away, even though the loop stays idle.
        let changed = ChangeFlag()
        let visible = withObservationTracking {
            loop.pushToTalkTranscript
        } onChange: {
            MainActor.assumeIsolated { changed.isSet = true }
        }
        #expect(visible == "Hello there.")
        try #require(await eventually { changed.isSet })
        #expect(reported.duration(to: .now) >= loop.pauseThreshold)
        #expect(loop.pushToTalkTranscript == nil)
    }

    @Test func aHoldTheRecognizerNeverFinishesIsSentAfterTheTimeoutWithWhatWasHeard() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.whenFinalizing = { _ in try? await Task.sleep(for: .seconds(30)) }
        recognizer.hear("Hello there", over: held)
        #expect(await eventually { loop.state == .listening(partial: "Hello there") })

        loop.endTalking()
        try await settle(.seconds(2))
        #expect(sent.texts.isEmpty)

        #expect(await eventually { sent.texts == ["Hello there"] })
    }

    @Test func wordsTimedAfterTheReleaseAreLeftOut() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)

        recognizer.hear("Hello there.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Hello there.") })
        // As it finalizes, the recognizer reports a word timed beyond the end of the input.
        recognizer.whenFinalizing = { through in
            recognizer.hear("Mhm.", over: (through.seconds + 0.1)...(through.seconds + 0.5), isFinal: true)
        }
        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there."] })
        try await settle()
        #expect(sent.texts == ["Hello there."])
    }

    @Test func aReleaseWithNothingHeardSendsNothing() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)

        loop.beginTalking()
        try #require(await eventually { loop.hasRunningPipeline })
        loop.endTalking()

        #expect(await eventually { bed.startedRecognizer?.finalizations.count == 1 })
        try await settle()
        #expect(sent.texts.isEmpty)
        #expect(loop.state == .listening(partial: ""))
        // Once the release is over, a reply plays.
        loop.speak("Hi.")
        #expect(await eventually { loop.state == .speaking })
        #expect(sent.texts.isEmpty)
    }

    @Test func theLastResultBeforeTheStreamEndsIsStillSent() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello", over: held)
        #expect(await eventually { loop.state == .listening(partial: "Hello") })
        // The last result and the end of the stream arrive together.
        recognizer.whenFinalizing = { through in
            recognizer.hear("Hello there.", over: held.lowerBound...through.seconds, isFinal: true)
        }
        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there."] })
    }

    /// Presses, says "Hello there." and releases, with the recognizer slow to finalize, so the
    /// release is still waiting for it. Returns the hold's recognizer.
    private func releaseWaitingForTheRecognizer(_ loop: VoiceLoop, on bed: VoiceTestBed) async throws -> ScriptedRecognizer {
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello there.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Hello there.") })
        recognizer.whenFinalizing = { _ in try? await Task.sleep(for: .seconds(30)) }
        loop.endTalking()
        #expect(await eventually { recognizer.finalizations.count == 1 })
        return recognizer
    }

    @Test func aReleasedHoldIsSentWithWhatWasHeardWhenVoiceModeStopsMeanwhile() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        let sent = UtteranceLog(loop)
        _ = try await releaseWaitingForTheRecognizer(loop, on: bed)
        #expect(sent.texts.isEmpty)

        // Adam lets go and, a moment later, closes the sheet.
        loop.stop()

        #expect(await eventually { sent.texts == ["Hello there."] })
        #expect(loop.state == .off)
    }

    @Test func aHoldReleasedAsTheSheetClosesIsStillSent() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello there.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Hello there.") })

        // Released and closed in one go, before the microphone's last audio is in.
        loop.endTalking()
        loop.stop()

        #expect(await eventually { sent.texts == ["Hello there."] })
        #expect(loop.state == .off)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
    }

    @Test func aHoldStillHeldWhenVoiceModeStopsIsDropped() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Never mind.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Never mind.") })

        loop.stop()

        #expect(loop.state == .off)
        #expect(!loop.isTalking)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(await eventually { recognizer.isCancelled })
        try await settle()
        #expect(sent.texts.isEmpty)
    }

    @Test func changingPauseOtherAudioDuringAHoldKeepsItAndAppliesFromTheNextOne() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        #expect(bed.sessionCalls.last == .activate(.holding, pausingOtherAudio: true))

        loop.pausesOtherAudio = false

        // Nothing is rebuilt: the same microphone and recognizer carry on.
        #expect(loop.isTalking)
        #expect(loop.hasRunningPipeline)
        recognizer.hear("Hello.", over: held, isFinal: true)
        loop.endTalking()
        #expect(await eventually { sent.texts == ["Hello."] })
        #expect(bed.recognizers.filter(\.isStarted).count == 1)
        #expect(microphoneEngines(on: bed).count == 1)

        _ = try await press(loop, talkingOn: bed)
        #expect(bed.sessionCalls.last == .activate(.holding, pausingOtherAudio: false))
    }

    @Test func aPressStopsTheReplyAndOneArrivingDuringTheHoldWaitsForTheRelease() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        loop.speak(longReply)
        loop.speak("Two.")
        #expect(await eventually { bed.audio.playedFrames > 0 })

        loop.beginTalking()

        #expect(loop.state == .listening(partial: ""))
        try #require(await eventually { loop.hasRunningPipeline })
        #expect(await cutOffSpeechDiesAway(on: bed))
        let playedWhenPressed = bed.audio.playedFrames
        loop.speak("Hi.")
        // Nothing plays during the hold, through many passes.
        try await settle()
        #expect(await renderPassesGoBy(20, on: bed))
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.playedFrames == playedWhenPressed)

        loop.endTalking()

        // Nothing was heard, so once the release is over the reply plays, and only it: the
        // queued one was dropped.
        #expect(await eventually { loop.state == .speaking })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > playedWhenPressed)
        #expect(bed.systemVoiceTexts == [longReply, "Hi."])
        try await settle()
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func aNewPressFinishesThePreviousUtteranceAndStartsAFreshRecording() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let first = try await releaseWaitingForTheRecognizer(loop, on: bed)

        let second = try await press(loop, talkingOn: bed)
        #expect(second.recognizer !== first)
        #expect(await eventually { first.isCancelled })
        #expect(await eventually { sent.texts == ["Hello there."] })
        first.hear("Late.", over: second.held, isFinal: true)
        second.recognizer.hear("Again.", over: second.held, isFinal: true)
        loop.endTalking()

        #expect(await eventually { sent.texts == ["Hello there.", "Again."] })
    }

    @Test func turningPushToTalkOffStopsTheLoopAndItStartsAgainHandsFree() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Hello.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Hello.") })
        bed.audio.isVoicePresent = false

        loop.isPushToTalk = false

        // The hold ends unsent, and push-to-talk's audio goes with it.
        #expect(loop.state == .off)
        #expect(!loop.isTalking)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(bed.sessionState == nil)
        // A press does nothing.
        loop.beginTalking()
        #expect(!loop.isTalking)

        // Started again, it hears the microphone without a press, and sends at a pause.
        try await loop.start()
        #expect(loop.hasRunningPipeline)
        bed.recognizer.hear("Again.", over: 0...1, isFinal: true)
        #expect(await eventually { sent.texts == ["Again."] })
    }

    @Test func turningPushToTalkOffWhileItStartsAbandonsTheStart() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        bed.whenRequestingPermissions = { loop.isPushToTalk = false }

        try await loop.start()

        // Nothing of push-to-talk was set up, and the loop isn't left listening to nothing.
        #expect(loop.state == .off)
        #expect(!loop.canTalk)
        #expect(bed.audio.engines.isEmpty)
        #expect(bed.sessionCalls.isEmpty)
        #expect(bed.recognizers.isEmpty)

        // Started again, it listens hands-free.
        bed.whenRequestingPermissions = {}
        try await loop.start()
        defer { loop.stop() }
        #expect(loop.state == .listening(partial: ""))
        #expect(loop.hasRunningPipeline)
        #expect(bed.sessionCalls.isEmpty)
    }

    @Test func turningPushToTalkOnWhileListeningHandsFreeGivesUpTheMicrophone() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let handsFree = try #require(bed.audio.engines.last)
        let listening = bed.recognizer

        loop.isPushToTalk = true

        #expect(loop.canTalk)
        #expect(loop.state == .listening(partial: ""))
        #expect(!handsFree.isRunning)
        #expect(!loop.hasRunningPipeline)
        #expect(await eventually { listening.isCancelled })
        // Push-to-talk's own engine plays, on a session that can't record.
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(bed.sessionState == .idle)
        // And a press records.
        _ = try await press(loop, talkingOn: bed)
        loop.endTalking()
    }

    @Test func aPressWhoseRecognizerCannotStartStopsPushToTalkAndSaysWhy() async throws {
        let bed = VoiceTestBed()
        // The recognizer for the first press is made as push-to-talk opens.
        bed.recognizerStartError = TestFailure()
        let loop = try await pushToTalkLoop(on: bed)
        var failure: (any Error)?
        loop.onPushToTalkStartFailed = { failure = $0 }

        loop.beginTalking()

        #expect(await eventually { loop.state == .off })
        #expect(failure is TestFailure)
        #expect(!loop.isTalking)
        #expect(!loop.canTalk)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(bed.sessionState == nil)
    }

    @Test(arguments: [false, true])
    func aRecognizerThatFailsToStartAfterTheHoldWasReleasedStopsPushToTalkAndSaysWhy(
        onceTheRecordingHasClosed: Bool
    ) async throws {
        let bed = VoiceTestBed()
        // The recognizer for the first press is made as push-to-talk opens.
        bed.recognizerStartError = TestFailure()
        let loop = try await pushToTalkLoop(on: bed)
        defer { bed.audio.rendersAutomatically = true }
        var failure: (any Error)?
        loop.onPushToTalkStartFailed = { failure = $0 }
        let sent = UtteranceLog(loop)
        bed.audio.isVoicePresent = true
        // The recognizer takes its time to fail. The hold is recorded and let go meanwhile.
        bed.whenRecognizerStarts = {
            bed.whenRecognizerStarts = {}
            #expect(await renderPassesGoBy(6, on: bed))
            #expect(loop.hasRunningPipeline)
            if onceTheRecordingHasClosed {
                loop.endTalking()
                #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
            } else {
                // Nothing renders, so the released hold is still waiting for its last audio.
                bed.audio.rendersAutomatically = false
                loop.endTalking()
                #expect(microphoneEngines(on: bed).last?.isRunning == true)
            }
            #expect(failure == nil)
            #expect(loop.state != .off)
        }

        loop.beginTalking()

        // What was said is lost, so it isn't dropped in silence.
        #expect(await eventually { loop.state == .off })
        #expect(failure is TestFailure)
        #expect(!loop.isTalking)
        #expect(!loop.canTalk)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(bed.sessionState == nil)
        try await settle()
        #expect(sent.texts.isEmpty)
    }

    @Test func aPressWhoseMicrophoneCannotStartStopsPushToTalkAndSaysWhy() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        var failure: (any Error)?
        loop.onPushToTalkStartFailed = { failure = $0 }
        bed.audio.nextEngineCannotStart = true

        loop.beginTalking()

        #expect(await eventually { loop.state == .off })
        #expect(failure != nil)
        #expect(!loop.isTalking)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(bed.startedRecognizer == nil)
        #expect(bed.sessionState == nil)
    }

    @Test func aPressTheSessionRefusesStopsPushToTalkAndSaysWhy() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        var failure: (any Error)?
        loop.onPushToTalkStartFailed = { failure = $0 }
        // A call has the audio.
        bed.sessionActivationError = TestFailure()

        loop.beginTalking()

        #expect(await eventually { loop.state == .off })
        #expect(failure is TestFailure)
        #expect(!loop.isTalking)
        // No microphone engine was made.
        #expect(bed.audio.engines.count == 1)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        // The session it had before the refusal is given up.
        #expect(bed.sessionCalls.last == .deactivate)
        #expect(bed.sessionDeactivationsWhileRunning == 0)
    }

    @Test func aHoldWhoseMicrophoneStopsItselfCarriesOnWithTheSameRecognizer() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        let microphone = try #require(bed.audio.engines.last)

        // As a new engine can on the iPhone, right after it starts.
        microphone.stop()
        postConfigurationChange(for: microphone)

        #expect(await eventually { microphone.isRunning })
        #expect(loop.isTalking)
        #expect(loop.hasRunningPipeline)
        let heard = recognizer.heardFrames
        #expect(await eventually { recognizer.heardFrames > heard })
        recognizer.hear("Hello.", over: held, isFinal: true)
        loop.endTalking()
        #expect(await eventually { sent.texts == ["Hello."] })
        #expect(bed.recognizers.filter(\.isStarted).count == 1)
        #expect(microphoneEngines(on: bed).count == 1)
    }

    @Test func aHoldWhoseMicrophoneCannotRestartIsCancelledAndTheNextPressRecords() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let first = try await press(loop, talkingOn: bed)
        first.recognizer.hear("Never mind.", over: first.held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Never mind.") })
        let microphone = try #require(bed.audio.engines.last)

        try bed.audio.breakEngine(microphone)
        postConfigurationChange(for: microphone)

        #expect(await eventually { !loop.isTalking })
        #expect(loop.canTalk)
        #expect(loop.state == .listening(partial: ""))
        #expect(!loop.hasRunningPipeline)
        #expect(await eventually { first.recognizer.isCancelled })
        // Lifting the finger sends nothing, and the next press starts afresh.
        loop.endTalking()
        let second = try await press(loop, talkingOn: bed)
        second.recognizer.hear("Again.", over: second.held, isFinal: true)
        loop.endTalking()
        #expect(await eventually { sent.texts == ["Again."] })
    }

    @Test func aRecognizerThatGivesUpDuringAHoldCancelsIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let (recognizer, held) = try await press(loop, talkingOn: bed)
        recognizer.hear("Never mind.", over: held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Never mind.") })

        recognizer.fail(TestFailure())

        #expect(await eventually { !loop.isTalking })
        #expect(loop.canTalk)
        #expect(loop.state == .listening(partial: ""))
        #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        loop.endTalking()
        try await settle()
        #expect(sent.texts.isEmpty)
    }
}

// What push-to-talk plays, and what it asks of the audio session.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: VoiceTestBed.canBuildAudioEngines))
struct PushToTalkAudioTests {
    @Test func openingMakesARecognizerAheadAndClosingGivesEverythingUp() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        // The first press finds its recognizer made, and not started.
        #expect(await eventually { bed.recognizers.count == 1 })
        #expect(bed.startedRecognizer == nil)

        loop.stop()

        #expect(loop.state == .off)
        #expect(bed.audio.engines.count == 1)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: true), .deactivate])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(await eventually { bed.recognizers.allSatisfy(\.isCancelled) })
        #expect(bed.recognizers.count == 1)
    }

    @Test func openingRightAfterHandsFreeListeningStopsEndsItsStopCueFirst() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        try await loop.start()
        let handsFree = try #require(bed.audio.engines.last)
        loop.stop()
        // Still playing its stop cue, on a session of its own.
        #expect(handsFree.isRunning)
        // Its engine is gone by the time push-to-talk sets the session up.
        var ranAsTheSessionWasSetUp: Bool?
        bed.whenSessionActivates = { _ in
            ranAsTheSessionWasSetUp = ranAsTheSessionWasSetUp ?? handsFree.isRunning
        }

        loop.isPushToTalk = true
        try await loop.start()
        defer { loop.stop() }

        #expect(ranAsTheSessionWasSetUp == false)
        #expect(!handsFree.isRunning)
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: true)])
        // Well after the stop cue would have ended: its timer leaves push-to-talk alone.
        try await settle(.milliseconds(600))
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: true)])
        loop.speak("Hi.")
        #expect(await eventually { bed.systemVoiceTexts == ["Hi."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
    }

    @Test func aHoldRecordsOnASessionThatCanAndOtherAudioComesBackWhenItEnds() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let output = try outputEngine(on: bed)

        _ = try await press(loop, talkingOn: bed)
        #expect(bed.sessionState == .holding)
        loop.endTalking()

        // iOS brings other apps' audio back only when the session is deactivated, which it
        // refuses while an engine runs: the microphone is off and the output paused by then.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: true),
            .activate(.holding, pausingOtherAudio: true),
            .deactivate,
            .activate(.idle, pausingOtherAudio: true),
        ])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(output.isRunning)
        // It plays as before.
        loop.speak("Hi.")
        #expect(await eventually { loop.state == .speaking })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func aDeactivationTheSessionReportsAsFailedStillLeavesPushToTalkPlaying() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        bed.sessionDeactivationError = TestFailure()

        _ = try await press(loop, talkingOn: bed)
        loop.endTalking()

        // The failure is only logged: the session is set up as idle again, and the engine runs.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls.suffix(2) == [.deactivate, .activate(.idle, pausingOtherAudio: true)])
        #expect(try outputEngine(on: bed).isRunning)
        loop.speak("Hi.")
        #expect(await eventually { bed.systemVoiceTexts == ["Hi."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func repliesInARowTurnOtherAudioDownOnceAndGiveItBackAMomentAfterTheLast() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let idled = Moment()
        bed.whenSessionActivates = { state in
            if state == .idle { idled.at = .now }
        }

        loop.speak("One.")
        // Long, so the test finds it still being said.
        loop.speak(longReply)
        #expect(bed.sessionState == .speaking)
        try #require(await eventually { bed.systemVoiceTexts == ["One.", longReply] && loop.state == .speaking })
        // When the last reply ends: `state` changes next as it does.
        let ended = Moment()
        withObservationTracking {
            _ = loop.state
        } onChange: {
            MainActor.assumeIsolated { ended.at = .now }
        }

        try #require(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: true),
            .activate(.speaking, pausingOtherAudio: true),
            .deactivate,
            .activate(.idle, pausingOtherAudio: true),
        ])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(try outputEngine(on: bed).isRunning)
        // Not the instant the reply ended, so one that follows closely finds it turned down.
        let idledAt = try #require(idled.at)
        let endedAt = try #require(ended.at)
        #expect(endedAt.duration(to: idledAt) >= VoiceLoop.idleSessionDelay)
    }

    @Test func withPauseOtherAudioOffRepliesAndHoldsLeaveOtherAudioAlone() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, pausingOtherAudio: false)
        defer { loop.stop() }

        loop.speak("Hi.")
        #expect(await eventually { loop.state == .speaking })
        #expect(await eventually { loop.state == .listening(partial: "") })
        // A reply plays on the idle session, mixed with other audio.
        #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: false)])

        _ = try await press(loop, talkingOn: bed)
        loop.endTalking()
        #expect(await eventually { bed.sessionState == .idle })
        // Nothing was paused, so there is nothing to bring back with a deactivation.
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: false),
            .activate(.holding, pausingOtherAudio: false),
            .activate(.idle, pausingOtherAudio: false),
        ])
    }

    @Test func changingPauseOtherAudioDuringAHoldStillGivesOtherAudioBackWhenItEnds() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        _ = try await press(loop, talkingOn: bed)

        loop.pausesOtherAudio = false
        loop.endTalking()

        // The stop cue plays on the session as the hold set it up, and then other apps get
        // back the audio the hold paused: the new setting applies from the next hold.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: true),
            .activate(.holding, pausingOtherAudio: true),
            .deactivate,
            .activate(.idle, pausingOtherAudio: false),
        ])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(try outputEngine(on: bed).isRunning)
    }

    @Test func aHoldThatLeavesOtherAudioAloneRightAfterAReplyThatTurnedItDownStillGivesItBack() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        loop.speak(longReply)
        try #require(await eventually { bed.audio.playedFrames > 0 })
        #expect(bed.sessionState == .speaking)

        // The setting is turned off, and the button pressed over the reply.
        loop.pausesOtherAudio = false
        _ = try await press(loop, talkingOn: bed)
        loop.endTalking()

        // The hold's session mixes, changed in place, so what the reply turned down is still
        // down until the deactivation that follows the hold.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: true),
            .activate(.speaking, pausingOtherAudio: true),
            .activate(.holding, pausingOtherAudio: false),
            .deactivate,
            .activate(.idle, pausingOtherAudio: false),
        ])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
    }

    @Test func aPressDuringTheFallingTapsOfAHoldTakesUpPauseOtherAudioTurnedOnMeanwhile() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true, pausingOtherAudio: false)
        defer { loop.stop() }
        _ = try await press(loop, talkingOn: bed)
        // The test renders, to hold the stop cue at its start.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        loop.pausesOtherAudio = true
        loop.endTalking()
        bed.audio.render(passes: 1)
        try #require(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        try await settle()
        // The falling taps are still to play, on the session of the hold, which mixed.
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: false),
            .activate(.holding, pausingOtherAudio: false),
        ])

        loop.beginTalking()

        // The session is still set up for a hold, but not for this one: it now pauses other
        // audio, changed in place.
        try #require(await eventually { microphoneEngines(on: bed).last?.isRunning == true })
        #expect(bed.sessionCalls == [
            .activate(.idle, pausingOtherAudio: false),
            .activate(.holding, pausingOtherAudio: false),
            .activate(.holding, pausingOtherAudio: true),
        ])
        // And other apps get their audio back once it has ended.
        bed.audio.rendersAutomatically = true
        loop.endTalking()
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls.suffix(2) == [.deactivate, .activate(.idle, pausingOtherAudio: true)])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(try outputEngine(on: bed).isRunning)
    }

    @Test func aCueDuringAReplyLeavesItsSessionAloneThoughPauseOtherAudioWasTurnedOffMeanwhile() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        loop.speak(longReply)
        try #require(await eventually { bed.audio.playedFrames > 0 })
        let duringTheReply: [VoiceTestBed.SessionCall] = [
            .activate(.idle, pausingOtherAudio: true),
            .activate(.speaking, pausingOtherAudio: true),
        ]
        #expect(bed.sessionCalls == duringTheReply)

        // The setting is turned off, and the bot reacts to a message, while the reply is said.
        loop.pausesOtherAudio = false
        #expect(loop.play(.reaction))

        // Making the output ready for the chime doesn't take the new setting for the reply's:
        // the session isn't given up, nor the engine paused, in the middle of it.
        #expect(bed.sessionCalls == duringTheReply)
        #expect(engine.isRunning)
        #expect(loop.state == .speaking)
        // The reply is said once, to its end, and then other apps get back what it turned
        // down. The setting applies from the next reply.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.systemVoiceTexts == [longReply])
        #expect(bed.sessionCalls == duringTheReply + [.deactivate, .activate(.idle, pausingOtherAudio: false)])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        loop.speak("Hi.")
        #expect(await eventually { bed.systemVoiceTexts == [longReply, "Hi."] })
        #expect(bed.sessionCalls.count == duringTheReply.count + 2)
    }

    @Test(arguments: [false, true])
    func aReplyRefusedAsTheOutputStopsUnderTheWorkingTapsStillGivesOtherAudioBack(
        refusedBeforeTheStop: Bool
    ) async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        _ = try await press(loop, talkingOn: bed)
        // The bot starts typing during the hold, so its taps follow the falling taps.
        loop.isAgentWorking = true
        // The test renders, to stop between the two.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        loop.endTalking()
        bed.audio.render(passes: 1)
        try #require(await eventually { bed.startedRecognizer?.isCancelled == true })
        try #require(await eventually { loop.hasPlayedWorkingCue })
        // Five passes of 85 ms: the falling taps, 170 ms, have played, and the working taps
        // after them, 300 ms after a wait of 100 ms, are still playing.
        bed.audio.render(passes: 5)
        try await settle()
        #expect(bed.sessionState == .holding)

        // From here on iOS refuses every change to the session.
        bed.sessionActivationError = TestFailure()
        if refusedBeforeTheStop {
            // A reply arrives, which iOS refuses, while the taps still play: they keep the
            // hold's session for as long as they do.
            loop.speak("Done.")
            #expect(bed.refusedSessionActivations == 1)
            #expect(bed.sessionCalls.last == .activate(.holding, pausingOtherAudio: true))
            #expect(loop.hasPlayedWorkingCue)
            // Then the hardware changes under them: the engine stops, and says so.
            engine.stop()
            postConfigurationChange(for: engine)
        } else {
            // The hardware changes under the working taps: the engine has stopped, and
            // nothing has told the loop yet when a reply arrives, which iOS refuses.
            engine.stop()
            loop.speak("Done.")
        }

        // The taps can't finish on a stopped engine, and nothing will start it for them on a
        // session iOS refused. They don't keep the hold's session: it is given up, with no
        // engine running, so other apps' audio comes back.
        try #require(await eventually { bed.sessionCalls.last == .deactivate })
        #expect(bed.refusedSessionActivations == 2)
        #expect(bed.sessionState == nil)
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(bed.systemVoiceTexts.isEmpty)
        // The taps are owed again.
        #expect(!loop.hasPlayedWorkingCue)

        if !refusedBeforeTheStop {
            // Hearing of the stop only now changes nothing.
            postConfigurationChange(for: engine)
        }
        try await settle()
        #expect(bed.sessionCalls.last == .deactivate)
        #expect(bed.refusedSessionActivations == 2)
        #expect(bed.systemVoiceTexts.isEmpty)
        #expect(loop.canTalk)

        // The reply stayed queued, and is said once the session can be had again. The taps
        // play after the replies.
        bed.sessionActivationError = nil
        bed.audio.rendersAutomatically = true
        loop.speak("Two.")
        #expect(await eventually { bed.systemVoiceTexts == ["Done.", "Two."] })
        #expect(engine.isRunning)
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await eventually { loop.hasPlayedWorkingCue })
        #expect(await eventually { bed.sessionState == .idle })
    }

    @Test func aReplyTheSessionRefusesAfterAHoldGivesOtherAudioBackAndIsSaidLater() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        _ = try await press(loop, talkingOn: bed)
        loop.speak("Done.")
        // The test renders, so the release is over before the stop cue ends.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        // From here on iOS refuses every change to the session, as when another app has it.
        bed.sessionActivationError = TestFailure()

        loop.endTalking()
        bed.audio.render(passes: 1)
        try #require(await eventually { bed.startedRecognizer?.isCancelled == true })
        // The stop cue plays on the hold's session, and then the reply's is refused.
        bed.audio.render(passes: 12)

        // Nothing plays, so the session is given up: other apps get back what the hold paused.
        try #require(await eventually { bed.sessionCalls.last == .deactivate })
        #expect(bed.sessionState == nil)
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(bed.systemVoiceTexts.isEmpty)
        #expect(loop.state == .listening(partial: ""))
        #expect(loop.canTalk)

        // The reply stayed queued, and is said once the session can be had again.
        bed.sessionActivationError = nil
        bed.audio.rendersAutomatically = true
        loop.speak("Two.")
        #expect(await eventually { bed.systemVoiceTexts == ["Done.", "Two."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(await eventually { bed.sessionState == .idle })
    }

    @Test(arguments: [false, true])
    func aHoldThatLeftOtherAudioAloneGivesItsSessionUpWhenGoingBackToIdleIsRefused(
        soundCues: Bool
    ) async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: soundCues, pausingOtherAudio: false)
        defer { loop.stop() }
        let output = try outputEngine(on: bed)
        _ = try await press(loop, talkingOn: bed)
        #expect(bed.sessionCalls.last == .activate(.holding, pausingOtherAudio: false))
        // From the release on iOS refuses every change to the session.
        bed.sessionActivationError = TestFailure()
        loop.endTalking()

        // Nothing was paused, so going back to idle is a change in place, with no deactivation
        // before it. Refused, it would leave the hold's session, which can record: it is given
        // up instead, with neither the microphone nor the output running.
        try #require(await eventually { bed.sessionCalls.last == .deactivate })
        #expect(bed.refusedSessionActivations == 1)
        #expect(bed.sessionState == nil)
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        // And it is left that way: nothing tries again by itself.
        try await settle()
        #expect(bed.sessionCalls.last == .deactivate)
        #expect(bed.refusedSessionActivations == 1)
        #expect(loop.canTalk)

        // The next press sets the session up again and records, and going back to idle after
        // it is the change in place it always is.
        bed.sessionActivationError = nil
        _ = try await press(loop, talkingOn: bed)
        #expect(bed.sessionState == .holding)
        #expect(output.isRunning)
        loop.endTalking()
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls.suffix(3) == [
            .deactivate,
            .activate(.holding, pausingOtherAudio: false),
            .activate(.idle, pausingOtherAudio: false),
        ])
        #expect(output.isRunning)
    }

    #if os(iOS)
    @Test(arguments: [false, true])
    func stoppingSpeechWhileAReplySiriRefusedWaitsToTryAgainStillGivesOtherAudioBack(
        byPreviewingNothing: Bool
    ) async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        _ = try await press(loop, talkingOn: bed)
        // The bot starts typing during the hold, so its taps follow the falling taps.
        loop.isAgentWorking = true
        // The test renders, to stop between the two.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        loop.endTalking()
        bed.audio.render(passes: 1)
        try #require(await eventually { bed.startedRecognizer?.isCancelled == true })
        try #require(await eventually { loop.hasPlayedWorkingCue })
        // Five passes of 85 ms: the falling taps have played, and the working taps after them
        // are still playing, on the hold's session.
        bed.audio.render(passes: 5)
        try await settle()
        #expect(bed.sessionState == .holding)

        // Siri still has the audio: iOS refuses the reply's session, and the loop means to try
        // again in a moment. Until then the session is left as it is.
        bed.sessionActivationError = NSError(
            domain: NSOSStatusErrorDomain,
            code: AVAudioSession.ErrorCode.siriIsRecording.rawValue
        )
        loop.speak("Done.")
        #expect(bed.refusedSessionActivations == 1)
        // The hardware changes under the taps: the engine stops, and says so. The taps are
        // lost, and the session is still left to the reply's next try.
        engine.stop()
        postConfigurationChange(for: engine)
        try #require(await eventually { !loop.hasPlayedWorkingCue })
        // Nothing has given the hold's session up yet: what does, below, is the stopping. (The
        // reply's tries run out after three quarters of a second, and the last one would.)
        try #require(bed.sessionState == .holding)
        // The bot is done typing, so no taps play again, and the reply is dropped before its
        // next try: by stopping, or by a preview, here one with nothing to say.
        loop.isAgentWorking = false
        if byPreviewingNothing {
            loop.preview("")
        } else {
            loop.stopSpeaking()
        }

        // Nothing is left to send the session back to idle, so stopping does: other apps get
        // back what the hold paused, at once.
        #expect(bed.sessionCalls.last == .deactivate)
        #expect(bed.sessionState == nil)
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        // The reply's next try never comes, and nothing is said.
        let refused = bed.refusedSessionActivations
        try await settle(.milliseconds(400))
        #expect(bed.refusedSessionActivations == refused)
        #expect(bed.sessionCalls.last == .deactivate)
        #expect(bed.systemVoiceTexts.isEmpty)
        #expect(loop.canTalk)

        // The next reply sets the session up again.
        bed.sessionActivationError = nil
        bed.audio.rendersAutomatically = true
        loop.speak("Two.")
        #expect(await eventually { bed.systemVoiceTexts == ["Two."] })
        #expect(engine.isRunning)
    }
    #endif

    @Test func whenTheOutputCannotStartAgainDuringTheStopCueOtherAudioStillComesBack() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        _ = try await press(loop, talkingOn: bed)
        // The test renders, to hold the stop cue at its start.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        loop.endTalking()
        bed.audio.render(passes: 1)
        try #require(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        #expect(bed.sessionState == .holding)

        // The hardware changes under the cue in a way the engine can't follow.
        try bed.audio.breakEngine(engine)
        postConfigurationChange(for: engine)

        // The cue is lost, but the hold's session doesn't stay: other apps' audio comes back.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionCalls.suffix(2) == [.deactivate, .activate(.idle, pausingOtherAudio: true)])
        #expect(bed.sessionDeactivationsWhileRunning == 0)
        #expect(loop.canTalk)
        #expect(loop.state == .listening(partial: ""))
    }

    @Test func aSessionRefusedAsPushToTalkOpensIsSetUpByTheNextReply() async throws {
        let bed = VoiceTestBed()
        // A call has the audio as the sheet opens.
        bed.sessionActivationError = TestFailure()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.canTalk)
        #expect(bed.sessionState == nil)
        #expect(bed.audio.engines.allSatisfy { !$0.isRunning })
        // A reply meanwhile waits.
        loop.speak("One.")
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.systemVoiceTexts.isEmpty)

        bed.sessionActivationError = nil
        loop.speak("Two.")

        #expect(await eventually { bed.systemVoiceTexts == ["One.", "Two."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
        #expect(bed.audio.engines.count == 1)
    }

    @Test func aReplyCutOffWhenTheOutputEngineStopsItselfIsSaidAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        loop.speak(longReply)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        let engine = try outputEngine(on: bed)

        // As when AirPods connect while it plays.
        engine.stop()
        postConfigurationChange(for: engine)

        #expect(await eventually { bed.systemVoiceTexts == [longReply, longReply] })
        #expect(engine.isRunning)
        #expect(await eventually { loop.state == .listening(partial: "") })
        // The same engine, and nothing recorded.
        #expect(bed.audio.engines.count == 1)
        #expect(bed.startedRecognizer == nil)
    }

    @Test func aReplyAStoppedOutputEngineGivesBackIsNotTakenForPlayed() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        loop.speak(longReply)
        loop.speak("Next.")
        #expect(await eventually { bed.audio.playedFrames > 0 })
        let engine = try outputEngine(on: bed)

        // The engine stops under the reply, and nothing has told the loop yet.
        engine.stop()
        try await settle()

        // The reply isn't over, so the next one doesn't start on an engine that can't play.
        #expect(loop.state == .speaking)
        #expect(bed.systemVoiceTexts == [longReply])

        // Once the loop hears of the stop, the engine starts again and the reply starts over.
        postConfigurationChange(for: engine)
        #expect(await eventually { bed.systemVoiceTexts == [longReply, longReply, "Next."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
    }

    @Test func afterTheSystemsAudioServicesRestartPushToTalkBuildsItsOutputAgain() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        loop.speak(longReply)
        #expect(await eventually { bed.audio.playedFrames > 0 })
        let first = try outputEngine(on: bed)

        loop.mediaServicesWereReset()

        #expect(!first.isRunning)
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.last?.isRunning == true)
        #expect(loop.canTalk)
        // The reply it cut off starts over on the new engine.
        #expect(await eventually { bed.systemVoiceTexts == [longReply, longReply] })
        #expect(await eventually { loop.state == .listening(partial: "") })
    }

    @Test func theStartCuePlaysBeforeTheRecordingBeginsAndIsNotInIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        // Loud in every frame, so the recording shows exactly where it began.
        bed.audio.voiceNeverPauses = true
        bed.audio.isVoicePresent = true
        // The test renders, so it knows how far the cue has got.
        bed.audio.rendersAutomatically = false

        loop.beginTalking()
        try #require(await eventually { bed.startedRecognizer != nil })
        let recognizer = try #require(bed.startedRecognizer)
        // Up to the pass the cue starts sounding in, `VoiceLoop.pressCueDelay` after the press:
        // part of the cue has played, and the microphone has delivered buffers.
        for _ in 0..<8 where bed.audio.playedFrames == 0 {
            bed.audio.render(passes: 1)
        }
        try #require(bed.audio.playedFrames > 0)
        try #require(await eventually { recognizer.heardFrames > 0 })
        try await settle()
        let heardDuringTheCue = recognizer.heardFrames

        // The recording hasn't begun: the recognizer got that buffer as silence.
        #expect(bed.audio.playedFrames > 0)
        #expect(loop.isTalking)
        #expect(!loop.hasRunningPipeline)
        #expect(recognizer.soundHeard == nil)

        // The rest of the cue.
        bed.audio.render(passes: 3)
        try #require(await eventually { loop.hasRunningPipeline })
        bed.audio.rendersAutomatically = true
        try #require(await eventually { recognizer.soundHeard != nil })
        let heard = try #require(recognizer.soundHeard)
        #expect(heard.lowerBound >= Double(heardDuringTheCue) / recognizer.audioFormat.sampleRate)
        let cue = soundingFrames(of: .listeningStarted)
        #expect(abs(bed.audio.playedFrames - cue) <= cue / 10)
        loop.endTalking()
    }

    @Test func withoutCuesTheRecordingBeginsAtThePress() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        bed.audio.voiceNeverPauses = true

        let (_, held) = try await press(loop, talkingOn: bed)

        // The microphone's first buffer is in the recording.
        #expect(held.lowerBound < 0.1)
        #expect(bed.audio.playedFrames == 0)
        loop.endTalking()
    }

    @Test func theStopCuePlaysOnceTheMicrophoneIsOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        _ = try await press(loop, talkingOn: bed)
        let microphone = try #require(bed.audio.engines.last)
        bed.audio.rendersAutomatically = false
        let played = bed.audio.playedFrames

        loop.endTalking()
        // The pass in which the microphone delivers its last audio. No cue sounds in it.
        bed.audio.render(passes: 1)
        #expect(bed.audio.playedFrames == played)
        try #require(await eventually { !microphone.isRunning })

        bed.audio.render(passes: 12)
        #expect(playedOneStopCue(on: bed, since: played))
        bed.audio.rendersAutomatically = true
    }

    @Test func aHoldPlaysTheRisingTapsBeforeItAndTheFallingTapsAfter() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)

        _ = try await press(loop, talkingOn: bed)
        let pressed = bed.audio.output(of: engine)
        let startCue = try #require(pressed.firstIndex { abs($0) >= 0.001 })
        #expect(risesInPitch(pressed, from: startCue))

        let releasedAt = bed.audio.output(of: engine).count
        loop.endTalking()
        // The stop cue is scheduled as the microphone goes off.
        #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        #expect(await cuesPlayOut(on: bed))

        let released = bed.audio.output(of: engine)
        let stopCue = try #require(released[releasedAt...].firstIndex { abs($0) >= 0.001 })
        #expect(fallsInPitch(released, from: stopCue))
        let expected = soundingFrames(of: .listeningStarted) + soundingFrames(of: .listeningStopped)
        #expect(abs(bed.audio.playedFrames - expected) <= expected / 10)
        // Once the stop cue has played, other apps' audio comes back.
        #expect(await eventually { bed.sessionState == .idle })
        #expect(bed.sessionDeactivationsWhileRunning == 0)
    }

    @Test func aReleaseBeforeTheStartCueHasPlayedCutsItOffAndRecordsNothing() async throws {
        let bed = VoiceTestBed()
        // Short passes, so one ends in the silence between the cue's first two taps (30 ms
        // long, 70 ms apart) and the cue is cut off there, with nothing left to die away.
        bed.audio.framesPerPass = 2048
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        bed.audio.voiceNeverPauses = true
        bed.audio.isVoicePresent = true
        bed.audio.rendersAutomatically = false

        // Touched long enough ago that the cue is due at once, so the passes line up with it.
        loop.beginTalking(pressedAt: uptime(secondsAgo: 1))
        try #require(await eventually { bed.startedRecognizer != nil })
        let recognizer = try #require(bed.startedRecognizer)
        // The cue's first tap.
        bed.audio.render(passes: 1)
        let played = bed.audio.playedFrames
        #expect(played > 0)
        loop.endTalking()

        #expect(!loop.isTalking)
        #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        #expect(await eventually { recognizer.isCancelled })
        // Only the stop cue follows: the rest of the start cue never sounds.
        bed.audio.render(passes: 12)
        #expect(playedOneStopCue(on: bed, since: played))
        bed.audio.rendersAutomatically = true
        try await settle()
        #expect(recognizer.soundHeard == nil)
        #expect(sent.texts.isEmpty)
        #expect(loop.canTalk)
    }

    @Test func aSessionChangeThatStopsTheOutputEngineRestartsItAndTheStartCueWaitsForIt() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        // As the iPhone's engine can when the session's category changes under it.
        bed.whenSessionActivates = { state in
            guard state == .holding else { return }
            engine.stop()
            postConfigurationChange(for: engine)
        }
        // Nothing renders between the press and the cue being scheduled.
        bed.audio.rendersAutomatically = false
        let pressedAt = bed.audio.output(of: engine).count

        loop.beginTalking()
        try #require(await eventually { bed.startedRecognizer != nil })
        #expect(engine.isRunning)
        bed.audio.rendersAutomatically = true
        try #require(await eventually { loop.hasRunningPipeline })

        // On an engine that has only just started, the cue waits for its output.
        #expect(startCueSounds(in: bed.audio.output(of: engine), waitingFrom: pressedAt))
        let cue = soundingFrames(of: .listeningStarted)
        #expect(abs(bed.audio.playedFrames - cue) <= cue / 10)
        loop.endTalking()
    }

    @Test func theStartCueSoundsThePressDelayAfterTheTouch() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        // Nothing renders between the touch and the cue being scheduled.
        bed.audio.rendersAutomatically = false
        let touchedAt = bed.audio.output(of: engine).count
        let touched = mach_absolute_time()

        loop.beginTalking(pressedAt: AVAudioTime.seconds(forHostTime: touched))
        // The cue is scheduled in the step that changes the session.
        try #require(await eventually { bed.sessionState == .holding })
        let scheduled = mach_absolute_time()
        bed.audio.rendersAutomatically = true
        try #require(await eventually { loop.hasRunningPipeline })

        // The delay after the touch, less what had gone by on the clock when it was scheduled.
        // The offline engine renders far faster than the clock, so the wait on the output
        // shows the silence the loop put ahead of the cue.
        let output = bed.audio.output(of: engine)
        let firstSound = try #require(output[touchedAt...].firstIndex { abs($0) >= 0.001 })
        let wait = Double(firstSound - touchedAt) / 48_000
        let delay = VoiceLoop.pressCueDelay / .seconds(1)
        #expect(wait <= delay + 0.001)
        #expect(wait >= delay - AVAudioTime.seconds(forHostTime: scheduled - touched) - 0.001)
        #expect(risesInPitch(output, from: firstSound))
        loop.endTalking()
    }

    @Test func aStartCueTheOutputEngineStopsUnderAsTheMicrophoneStartsPlaysAgainInFull() async throws {
        let bed = VoiceTestBed()
        bed.audio.recordsOutput = true
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let engine = try outputEngine(on: bed)
        bed.audio.isVoicePresent = true
        bed.audio.voiceNeverPauses = true
        // As the iPhone's output can when the microphone engine starts, while the cue waits
        // on the player.
        bed.whenRecognizerStarts = {
            bed.whenRecognizerStarts = {}
            engine.stop()
            postConfigurationChange(for: engine)
        }
        bed.audio.rendersAutomatically = false

        loop.beginTalking()

        try #require(await eventually { engine.isRunning && bed.startedRecognizer != nil })
        // Nothing of the cue had played: the engine stopped during its wait.
        #expect(bed.audio.playedFrames == 0)
        let restartedAt = bed.audio.output(of: engine).count
        bed.audio.rendersAutomatically = true
        try #require(await eventually { loop.hasRunningPipeline })

        // Played again from the start once the engine runs, after its output's wait, once.
        #expect(startCueSounds(in: bed.audio.output(of: engine), waitingFrom: restartedAt))
        let cue = soundingFrames(of: .listeningStarted)
        #expect(abs(bed.audio.playedFrames - cue) <= cue / 10)
        // The recording begins after it.
        try #require(await eventually { bed.startedRecognizer?.soundHeard != nil })
        loop.endTalking()
    }

    @Test func aCuePlaysBetweenHoldsAndWithAReplyButNotDuringAHold() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let chime = soundingFrames(of: .reaction)

        // Between holds, on the idle session: other apps' audio carries on under it.
        #expect(loop.play(.reaction))
        #expect(await cuesPlayOut(on: bed))
        #expect(abs(bed.audio.playedFrames - chime) <= chime / 10)
        #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: true)])

        // Not while the button is held: nothing sounds while the microphone is open.
        _ = try await press(loop, talkingOn: bed)
        let playedWhileHeld = bed.audio.playedFrames
        #expect(!loop.play(.reaction))
        #expect(await renderPassesGoBy(20, on: bed))
        #expect(bed.audio.playedFrames == playedWhileHeld)
        loop.endTalking()
        #expect(await eventually { bed.sessionState == .idle })

        // With a reply, which starts once the hold's last result is in.
        loop.speak(longReply)
        try #require(await eventually { loop.state == .speaking })
        #expect(loop.play(.reaction))
        #expect(await eventually { loop.state == .listening(partial: "") })
    }

    @Test func withSoundCuesOffNoCuePlays() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }

        #expect(!loop.play(.reaction))
        _ = try await press(loop, talkingOn: bed)
        loop.endTalking()
        #expect(await eventually { bed.sessionState == .idle })
        #expect(await renderPassesGoBy(20, on: bed))

        #expect(bed.audio.playedFrames == 0)
    }

    @Test func theWorkingTapsPlayBetweenHoldsAndWaitForAHoldToEnd() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let taps = soundingFrames(of: .agentWorking)

        // Between holds they play at once.
        loop.isAgentWorking = true
        #expect(loop.hasPlayedWorkingCue)
        #expect(await cuesPlayOut(on: bed))
        #expect(abs(bed.audio.playedFrames - taps) <= taps / 10)
        loop.isAgentWorking = false

        // During a hold they wait, and play after its stop cue.
        _ = try await press(loop, talkingOn: bed)
        let playedWhileHeld = bed.audio.playedFrames
        loop.isAgentWorking = true
        #expect(!loop.hasPlayedWorkingCue)
        #expect(await renderPassesGoBy(20, on: bed))
        #expect(bed.audio.playedFrames == playedWhileHeld)

        loop.endTalking()

        #expect(await eventually { loop.hasPlayedWorkingCue })
        #expect(await cuesPlayOut(on: bed))
        let expected = soundingFrames(of: .listeningStopped) + taps
        #expect(abs(bed.audio.playedFrames - playedWhileHeld - expected) <= expected / 10)
    }

    @Test func aReplyThatArrivedDuringTheHoldWaitsForTheStopCue() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        _ = try await press(loop, talkingOn: bed)
        loop.speak("Done.")
        // The test renders, to hold the stop cue at its start.
        bed.audio.rendersAutomatically = false
        let played = bed.audio.playedFrames

        loop.endTalking()
        // The microphone's last audio, and then the release finishes with nothing heard.
        bed.audio.render(passes: 1)
        try #require(await eventually { bed.startedRecognizer?.isCancelled == true })
        try await settle()
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.systemVoiceTexts.isEmpty)

        // Render only the cue. Its end starts the reply.
        bed.audio.render(passes: 12)
        try #require(await eventually { loop.state == .speaking })
        #expect(playedOneStopCue(on: bed, since: played))
        #expect(bed.systemVoiceTexts == ["Done."])
        let afterCue = bed.audio.playedFrames
        bed.audio.rendersAutomatically = true
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > afterCue)
    }

    @Test func aReplyWaitsForTheStopCueWhenTheRecognizerGaveUpAsTheHoldWasReleased() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let (recognizer, _) = try await press(loop, talkingOn: bed)
        let microphone = try #require(microphoneEngines(on: bed).last)
        loop.speak("Done.")
        // Nothing renders from here on: the release waits for its last audio, which gives the
        // recognizer time to give up first, and the stop cue can't finish.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }

        loop.endTalking()
        recognizer.endResults()

        // The recording closes with its results already over, and the stop cue is scheduled.
        try #require(await eventually { !microphone.isRunning })
        try await settle()
        // The reply waits for the cue: the two never sound together.
        #expect(bed.systemVoiceTexts.isEmpty)
        #expect(loop.state == .listening(partial: ""))

        bed.audio.rendersAutomatically = true
        #expect(await eventually { bed.systemVoiceTexts == ["Done."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
    }

    @Test func theWorkingTapsPlayAsPushToTalkOpensIfTheAgentIsAlreadyWorking() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        loop.isPushToTalk = true
        // The bot is typing before the sheet opens.
        loop.isAgentWorking = true
        #expect(!loop.hasPlayedWorkingCue)

        try await loop.start()
        defer { loop.stop() }

        #expect(loop.hasPlayedWorkingCue)
        #expect(await cuesPlayOut(on: bed))
        let taps = soundingFrames(of: .agentWorking)
        #expect(abs(bed.audio.playedFrames - taps) <= taps / 10)
    }

    @Test func workingTapsCutOffWhenTheAudioServicesRestartPlayAgainInFull() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        // Nothing renders, so the taps haven't sounded when the services restart.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        loop.isAgentWorking = true
        #expect(loop.hasPlayedWorkingCue)

        loop.mediaServicesWereReset()

        // They play on the output built afresh.
        #expect(loop.hasPlayedWorkingCue)
        #expect(bed.audio.engines.count == 2)
        bed.audio.rendersAutomatically = true
        #expect(await cuesPlayOut(on: bed))
        let taps = soundingFrames(of: .agentWorking)
        #expect(abs(bed.audio.playedFrames - taps) <= taps / 10)
    }

    @Test func aDeviceChangeCancelsOnlyTheHoldAndPlaysTheStopCue() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        let first = try await press(loop, talkingOn: bed)
        first.recognizer.hear("Never mind.", over: first.held, isFinal: true)
        #expect(await eventually { loop.state == .listening(partial: "Never mind.") })
        let played = bed.audio.playedFrames

        // AirPods connect.
        bed.reportRouteChange(isDeviceChange: true, from: builtIn, to: airPods)

        #expect(await eventually { !loop.isTalking })
        #expect(loop.state == .listening(partial: ""))
        #expect(loop.canTalk)
        #expect(!loop.hasRunningPipeline)
        #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
        #expect(await cuesPlayOut(on: bed))
        #expect(playedOneStopCue(on: bed, since: played))
        #expect(try outputEngine(on: bed).isRunning)
        try await settle()
        #expect(sent.texts.isEmpty)

        // A new hold must observe the new devices, including the Mac's default-device poll.
        bed.audioDevices = airPods
        _ = try await press(loop, talkingOn: bed)
        bed.audioDevices = builtIn
        #if os(iOS)
        bed.reportRouteChange(isDeviceChange: true, from: airPods, to: builtIn)
        #endif
        try #require(await eventually { !loop.isTalking })
        #expect(loop.canTalk)
        #expect(!loop.hasRunningPipeline)
        #expect(await eventually { microphoneEngines(on: bed).allSatisfy { !$0.isRunning } })
    }

    @Test func aDeviceChangeBetweenHoldsChangesNothing() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed, soundCues: true)
        defer { loop.stop() }

        bed.reportRouteChange(isDeviceChange: true, from: builtIn, to: airPods)
        try await settle()

        // Nothing was recording, so there is nothing to stop, and no stop cue.
        #expect(loop.canTalk)
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.playedFrames == 0)
        #expect(try outputEngine(on: bed).isRunning)
        #expect(bed.sessionCalls == [.activate(.idle, pausingOtherAudio: true)])
    }

    @Test func devicesThatChangeWhileAPressWaitsForItsRecognizerAreTheOnesTheHoldRecordsThrough() async throws {
        let bed = VoiceTestBed()
        // The speech model is still installing: the recognizer made as the sheet opens isn't
        // ready when the button is pressed.
        let ready = ChangeFlag()
        defer { ready.isSet = true }
        bed.whenMakingRecognizer = {
            _ = await eventually(timeout: .seconds(30)) { ready.isSet }
        }
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        loop.beginTalking()
        try await settle()
        #expect(microphoneEngines(on: bed).isEmpty)

        // AirPods connect before there is a microphone, and it then starts on them.
        bed.audioDevices = airPods
        bed.audio.isVoicePresent = true
        ready.isSet = true
        try #require(await eventually { loop.hasRunningPipeline && bed.startedRecognizer?.soundHeard != nil })
        let recognizer = try #require(bed.startedRecognizer)

        // The Mac checks the devices every 100 ms. They are the ones the hold began on, so
        // it carries on, and is sent.
        try await settle(.milliseconds(400))
        #expect(loop.isTalking)
        #expect(loop.hasRunningPipeline)
        let held = try #require(recognizer.soundHeard)
        recognizer.hear("Hello.", over: held, isFinal: true)
        loop.endTalking()
        #expect(await eventually { sent.texts == ["Hello."] })
    }

    #if os(macOS)
    @Test func newDefaultDevicesCancelAHoldOnTheMacWhileItsRecognizerIsStillStarting() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        let sent = UtteranceLog(loop)
        // The recognizer takes its time to start. The microphone records meanwhile.
        let started = ChangeFlag()
        defer { started.isSet = true }
        bed.whenRecognizerStarts = {
            bed.whenRecognizerStarts = {}
            _ = await eventually(timeout: .seconds(30)) { started.isSet }
        }
        bed.audio.isVoicePresent = true
        loop.beginTalking()
        try #require(await eventually { loop.hasRunningPipeline })
        let microphone = try #require(microphoneEngines(on: bed).last)
        #expect(microphone.isRunning)
        #expect(bed.startedRecognizer == nil)

        // AirPods become the default devices, with no notification to say so.
        bed.audioDevices = airPods

        // The devices are watched from when the microphone runs, not from when the recognizer
        // has started: the hold is cancelled, and nothing of it is sent.
        #expect(await eventually { !loop.isTalking })
        #expect(!loop.hasRunningPipeline)
        #expect(!microphone.isRunning)
        #expect(bed.startedRecognizer == nil)
        #expect(loop.canTalk)
        started.isSet = true
        try await settle()
        #expect(sent.texts.isEmpty)
        #expect(loop.state == .listening(partial: ""))
    }
    #endif

    @Test func aReplyQueuedDuringAHoldIsSaidAfterADeviceChangeCancelsIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await pushToTalkLoop(on: bed)
        defer { loop.stop() }
        _ = try await press(loop, talkingOn: bed)
        loop.speak("Done.")

        bed.reportRouteChange(isDeviceChange: true, from: builtIn, to: airPods)

        #expect(await eventually { bed.systemVoiceTexts == ["Done."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(!loop.isTalking)
    }
}

// MARK: - Voices

@Suite struct VoiceOptionTests {
    @MainActor
    @Test func availableSystemVoicesAreForTheCurrentLanguageBestQualityFirst() throws {
        let all = VoiceLoop.availableVoices()
        let voices = all.filter { $0.engine == .system }
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let systemDefault = AVSpeechSynthesisVoice(language: language)?.identifier

        #expect(!voices.isEmpty)
        #expect(Set(all.map(\.id)).count == all.count)
        // The system voices come first, then any Kokoro voices.
        #expect(Array(all.prefix(voices.count)) == voices)
        for option in voices {
            let voice = try #require(AVSpeechSynthesisVoice(identifier: option.id))
            #expect(voice.language == language)
            #expect(voice.name == option.name)
            #expect(!voice.voiceTraits.contains(.isNoveltyVoice))
        }
        #expect(voices.map(\.quality) == voices.map(\.quality).sorted(by: >))
        // Within a quality: the system's default voice first, then by name.
        for quality in Set(voices.map(\.quality)) {
            let group = voices.filter { $0.quality == quality }
            if group.contains(where: { $0.id == systemDefault }) {
                #expect(group.first?.id == systemDefault)
            }
            let names = group.filter { $0.id != systemDefault }.map(\.name)
            #expect(names == names.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        }
    }

    @Test func qualitiesOrderFromStandardToPremium() {
        #expect(VoiceOption.Quality.standard < .enhanced)
        #expect(VoiceOption.Quality.enhanced < .premium)
        let option = VoiceOption(id: "voice.id", name: "Ava", quality: .premium)
        #expect(option.id == "voice.id")
        #expect(option.name == "Ava")
        #expect(option.quality == .premium)
        #expect(option.engine == .system)
    }
}
