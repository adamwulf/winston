import Foundation
import Testing
import TelegramLink
import TelegramLinkTestSupport
import VoiceLoopTestSupport
import WinstonCore

/// A bot chat stays in Winston once shown, across launches, even after Telegram stops listing it
/// because it has no messages left.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct KeptChatsTests {
    private let home = BotChat(id: ChatID(1), title: "Home", username: "home_bot")
    private let laptop = BotChat(id: ChatID(2), title: "Laptop", username: "laptop_bot")

    @Test func aChatWhoseMessagesWereAllDeletedStaysAfterARelaunchAndGetsNewMessages() async throws {
        let harness = Harness.withTwoBots(settings: ["selectedChatID": Int64(2)])
        #expect(await harness.startAndLoadChats())
        // Auto-delete removes Laptop's last message, and Telegram stops listing the chat.
        harness.fake.deleteAllMessages(in: 2)

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home, laptop])
        #expect(relaunched.selectedChatID == ChatID(2))
        #expect(relaunched.messages[ChatID(2)] == [])
        #expect(relaunched.currentMessages.isEmpty)
        // It is the same chat, so its bot's next message shows in it.
        harness.fake.receive(textMessage(id: 21, chatID: 2, "Back online."))
        #expect(await eventually { relaunched.currentMessages.map(\.text) == ["Back online."] })
    }

    @Test func aChatWhoseMessagesAreDeletedWhileItIsShownEmptiesAndStays() async throws {
        let harness = Harness.withTwoBots(settings: ["selectedChatID": Int64(2)])
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        #expect(model.currentMessages.map(\.text) == ["The coordinator is offline."])

        harness.fake.deleteAllMessages(in: 2)

        #expect(await eventually { model.messages[ChatID(2)] == [] })
        #expect(model.chats == [home, laptop])
        #expect(model.selectedChatID == ChatID(2))
        // Home's messages stay.
        #expect(model.messages[ChatID(1)]?.count == 2)
    }

    @Test func aChatWhoseMessagesWereAllDeletedStaysWhenTheChatsLoadAgain() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.fake.deleteAllMessages(in: 2)

        // As when a notification names a bot the chats loaded without.
        await harness.model.loadChats()

        #expect(harness.model.chats == [home, laptop])
        #expect(harness.model.chatsError == nil)
        #expect(await eventually { harness.model.messages[ChatID(2)] == [] })
    }

    @Test func aShownChatTDLibNoLongerKnowsIsLeftOutWithoutAnError() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())

        // TDLib's data for the account has Home but no longer Laptop, which it answers "Chat not found" for.
        let fake = FakeTDLib()
        fake.addBotChat(id: 1, title: "Home", username: "home_bot")
        let other = Harness(fake: fake)
        let relaunched = AppModel(link: fake.makeLink(), voiceLoop: other.bed.makeLoop(), defaults: harness.defaults)
        #expect(await other.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home])
        #expect(relaunched.chatsError == nil)
        #expect(relaunched.errorMessage == nil)
        // It is no longer saved, so TDLib isn't asked again.
        fake.addBotChat(id: 2, title: "Laptop", username: "laptop_bot")
        fake.deleteAllMessages(in: 2)
        let again = AppModel(link: fake.makeLink(), voiceLoop: other.bed.makeLoop(), defaults: harness.defaults)
        #expect(await other.startAndLoadChats(of: again))
        #expect(again.chats == [home])
    }

    @Test func aShownChatTDLibCouldNotLookUpStaysSavedForTheNextLaunch() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.fake.deleteAllMessages(in: 2)
        // TDLib answers for Home, in the main list, then fails Laptop's lookup, as when it closes
        // as the app quits.
        harness.fake.fail(.getChat, code: 500, message: "Request aborted", afterSucceeding: 1)

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [home])
        #expect(relaunched.errorMessage == nil)

        harness.fake.succeed(.getChat)
        let again = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: again))
        #expect(again.chats == [home, laptop])
    }

    @Test func aShownChatStaysWhenTDLibCannotLookItUpOnAReload() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        harness.fake.deleteAllMessages(in: 2)
        // TDLib answers for Home, in the main list, then fails Laptop's lookup.
        harness.fake.fail(.getChat, code: 500, message: "Request aborted", afterSucceeding: 1)

        // As when a notification names a bot the chats loaded without.
        await model.loadChats()

        #expect(model.chats == [home, laptop])
    }

    @Test func aMessageDeletedWhileItsHistoryLoadsStaysDeleted() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        // The chats load again, and TDLib has read Home's history, its answer on the way.
        harness.fake.hold(.chatHistoryReply)
        let load = Task { await model.loadChats() }
        #expect(await eventually { harness.fake.isWaiting(on: .chatHistoryReply) })

        harness.fake.deleteAllMessages(in: 1)
        // The deletion reaches the model before the history does.
        #expect(await eventually { model.messages[ChatID(1)] == [] })
        harness.fake.release(.chatHistoryReply)
        await load.value

        #expect(model.messages[ChatID(1)] == [])
        #expect(model.chats == [home, laptop])
    }

    @Test func aMessageDeletedWhileItsHistoryFirstLoadsIsNotShown() async throws {
        let harness = Harness.withTwoBots()
        harness.fake.hold(.chatHistoryReply)
        let model = harness.model
        model.start()
        // At launch TDLib has read Home's history, none of it shown yet, and its answer is on the way.
        #expect(await eventually { harness.fake.isWaiting(on: .chatHistoryReply) })

        harness.fake.deleteAllMessages(in: 1)
        // Updates reach the model in order: once the bot's typing has, the deletion has too.
        harness.fake.setTyping(true, in: 2)
        #expect(await eventually { model.typingChats.contains(ChatID(2)) })
        harness.fake.release(.chatHistoryReply)

        #expect(await eventually { model.messages[ChatID(2)] != nil })
        #expect(model.messages[ChatID(1)] == [])
    }

    @Test func loggingOutForgetsTheKeptAndClosedChats() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.closeChat(ChatID(1))
        harness.fake.deleteAllMessages(in: 2)

        await model.logOut()
        #expect(await eventually { model.authState == .needsPhoneNumber })
        // Logging in again, maybe to another account, starts from Telegram's list alone.
        try await model.submitPhoneNumber("+15551234567")
        #expect(await eventually { model.authState == .needsCode })
        try await model.submitCode("12345")
        #expect(await eventually { model.authState == .ready && model.chatsLoaded })

        // Home, closed before, is listed again; Laptop, kept before, isn't.
        #expect(model.chats == [home])
    }

    @Test func aMessageInAChatThatWasNeverShownDoesNotAddIt() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model

        harness.fake.receive(textMessage(id: 40, chatID: 4, "Hello from a group."))
        try await settle()

        #expect(model.chats == [home, laptop])
    }
}

/// Adam closes a bot chat, which is then left out until its bot writes again.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ClosedChatsTests {
    private let home = BotChat(id: ChatID(1), title: "Home", username: "home_bot")
    private let laptop = BotChat(id: ChatID(2), title: "Laptop", username: "laptop_bot")

    @Test func closingAChatRemovesItChoosesAnotherAndItStaysClosedAfterARelaunch() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        #expect(model.selectedChatID == ChatID(1))

        model.closeChat(ChatID(1))

        #expect(model.chats == [laptop])
        #expect(model.selectedChatID == ChatID(2))
        #expect(model.currentChat == laptop)
        #expect(model.messages[ChatID(1)] == nil)
        // Telegram still lists Home, with its messages. Winston leaves it closed.
        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [laptop])
        #expect(relaunched.selectedChatID == ChatID(2))
    }

    @Test func closingAChatThatIsNotShownKeepsTheChosenOne() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model

        model.closeChat(ChatID(2))

        #expect(model.chats == [home])
        #expect(model.selectedChatID == ChatID(1))
        #expect(model.currentMessages.map(\.text) == ["What's on the build server?", "Two jobs are queued."])
    }

    @Test func closingTheOnlyChatLeavesNoChatChosen() async throws {
        let harness = Harness()
        harness.fake.addBotChat(id: 1, title: "Home", username: "home_bot")
        #expect(await harness.startAndLoadChats())
        let model = harness.model

        model.closeChat(ChatID(1))

        #expect(model.chats.isEmpty)
        #expect(model.selectedChatID == nil)
        #expect(model.currentChat == nil)
        #expect(model.chatsLoaded)
    }

    @Test func closingTheChatVoiceModeIsTalkingToEndsVoiceMode() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        await model.setVoiceMode(true)
        #expect(model.voiceLoop.state == .listening(partial: ""))

        model.closeChat(ChatID(1))

        #expect(!model.isVoiceMode)
        #expect(model.voiceLoop.state == .off)
    }

    @Test func closingAnEmptyChatForgetsIt() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.fake.deleteAllMessages(in: 2)
        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [home, laptop])

        relaunched.closeChat(ChatID(2))

        #expect(relaunched.chats == [home])
        let requestsBefore = harness.fake.requests.count
        let again = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: again))
        #expect(again.chats == [home])
        // Winston no longer asks TDLib for it.
        #expect(!harness.fake.requests.dropFirst(requestsBefore).contains(.getChat(2)))
    }

    @Test func aClosedChatComesBackWhenItsBotSendsANewMessage() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.closeChat(ChatID(1))

        harness.fake.receive(textMessage(id: 12, chatID: 1, date: afterTheClose, "Both jobs are done."))

        #expect(await eventually {
            model.chats == [home, laptop] && model.messages[ChatID(1)]?.last?.text == "Both jobs are done."
        })
        // The chat Adam is in stays chosen.
        #expect(model.selectedChatID == ChatID(2))
    }

    @Test func aBotReplyInTheSameSecondAsTheCloseBringsTheChatBack() async throws {
        let harness = Harness.withTwoBots(now: { halfwayThroughTheCloseSecond })
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.closeChat(ChatID(1))

        // Telegram dates messages to the second: this one, sent after the close, shares its second.
        harness.fake.receive(textMessage(id: 12, chatID: 1, date: closeSecond, "Done."))

        #expect(await eventually { model.chats == [home, laptop] })
    }

    @Test func aReplyShownInTheSecondOfTheCloseDoesNotBringTheChatBack() async throws {
        let harness = Harness.withTwoBots(now: { halfwayThroughTheCloseSecond })
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        harness.fake.receive(textMessage(id: 12, chatID: 1, date: closeSecond, "Done."))
        #expect(await eventually { model.messages[ChatID(1)]?.last?.text == "Done." })

        // Adam closes the chat with the reply already on screen, within its second.
        model.closeChat(ChatID(1))

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [laptop])
    }

    @Test func aReplyFollowedByManyOfAdamsMessagesStillBringsTheChatBackAtLaunch() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.model.closeChat(ChatID(1))
        // While Winston isn't running, the bot replies, then Adam sends a dozen photos from another app.
        let later = afterTheClose
        harness.fake.addHistory(
            [textMessage(id: 12, chatID: 1, date: later, "Send me the photos.")]
                + (13...24).map { textMessage(id: $0, chatID: 1, isOutgoing: true, date: later, "Photo") }
        )

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home, laptop])
    }

    @Test func aReplyWhileTheChatsLoadReopensAChatTelegramDoesNotList() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.closeChat(ChatID(1))
        // Home is archived in Telegram, and Laptop's messages expire, so a load looks Laptop up by ID.
        harness.fake.archive(1)
        harness.fake.deleteAllMessages(in: 2)
        harness.fake.hold(.getChat)
        let load = Task { await model.loadChats() }
        #expect(await eventually { harness.fake.isWaiting(on: .getChat) })

        // Home's bot replies while the load looks Laptop up, and the reopening is saved.
        harness.fake.receive(textMessage(id: 12, chatID: 1, date: afterTheClose, "Both jobs are done."))
        #expect(await eventually {
            (harness.defaults.array(forKey: "shownChatIDs") as? [Int64])?.contains(1) == true
        })
        harness.fake.release(.getChat)
        await load.value

        #expect(await eventually { model.chats == [home, laptop] })
    }

    @Test func aReopenedChatStaysEvenIfItsReplyExpiresBeforeTheChatsLoad() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.closeChat(ChatID(1))
        // The load the reply starts fails, and the reply expires before the next launch.
        harness.fake.fail(.getChats, code: 500, message: "Internal Server Error")
        harness.fake.receive(textMessage(id: 12, chatID: 1, date: afterTheClose, "Both jobs are done."))
        #expect(await eventually { model.chatsError == "Internal Server Error" })
        harness.fake.succeed(.getChats)
        harness.fake.deleteAllMessages(in: 1)

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home, laptop])
        #expect(relaunched.messages[ChatID(1)] == [])
    }

    @Test func aClosedChatWhoseBotWroteWhileWinstonWasNotRunningComesBackAtLaunch() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.model.closeChat(ChatID(1))
        harness.fake.addHistory([textMessage(id: 12, chatID: 1, date: afterTheClose, "Both jobs are done.")])

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home, laptop])
        #expect(relaunched.messages[ChatID(1)]?.last?.text == "Both jobs are done.")
    }

    @Test func adamsOwnNewMessageDoesNotBringAClosedChatBack() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        let model = harness.model
        model.closeChat(ChatID(1))

        // Sent from another Telegram app.
        harness.fake.receive(textMessage(id: 12, chatID: 1, isOutgoing: true, date: afterTheClose, "Are both done?"))
        try await settle()

        #expect(model.chats == [laptop])
        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [laptop])
    }

    @Test func aChatClosedWhileItsHistoryLoadsGetsNoMessagesAndStaysClosed() async throws {
        let harness = Harness.withTwoBots()
        harness.fake.hold(.getChatHistory)
        let model = harness.model
        model.start()
        #expect(await eventually { model.chatsLoaded && harness.fake.isWaiting(on: .getChatHistory) })

        // Before any of Home's history has loaded.
        model.closeChat(ChatID(1))
        harness.fake.release(.getChatHistory)

        #expect(await eventually { model.messages[ChatID(2)] != nil })
        #expect(model.chats == [laptop])
        #expect(model.messages[ChatID(1)] == nil)
        // Its messages from before the close don't bring it back.
        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [laptop])
    }

    @Test func aChatClosedWhileItsHistoryLoadsShowsNoErrorWhenTheHistoryFails() async throws {
        let harness = Harness.withTwoBots()
        harness.fake.failHistory(of: 1, code: 400, message: "CHAT_ACCESS_DENIED")
        harness.fake.hold(.getChatHistory)
        let model = harness.model
        model.start()
        #expect(await eventually { model.chatsLoaded && harness.fake.isWaiting(on: .getChatHistory) })

        model.closeChat(ChatID(1))
        harness.fake.release(.getChatHistory)

        #expect(await eventually { model.messages[ChatID(2)] != nil })
        #expect(model.errorMessage == nil)
    }
}

/// A second, in seconds since 1970, that a test closes a chat in.
private let closeSecond = 1_800_000_000

/// Halfway through `closeSecond`: the time a test with a fixed clock closes a chat.
private let halfwayThroughTheCloseSecond = Date(timeIntervalSince1970: Double(closeSecond) + 0.5)

/// Seconds since 1970 a minute from now: when a bot replies after a chat is closed.
private var afterTheClose: Int {
    Int(Date.now.timeIntervalSince1970) + 60
}
