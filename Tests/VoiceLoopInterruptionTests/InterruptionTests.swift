// Audio-session interruptions (a phone call, Siri, another app's audio) only exist on iOS, and
// so does the code that handles them. These tests run on an iOS simulator:
//
//     xcodebuild test -scheme Winston-Package -destination "platform=iOS Simulator,name=<device>"
//
// They are a test target of their own because the voice loop listens for interruptions
// process-wide: a test that posts one would disturb every other loop running in the same
// process. Each test target runs in its own process.
#if os(iOS)
import AVFoundation
import Testing
import UIKit
import VoiceLoop
import VoiceLoopTestSupport

/// Posts what iOS posts when another app takes the audio session, or gives it back.
@MainActor
private func postInterruption(
    _ type: AVAudioSession.InterruptionType,
    options: AVAudioSession.InterruptionOptions = []
) {
    var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    if type == .ended {
        info[AVAudioSessionInterruptionOptionKey] = options.rawValue
    }
    NotificationCenter.default.post(
        name: AVAudioSession.interruptionNotification,
        object: AVAudioSession.sharedInstance(),
        userInfo: info
    )
}

/// Posts what iOS posts when the app comes back to the foreground.
@MainActor
private func postDidBecomeActive() {
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
}

@MainActor
private func startedLoop(on bed: VoiceTestBed) async throws -> VoiceLoop {
    let loop = bed.makeLoop()
    loop.pauseThreshold = .milliseconds(50)
    try await loop.start()
    return loop
}

/// Lets queued main-actor work run for a moment, before checking that something did NOT happen.
private func settle(_ duration: Duration = .milliseconds(250)) async throws {
    try await Task.sleep(for: duration)
}

/// A voice preview long enough to still be playing when a test interrupts it.
private let longPreview = "This is a long preview, with enough words to still be playing when a call comes in."

/// Previews `text` while the loop is off and waits until it has played. Returns how much sound
/// came out of the speaker.
@MainActor
private func framesPlayed(previewing text: String, by loop: VoiceLoop, on bed: VoiceTestBed) async throws -> Int {
    let before = bed.audio.playedFrames
    loop.preview(text)
    let engine = try #require(bed.audio.engines.last)
    #expect(await eventually { !engine.isRunning })
    return bed.audio.playedFrames - before
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct InterruptionTests {
    // Push-to-talk. The test bed stands in for its audio session (`bed.sessionCalls`), which
    // doesn't know of an interruption: iOS deactivates the real one without being asked.

    @Test(arguments: [true, false])
    func aPushToTalkReplyCutOffByAnInterruptionStartsOverAfterItWithoutRecording(pauses: Bool) async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        loop.pausesOtherAudio = pauses
        try await loop.start()
        defer { loop.stop() }
        loop.speak(longPreview)
        loop.speak("Next.")
        let engine = try #require(bed.audio.engines.first)
        // A reply turns other audio down only with the setting on.
        #expect(bed.sessionState == (pauses ? .speaking : .idle))

        postInterruption(.began)
        try #require(await eventually { loop.state == .listening(partial: "") })
        // iOS has taken the session: the engine stops, and nothing is asked of the session.
        #expect(!engine.isRunning)
        let callsWhenInterrupted = bed.sessionCalls
        try await settle()
        loop.speak("Last.")
        #expect(bed.sessionCalls == callsWhenInterrupted)
        #expect(bed.systemVoiceTexts == [longPreview])
        postInterruption(.ended, options: .shouldResume)

        #expect(await eventually { bed.systemVoiceTexts == [longPreview, longPreview, "Next.", "Last."] })
        #expect(await eventually { loop.state == .listening(partial: "") })
        // The same engine plays again, and nothing recorded.
        #expect(engine.isRunning)
        #expect(bed.audio.engines.count == 1)
        #expect(bed.startedRecognizer == nil)
        #expect(loop.canTalk)
    }

    @Test func aPushToTalkReplyStartsOnceSiriLetsGoWithoutAnInterruptionNotification() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        try await loop.start()
        defer { loop.stop() }

        // Siri still has the audio: the session refuses to be set up for a reply.
        bed.sessionActivationError = NSError(
            domain: NSOSStatusErrorDomain,
            code: AVAudioSession.ErrorCode.siriIsRecording.rawValue
        )
        loop.speak("Hello.")
        #expect(bed.systemVoiceTexts.isEmpty)
        #expect(bed.refusedSessionActivations == 1)
        bed.sessionActivationError = nil

        // It tries again a moment later, with no interruption's end to prompt it.
        #expect(await eventually { bed.systemVoiceTexts == ["Hello."] })
        #expect(bed.refusedSessionActivations == 1)
        #expect(bed.startedRecognizer == nil)
    }

    @Test func aLateInterruptionEndResumesPushToTalkRepliesAfterOneSharedSetOfRetries() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        try await loop.start()
        defer { loop.stop() }
        loop.handleInterruption(.began)
        bed.sessionActivationError = NSError(
            domain: NSOSStatusErrorDomain,
            code: AVAudioSession.ErrorCode.siriIsRecording.rawValue
        )
        loop.speak("One.")
        postDidBecomeActive()
        try #require(await eventually { bed.refusedSessionActivations > 0 })

        loop.speak("Two.")
        // The foreground's attempt to bring the output back, then the reply's first try and
        // its three retries: five in all, and the second reply adds none.
        try #require(await eventually { bed.refusedSessionActivations >= 5 })
        try await settle(.milliseconds(400))
        #expect(bed.refusedSessionActivations == 5)
        bed.sessionActivationError = nil
        postInterruption(.ended, options: .shouldResume)

        #expect(await eventually { bed.systemVoiceTexts == ["One.", "Two."] })
        #expect(bed.startedRecognizer == nil)
    }

    @Test func aPushToTalkHoldCancelledByAnInterruptionDoesNotRecordAgainByItself() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        try await loop.start()
        defer { loop.stop() }
        loop.beginTalking()
        // The recording begins while the recognizer is still starting.
        try #require(await eventually { loop.hasRunningPipeline && bed.startedRecognizer != nil })
        #expect(bed.sessionState == .holding)
        let recognizer = try #require(bed.startedRecognizer)
        let microphone = try #require(bed.audio.engines.last)

        loop.handleInterruption(.began)
        #expect(!loop.isTalking)
        #expect(!loop.hasRunningPipeline)
        #expect(!microphone.isRunning)
        loop.endTalking()
        loop.handleInterruption(.ended(shouldResume: true))
        try await settle()

        // The output is back, on a session that can't record, and the microphone stays off
        // until the next press.
        #expect(bed.audio.engines.count == 2)
        #expect(bed.audio.engines.first?.isRunning == true)
        #expect(!microphone.isRunning)
        #expect(bed.sessionState == .idle)
        #expect(bed.recognizers.filter(\.isStarted).count == 1)
        #expect(recognizer.isCancelled)
        #expect(loop.canTalk)
    }

    @Test func anInterruptionThatMayNotBeResumedDropsPushToTalksQueuedRepliesAndKeepsItReady() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.isPushToTalk = true
        try await loop.start()
        defer { loop.stop() }
        loop.speak(longPreview)

        loop.handleInterruption(.began)
        loop.handleInterruption(.ended(shouldResume: false))
        try await settle()

        // The reply isn't said again, and the output is ready for the next one.
        #expect(bed.systemVoiceTexts == [longPreview])
        #expect(loop.canTalk)
        #expect(bed.audio.engines.first?.isRunning == true)
        loop.speak("Next.")
        #expect(await eventually { bed.systemVoiceTexts == [longPreview, "Next."] })
    }

    @Test func pushToTalksWorkingTapsCutOffByAnInterruptionPlayAgainOnceItEnds() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop(soundCues: true)
        loop.isPushToTalk = true
        try await loop.start()
        defer { loop.stop() }
        // Nothing renders, so the taps haven't sounded when the call comes in.
        bed.audio.rendersAutomatically = false
        defer { bed.audio.rendersAutomatically = true }
        loop.isAgentWorking = true
        #expect(loop.hasPlayedWorkingCue)

        loop.handleInterruption(.began)
        // Cut off unheard, so they are owed again.
        #expect(!loop.hasPlayedWorkingCue)
        loop.handleInterruption(.ended(shouldResume: true))

        #expect(loop.hasPlayedWorkingCue)
        bed.audio.rendersAutomatically = true
        #expect(await cuesPlayOut(on: bed))
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func theLiveSessionIsSetUpForEachPushToTalkState() throws {
        let session = AVAudioSession.sharedInstance()
        let live = PushToTalkSession.live
        defer { try? live.deactivate() }

        // Idle only plays, mixed with other apps' audio.
        try live.activate(.idle, true)
        #expect(session.category == .playback)
        #expect(session.mode == .spokenAudio)
        #expect(session.categoryOptions.contains(.mixWithOthers))
        #expect(!session.categoryOptions.contains(.duckOthers))

        // A reply turns music down and pauses spoken audio, still without recording.
        try live.activate(.speaking, true)
        #expect(session.category == .playback)
        #expect(session.mode == .spokenAudio)
        #expect(session.categoryOptions.contains(.duckOthers))
        #expect(session.categoryOptions.contains(.interruptSpokenAudioAndMixWithOthers))
        // With "Pause Other Audio" off it leaves other audio alone.
        try live.activate(.speaking, false)
        #expect(session.category == .playback)
        #expect(!session.categoryOptions.contains(.duckOthers))

        // A hold records, through the speaker, with AirPods kept out of their hands-free
        // profile.
        try live.activate(.holding, true)
        #expect(session.category == .playAndRecord)
        #expect(session.mode == .default)
        #expect(session.categoryOptions.contains(.defaultToSpeaker))
        #expect(session.categoryOptions.contains(.allowBluetoothA2DP))
        #expect(!session.categoryOptions.contains(.allowBluetoothHFP))
        #expect(!session.categoryOptions.contains(.mixWithOthers))
        try live.activate(.holding, false)
        #expect(session.category == .playAndRecord)
        #expect(session.categoryOptions.contains(.mixWithOthers))
    }

    @Test func anInterruptionPausesListeningAndItsEndResumesIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        postInterruption(.began)

        // The engine is gone, but voice mode is still on: the loop shows it is listening.
        #expect(await eventually { bed.audio.engines.last?.isRunning == false })
        #expect(await eventually { bed.recognizer.isCancelled })
        #expect(loop.state == .listening(partial: ""))

        postInterruption(.ended, options: .shouldResume)

        #expect(await eventually { bed.recognizers.count == 2 && bed.recognizer.isStarted })
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.last?.isRunning == true)
    }

    @Test func anInterruptionThatMayNotBeResumedTurnsTheLoopOff() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)

        postInterruption(.began)
        #expect(await eventually { bed.audio.engines.last?.isRunning == false })
        postInterruption(.ended)

        #expect(await eventually { loop.state == .off })
        #expect(bed.recognizers.count == 1)
    }

    @Test func anInterruptionWhileOffIsIgnored() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()

        postInterruption(.began)
        postInterruption(.ended, options: .shouldResume)
        try await settle()

        #expect(loop.state == .off)
        #expect(bed.recognizers.isEmpty)
    }

    @Test func anEndWithoutABeginningChangesNothing() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        postInterruption(.ended, options: .shouldResume)
        try await settle()

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.recognizers.count == 1)
        #expect(bed.audio.engines.last?.isRunning == true)
    }

    @Test func aNotificationThatDoesNotSayWhatHappenedIsIgnored() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil)
        try await settle()

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.recognizers.count == 1)
        #expect(bed.audio.engines.last?.isRunning == true)
    }

    @Test func aReplyCutOffByAnInterruptionIsSpokenAfterIt() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        loop.speak("Hi there, how are you doing today?")
        #expect(await eventually { bed.audio.playedFrames > 0 })
        postInterruption(.began)
        #expect(await eventually { bed.audio.engines.last?.isRunning == false })
        #expect(loop.state == .listening(partial: ""))
        let playedBeforeInterruption = bed.audio.playedFrames

        postInterruption(.ended, options: .shouldResume)

        #expect(await eventually { bed.audio.engines.count == 2 && loop.state == .speaking })
        #expect(await eventually { bed.audio.playedFrames > playedBeforeInterruption })
    }

    @Test func anInterruptionDuringAStartAbandonsItUntilTheInterruptionEnds() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        defer { loop.stop() }
        bed.whenRequestingPermissions = {
            postInterruption(.began)
            // Long enough for the loop to hear of it while the permission request is pending.
            try? await Task.sleep(for: .milliseconds(100))
        }

        try await loop.start()

        // No engine was built, and voice mode is still on, waiting for the interruption to end.
        #expect(bed.audio.engines.isEmpty)
        #expect(loop.state == .listening(partial: ""))

        bed.whenRequestingPermissions = {}
        postInterruption(.ended, options: .shouldResume)

        #expect(await eventually { bed.recognizers.last?.isStarted == true })
        #expect(loop.state == .listening(partial: ""))
        #expect(bed.audio.engines.last?.isRunning == true)
    }

    @Test func whenTheEndOfAnInterruptionNeverComesReturningToTheAppResumes() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        postInterruption(.began)
        #expect(await eventually { bed.audio.engines.last?.isRunning == false })
        // A call that keeps the audio session: iOS never reports the interruption's end.
        postDidBecomeActive()

        #expect(await eventually { bed.recognizers.count == 2 && bed.recognizer.isStarted })
        #expect(loop.state == .listening(partial: ""))

        // The end arriving late changes nothing: the loop has already resumed.
        postInterruption(.ended, options: .shouldResume)
        try await settle()
        #expect(bed.recognizers.count == 2)
    }

    @Test func returningToTheAppWithNoInterruptionChangesNothing() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        postDidBecomeActive()
        try await settle()

        #expect(loop.state == .listening(partial: ""))
        #expect(bed.recognizers.count == 1)
    }

    @Test func aFailedRetryOnReturningToTheAppStillResumesWhenTheInterruptionEnds() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }

        postInterruption(.began)
        #expect(await eventually { bed.audio.engines.last?.isRunning == false })
        // Adam comes back mid-call: the retry can't start the engine yet.
        bed.engineError = AVAudioSessionStillBusy()
        postDidBecomeActive()
        #expect(await eventually { loop.state == .off })

        // A reply that arrives meanwhile is kept for the resume.
        loop.speak("Hi.")
        #expect(loop.state == .off)

        bed.engineError = nil
        postInterruption(.ended, options: .shouldResume)

        #expect(await eventually { loop.state == .speaking })
        #expect(await eventually { loop.state == .listening(partial: "") })
        #expect(bed.audio.playedFrames > 0)
    }

    @Test func anInterruptionEndsAVoicePreviewPlayingWhileOff() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        let wholePreview = try await framesPlayed(previewing: longPreview, by: loop, on: bed)
        let before = bed.audio.playedFrames
        loop.preview(longPreview)
        #expect(await eventually { bed.audio.playedFrames > before })
        let previewEngine = try #require(bed.audio.engines.last)

        // A call comes in. The test engine would render on through a pretend interruption, so
        // only the preview ending stops it.
        postInterruption(.began)

        #expect(await eventually { !previewEngine.isRunning })
        try await settle()
        // Cut off, not played to its end.
        #expect(bed.audio.playedFrames - before < wholePreview / 2)
        #expect(loop.state == .off)
        #expect(bed.recognizers.isEmpty)
    }

    // MARK: - The audio session
    //
    // In this suite because the session is process-wide too.

    @Test func aVoicePreviewWhileOffPlaysInASessionTheSilentSwitchDoesNotMute() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()

        loop.preview("Hi.")
        let session = AVAudioSession.sharedInstance()

        // Playback is the category the silent switch leaves alone. Other audio is turned down
        // while it plays, not stopped.
        #expect(session.category == .playback)
        #expect(session.mode == .spokenAudio)
        #expect(session.categoryOptions.contains(.duckOthers))
        #expect(await eventually { bed.audio.engines.last?.isRunning == false })
    }

    @Test func withVoiceProcessingTheSessionIsAVoiceChatThatPausesOtherAudio() async throws {
        let bed = VoiceTestBed()
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let session = AVAudioSession.sharedInstance()

        #expect(session.category == .playAndRecord)
        #expect(session.mode == .voiceChat)
        #expect(session.categoryOptions.contains(.defaultToSpeaker))
        #expect(!session.categoryOptions.contains(.mixWithOthers))
    }

    @Test func withoutVoiceProcessingTheSessionKeepsTheDefaultMode() async throws {
        let bed = VoiceTestBed()
        bed.hasVoiceProcessing = false
        let loop = try await startedLoop(on: bed)
        defer { loop.stop() }
        let session = AVAudioSession.sharedInstance()

        // Voice chat without voice processing would only lower the playback level.
        #expect(session.category == .playAndRecord)
        #expect(session.mode == .default)
    }

    @Test func withPauseOtherAudioOffTheSessionMixesWithOtherAudio() async throws {
        let bed = VoiceTestBed()
        let loop = bed.makeLoop()
        loop.pausesOtherAudio = false
        try await loop.start()
        defer { loop.stop() }
        let session = AVAudioSession.sharedInstance()
        #expect(session.categoryOptions.contains(.mixWithOthers))

        // Turned back on while listening: the engine is rebuilt and the session interrupts again.
        loop.pausesOtherAudio = true

        #expect(await eventually { bed.recognizers.count == 2 && bed.recognizer.isStarted })
        #expect(!session.categoryOptions.contains(.mixWithOthers))
        #expect(loop.state == .listening(partial: ""))
    }
}

/// Stands for the engine failing to start while another app still holds the audio session.
private struct AVAudioSessionStillBusy: Error {}
#endif
