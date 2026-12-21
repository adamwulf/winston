import Foundation
import Testing
import TelegramLink
import TelegramLinkTestSupport
import VoiceLoop
import VoiceLoopTestSupport
import WinstonCore

/// Which message the push-to-talk sheet's 👍 button is for. These stay in text mode, where
/// push-to-talk's recipient is the chat shown, as when the sheet first shows: entering
/// push-to-talk starts its audio engines, which some processes can't build (see
/// `PushToTalkThumbsUpTests`).
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PushToTalkThumbsUpTargetTests {
    @Test func anotherTapWhileAddingDoesNotRepeatTheAdd() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        harness.fake.hold(.addMessageReaction)
        let first = Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }
        #expect(await eventually { harness.fake.isWaiting(on: .addMessageReaction) })
        let requests = harness.fake.requests
        let second = Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }
        harness.fake.release(.addMessageReaction)
        await first.value
        await second.value

        #expect(harness.fake.requests == requests)
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == true })
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(harness.fake.requests.last == .removeReaction(chatID: 1, messageID: 11, emoji: "👍"))
    }

    @Test func anotherTapWhileRemovingDoesNotRepeatTheRemove() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == true })
        harness.fake.hold(.removeMessageReaction)
        let first = Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }
        #expect(await eventually { harness.fake.isWaiting(on: .removeMessageReaction) })
        let requests = harness.fake.requests
        // Telegram may have taken it off already: a second toggle would put it back.
        let second = Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }
        harness.fake.release(.removeMessageReaction)
        await first.value
        await second.value

        #expect(harness.fake.requests == requests)
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == false })
        // Once it shows as gone, a tap adds it again.
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 11, emoji: "👍"))
    }

    @Test func adamsOwnMessageAfterTheBotsLeavesTheButtonOnTheBotsMessage() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        // As after a hold is sent.
        #expect(await model.sendText("🎙️ Thanks."))
        #expect(await eventually { model.currentMessages.last?.isOutgoing == true })

        #expect(model.pushToTalkLatestReply?.id == MessageID(11))
        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 11, emoji: "👍"))
    }

    @Test func theButtonIsForTheNewestReplyWhenAReloadLeavesAnOlderOneLast() async throws {
        let fake = FakeTDLib()
        fake.addBotChat(id: 1, title: "Home", username: "home_bot")
        fake.addHistory((1...60).map { textMessage(id: Int64($0), chatID: 1, "Reply \($0).") })
        let harness = Harness(fake: fake)
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        harness.fake.receive(textMessage(id: 61, chatID: 1, "Reply 61."))
        #expect(await eventually { model.currentMessages.last?.id == MessageID(61) })

        // A reload reads the newest 50 and keeps the one shown before them after them, at the end.
        await model.loadChats()
        try #require(model.currentMessages.last?.id == MessageID(11))

        #expect(model.pushToTalkLatestReply?.id == MessageID(61))
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 61, emoji: "👍"))
    }

    @Test func withNoMessageFromTheBotTheButtonDoesNothing() async throws {
        let fake = FakeTDLib()
        fake.addBotChat(id: 1, title: "Home", username: "home_bot")
        fake.addHistory([textMessage(id: 10, chatID: 1, isOutgoing: true, "Are you there?")])
        let harness = Harness(fake: fake)
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        #expect(model.pushToTalkLatestReply == nil)
        let requestsBefore = harness.fake.requests.count

        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.count == requestsBefore)
    }
}

/// The 👍 button on the push-to-talk sheet: Adam's 👍 on the bot's latest message in the chat
/// push-to-talk sends to, added with one note of the bot's chime and removed with that note
/// falling a fifth.
/// Skipped where audio engines can't be built, as push-to-talk starts one as it is entered.
@MainActor
@Suite(.timeLimit(.minutes(1)), .enabled(if: VoiceTestBed.canBuildAudioEngines))
struct PushToTalkThumbsUpTests {
    @Test func theButtonAddsAdamsThumbsUpToTheBotsLatestMessageThenRemovesIt() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setPushToTalk(true)
        #expect(model.pushToTalkLatestReply?.id == MessageID(11))
        #expect(model.pushToTalkLatestReply?.hasMyThumbsUp == false)

        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 11, emoji: "👍"))
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == true })

        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.last == .removeReaction(chatID: 1, messageID: 11, emoji: "👍"))
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == false })
        #expect(model.errorMessage == nil)
        // Without starting a conversation: nothing recorded, nothing sent.
        #expect(!model.voiceLoop.isTalking)
        #expect(!model.voiceLoop.hasRunningPipeline)
        #expect(harness.bed.startedRecognizer == nil)
        #expect(!harness.fake.requests.contains { if case .sendText = $0 { true } else { false } })
        await model.setPushToTalk(false)
    }

    @Test func theButtonStaysWithTheChatPushToTalkSendsToWhenAnotherIsShown() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        #expect(model.currentChat?.id == ChatID(1))
        await model.setPushToTalk(true)
        // As when a notification for the other bot opens its chat while the sheet is still up.
        model.selectedChatID = ChatID(2)

        #expect(model.pushToTalkLatestReply?.id == MessageID(11))
        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 11, emoji: "👍"))
        await model.setPushToTalk(false)
    }

    @Test func aNewMessageFromTheBotIsTheOneTheButtonIsFor() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setPushToTalk(true)
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == true })

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Both jobs are done."))

        // The button shows the new message, without Adam's 👍, and a tap puts one on it.
        #expect(await eventually { model.pushToTalkLatestReply?.id == MessageID(12) })
        #expect(model.pushToTalkLatestReply?.hasMyThumbsUp == false)
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 12, emoji: "👍"))
        await model.setPushToTalk(false)
    }

    @Test func aTapLeavesTheReplyBeingSpokenPlaying() async throws {
        // With the sound cues on, so the tap asks for its chime as in the app.
        let harness = Harness.withTwoBots(soundCues: true)
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setPushToTalk(true)
        // Held at its start, so the reply is still being spoken when the button is tapped.
        harness.bed.audio.rendersAutomatically = false
        harness.fake.receive(textMessage(id: 12, chatID: 1, "Both jobs are done."))
        #expect(await eventually { model.voiceLoop.state == .speaking })

        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 12, emoji: "👍"))
        #expect(model.voiceLoop.state == .speaking)
        harness.bed.audio.rendersAutomatically = true
        #expect(await eventually { model.voiceLoop.state == .listening(partial: "") })
        #expect(harness.bed.audio.playedFrames > 0)
        await model.setPushToTalk(false)
    }

    @Test func aTapDuringAHoldLeavesItHeldAndWhatIsSaidIsSent() async throws {
        // With the sound cues on, so the tap asks for its chime as in the app.
        let harness = Harness.withTwoBots(soundCues: true)
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setPushToTalk(true)
        harness.bed.audio.isVoicePresent = true
        model.voiceLoop.beginTalking()
        try #require(await eventually {
            model.voiceLoop.hasRunningPipeline && harness.bed.startedRecognizer?.soundHeard != nil
        })
        let recognizer = try #require(harness.bed.startedRecognizer)
        let beforeTap = try #require(recognizer.soundHeard)
        let playedBeforeTap = harness.bed.audio.playedFrames

        await model.toggleThumbsUpOnPushToTalkReply()

        #expect(harness.fake.requests.last == .addReaction(chatID: 1, messageID: 11, emoji: "👍"))
        #expect(model.voiceLoop.isTalking)
        // Its chime doesn't sound: nothing does while the microphone is open.
        #expect(await renderPassesGoBy(20, on: harness.bed))
        #expect(harness.bed.audio.playedFrames == playedBeforeTap)
        // The same recording goes on hearing Adam after the tap.
        try #require(await eventually { (recognizer.soundHeard?.upperBound ?? 0) > beforeTap.upperBound + 0.2 })
        #expect(harness.bed.startedRecognizer === recognizer)
        let held = try #require(recognizer.soundHeard)
        recognizer.hear("Mark that read.", over: held, isFinal: true)
        model.voiceLoop.endTalking()
        #expect(await eventually {
            harness.fake.requests.last == .sendText(chatID: 1, text: "🎙️ Mark that read.")
        })
        await model.setPushToTalk(false)
    }

    // MARK: - The chime

    /// Two bots with their chats loaded and the sound cues on, in push-to-talk between holds. Its
    /// output engine runs from the start, and reaction sounds play on it then (see
    /// `VoiceLoop.play(_:)`).
    private func pushToTalkWithSoundCues() async throws -> Harness {
        let harness = Harness.withTwoBots(soundCues: true)
        #expect(await harness.startAndLoadChats())
        await harness.model.setPushToTalk(true)
        try #require(harness.bed.audio.engines.first?.isRunning == true)
        return harness
    }

    @Test func addingChimesOnceAtTheTapAndOnlyTheBotChimesAfterwards() async throws {
        let harness = try await pushToTalkWithSoundCues()
        let model = harness.model
        let audio = harness.bed.audio
        audio.rendersAutomatically = false
        audio.recordsOutput = true
        // The quiet working taps are already scheduled. The 👍 mustn't queue behind them.
        harness.fake.setTyping(true, in: 1)
        try #require(await eventually { model.voiceLoop.hasPlayedWorkingCue })
        harness.fake.hold(.addMessageReaction)

        let toggle = Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }

        // Render before yielding to Telegram. The first 85 ms already include the loud strike.
        audio.render(passes: 1)
        #expect(audio.output.contains { abs($0) > 0.08 })
        audio.rendersAutomatically = true
        #expect(await eventually { harness.fake.isWaiting(on: .addMessageReaction) })
        #expect(await cuesPlayOut(on: harness.bed))
        // After 100 ms only the fading note and quiet working taps remain.
        #expect(!audio.output.dropFirst(4800).contains { abs($0) > 0.08 })
        let played = audio.playedFrames
        harness.fake.release(.addMessageReaction)
        await toggle.value
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == true })
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(audio.playedFrames == played)

        try harness.fake.botReacts("👍", to: 11, in: 1)
        #expect(await eventually {
            model.pushToTalkLatestReply?.reactions == [Reaction(emoji: "👍", count: 2, isChosen: true)]
        })
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(audio.playedFrames > played)
        await model.setPushToTalk(false)
    }

    @Test func removingPlaysTheFallingChimeOnceAtTheTap() async throws {
        let harness = try await pushToTalkWithSoundCues()
        let model = harness.model
        let audio = harness.bed.audio
        await model.toggleThumbsUpOnPushToTalkReply()
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == true })
        #expect(await cuesPlayOut(on: harness.bed))
        audio.rendersAutomatically = false
        audio.recordsOutput = true
        let played = audio.playedFrames
        harness.fake.hold(.removeMessageReaction)

        let toggle = Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }

        // Render before yielding to Telegram. The first 85 ms already include the loud strike,
        // the same one adding it makes.
        audio.render(passes: 1)
        #expect(audio.output.contains { abs($0) > 0.08 })
        audio.rendersAutomatically = true
        #expect(await eventually { harness.fake.isWaiting(on: .removeMessageReaction) })
        #expect(await cuesPlayOut(on: harness.bed))
        // After 100 ms, where adding it only fades, the lower note strikes.
        #expect(audio.output.dropFirst(4800).contains { abs($0) > 0.08 })
        let chime = SoundCue.pushToTalkThumbsUpRemoved.samples(sampleRate: 48_000).count { abs($0) >= 0.001 }
        #expect(abs(audio.playedFrames - played - chime) <= chime / 10)

        // Nothing more when Telegram shows it gone.
        let afterTap = audio.playedFrames
        harness.fake.release(.removeMessageReaction)
        await toggle.value
        #expect(await eventually { model.pushToTalkLatestReply?.hasMyThumbsUp == false })
        #expect(await cuesPlayOut(on: harness.bed))
        #expect(audio.playedFrames == afterTap)
        await model.setPushToTalk(false)
    }
}
