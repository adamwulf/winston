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

    @Test func aShownChatTelegramNoLongerHasIsLeftOutWithoutAnError() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())

        // Another account, which has Home but not Laptop.
        let fake = FakeTDLib()
        fake.addBotChat(id: 1, title: "Home", username: "home_bot")
        let other = Harness(fake: fake)
        let relaunched = AppModel(link: fake.makeLink(), voiceLoop: other.bed.makeLoop(), defaults: harness.defaults)
        #expect(await other.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home])
        #expect(relaunched.chatsError == nil)
        #expect(relaunched.errorMessage == nil)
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

        harness.fake.receive(textMessage(id: 12, chatID: 1, "Both jobs are done."))

        #expect(await eventually {
            model.chats == [home, laptop] && model.messages[ChatID(1)]?.last?.text == "Both jobs are done."
        })
        // The chat Adam is in stays chosen.
        #expect(model.selectedChatID == ChatID(2))
        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))
        #expect(relaunched.chats == [home, laptop])
    }

    @Test func aClosedChatWhoseBotWroteWhileWinstonWasNotRunningComesBackAtLaunch() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.model.closeChat(ChatID(1))
        harness.fake.addHistory([textMessage(id: 12, chatID: 1, "Both jobs are done.")])

        let relaunched = harness.relaunchedModelOnTheSameAccount()
        #expect(await harness.startAndLoadChats(of: relaunched))

        #expect(relaunched.chats == [home, laptop])
        #expect(relaunched.messages[ChatID(1)]?.last?.text == "Both jobs are done.")
    }
}
