import Foundation
import Testing
import TelegramLink
import TelegramLinkTestSupport
import VoiceLoop
import VoiceLoopTestSupport
import WinstonCore
#if os(iOS)
import AVFAudio
#endif

// The real `VoiceLoop` on a `VoiceTestBed`: replies are spoken by the real synthesizer into an
// offline audio engine, and `bed.audio.playedFrames` is how much sound came out of the speaker.
// Speech takes real time, so the replies spoken here are short.

/// AirPods, as the iOS route names them during a call: microphone and output both.
private let airPods = AudioDevices(
    inputs: [.init(id: "airpods-hfp", kind: "BluetoothHFP")],
    outputs: [.init(id: "airpods-hfp", kind: "BluetoothHFP")]
)

/// Voice mode: what is heard goes to the bot, and the bot's replies are spoken.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct VoiceModeTests {
    #if os(iOS)
    @Test(arguments: [AVAudioSession.ErrorCode.siriIsRecording, .insufficientPriority])
    func voiceShortcutStartsListeningWhenSiriReleasesAudio(_ code: AVAudioSession.ErrorCode) async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        harness.bed.recognizerStartError = NSError(domain: NSOSStatusErrorDomain, code: code.rawValue)

        try #require(harness.model.requestVoiceMode())
        await harness.model.startRequestedVoiceMode()

        #expect(harness.bed.recognizers.count == 2)
        #expect(harness.model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.model.errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func voiceShortcutWaitsForTheSceneToReactivateBeforeRetrying(siriOwnsAudio: Bool) async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        var sceneIsReady = true
        harness.bed.whenRecognizerStarts = { sceneIsReady = false }
        if siriOwnsAudio {
            harness.bed.recognizerStartError = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.siriIsRecording.rawValue)
        }

        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode { sceneIsReady }
        #expect(harness.bed.recognizers.count == 1)
        #expect(harness.bed.recognizer.isCancelled)
        #expect(harness.bed.audio.engines.last?.isRunning == false)
        #expect(!model.isVoiceMode)
        try #require(model.canStartRequestedVoiceMode)

        harness.bed.whenRecognizerStarts = {}
        sceneIsReady = true
        await model.startRequestedVoiceMode { sceneIsReady }
        #expect(model.voiceLoop.hasRunningPipeline)
    }

    @Test func voiceShortcutDefersCaptureIfTheSceneGoesInactiveDuringSetup() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        var sceneIsReady = true
        harness.bed.whenRequestingPermissions = { sceneIsReady = false }
        try #require(harness.model.requestVoiceMode())
        await harness.model.startRequestedVoiceMode { sceneIsReady }
        #expect(harness.bed.audio.engines.isEmpty)
        #expect(harness.model.canStartRequestedVoiceMode)
    }

    @Test func aCallThatMakesTheSceneInactiveDuringShortcutStartupDoesNotRequeueIt() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        var sceneIsReady = true
        harness.bed.whenRecognizerStarts = {
            model.voiceLoop.handleInterruption(.began)
            sceneIsReady = false
        }
        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode { sceneIsReady }
        model.voiceLoop.handleInterruption(.ended(shouldResume: true))
        sceneIsReady = true
        model.errorMessage = nil
        #expect(!model.canStartRequestedVoiceMode)
        #expect(!model.isVoiceMode)
        #expect(!model.voiceLoop.hasRunningPipeline)
    }

    @Test func voiceShortcutTakesOverAManualStartWhenSiriOwnsAudio() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        harness.bed.whenRecognizerStarts = { #expect(model.requestVoiceMode()) }
        harness.bed.recognizerStartError = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.siriIsRecording.rawValue)

        await model.setVoiceMode(true)
        try #require(model.canStartRequestedVoiceMode)
        harness.bed.whenRecognizerStarts = {}
        await model.startRequestedVoiceMode()
        #expect(model.voiceLoop.hasRunningPipeline)
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func shortResumableInterruptionDuringShortcutStartupKeepsListening(endsDuringStart: Bool) async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        harness.bed.whenRecognizerStarts = {
            harness.bed.whenRecognizerStarts = {}
            // iOS may allow a resume just before Siri releases the microphone.
            harness.bed.recognizerStartError = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.siriIsRecording.rawValue)
            model.voiceLoop.handleInterruption(.began)
            if endsDuringStart { model.voiceLoop.handleInterruption(.ended(shouldResume: true)) }
        }
        try #require(model.requestVoiceMode())
        let start = Task { await model.startRequestedVoiceMode() }
        try #require(await eventually { harness.bed.recognizers.first?.isCancelled == true })

        if !endsDuringStart { model.voiceLoop.handleInterruption(.ended(shouldResume: true)) }
        await start.value
        #expect(harness.bed.recognizers.count == 3)
        #expect(model.voiceLoop.hasRunningPipeline)
        #expect(model.errorMessage == nil)
    }
    #endif

    @Test func voiceShortcutWaitsForTheRestoredChatAndStartsListeningOnce() async throws {
        let harness = Harness.withTwoBots(settings: ["selectedChatID": Int64(2)])
        let model = harness.model
        try #require(model.requestVoiceMode())
        #expect(!model.canStartRequestedVoiceMode)
        await model.startRequestedVoiceMode()
        #expect(!model.isVoiceMode)

        try #require(await harness.startAndLoadChats())
        #expect(model.currentChat?.id == ChatID(2))
        #expect(model.canStartRequestedVoiceMode)
        await model.startRequestedVoiceMode()
        #expect(!model.canStartRequestedVoiceMode)
        try #require(model.voiceLoop.state == .listening(partial: ""))
        try #require(harness.bed.recognizers.count == 1 && harness.bed.recognizer.isStarted)

        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode()
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.bed.recognizers.count == 1)
    }

    @Test func leavingTheForegroundDropsAPendingVoiceShortcut() async throws {
        let harness = Harness.withTwoBots()
        harness.model.requestVoiceMode()
        harness.model.appDidLeaveForeground()

        try #require(await harness.startAndLoadChats())
        #expect(!harness.model.canStartRequestedVoiceMode)
        #expect(!harness.model.isVoiceMode)
    }

    @Test func leavingTheForegroundDuringShortcutSetupCancelsTheMicrophoneStart() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        harness.bed.whenRequestingPermissions = { model.appDidLeaveForeground() }
        harness.bed.permissionError = .microphonePermissionDenied

        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode()

        #expect(!model.isVoiceMode)
        #expect(model.errorMessage == nil)
        #expect(harness.bed.audio.engines.isEmpty)
    }

    @Test func dismissingAnAlertDoesNotStartARejectedVoiceShortcut() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        model.errorMessage = "Couldn't send."
        #expect(!model.requestVoiceMode())
        model.errorMessage = nil
        #expect(!model.canStartRequestedVoiceMode)
    }

    @Test func backgroundingStopsCaptureWhileTheShortcutRecognizerIsStarting() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        var stoppedDuringStart = false
        harness.bed.whenRecognizerStarts = {
            model.appDidLeaveForeground()
            stoppedDuringStart = harness.bed.audio.engines.last?.isRunning == false
        }
        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode()
        #expect(stoppedDuringStart)
        #expect(!model.isVoiceMode)
    }

    @Test func repeatingTheShortcutDuringSetupHonorsASubsequentTextModeTap() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        harness.bed.whenRequestingPermissions = {
            #expect(model.requestVoiceMode())
            await model.setVoiceMode(false)
        }
        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode()
        #expect(!model.canStartRequestedVoiceMode)
        #expect(!model.isVoiceMode)
    }

    @Test func aNewManualStartSurvivesTheCancelledShortcutsPermissionError() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        let bed = harness.bed
        bed.whenRequestingPermissions = { [weak bed] in
            bed?.permissionError = .microphonePermissionDenied
            bed?.whenRequestingPermissions = { [weak bed] in bed?.permissionError = nil }
            await model.setVoiceMode(false)
            await model.setVoiceMode(true)
        }

        try #require(model.requestVoiceMode())
        await model.startRequestedVoiceMode()
        #expect(model.errorMessage == nil)
        #expect(model.voiceLoop.hasRunningPipeline)
    }

    @Test(arguments: [".", " . ", "\t.\n"])
    func aLonePeriodIsSkippedAndTheNextSentenceIsSentToTheCurrentChat(_ period: String) async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.pauseThreshold = 30

        await model.setVoiceMode(true)
        #expect(model.isVoiceMode)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        harness.bed.recognizer.hear(period, over: 0...1, isFinal: true)
        try #require(await eventually { model.voiceLoop.state == .listening(partial: ".") })
        model.pauseThreshold = 0.05
        try #require(await eventually { model.voiceLoop.state == .listening(partial: "") })

        harness.bed.recognizer.hear("Mark that read.", over: 2...3, isFinal: true, alternatives: ["Mark that red."])
        #expect(await eventually {
            harness.fake.requests.filter { if case .sendText = $0 { true } else { false } }
                == [.sendText(chatID: 1, text: "🎙️ Mark that read. (alt: Mark that red.)")]
        })
    }

    @Test func inVoiceModeAReplyInTheCurrentChatIsSpokenAndOneElsewhereIsNot() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)

        // The other chat's reply is shown but not read out.
        harness.fake.receive(textMessage(id: 21, chatID: 2, "Starting the coordinator."))
        #expect(await eventually { model.messages[ChatID(2)]?.last?.text == "Starting the coordinator." })
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.bed.audio.playedFrames == 0)

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done."))
        #expect(await eventually { model.voiceLoop.state == .speaking })
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(harness.bed.audio.playedFrames > 0)
    }

    @Test func turningVoiceModeOnStartsListeningAndTurningItOffStops() async throws {
        let harness = Harness()
        let model = harness.model

        await model.setVoiceMode(true)

        #expect(model.isVoiceMode)
        #expect(!model.isStartingVoice)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.bed.recognizers.count == 1)
        #expect(harness.bed.recognizer.isStarted)

        await model.setVoiceMode(false)

        #expect(!model.isVoiceMode)
        #expect(model.voiceLoop.state == .off)
        #expect(await eventually { harness.bed.recognizer.isCancelled })
    }

    @Test func aChangeOfAudioDevicesLeavesVoiceMode() async throws {
        let harness = Harness()
        let model = harness.model
        await model.setVoiceMode(true)
        #expect(model.voiceLoop.state == .listening(partial: ""))

        // AirPods connect.
        harness.bed.reportRouteChange(isDeviceChange: true, from: VoiceTestBed.builtInDevices, to: airPods)

        #expect(await eventually { !model.isVoiceMode })
        #expect(model.voiceLoop.state == .off)
        #expect(await eventually { harness.bed.recognizer.isCancelled })
    }

    @Test func withoutTheMicrophoneVoiceModeStaysOffAndSaysWhy() async throws {
        let harness = Harness()
        harness.bed.permissionError = .microphonePermissionDenied
        let model = harness.model

        await model.setVoiceMode(true)

        #expect(!model.isVoiceMode)
        #expect(!model.isStartingVoice)
        #expect(model.errorMessage == userMessage(for: VoiceLoopError.microphonePermissionDenied))
        #expect(model.voiceLoop.state == .off)
        #expect(harness.bed.recognizers.isEmpty)
    }

    @Test func turningVoiceModeOffWhileItIsStartingLeavesItOff() async throws {
        let harness = Harness()
        let model = harness.model
        harness.bed.whenRequestingPermissions = { await model.setVoiceMode(false) }

        await model.setVoiceMode(true)

        #expect(!model.isVoiceMode)
        #expect(!model.isStartingVoice)
        #expect(model.voiceLoop.state == .off)
        #expect(harness.bed.recognizers.allSatisfy { !$0.isStarted })
        try await settle()
        #expect(model.voiceLoop.state == .off)
    }

    @Test func turningVoiceModeOnAgainWhileItIsStartingStartsOneSession() async throws {
        let harness = Harness()
        let model = harness.model
        var startingAfterSecondTap = false
        harness.bed.whenRequestingPermissions = {
            await model.setVoiceMode(true)
            startingAfterSecondTap = model.isStartingVoice
        }

        await model.setVoiceMode(true)

        // The first start still owned the flag after the second tap, and cleared it when done.
        #expect(startingAfterSecondTap)
        #expect(model.isVoiceMode)
        #expect(!model.isStartingVoice)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.bed.recognizers.count == 1)
        #expect(harness.bed.audio.engines.count == 1)
    }

    @Test func aQuickOffAndOnWhileStartingLeavesVoiceModeListening() async throws {
        let harness = Harness()
        let model = harness.model
        var permissionRequests = 0
        harness.bed.whenRequestingPermissions = {
            permissionRequests += 1
            // The mic button is tapped off and on again during the first start only.
            guard permissionRequests == 1 else { return }
            await model.setVoiceMode(false)
            await model.setVoiceMode(true)
        }

        await model.setVoiceMode(true)

        // The off made the first start give up, so the model started again for the on. Before,
        // the button showed voice mode while the loop was off.
        #expect(permissionRequests == 2)
        #expect(model.isVoiceMode)
        #expect(!model.isStartingVoice)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.bed.recognizer.isStarted)
        #expect(harness.bed.audio.engines.count == 1)
    }

    @Test func turningVoiceModeOnWhileListeningChangesNothing() async throws {
        let harness = Harness()
        let model = harness.model
        await model.setVoiceMode(true)

        await model.setVoiceMode(true)

        #expect(model.isVoiceMode)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(harness.bed.recognizers.count == 1)
        #expect(harness.bed.audio.engines.count == 1)
        #expect(!harness.bed.recognizer.isCancelled)
    }

    @Test func aVoicePreviewInVoiceModeIsSpokenThroughTheLoop() async throws {
        let harness = Harness()
        let model = harness.model
        await model.setVoiceMode(true)

        model.previewVoice()

        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { harness.bed.audio.playedFrames > 0 })
    }

    @Test func aKokoroVoiceIsPreviewedOnceItsModelIsReadyAndNotBefore() async throws {
        let harness = Harness()
        harness.bed.kokoro.loadBehavior = .waits
        let model = harness.model
        await model.setVoiceMode(true)
        model.voiceIdentifier = "kokoro.af_heart"

        // Still downloading: the preview would only be the system voice.
        model.previewVoice()
        #expect(model.voiceLoop.state == .listening(partial: ""))

        harness.bed.kokoro.finishLoading(succeeding: true)
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        model.previewVoice()

        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(!harness.bed.kokoro.requests.isEmpty)
        #expect(harness.bed.kokoro.requests.allSatisfy { $0.voice == "af_heart" })
    }

    @Test func pickingAKokoroVoiceThatIsNotReadyCutsOffThePreviewBefore() async throws {
        let harness = Harness()
        harness.bed.kokoro.loadBehavior = .waits
        let model = harness.model
        model.previewVoice()
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(engine.isRunning)

        model.voiceIdentifier = "kokoro.af_heart"
        model.previewVoice()

        // The system voice's preview stopped, and nothing took its place.
        #expect(!engine.isRunning)
        #expect(harness.bed.audio.engines.count == 1)
        harness.bed.kokoro.finishLoading(succeeding: true)
    }

    @Test func inVoiceModePickingAKokoroVoiceThatIsNotReadyCutsOffThePreviewBefore() async throws {
        let harness = Harness()
        harness.bed.kokoro.loadBehavior = .waits
        let model = harness.model
        await model.setVoiceMode(true)
        model.previewVoice()
        #expect(model.voiceLoop.state == .speaking)

        model.voiceIdentifier = "kokoro.af_heart"
        model.previewVoice()

        #expect(model.voiceLoop.state == .listening(partial: ""))
        harness.bed.kokoro.finishLoading(succeeding: true)
    }

    @Test func outsideVoiceModeAKokoroVoiceIsPreviewedOnceItsModelIsReadyAndNotBefore() async throws {
        let harness = Harness()
        harness.bed.kokoro.loadBehavior = .waits
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"

        // Still downloading: nothing plays, not even the system voice.
        model.previewVoice()
        try await settle()
        #expect(harness.bed.audio.engines.isEmpty)

        harness.bed.kokoro.finishLoading(succeeding: true)
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        model.previewVoice()

        // The preview player's own engine plays Kokoro, and stops once it has played.
        #expect(model.voiceLoop.state == .off)
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        #expect(harness.bed.audio.playedFrames > 0)
        #expect(!harness.bed.kokoro.requests.isEmpty)
        #expect(harness.bed.kokoro.requests.allSatisfy { $0.voice == "af_heart" })
    }
}

/// Push-to-talk, from the sheet a long press on the mic button opens: voice mode that hears only
/// while the button is held.
@MainActor
@Suite(.timeLimit(.minutes(1)), .enabled(if: VoiceTestBed.canBuildAudioEngines))
struct PushToTalkModeTests {
    @Test func sheetTitleFollowsTheReceivingBotsTypingActivity() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.selectedChatID = ChatID(2)
        await model.setPushToTalk(true)

        #expect(model.pushToTalkTitle?.text == "Laptop 🟡")
        harness.fake.setTyping(true, in: 1)
        #expect(await eventually { model.typingChats.contains(ChatID(1)) })
        #expect(model.pushToTalkTitle?.text == "Laptop 🟡")

        harness.fake.setTyping(true, in: 2)
        #expect(await eventually { model.pushToTalkTitle?.text == "Laptop 🟢" })
        model.selectedChatID = ChatID(1)
        harness.fake.setTyping(false, in: 2)
        #expect(await eventually { model.pushToTalkTitle?.text == "Laptop 🟡" })
        await model.setPushToTalk(false)
    }

    @Test func whatIsSaidWhileHeldIsSentAfterTheReleaseAndLeavingReturnsToTextMode() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.pauseThreshold = 0.05
        let requestsBefore = harness.fake.requests.count

        await model.setPushToTalk(true)

        #expect(model.isVoiceMode)
        #expect(model.voiceLoop.isPushToTalk)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        // Its engine for replies and cues runs, on a session that can't record, and nothing
        // records until the button is held.
        #expect(harness.bed.audio.engines.count == 1)
        #expect(harness.bed.audio.engines.first?.isRunning == true)
        #expect(harness.bed.sessionState == .idle)
        #expect(harness.bed.startedRecognizer == nil)
        #expect(!model.voiceLoop.hasRunningPipeline)
        #expect(harness.fake.requests.count == requestsBefore)
        harness.bed.audio.isVoicePresent = true
        model.voiceLoop.beginTalking()
        try #require(await eventually {
            model.voiceLoop.hasRunningPipeline && harness.bed.startedRecognizer?.soundHeard != nil
        })
        let recognizer = try #require(harness.bed.startedRecognizer)
        #expect(harness.bed.sessionState == .holding)
        let microphone = try #require(harness.bed.audio.engines.last)
        recognizer.hear("Mark that read.", over: try #require(recognizer.soundHeard), isFinal: true)
        try await settle()
        #expect(harness.fake.requests.count == requestsBefore)
        model.voiceLoop.endTalking()
        // The microphone goes off, and the session back to one that can't record.
        #expect(await eventually { !microphone.isRunning })
        #expect(await eventually { harness.bed.sessionState == .idle })

        #expect(await eventually {
            harness.fake.requests.last == .sendText(chatID: 1, text: "🎙️ Mark that read.")
        })
        #expect(harness.fake.requests.count == requestsBefore + 1)

        await model.setPushToTalk(false)

        #expect(!model.isVoiceMode)
        #expect(!model.voiceLoop.isPushToTalk)
        #expect(model.voiceLoop.state == .off)
        #expect(harness.bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(harness.bed.sessionState == nil)
        #expect(await eventually { harness.bed.recognizers.allSatisfy(\.isCancelled) })
    }

    @Test func changingDevicesCancelsTheHoldAndKeepsPushToTalkReadyForTheNextPress() async throws {
        let harness = Harness.withTwoBots()
        try #require(await harness.startAndLoadChats())
        let model = harness.model
        await model.setPushToTalk(true)
        let loop = model.voiceLoop
        harness.bed.audio.isVoicePresent = true
        loop.beginTalking()
        try #require(await eventually { loop.hasRunningPipeline && harness.bed.startedRecognizer?.soundHeard != nil })
        let first = try #require(harness.bed.startedRecognizer)
        first.hear("Partial", over: try #require(first.soundHeard), isFinal: true)
        try #require(await eventually { loop.pushToTalkTranscript == "Partial" })

        // AirPods are taken out.
        harness.bed.reportRouteChange(isDeviceChange: true, from: airPods, to: VoiceTestBed.builtInDevices)

        try #require(await eventually { first.isCancelled })
        #expect(model.isVoiceMode)
        #expect(loop.isPushToTalk)
        #expect(loop.canTalk)
        #expect(!loop.isTalking)
        #expect(!loop.hasRunningPipeline)
        #expect(loop.pushToTalkTranscript == nil)

        // Lifting the interrupted press must not send it. The next press starts fresh.
        loop.endTalking()
        loop.beginTalking()
        try #require(await eventually {
            guard loop.hasRunningPipeline, let recognizer = harness.bed.startedRecognizer else { return false }
            return recognizer !== first && recognizer.soundHeard != nil
        })
        let second = try #require(harness.bed.startedRecognizer)
        second.hear("Try again.", over: try #require(second.soundHeard), isFinal: true)
        loop.endTalking()
        #expect(await eventually {
            harness.fake.requests.filter { if case .sendText = $0 { true } else { false } }
                == [.sendText(chatID: 1, text: "🎙️ Try again.")]
        })

        await model.setPushToTalk(false)
        #expect(!model.isVoiceMode)
        #expect(loop.state == .off)
    }

    @Test func aHoldGoesToTheChatItWasSaidInWhenANotificationOpensAnotherBeforeItIsSent() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        #expect(model.currentChat?.id == ChatID(1))
        await model.setPushToTalk(true)
        harness.bed.audio.isVoicePresent = true
        model.voiceLoop.beginTalking()
        try #require(await eventually {
            model.voiceLoop.hasRunningPipeline && harness.bed.startedRecognizer?.soundHeard != nil
        })
        let recognizer = try #require(harness.bed.startedRecognizer)
        recognizer.hear("Mark that read.", over: try #require(recognizer.soundHeard), isFinal: true)
        // The recognizer is slow to finalize, so the release is still waiting...
        recognizer.whenFinalizing = { _ in try? await Task.sleep(for: .seconds(30)) }
        model.voiceLoop.endTalking()
        #expect(await eventually { recognizer.finalizations.count == 1 })
        let requestsBefore = harness.fake.requests.count

        // ...when a notification for the other bot opens its chat, and the sheet closes.
        model.openNotification(try #require(TelegramNotification(userInfo: ["from_id": "2"])))
        #expect(await eventually { model.selectedChatID == ChatID(2) })
        await model.setPushToTalk(false)

        #expect(await eventually {
            harness.fake.requests.last == .sendText(chatID: 1, text: "🎙️ Mark that read.")
        })
        let sent = harness.fake.requests.dropFirst(requestsBefore).filter {
            if case .sendText = $0 { true } else { false }
        }
        #expect(sent == [.sendText(chatID: 1, text: "🎙️ Mark that read.")])
    }

    @Test func handsFreeVoiceModeSendsToTheChatShownAfterPushToTalkWasUsedInAnother() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.pauseThreshold = 0.05
        await model.setPushToTalk(true)
        await model.setPushToTalk(false)
        model.selectedChatID = ChatID(2)

        await model.setVoiceMode(true)
        // Push-to-talk made a recognizer ahead that it never started. This is hands-free's.
        let recognizer = try #require(harness.bed.startedRecognizer)
        recognizer.hear("Status?", over: 0...1, isFinal: true)

        #expect(await eventually { harness.fake.requests.last == .sendText(chatID: 2, text: "🎙️ Status?") })
    }

    @Test func inPushToTalkTheBotsReplyIsSpoken() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setPushToTalk(true)

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done."))

        #expect(await eventually { model.voiceLoop.state == .speaking })
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(harness.bed.audio.playedFrames > 0)
        // It played on push-to-talk's one engine, which runs on, and nothing recorded.
        #expect(harness.bed.audio.engines.count == 1)
        #expect(harness.bed.audio.engines.first?.isRunning == true)
        #expect(harness.bed.startedRecognizer == nil)
        await model.setPushToTalk(false)
    }

    @Test func aFailedPressLeavesPushToTalkAndReportsTheError() async throws {
        let harness = Harness()
        let model = harness.model
        // The recognizer for the first press is made as push-to-talk opens.
        harness.bed.recognizerStartError = VoiceLoopError.speechModelUnavailable
        await model.setPushToTalk(true)
        model.voiceLoop.beginTalking()

        #expect(await eventually { !model.isVoiceMode })
        #expect(!model.voiceLoop.isPushToTalk)
        #expect(model.errorMessage == userMessage(for: VoiceLoopError.speechModelUnavailable))
        #expect(harness.bed.audio.engines.allSatisfy { !$0.isRunning })
        #expect(harness.bed.sessionState == nil)
    }

    @Test func aFailedStartLeavesPushToTalkOffAndSaysWhy() async throws {
        let harness = Harness()
        harness.bed.permissionError = .microphonePermissionDenied
        let model = harness.model

        await model.setPushToTalk(true)

        #expect(!model.isVoiceMode)
        #expect(!model.voiceLoop.isPushToTalk)
        #expect(model.errorMessage == userMessage(for: VoiceLoopError.microphonePermissionDenied))
        #expect(model.voiceLoop.state == .off)

        // Voice mode turned on later is hands-free.
        harness.bed.permissionError = nil
        await model.setVoiceMode(true)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(!model.voiceLoop.isPushToTalk)
    }

    @Test func leavingWhileItStartsLeavesVoiceModeOff() async throws {
        let harness = Harness()
        let model = harness.model
        harness.bed.whenRequestingPermissions = { await model.setPushToTalk(false) }

        await model.setPushToTalk(true)

        #expect(!model.isVoiceMode)
        #expect(!model.voiceLoop.isPushToTalk)
        #expect(model.voiceLoop.state == .off)
        try await settle()
        #expect(model.voiceLoop.state == .off)
    }
}

/// A pronunciation's play buttons in settings, one for its word and one for its replacement: what
/// each says, said in the chosen voice and model.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PronunciationPreviewTests {
    @Test func outsideVoiceModeTheReplacementIsSaidAsWrittenNotReplacedAgain() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        // A swap: said through the pronunciations, "dog" would come out as "cat" again.
        model.pronunciations = [
            Pronunciation(word: "cat", replacement: "dog"),
            Pronunciation(word: "dog", replacement: "cat"),
        ]

        model.previewPronunciation(model.pronunciations[0].replacement)

        // The preview player's own engine plays it, and stops once it has played.
        #expect(model.voiceLoop.state == .off)
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        #expect(harness.bed.audio.playedFrames > 0)
        #expect(harness.bed.kokoro.requests == [FakeKokoro.Request(text: "dog", voice: "af_heart", speed: 1)])
    }

    @Test func inVoiceModeTheReplacementIsSaidAsWrittenThroughTheLoop() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        await model.setVoiceMode(true)
        model.pronunciations = [
            Pronunciation(word: "cat", replacement: "dog"),
            Pronunciation(word: "dog", replacement: "cat"),
        ]

        model.previewPronunciation(model.pronunciations[1].replacement)

        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(harness.bed.kokoro.requests.map(\.text) == ["cat"])
    }

    @Test func theReplacementKeepsWhatLooksLikeMarkdownInVoiceModeAndOutsideIt() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        // Made speakable as a message is, the asterisks would go: they read as emphasis.
        model.pronunciations = [Pronunciation(word: "Kokoro", replacement: "*Ko*-ko-ro")]

        model.previewPronunciation(model.pronunciations[0].replacement)
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        await model.setVoiceMode(true)
        model.previewPronunciation(model.pronunciations[0].replacement)

        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        // Its hyphens are spaces, as every voice has them (`SpokenDashes`).
        #expect(harness.bed.kokoro.requests.map(\.text) == ["*Ko* ko ro", "*Ko* ko ro"])
    }

    @Test func theWordIsSaidTrimmedAndAsWrittenNotReplacedByItsOwnPronunciation() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        // Said through the pronunciations, the word would come out as its replacement, and the
        // two buttons would sound the same.
        model.pronunciations = [Pronunciation(word: " cat ", replacement: "dog")]

        model.previewPronunciation(model.pronunciations[0].word)

        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        #expect(harness.bed.kokoro.requests.map(\.text) == ["cat"])
    }

    @Test func blankTextSaysNothingAndWhatIsBeingSaidCarriesOn() async throws {
        let harness = Harness()
        let model = harness.model
        await model.setVoiceMode(true)
        model.previewVoice()
        #expect(model.voiceLoop.state == .speaking)

        model.previewPronunciation("  ")

        #expect(model.voiceLoop.state == .speaking)
    }

    @Test func ipaPhonemesAreSaidTrimmedByKokoroInVoiceModeAndOutsideIt() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })

        model.previewPronunciation(word: " Kokoro ", phonemes: " kˈOkəɹO ")
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        await model.setVoiceMode(true)
        model.previewPronunciation(word: "Kokoro", phonemes: "kəkˈɔɹO")
        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })

        let requests = harness.bed.kokoro.requests
        #expect(requests.map { Array($0.pronunciations.values) } == [["kˈOkəɹO"], ["kəkˈɔɹO"]])
        // Each is the placeholder Kokoro was given the phonemes for, with the word's capital.
        #expect(requests.allSatisfy { [$0.text.lowercased()] == Array($0.pronunciations.keys) && $0.text.first?.isUppercase == true })
        #expect(harness.bed.systemVoiceTexts.isEmpty)
    }

    @Test func withASystemVoiceIPAPhonemesPlayTheWordAsWritten() async throws {
        let harness = Harness()
        let model = harness.model

        model.previewPronunciation(word: " Kokoro ", phonemes: "kˈOkəɹO")

        // The system voice is given the preview as it starts; it needn't be heard.
        model.voiceLoop.stopPreview()
        #expect(harness.bed.systemVoiceTexts == ["Kokoro"])
        #expect(harness.bed.kokoro.requests.isEmpty)
    }

    @Test func ipaPhonemesOrTheirWordLeftBlankSayNothingAndWhatIsBeingSaidCarriesOn() async throws {
        let harness = Harness()
        let model = harness.model
        let bed = harness.bed
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        await model.setVoiceMode(true)
        // Held while Kokoro renders it, so a cut-off would drop it.
        bed.kokoro.holdsSynthesis = true
        model.previewVoice()
        #expect(await eventually { bed.kokoro.heldSyntheses == 1 })

        model.previewPronunciation(word: "Kokoro", phonemes: "  ")
        model.previewPronunciation(word: " ", phonemes: "kˈOkəɹO")
        bed.kokoro.holdsSynthesis = false
        bed.kokoro.releaseSyntheses()

        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(await lastPassPlays(on: bed))
        // The voice preview was the only thing said, and all of it played.
        #expect(bed.kokoro.requests.map(\.text) == ["This is how I sound with the Heart voice."])
        let sentenceFrames = Int(FakeKokoro.secondsPerSentence * 48_000)
        #expect(abs(bed.audio.playedFrames - sentenceFrames) <= sentenceFrames / 20)
    }
}

/// The message list's Speak item: a message said again in the chosen voice and model.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ReadAloudTests {
    @Test func outsideVoiceModeAMessageIsSaidAgainInTheChosenKokoroVoiceWithoutItsMarkdown() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        harness.fake.receive(textMessage(id: 12, chatID: 1, "**Done.** Two jobs left."))
        #expect(await eventually { model.currentMessages.last?.id == MessageID(12) })
        let message = try #require(model.currentMessages.last)

        model.readAloud(message)

        // The preview player's own engine plays it, and stops once it has played.
        #expect(model.voiceLoop.state == .off)
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        #expect(harness.bed.audio.playedFrames > 0)
        #expect(harness.bed.kokoro.requests == [
            FakeKokoro.Request(text: "Done.", voice: "af_heart", speed: 1),
            FakeKokoro.Request(text: "Two jobs left.", voice: "af_heart", speed: 1),
        ])
    }

    @Test func inVoiceModeAMessageIsSaidAgainThroughTheLoop() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        await model.setVoiceMode(true)
        let message = try #require(model.currentMessages.first { $0.id == MessageID(11) })

        model.readAloud(message)

        #expect(model.voiceLoop.state == .speaking)
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(harness.bed.kokoro.requests.map(\.text) == ["Two jobs are queued."])
    }

    @Test func aPhotoIsSaidAgainAsAnnouncedAndAnEmptyMessageNotAtAll() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        harness.fake.receive(photoMessage(id: 12, chatID: 1, sizes: []))
        harness.fake.receive(photoMessage(id: 13, chatID: 1, sizes: [photoSize(fileID: 5, width: 1280, height: 960)]))
        #expect(await eventually { model.currentMessages.last?.id == MessageID(13) })
        let empty = try #require(model.currentMessages.first { $0.id == MessageID(12) })
        let photo = try #require(model.currentMessages.last)

        model.readAloud(empty)
        #expect(harness.bed.audio.engines.isEmpty)
        model.readAloud(photo)

        #expect(model.voiceLoop.state == .off)
        let engine = try #require(harness.bed.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        #expect(harness.bed.kokoro.requests.map(\.text) == ["Photo"])
    }
}

/// Which of the bot's messages voice mode reads out.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SpokenMessageTests {
    @Test func aPhotoWithoutACaptionIsAnnounced() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)

        harness.fake.receive(photoMessage(id: 12, chatID: 1, sizes: [photoSize(fileID: 5, width: 1280, height: 960)]))

        #expect(await eventually { harness.bed.audio.playedFrames > 0 })
        #expect(model.currentMessages.last?.text == "")
        #expect(model.currentMessages.last?.attachment == .photo(FileRef(id: 5, localPath: nil), width: 1280, height: 960))
    }

    @Test func aDocumentIsAnnounced() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)

        harness.fake.receive(documentMessage(
            id: 12,
            chatID: 1,
            document: file(id: 6, size: 2048),
            fileName: "notes.txt",
            mimeType: "text/plain"
        ))

        #expect(await eventually { harness.bed.audio.playedFrames > 0 })
        #expect(model.currentMessages.last?.attachment == .document(
            FileRef(id: 6, localPath: nil),
            fileName: "notes.txt",
            mimeType: "text/plain",
            size: 2048
        ))
    }

    @Test func aMessageWithNoTextAndNoAttachmentIsNotSpoken() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)

        // A photo TDLib sent no sizes for, and no caption.
        harness.fake.receive(photoMessage(id: 12, chatID: 1, sizes: []))

        #expect(await eventually { model.currentMessages.last?.id == MessageID(12) })
        #expect(model.currentMessages.last?.text == "")
        #expect(model.currentMessages.last?.attachment == nil)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        try await settle()
        #expect(harness.bed.audio.playedFrames == 0)
    }

    @Test func anOutgoingMessageIsNotReadBack() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)

        #expect(await model.sendText("Run the tests."))
        #expect(await eventually { model.currentMessages.last?.text == "Run the tests." })
        let pending = try #require(model.currentMessages.last)
        #expect(pending.isOutgoing)
        harness.fake.confirmSend(of: pending.id.rawValue, in: 1, as: 13)
        #expect(await eventually { model.currentMessages.last?.id == MessageID(13) })

        #expect(model.voiceLoop.state == .listening(partial: ""))
        try await settle()
        #expect(harness.bed.audio.playedFrames == 0)
    }

    @Test func aMessageThatReplacesOneAlreadyShownIsNotSpokenAgain() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)
        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done."))
        // Spoken, and finished.
        #expect(await eventually {
            harness.bed.audio.playedFrames > 0 && model.voiceLoop.state == .listening(partial: "")
        })
        #expect(await lastPassPlays(on: harness.bed))
        let played = harness.bed.audio.playedFrames

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done, all green."))

        #expect(await eventually { model.currentMessages.last?.text == "Done, all green." })
        #expect(model.currentMessages.map(\.id) == [MessageID(10), MessageID(11), MessageID(12)])
        #expect(model.voiceLoop.state == .listening(partial: ""))
        // Nothing more plays, through many passes.
        try await settle()
        #expect(await renderPassesGoBy(20, on: harness.bed))
        #expect(harness.bed.audio.playedFrames == played)
    }

    @Test func nothingIsSpokenOnceVoiceModeIsOff() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)
        await model.setVoiceMode(false)

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done."))

        #expect(await eventually { model.currentMessages.last?.text == "Done." })
        #expect(model.voiceLoop.state == .off)
        try await settle()
        #expect(harness.bed.audio.playedFrames == 0)
    }
}

/// The chime when the bot reacts to a message with any emoji, in voice mode. These harnesses turn the sound
/// cues on; `cuesPlayOut(on:)` lets one finish, however long the machine takes to render it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ReactionChimeTests {
    /// Two bots with their chats loaded and the sound cues on, in voice mode once the start cue
    /// has played, or in text mode.
    private func twoBots(inVoiceMode: Bool = true) async throws -> Harness {
        let harness = Harness.withTwoBots(soundCues: true)
        #expect(await harness.startAndLoadChats())
        if inVoiceMode {
            await harness.model.setVoiceMode(true)
            #expect(await eventually { harness.bed.audio.playedFrames > 0 })
            #expect(await cuesPlayOut(on: harness.bed))
        }
        return harness
    }

    @Test func theBotsThumbsUpInTheCurrentChatChimes() async throws {
        let harness = try await twoBots()
        let model = harness.model
        let played = harness.bed.audio.playedFrames

        try harness.fake.botReacts("👍", to: 11, in: 1)

        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "👍", count: 1, isChosen: false)]
        })
        #expect(await eventually { harness.bed.audio.playedFrames > played })
        #expect(model.voiceLoop.state == .listening(partial: ""))
    }

    @Test func adamsOwnThumbsUpIsSilentButTheBotsBesideItChimes() async throws {
        let harness = try await twoBots()
        let model = harness.model
        let played = harness.bed.audio.playedFrames

        await model.toggleThumbsUp(on: try #require(model.latestIncomingMessage))
        #expect(await eventually { model.latestIncomingMessage?.hasMyThumbsUp == true })
        // Handled: a chime, had one started, would have played out by now.
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(harness.bed.audio.playedFrames == played)

        try harness.fake.botReacts("👍", to: 11, in: 1)
        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "👍", count: 2, isChosen: true)]
        })
        #expect(await eventually { harness.bed.audio.playedFrames > played })

        // Adam taking his back leaves the bot's, and is silent too.
        #expect(await cuesPlayOut(on: harness.bed))
        let playedWithBoth = harness.bed.audio.playedFrames
        await model.toggleThumbsUp(on: try #require(model.latestIncomingMessage))
        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "👍", count: 1, isChosen: false)]
        })
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(harness.bed.audio.playedFrames == playedWithBoth)
    }

    @Test func theBotsThumbsUpIsSilentInTextMode() async throws {
        let harness = try await twoBots(inVoiceMode: false)
        let model = harness.model

        try harness.fake.botReacts("👍", to: 11, in: 1)

        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "👍", count: 1, isChosen: false)]
        })
        try await settle()
        #expect(harness.bed.audio.playedFrames == 0)
        #expect(harness.bed.audio.engines.isEmpty)
    }

    @Test func theBotsThumbsUpInAnotherChatIsSilent() async throws {
        let harness = try await twoBots()
        let model = harness.model
        let played = harness.bed.audio.playedFrames

        try harness.fake.botReacts("👍", to: 20, in: 2)

        #expect(await eventually {
            model.messages[ChatID(2)]?.last?.reactions == [Reaction(emoji: "👍", count: 1, isChosen: false)]
        })
        // Handled: a chime, had one started, would have played out by now.
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(harness.bed.audio.playedFrames == played)
    }

    @Test func anotherEmojiFromTheBotChimesToo() async throws {
        let harness = try await twoBots()
        let model = harness.model
        let played = harness.bed.audio.playedFrames

        try harness.fake.botReacts("🎉", to: 11, in: 1)

        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "🎉", count: 1, isChosen: false)]
        })
        #expect(await eventually { harness.bed.audio.playedFrames > played })
    }

    @Test func theBotSwappingItsThumbsUpForAnotherEmojiChimesAgain() async throws {
        let harness = try await twoBots()
        let model = harness.model

        let playedBefore = harness.bed.audio.playedFrames
        try harness.fake.botReacts("👍", to: 11, in: 1)
        #expect(await eventually { harness.bed.audio.playedFrames > playedBefore })
        #expect(await cuesPlayOut(on: harness.bed))
        let played = harness.bed.audio.playedFrames

        // One reaction before and after: a new emoji chimes even though the total didn't go up.
        try harness.fake.botChangesReaction(from: "👍", to: "🎉", on: 11, in: 1)

        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "🎉", count: 1, isChosen: false)]
        })
        #expect(await eventually { harness.bed.audio.playedFrames > played })
    }

    @Test func adamsOwnEmojiFromAnotherAppIsSilent() async throws {
        let harness = try await twoBots()
        let model = harness.model
        let played = harness.bed.audio.playedFrames

        try harness.fake.adamReactsInAnotherApp("🎉", to: 11, in: 1)

        #expect(await eventually {
            model.latestIncomingMessage?.reactions == [Reaction(emoji: "🎉", count: 1, isChosen: true)]
        })
        // Handled: a chime, had one started, would have played out by now.
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(harness.bed.audio.playedFrames == played)
    }

    @Test func theBotsThumbsUpOnAMessageThatIsNotLoadedIsSilent() async throws {
        let harness = try await twoBots()
        let model = harness.model
        harness.fake.addHistory([textMessage(id: 5, chatID: 1, "An old reply.")])
        let played = harness.bed.audio.playedFrames

        try harness.fake.botReacts("👍", to: 5, in: 1)
        // Events arrive in order, so once this one shows, the reaction was handled. In the other
        // chat, so the bot typing plays no working sound.
        harness.fake.setTyping(true, in: 2)

        #expect(await eventually { model.typingChats.contains(ChatID(2)) })
        // A chime, had one started, would have played out by now.
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(harness.bed.audio.playedFrames == played)
        #expect(!model.currentMessages.contains { $0.id == MessageID(5) })
    }
}

/// The working cue: low taps the voice loop plays once when the bot in the current chat starts
/// typing a reply.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BotTypingSoundTests {
    @Test func theBotTypingInTheCurrentChatIsWorkingUntilItsMessageArrives() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        #expect(!model.voiceLoop.isAgentWorking)

        harness.fake.setTyping(true, in: 1)
        #expect(await eventually { model.voiceLoop.isAgentWorking })

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done."))

        #expect(await eventually { model.currentMessages.last?.text == "Done." })
        #expect(!model.voiceLoop.isAgentWorking)
    }

    @Test func theBotStoppingTypingIsDoneWorking() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        harness.fake.setTyping(true, in: 1)
        #expect(await eventually { model.voiceLoop.isAgentWorking })

        harness.fake.setTyping(false, in: 1)

        #expect(await eventually { !model.voiceLoop.isAgentWorking })
    }

    @Test func theBotTypingInAnotherChatIsWorkingOnlyOnceThatChatIsChosen() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model

        harness.fake.setTyping(true, in: 2)
        #expect(await eventually { model.typingChats == [ChatID(2)] })
        #expect(!model.voiceLoop.isAgentWorking)

        model.selectedChatID = ChatID(2)
        #expect(model.voiceLoop.isAgentWorking)

        model.selectedChatID = ChatID(1)
        #expect(!model.voiceLoop.isAgentWorking)
    }

    @Test func inVoiceModeTheBotStartingToTypeTapsOnce() async throws {
        let harness = Harness.withTwoBots(soundCues: true)
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)
        #expect(await eventually { harness.bed.audio.playedFrames > 0 })
        #expect(await cuesPlayOut(on: harness.bed))
        let played = harness.bed.audio.playedFrames

        harness.fake.setTyping(true, in: 1)

        #expect(await eventually { model.voiceLoop.hasPlayedWorkingCue })
        #expect(await eventually { harness.bed.audio.playedFrames > played })

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Done."))

        // The message ends the typing, so the next typing taps again.
        #expect(await eventually { model.voiceLoop.state == .speaking })
        #expect(!model.voiceLoop.isAgentWorking)
        #expect(!model.voiceLoop.hasPlayedWorkingCue)
    }

    @Test func inTextModeTheBotTypingPlaysNothing() async throws {
        let harness = Harness.withTwoBots(soundCues: true)
        #expect(await harness.startAndLoadChats())
        let model = harness.model

        harness.fake.setTyping(true, in: 1)

        #expect(await eventually { model.voiceLoop.isAgentWorking })
        try await settle()
        #expect(!model.voiceLoop.hasPlayedWorkingCue)
        #expect(harness.bed.audio.playedFrames == 0)
        #expect(harness.bed.audio.engines.isEmpty)
    }
}

/// The voice settings: how long a pause ends what Adam says, and the voice replies are read in.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct VoiceSettingsTests {
    @Test func theDefaultsAreAPauseOfOnePointTwoSecondsAndTheDefaultVoice() async throws {
        let harness = Harness()
        let model = harness.model

        #expect(model.pauseThreshold == 1.2)
        #expect(model.voiceIdentifier == nil)
        #expect(model.voiceLoop.pauseThreshold == .seconds(1.2))
        #expect(model.voiceLoop.voiceIdentifier == nil)
    }

    @Test func settingsAreSavedAppliedToTheLoopAndRestoredOnRelaunch() async throws {
        let harness = Harness()
        let model = harness.model
        let voice = "com.apple.voice.compact.en-US.Samantha"

        model.pauseThreshold = 0.8
        model.voiceIdentifier = voice

        #expect(harness.defaults.object(forKey: "pauseThreshold") as? Double == 0.8)
        #expect(harness.defaults.string(forKey: "voiceIdentifier") == voice)
        #expect(model.voiceLoop.pauseThreshold == .seconds(0.8))
        #expect(model.voiceLoop.voiceIdentifier == voice)
        let relaunched = harness.relaunchedModel()
        #expect(relaunched.pauseThreshold == 0.8)
        #expect(relaunched.voiceIdentifier == voice)
        #expect(relaunched.voiceLoop.pauseThreshold == .seconds(0.8))
        #expect(relaunched.voiceLoop.voiceIdentifier == voice)
        // A system voice needs no Kokoro model.
        #expect(harness.bed.kokoro.loads == 0)
        #expect(relaunched.voiceLoop.kokoroModelState == .notLoaded)

        // Back to the default voice.
        model.voiceIdentifier = nil

        #expect(harness.defaults.object(forKey: "voiceIdentifier") == nil)
        #expect(model.voiceLoop.voiceIdentifier == nil)
        #expect(harness.relaunchedModel().voiceIdentifier == nil)
    }

    @Test func choosingAKokoroVoiceDownloadsItsModelAndARelaunchLoadsItAtOnce() async throws {
        let harness = Harness()
        let model = harness.model

        model.voiceIdentifier = "kokoro.af_heart"

        #expect(harness.defaults.string(forKey: "voiceIdentifier") == "kokoro.af_heart")
        #expect(model.voiceLoop.voiceIdentifier == "kokoro.af_heart")
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        #expect(harness.bed.kokoro.loads == 1)
        let relaunched = harness.relaunchedModel()
        #expect(relaunched.voiceLoop.kokoroModelState == .loading)
        #expect(await eventually { relaunched.voiceLoop.kokoroModelState == .ready })
    }

    @Test func theKokoroModelIsSavedAppliedAndRestored() async throws {
        let harness = Harness()
        let model = harness.model
        #expect(model.kokoroModelVariant == VoiceLoop.defaultKokoroModelVariant)
        #expect(model.voiceLoop.kokoroModelVariant == VoiceLoop.defaultKokoroModelVariant)

        model.kokoroModelVariant = .fluidAudio10s

        #expect(harness.defaults.string(forKey: "kokoroModelVariant") == "fluid10s")
        #expect(model.voiceLoop.kokoroModelVariant == .fluidAudio10s)
        let relaunched = harness.relaunchedModel()
        #expect(relaunched.kokoroModelVariant == .fluidAudio10s)
        #expect(relaunched.voiceLoop.kokoroModelVariant == .fluidAudio10s)
    }

    @Test func noModelIsSavedAppliedAndRestored() async throws {
        let harness = Harness()
        harness.model.voiceIdentifier = "kokoro.af_heart"

        harness.model.kokoroModelVariant = nil

        #expect(harness.defaults.string(forKey: "kokoroModelVariant") == "none")
        #expect(harness.model.voiceLoop.kokoroModelVariant == nil)
        let bed = VoiceTestBed()
        let relaunched = harness.relaunchedModel(on: bed)
        #expect(relaunched.kokoroModelVariant == nil)
        #expect(relaunched.voiceLoop.kokoroModelVariant == nil)
        try await settle()
        #expect(bed.kokoro.loadCalls == 0)
        #expect(relaunched.voiceLoop.kokoroModelState == .notLoaded)
    }

    @Test func deletingTheModelsChoosesNoModelSoNoneDownloadsAgain() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })

        model.deleteKokoroModels()

        #expect(model.kokoroModelVariant == nil)
        #expect(model.voiceLoop.kokoroModelVariant == nil)
        #expect(harness.defaults.string(forKey: "kokoroModelVariant") == "none")
        #expect(await eventually { harness.bed.kokoro.removals == 1 })
        try await settle()
        #expect(!harness.bed.kokoro.isStored)
        #expect(harness.bed.kokoro.loads == 1)
        #expect(model.voiceLoop.kokoroModelState == .notLoaded)

        // Choosing a model downloads it again.
        model.kokoroModelVariant = .masked5s
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        #expect(harness.bed.kokoro.loadedModels == [VoiceLoop.defaultKokoroModelVariant, .masked5s])
    }

    @Test func aRelaunchWithAKokoroVoiceLoadsOnlyTheSavedModel() async throws {
        let harness = Harness()
        harness.model.kokoroModelVariant = .fluidAudio10s
        harness.model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { harness.model.voiceLoop.kokoroModelState == .ready })

        let bed = VoiceTestBed()
        let relaunched = harness.relaunchedModel(on: bed)

        #expect(await eventually { relaunched.voiceLoop.kokoroModelState == .ready })
        #expect(bed.kokoro.loadedModels == [.fluidAudio10s])
    }

    @Test func aKokoroVoiceChosenInAnotherLanguageIsKeptButNotUsedAfterARelaunch() async throws {
        let harness = Harness()
        harness.model.voiceIdentifier = "kokoro.af_heart"
        let british = VoiceTestBed()
        british.languageCode = "en-GB"

        let relaunched = harness.relaunchedModel(on: british)

        // Still saved, for when American English is back.
        #expect(relaunched.voiceIdentifier == "kokoro.af_heart")
        #expect(harness.defaults.string(forKey: "voiceIdentifier") == "kokoro.af_heart")
        // But as good as no choice: no model loads, and the preview is the best system voice.
        #expect(relaunched.voiceLoop.chosenVoice == nil)
        relaunched.previewVoice()
        let engine = try #require(british.audio.engines.last)
        #expect(await eventually { !engine.isRunning })
        #expect(british.audio.playedFrames > 0)
        #expect(british.kokoro.loads == 0)
        #expect(british.kokoro.requests.isEmpty)
        #expect(relaunched.voiceLoop.kokoroModelState == .notLoaded)
    }

    @Test func aLaunchADayAfterTheLastKokoroVoiceWasUnchosenDeletesItsModel() async throws {
        let harness = Harness()
        let model = harness.model
        model.voiceIdentifier = "kokoro.af_heart"
        #expect(await eventually { model.voiceLoop.kokoroModelState == .ready })
        model.voiceIdentifier = nil

        // Relaunched on the same device, which keeps the model and the record of when it was
        // last unchosen.
        harness.bed.now += 23 * 60 * 60
        let early = harness.relaunchedModel(on: harness.bed)
        try await settle()
        #expect(harness.bed.kokoro.isStored)

        harness.bed.now += 60 * 60
        let later = harness.relaunchedModel(on: harness.bed)
        #expect(await eventually { !harness.bed.kokoro.isStored })
        #expect(early.voiceLoop.kokoroModelState == .notLoaded)
        #expect(later.voiceLoop.kokoroModelState == .notLoaded)
    }

    @Test func aModelLeftByAnEarlierVersionIsDeletedADayAfterTheFirstLaunchNotAtIt() async throws {
        let harness = Harness()
        let bed = VoiceTestBed()
        // Downloaded by a version that kept no record of when it was last used.
        bed.kokoro.isStored = true

        let launched = harness.relaunchedModel(on: bed)
        try await settle()
        #expect(bed.kokoro.isStored)
        #expect(bed.kokoroUnchosenSince == bed.now)

        bed.now += 24 * 60 * 60
        let relaunched = harness.relaunchedModel(on: bed)
        #expect(await eventually { !bed.kokoro.isStored })
        #expect(launched.voiceLoop.kokoroModelState == .notLoaded)
        #expect(relaunched.voiceLoop.kokoroModelState == .notLoaded)
    }

    @Test func aLaunchWithAKokoroVoiceKeepsItsModelHoweverOldTheRecord() async throws {
        let harness = Harness()
        harness.model.voiceIdentifier = "kokoro.af_heart"
        let bed = VoiceTestBed()
        bed.kokoro.isStored = true
        bed.kokoroUnchosenSince = bed.now - 7 * 24 * 60 * 60

        let relaunched = harness.relaunchedModel(on: bed)

        #expect(await eventually { relaunched.voiceLoop.kokoroModelState == .ready })
        try await settle()
        #expect(bed.kokoro.removals == 0)
        #expect(bed.kokoro.isStored)
        #expect(bed.kokoroUnchosenSince == nil)
    }

    @Test func repliesAreSpokenAtNormalSpeedAndOtherAudioPausesByDefault() async throws {
        let harness = Harness()
        let model = harness.model

        #expect(model.speechRate == VoiceLoop.defaultSpeechRate)
        #expect(model.pausesOtherAudio)
        #expect(model.voiceLoop.speechRate == VoiceLoop.defaultSpeechRate)
        #expect(model.voiceLoop.pausesOtherAudio)
    }

    @Test func theSpeakingSpeedAndPauseOtherAudioAreSavedAppliedAndRestored() async throws {
        let harness = Harness()
        let model = harness.model
        let fastest = VoiceLoop.speechRates.upperBound

        model.speechRate = fastest
        model.pausesOtherAudio = false

        #expect(harness.defaults.object(forKey: "speechRate") as? Float == fastest)
        #expect(harness.defaults.object(forKey: "pausesOtherAudio") as? Bool == false)
        #expect(model.voiceLoop.speechRate == fastest)
        #expect(!model.voiceLoop.pausesOtherAudio)
        let relaunched = harness.relaunchedModel()
        #expect(relaunched.speechRate == fastest)
        #expect(!relaunched.pausesOtherAudio)
        #expect(relaunched.voiceLoop.speechRate == fastest)
        #expect(!relaunched.voiceLoop.pausesOtherAudio)
    }

    @Test func repliesAreSpokenAtTheVoicesOwnPitchByDefault() async throws {
        let harness = Harness()
        let model = harness.model

        #expect(model.speechPitch == VoiceLoop.defaultSpeechPitch)
        #expect(model.voiceLoop.speechPitch == VoiceLoop.defaultSpeechPitch)
    }

    @Test func theSpeakingPitchIsSavedAppliedAndRestored() async throws {
        let harness = Harness()
        let model = harness.model
        let highest = VoiceLoop.speechPitches.upperBound

        model.speechPitch = highest

        #expect(harness.defaults.object(forKey: "speechPitch") as? Float == highest)
        #expect(model.voiceLoop.speechPitch == highest)
        let relaunched = harness.relaunchedModel()
        #expect(relaunched.speechPitch == highest)
        #expect(relaunched.voiceLoop.speechPitch == highest)
    }

    @Test func thereAreNoPronunciationsByDefault() async throws {
        let harness = Harness()

        #expect(harness.model.pronunciations.isEmpty)
        #expect(harness.model.voiceLoop.pronunciations.isEmpty)
    }

    @Test func pronunciationsAreSavedAppliedAndRestoredInOrder() async throws {
        let harness = Harness()
        let model = harness.model
        let pronunciations = [
            Pronunciation(word: "JSON", replacement: "Jason"),
            Pronunciation(word: "Kokoro", replacement: "Ko ko ro"),
        ]

        model.pronunciations = pronunciations

        #expect(harness.defaults.data(forKey: "pronunciations") != nil)
        #expect(model.voiceLoop.pronunciations == pronunciations)
        let relaunched = harness.relaunchedModel()
        #expect(relaunched.pronunciations == pronunciations)
        #expect(relaunched.voiceLoop.pronunciations == pronunciations)
    }

    @Test func ipaPronunciationsAreSavedAndRestoredWithTheirMode() async throws {
        let harness = Harness()
        let model = harness.model
        let pronunciations = [
            Pronunciation(word: "Kokoro", replacement: "kˈOkəɹO", mode: .phonetic),
            Pronunciation(word: "JSON", replacement: "Jason"),
        ]

        model.pronunciations = pronunciations

        let relaunched = harness.relaunchedModel()
        #expect(relaunched.pronunciations == pronunciations)
        #expect(relaunched.voiceLoop.pronunciations == pronunciations)
    }

    @Test func pronunciationsSavedBeforeIPAAreRestoredAsSayAs() async throws {
        let harness = Harness()
        let id = UUID()
        harness.defaults.set(
            Data(#"[{"id": "\#(id.uuidString)", "word": "JSON", "replacement": "Jason"}]"#.utf8),
            forKey: "pronunciations"
        )

        let relaunched = harness.relaunchedModel()

        #expect(relaunched.pronunciations == [Pronunciation(id: id, word: "JSON", replacement: "Jason", mode: .respelling)])
    }

    @Test func unreadableSavedPronunciationsAreDropped() async throws {
        let harness = Harness()
        harness.defaults.set(Data("not json".utf8), forKey: "pronunciations")

        let relaunched = harness.relaunchedModel()

        #expect(relaunched.pronunciations.isEmpty)
    }

    @Test func turningPauseOtherAudioOffInVoiceModeRebuildsTheEngineAndKeepsListening() async throws {
        let harness = Harness()
        let model = harness.model
        await model.setVoiceMode(true)

        model.pausesOtherAudio = false

        #expect(model.isVoiceMode)
        #expect(model.voiceLoop.state == .listening(partial: ""))
        #expect(await eventually { harness.bed.recognizers.count == 2 && harness.bed.recognizer.isStarted })
        #expect(harness.bed.audio.engines.count == 2)
        #expect(model.voiceLoop.state == .listening(partial: ""))
    }
}
