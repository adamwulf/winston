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

    @Test func aChatWhoseMessagesWereAllDeletedStaysWhenTheChatsLoadAgain() async throws {
        let harness = Harness.withTwoBots()
        #expect(await harness.startAndLoadChats())
        harness.fake.deleteAllMessages(in: 2)

        // As when a notification names a bot the chats loaded without.
        await harness.model.loadChats()

        #expect(harness.model.chats == [home, laptop])
        #expect(harness.model.chatsError == nil)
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
