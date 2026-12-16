import Foundation
import ImageIO
import Logging
import LogSupport
// TDLibKit predates Swift concurrency, so its types aren't marked Sendable. `TDLibClient`
// is safe to share: requests go through its own dispatch queues and a concurrent dictionary.
@preconcurrency import TDLibKit

/// A Telegram user-client session for talking to Adam's bots.
///
/// Wraps TDLibKit and exposes only the plain value types in `Models.swift`.
/// The app never touches TDLibKit types directly.
///
/// `authStates` and `events` are single-consumer streams created once per instance.
/// Consume each one from a single long-lived task, such as the app model's: an
/// `AsyncStream` finishes for good if the task iterating it is cancelled.
///
/// Create one instance and keep it for the life of the app: once `start()` has run, the
/// TDLib client stays alive for the rest of the process. After `logOut()`, TDLib closes the
/// client and this actor creates a fresh one by itself, so `authStates` continues with
/// `.loggingOut`, `.closed`, `.starting` and `.needsPhoneNumber`. Call `start()` only once.
public actor TelegramLink {
    private static let log = Logger(label: "telegram.link")

    public nonisolated let authStates: AsyncStream<AuthState>
    public nonisolated let events: AsyncStream<ChatEvent>

    private let config: TelegramConfig
    private let authContinuation: AsyncStream<AuthState>.Continuation
    private let eventContinuation: AsyncStream<ChatEvent>.Continuation

    /// Raw TDLib updates, in arrival order, carried from TDLib's queue into the actor.
    private let updates: AsyncStream<Data>
    private let updateContinuation: AsyncStream<Data>.Continuation
    private let decoder = JSONDecoder()

    private let makeClientSource: @Sendable () -> any TDLibClientSource
    private var manager: (any TDLibClientSource)?
    private var client: (any TDLibRequests)?
    /// Set by `closeForTermination()`, so the closed client isn't replaced with a fresh one.
    private var isClosingForTermination = false
    /// How many chats from the top of the main chat list `botChats()` looks at.
    private static let chatListLimit = 100

    public init(config: TelegramConfig) {
        self.init(config: config) { TDLibClientManager() }
    }

    /// Tests pass a fake in place of TDLib.
    package init(
        config: TelegramConfig,
        makeClientSource: @escaping @Sendable () -> any TDLibClientSource
    ) {
        self.config = config
        self.makeClientSource = makeClientSource
        (authStates, authContinuation) = AsyncStream.makeStream(of: AuthState.self)
        (events, eventContinuation) = AsyncStream.makeStream(of: ChatEvent.self)
        (updates, updateContinuation) = AsyncStream.makeStream(of: Data.self)
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    /// Creates the TDLib client and starts the login state machine. Watch `authStates`.
    public func start() async throws {
        guard manager == nil else { return }
        let manager = makeClientSource()
        self.manager = manager
        Task {
            for await data in updates {
                handle(data)
            }
        }
        let client = makeClient(manager)
        // TDLib logs verbosely by default; keep only errors. The client's encoder writes the
        // snake_case keys TDLib expects.
        do {
            _ = try client.execute(query: DTO(SetLogVerbosityLevel(newVerbosityLevel: 1), encoder: client.encoder))
        } catch {
            Self.log.warning("couldn't lower TDLib log verbosity", error.tdlibLogContext())
        }
    }

    // MARK: - Login

    public func submitPhoneNumber(_ phoneNumber: String) async throws {
        try await perform { try await $0.setAuthenticationPhoneNumber(phoneNumber: phoneNumber, settings: nil) }
    }

    public func submitCode(_ code: String) async throws {
        try await perform { try await $0.checkAuthenticationCode(code: code) }
    }

    public func submitPassword(_ password: String) async throws {
        try await perform { try await $0.checkAuthenticationPassword(password: password) }
    }

    /// Closes the TDLib client so its database is saved cleanly, right before the process
    /// exits. Blocks until TDLib reports the client closed; the instance can't be used after.
    ///
    /// TDLibKit keeps calling `td_receive` on a background thread for as long as the process
    /// runs, and `exit()`'s C++ static destructors tear TDLib down under it, which crashes.
    /// So after this returns, end the process with `_exit` rather than `exit`.
    public func closeForTermination() {
        isClosingForTermination = true
        manager?.closeClients()
    }

    public func logOut() async throws {
        try await perform { try await $0.logOut() }
    }

    /// Registers this installation for ordinary APNs alerts. Telegram must also have the
    /// app's APNs credentials; a successful registration alone does not prove delivery.
    public func registerForPushNotifications(token: String, isSandbox: Bool) async throws {
        try await perform {
            try await $0.registerDevice(
                deviceToken: .deviceTokenApplePush(DeviceTokenApplePush(
                    deviceToken: token, isAppSandbox: isSandbox
                )),
                otherUserIds: []
            )
        }
    }

    /// Tells TDLib whether the app is in the foreground, through its `online` option.
    ///
    /// Going online, TDLib pings its connection at once and gives it up if no answer comes within
    /// a couple of seconds, then reconnects and fetches what it missed. Offline, it waits about
    /// 135 seconds without hearing from the server before it gives up on a connection. After iOS
    /// has suspended the app, the connection is often dead, so without this, catching up can wait
    /// that long. Online also shows Adam as online in Telegram, as Telegram's own apps do in the
    /// foreground.
    public func setOnline(_ isOnline: Bool) async throws {
        try await perform {
            try await $0.setOption(name: "online", value: .optionValueBoolean(OptionValueBoolean(value: isOnline)))
        }
    }

    /// The current account, to check an alert's user_id when Telegram supplies it.
    public func currentUserID() async throws -> Int64 {
        try await perform { try await $0.getMe().id }
    }

    // MARK: - Chats and messages

    /// Adam's private chats whose peer is a bot.
    public func botChats() async throws -> [BotChat] {
        try await perform { client in
            do {
                try await client.loadChats(chatList: .chatListMain, limit: Self.chatListLimit)
            } catch let error as TDLibKit.Error where error.code == 404 {
                // Every chat in the main list is already loaded.
                Self.log.debug("main chat list already loaded", error.tdlibLogContext())
            }
            let chats = try await client.getChats(chatList: .chatListMain, limit: Self.chatListLimit)
            var bots: [BotChat] = []
            for chatID in chats.chatIds {
                if let bot = try await Self.botChat(chatID, client: client) {
                    bots.append(bot)
                }
            }
            return bots
        }
    }

    /// The private chat with a bot that `chat` names, whether or not it is in the main chat list:
    /// TDLib takes a chat out of its chat lists once it has no messages, as when auto-delete has
    /// removed them all, but still knows it. Nil when the chat isn't a private chat with a bot.
    public func botChat(_ chat: ChatID) async throws -> BotChat? {
        try await perform { try await Self.botChat(chat.rawValue, client: $0) }
    }

    private static func botChat(_ chatID: Int64, client: any TDLibRequests) async throws -> BotChat? {
        let chat = try await client.getChat(chatId: chatID)
        guard case .chatTypePrivate(let info) = chat.type else { return nil }
        let user = try await client.getUser(userId: info.userId)
        return Mapping.botChat(chat: chat, user: user)
    }

    /// The most recent messages in a chat, oldest first.
    public func history(in chat: ChatID, limit: Int) async throws -> [ChatMessage] {
        guard limit > 0 else { return [] }
        return try await perform { client in
            // TDLib returns newest first, often only a few messages per call, so page
            // backwards until there are `limit` messages or no older ones.
            var messages: [Message] = []
            var fromID: Int64 = 0
            var pages = 0
            while messages.count < limit {
                pages += 1
                let batch = try await client.getChatHistory(
                    chatId: chat.rawValue,
                    fromMessageId: fromID,
                    limit: min(100, limit - messages.count),
                    offset: 0,
                    onlyLocal: false
                )
                let older = (batch.messages ?? []).filter { fromID == 0 || $0.id < fromID }
                guard let oldest = older.last else { break }
                messages += older
                fromID = oldest.id
            }
            Self.log.info("chat history read", [
                "chatID": chat.rawValue,
                "count": messages.count,
                "pages": pages,
                "newestID": messages.first?.id ?? 0,
                "oldestID": messages.last?.id ?? 0,
            ])
            return messages.reversed().map(Mapping.chatMessage)
        }
    }

    public func sendText(_ text: String, to chat: ChatID) async throws {
        let content = InputMessageContent.inputMessageText(InputMessageText(
            clearDraft: false,
            linkPreviewOptions: nil,
            text: FormattedText(entities: [], text: text)
        ))
        try await send(content, to: chat)
    }

    /// Sends a local image file. TDLib uploads it after this returns, so leave the file
    /// in place until `.sendSucceeded` or `.sendFailed` arrives for the message, whose
    /// temporary ID this returns.
    /// The image should be upright with no EXIF orientation tag (the app's export bakes the
    /// orientation in), because the width and height passed to TDLib are the stored pixel size.
    @discardableResult
    public func sendPhoto(fileURL: URL, caption: String?, to chat: ChatID) async throws -> MessageID {
        let size = Self.pixelSize(of: fileURL)
        let photo = InputPhoto(
            addedStickerFileIds: [],
            height: size.height,
            photo: .inputFileLocal(InputFileLocal(path: fileURL.path(percentEncoded: false))),
            thumbnail: nil,
            video: nil,
            width: size.width
        )
        let content = InputMessageContent.inputMessagePhoto(InputMessagePhoto(
            caption: caption.map { FormattedText(entities: [], text: $0) },
            hasSpoiler: false,
            photo: photo,
            selfDestructType: nil,
            showCaptionAboveMedia: false
        ))
        return try await send(content, to: chat)
    }

    /// Sends a local file as a document, named as the file is. TDLib uploads it after this
    /// returns, so leave the file in place until `.sendSucceeded` or `.sendFailed` arrives for the
    /// message, whose temporary ID this returns. It always arrives as a document: TDLib doesn't
    /// turn a video or song into a video or audio message, which the app couldn't show.
    @discardableResult
    public func sendDocument(fileURL: URL, caption: String?, to chat: ChatID) async throws -> MessageID {
        let document = InputDocument(
            disableContentTypeDetection: true,
            document: .inputFileLocal(InputFileLocal(path: fileURL.path(percentEncoded: false))),
            thumbnail: nil
        )
        let content = InputMessageContent.inputMessageDocument(InputMessageDocument(
            caption: caption.map { FormattedText(entities: [], text: $0) },
            document: document
        ))
        return try await send(content, to: chat)
    }

    /// Adds `emoji` to the message if Adam hasn't reacted with it, otherwise removes it.
    public func toggleReaction(_ emoji: String, on message: MessageID, in chat: ChatID) async throws {
        try await perform { client in
            let current = try await client.getMessage(chatId: chat.rawValue, messageId: message.rawValue)
            let isChosen = Mapping.reactions(current.interactionInfo)
                .contains { $0.emoji == emoji && $0.isChosen }
            let reaction = ReactionType.reactionTypeEmoji(ReactionTypeEmoji(emoji: emoji))
            if isChosen {
                try await client.removeMessageReaction(
                    chatId: chat.rawValue,
                    messageId: message.rawValue,
                    reactionType: reaction
                )
            } else {
                try await client.addMessageReaction(
                    chatId: chat.rawValue,
                    isBig: false,
                    messageId: message.rawValue,
                    reactionType: reaction,
                    updateRecentReactions: false
                )
            }
        }
    }

    /// Downloads a file (if needed) and returns its local URL.
    public func downloadFile(_ file: FileRef) async throws -> URL {
        let downloaded = try await perform {
            try await $0.downloadFile(fileId: Int(file.id), limit: 0, offset: 0, priority: 1, synchronous: true)
        }
        guard downloaded.local.isDownloadingCompleted else {
            throw TelegramLinkError.tdlib(code: 0, message: "The download didn't finish.")
        }
        return URL(filePath: downloaded.local.path)
    }

    /// Marks messages as read so other Telegram apps don't show stale unread badges.
    public func markRead(_ messages: [MessageID], in chat: ChatID) async throws {
        guard !messages.isEmpty else { return }
        try await perform {
            try await $0.viewMessages(
                chatId: chat.rawValue,
                forceRead: true,
                messageIds: messages.map(\.rawValue),
                source: nil
            )
        }
    }

    /// The image's pixel size, so the pending message shows the right shape before the
    /// server replies. Zero when the file can't be read; the server fills it in then.
    private static func pixelSize(of url: URL) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return (0, 0) }
        return (width, height)
    }

    // MARK: - TDLib plumbing

    private func makeClient(_ manager: any TDLibClientSource) -> any TDLibRequests {
        let continuation = updateContinuation
        // TDLib calls this on its own queue; the stream carries updates into the actor in order.
        let client = manager.makeClient { data in
            continuation.yield(data)
        }
        self.client = client
        return client
    }

    /// Runs a TDLib request and turns TDLib errors into `TelegramLinkError.tdlib`.
    @discardableResult
    private func perform<T>(_ request: (any TDLibRequests) async throws -> T) async throws -> T {
        guard let client else { throw TelegramLinkError.notStarted }
        do {
            return try await request(client)
        } catch let error as TDLibKit.Error {
            throw TelegramLinkError.tdlib(code: error.code, message: error.message)
        }
    }

    /// Sends a message, and returns its temporary ID while it is pending, which its
    /// `.sendSucceeded` or `.sendFailed` names.
    @discardableResult
    private func send(_ content: InputMessageContent, to chat: ChatID) async throws -> MessageID {
        let pending = try await perform {
            try await $0.sendMessage(
                chatId: chat.rawValue,
                inputMessageContent: content,
                options: nil,
                replyMarkup: nil,
                replyTo: nil,
                topicId: nil
            )
        }
        return MessageID(pending.id)
    }

    // MARK: - Updates

    private func handle(_ data: Data) {
        let update: Update
        do {
            update = try decoder.decode(Update.self, from: data)
        } catch {
            // Updates this version of TDLibKit can't decode are ones the app doesn't use. Codes
            // only: a decoding error's description can quote the update's values.
            Self.log.debug("skipped an update TDLibKit can't decode", error.logCodes(["bytes": String(data.count)]))
            return
        }
        switch update {
        case .updateAuthorizationState(let update):
            handleAuthorizationState(update.authorizationState)
        case .updateNewMessage(let update):
            Self.logNewMessage(update.message)
            eventContinuation.yield(.newMessage(Mapping.chatMessage(update.message)))
        case .updateConnectionState(let update):
            // `updating` is TDLib downloading what arrived while it was offline (getDifference).
            Self.log.notice("connection state changed", ["state": Self.logName(of: update.state)])
        case .updateMessageInteractionInfo(let update):
            eventContinuation.yield(.reactionsChanged(
                chat: ChatID(update.chatId),
                message: MessageID(update.messageId),
                reactions: Mapping.reactions(update.interactionInfo)
            ))
        case .updateChatAction(let update):
            handleChatAction(update.action, in: ChatID(update.chatId))
        case .updateChatTitle(let update):
            eventContinuation.yield(.titleChanged(chat: ChatID(update.chatId), title: update.title))
        case .updateMessageSendSucceeded(let update):
            eventContinuation.yield(.sendSucceeded(
                chat: ChatID(update.message.chatId),
                oldID: MessageID(update.oldMessageId),
                message: Mapping.chatMessage(update.message)
            ))
        case .updateMessageSendFailed(let update):
            eventContinuation.yield(.sendFailed(
                chat: ChatID(update.message.chatId),
                message: MessageID(update.oldMessageId),
                error: update.error.message
            ))
        case .updateDeleteMessages(let update):
            // From the cache only, the messages are still there.
            guard !update.fromCache else { break }
            eventContinuation.yield(.messagesDeleted(
                chat: ChatID(update.chatId),
                messages: update.messageIds.map(MessageID.init)
            ))
        default:
            break
        }
    }

    /// Logs a new message TDLib hands over, by its IDs only. `ageSeconds` is how long ago it was
    /// sent: one that TDLib only fetched after the app was away arrives with a large age.
    private static func logNewMessage(_ message: Message) {
        log.info("new message from TDLib", [
            "chatID": message.chatId,
            "messageID": message.id,
            "outgoing": message.isOutgoing,
            "pending": message.sendingState != nil,
            "ageSeconds": Int(Date().timeIntervalSince1970) - message.date,
        ])
    }

    private static func logName(of state: ConnectionState) -> String {
        switch state {
        case .connectionStateWaitingForNetwork: "waitingForNetwork"
        case .connectionStateConnectingToProxy: "connectingToProxy"
        case .connectionStateConnecting: "connecting"
        case .connectionStateUpdating: "updating"
        case .connectionStateReady: "ready"
        }
    }

    private func handleAuthorizationState(_ state: AuthorizationState) {
        let mapped = Mapping.authState(state)
        if case .unsupported(let tdlibState) = mapped {
            // Mapping names the TDLib state the app doesn't handle.
            publish(mapped, tdlibState: tdlibState)
        } else {
            publish(mapped)
        }
        switch state {
        case .authorizationStateWaitTdlibParameters:
            setTdlibParameters()
        case .authorizationStateClosed:
            // After a log out TDLib closes the client. Start a fresh one so login can begin again.
            if let manager, !isClosingForTermination {
                _ = makeClient(manager)
            }
        default:
            break
        }
    }

    private func setTdlibParameters() {
        guard let client else { return }
        let config = config
        Task {
            do {
                try await client.setTdlibParameters(
                    apiHash: config.apiHash,
                    apiId: Int(config.apiID),
                    applicationVersion: config.applicationVersion,
                    databaseDirectory: config.databaseDirectory.path(percentEncoded: false),
                    databaseEncryptionKey: nil,
                    deviceModel: config.deviceModel,
                    filesDirectory: config.filesDirectory.path(percentEncoded: false),
                    systemLanguageCode: config.systemLanguageCode,
                    systemVersion: config.systemVersion,
                    useChatInfoDatabase: true,
                    useFileDatabase: true,
                    useMessageDatabase: true,
                    useSecretChats: false,
                    useTestDc: false
                )
            } catch {
                // Usually a missing api_id / api_hash: TDLib only checks here that they are
                // present. A wrong but non-empty value fails later, as a TelegramLinkError.tdlib
                // thrown from submitPhoneNumber. Login can't go further.
                let tdlibMessage = (error as? TDLibKit.Error)?.message
                // Codes and a fixed reason only: when the database is locked, TDLib's message
                // holds the td.binlog path, which names the macOS account.
                Self.log.error("setTdlibParameters failed", error.tdlibLogCodes([
                    "reason": Self.setupFailureReason(tdlibMessage),
                ]))
                let message = tdlibMessage ?? error.localizedDescription
                publish(.unsupported("setTdlibParameters failed: \(message)"))
            }
        }
    }

    /// Why `setTdlibParameters` failed, as a fixed string for the log, from TDLib's message.
    /// Internal so the tests can check it: it only reaches the log.
    static func setupFailureReason(_ tdlibMessage: String?) -> String {
        guard let tdlibMessage else { return "notTDLib" }
        if tdlibMessage.contains("api_id") || tdlibMessage.contains("api_hash") {
            return "apiCredentials"
        }
        if tdlibMessage.localizedCaseInsensitiveContains("lock") {
            // Another process, such as a second build of the app, has the database open.
            return "databaseLocked"
        }
        return "other"
    }

    /// Hands a login state to `authStates`, and logs the transition. The state's name only: a
    /// password hint or an error message stays out of the log.
    private func publish(_ state: AuthState, tdlibState: String? = nil) {
        var metadata = ["state": state.logName]
        if let tdlibState {
            metadata["tdlibState"] = tdlibState
        }
        Self.log.notice("auth state changed", metadata)
        authContinuation.yield(state)
    }

    /// "Typing" starts with TDLib's typing action and ends with its cancel, with no timeout here.
    ///
    /// TDLib reports a chat action only when it changes. A bot keeps typing by sending the action
    /// again every few seconds, and TDLib takes each repeat as a refresh of its own timer without
    /// telling the app. When the repeats stop, TDLib's timer runs out about 5.5 seconds after the
    /// last one and TDLib sends the cancel itself. A timer here would start from the only typing
    /// action TDLib reports, so it would end typing while the bot was still typing.
    private func handleChatAction(_ action: ChatAction, in chat: ChatID) {
        switch action {
        case .chatActionTyping:
            eventContinuation.yield(.typing(chat: chat, isTyping: true))
        case .chatActionCancel:
            eventContinuation.yield(.typing(chat: chat, isTyping: false))
        default:
            break
        }
    }
}

extension AuthState {
    /// The state's name for logs, without its associated value (a password hint, or an error
    /// message).
    public var logName: String {
        switch self {
        case .starting: "starting"
        case .needsPhoneNumber: "needsPhoneNumber"
        case .needsCode: "needsCode"
        case .needsPassword: "needsPassword"
        case .ready: "ready"
        case .loggingOut: "loggingOut"
        case .closed: "closed"
        case .unsupported: "unsupported"
        }
    }
}

extension Swift.Error {
    /// `logCodes`, plus TDLib's error code for a `TelegramLinkError.tdlib` or a `TDLibKit.Error`.
    /// Use it instead of `logContext` where TDLib's message can hold a file path or something the
    /// user typed: file downloads and uploads, and the database.
    public func tdlibLogCodes(_ extra: [String: String] = [:]) -> [String: String] {
        var context = logCodes(extra)
        if let code = tdlibCode {
            context["tdlibCode"] = String(code)
        }
        return context
    }

    private var tdlibCode: Int? {
        if let error = self as? TDLibKit.Error {
            return error.code
        }
        if case .tdlib(let code, _)? = self as? TelegramLinkError {
            return code
        }
        return nil
    }
}

private extension Swift.Error {
    /// `logContext`, plus TDLib's code and message when this is a `TDLibKit.Error`, a struct
    /// that `logContext` doesn't reflect. Only for calls whose message can't hold a path or user
    /// input; otherwise use `tdlibLogCodes`.
    func tdlibLogContext() -> [String: String] {
        var context = logContext()
        if let error = self as? TDLibKit.Error {
            context["tdlibCode"] = String(error.code)
            context["tdlibMessage"] = error.message
        }
        return context
    }
}
