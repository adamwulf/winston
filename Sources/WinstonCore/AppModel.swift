import Foundation
import Logging
import LogSupport
import Observation
import ShareOutbox
import TelegramLink
import UniformTypeIdentifiers
import VoiceLoop
#if os(iOS)
import UIKit
import UserNotifications
#elseif os(macOS)
import AppKit
#endif

/// UserDefaults keys for the settings AppModel persists.
private enum StorageKey {
    static let selectedChatID = "selectedChatID"
    /// The IDs of the bot chats shown, so each stays after Telegram stops listing it (see `keptChats`).
    static let shownChatIDs = "shownChatIDs"
    /// The bot chats Adam closed, as JSON: chat ID strings to `ClosedChat`s (see `closedChats`).
    static let closedChats = "closedChats"
    static let pauseThreshold = "pauseThreshold"
    static let voiceIdentifier = "voiceIdentifier"
    static let kokoroModelVariant = "kokoroModelVariant"
    static let speechRate = "speechRate"
    static let speechPitch = "speechPitch"
    static let pausesOtherAudio = "pausesOtherAudio"
    static let pronunciations = "pronunciations"
    /// When this device first launched a build that syncs pronunciations.
    static let pronunciationsFirstLaunch = "pronunciationsFirstLaunch"
    /// Set once a merge brought in another device's pronunciations, deduplicated by word.
    static let pronunciationsMergedFromICloud = "pronunciationsMergedFromICloud"
}

/// A bot chat Adam closed (see `AppModel.closeChat(_:)`).
private struct ClosedChat: Codable {
    /// When it was closed, to the second, as Telegram dates messages.
    var closedAt: Date
    /// The newest of its bot's messages shown then, or 0: a reply in the second of the close counts
    /// only if it is newer.
    var newestReply: MessageID
}

/// The chat picker's title, also shown while push-to-talk covers the picker.
public struct ChatTitle {
    public let name: String
    public let isTyping: Bool

    public init(chat: BotChat, typingChats: Set<ChatID>) {
        name = chat.title
        isTyping = typingChats.contains(chat.id)
    }

    public var text: String { name + (isTyping ? " 🟢" : " 🟡") }
}

/// Owns all app state: the Telegram session, the bot chats and their messages, and the voice loop.
@MainActor
@Observable
public final class AppModel {
    private static let log = Logger(label: "app.model")

    /// False when `Secrets.xcconfig` is missing, so there is no Telegram session.
    public let hasCredentials: Bool
    public let voiceLoop: VoiceLoop
    public let pushRegistration: PushRegistration
    #if os(iOS)
    public let notificationAccess = NotificationAccess()
    #endif

    public private(set) var authState: AuthState = .starting
    /// Why TDLib failed to start, if it did.
    public private(set) var startError: String?

    public private(set) var chats: [BotChat] = [] {
        didSet { updateAgentWorking() }
    }
    public private(set) var chatsLoaded = false
    public private(set) var chatsError: String?
    /// The bot chats Adam closed (see `closeChat(_:)`). Telegram still lists a closed chat while it
    /// has messages; Winston leaves it out until its bot writes again (see `reopens(_:closed:)`).
    /// Persisted.
    @ObservationIgnored private var closedChats: [ChatID: ClosedChat] {
        didSet {
            let saved = Dictionary(uniqueKeysWithValues: closedChats.map { ($0.key.description, $0.value) })
            do {
                defaults.set(try JSONEncoder().encode(saved), forKey: StorageKey.closedChats)
            } catch {
                Self.log.error("saving closed chats failed", error.logContext())
            }
        }
    }
    /// Each notification tap dismisses the iOS settings sheet, even for the same chat.
    public private(set) var notificationOpenCount = 0
    private var voiceModeOpenCount = 0
    /// A notification tap or Siri request brings the chat back in front of its settings and pickers.
    public var chatOpenCount: Int { notificationOpenCount + voiceModeOpenCount }
    private var voiceModeRequested = false
    @ObservationIgnored private var shortcutSceneIsReady: (@MainActor () -> Bool)?
    private var isStartingVoiceFromShortcut: Bool { shortcutSceneIsReady != nil }
    /// Shown inline, so a picker or preview closing cannot swallow a routing error alert.
    public var notificationErrorMessage: String?
    /// The bot chat shown in the chat screen. Persisted; reset to the first chat if it's no longer a bot chat.
    public var selectedChatID: ChatID? {
        didSet {
            defaults.set(selectedChatID?.rawValue, forKey: StorageKey.selectedChatID)
            updateAgentWorking()
        }
    }
    public private(set) var messages: [ChatID: [ChatMessage]] = [:]
    public private(set) var typingChats: Set<ChatID> = [] {
        didSet { updateAgentWorking() }
    }
    /// The latest 👍 Adam added from this app, set once TDLib's update shows it on its message in the
    /// current chat. The message list scrolls it into view, so it doesn't land behind the bottom bar.
    public private(set) var addedThumbsUp: AddedThumbsUp?
    /// The message Adam is adding a 👍 to from this app, until TDLib's update shows it there.
    @ObservationIgnored private var thumbsUpBeingAdded: (chat: ChatID, message: MessageID)?
    /// The message Adam is taking his 👍 off from this app, until TDLib's update shows it gone.
    @ObservationIgnored private var thumbsUpBeingRemoved: (chat: ChatID, message: MessageID)?
    public private(set) var downloadedFiles: [Int32: URL] = [:]
    public private(set) var downloadingFiles: Set<Int32> = []
    /// True while a picked photo or file, or dropped files, are being prepared and handed to TDLib.
    public private(set) var isSendingAttachment = false

    /// The files opened in Winston from another app (`openFile(at:)`), in the order they came,
    /// each from when it is opened, while Winston copies it, until it is handed to TDLib for an
    /// agent or cancelled. One whose copy fails stays, to try again; one whose upload fails comes
    /// back in its place.
    public private(set) var openedFiles: [OpenedFile] = [] {
        didSet { if !openedFiles.isEmpty { cancelVoiceModeLaunch() } }
    }
    /// The agent the opened files are going to, while `sendOpenedFiles(to:)` runs.
    public private(set) var openedFilesSendingTo: ChatID?
    /// Why an opened file couldn't be sent, for the agent sheet, which stays open to show it.
    public private(set) var openedFileError: String?
    /// Counts the files Adam opened in Winston. Each closes the settings sheet and the pickers, as
    /// a notification tap does, so the agent sheet can show. Not push-to-talk, which could be
    /// holding: the sheet waits for it to close.
    public private(set) var openedFileCount = 0
    /// Where iOS puts the copy of a file it opens in Winston (see `appOpenedFileInboxes`).
    @ObservationIgnored private let openedFileInboxes: [URL]
    /// Where Winston keeps its working copies of opened files, in the temporary directory: a folder
    /// of their own, which each launch clears of what an earlier run left.
    @ObservationIgnored private let openedFileFolder: URL
    /// Where the iOS share extension saves files for Winston, in the App Group container (see
    /// `openSharedFiles()`). Nil on the Mac, which has no share extension, in a build not signed
    /// with the App Group, and in tests that don't pass one.
    @ObservationIgnored private let shareOutbox: ShareOutbox?
    /// The latest scan of the share outbox (see `openSharedFiles()`). Each waits for the one before.
    @ObservationIgnored private var sharedFilesScan: Task<Void, Never>?
    /// Gives each opened file its place in the order they were opened.
    @ObservationIgnored private var nextOpenedFileSequence = 0
    /// The copies being made, by file (see `waitForOpenedFileCopies()`).
    @ObservationIgnored private var openedFileCopies: [OpenedFile.ID: Task<Void, Never>] = [:]
    /// The opened files TDLib is uploading, by their pending message, until it says each was sent
    /// or failed. Not kept across launches.
    @ObservationIgnored private var openedFileUploads: [PendingMessage: OpenedFileUpload] = [:]
    /// TDLib's outcomes for pending messages that came while the opened files were being handed
    /// off, before the upload they settle was in `openedFileUploads`.
    @ObservationIgnored private var earlyUploadOutcomes: [PendingMessage: UploadOutcome] = [:]
    /// Set by `logOut()` until TDLib starts logging out, to tell that from it closing as the app
    /// quits, which comes as the same `.loggingOut`.
    @ObservationIgnored private var isLogOutRequested = false
    /// The session a logout last ended, for a handoff of an opened file that outlives it.
    @ObservationIgnored private var loggedOutSessionGeneration: Int?

    public private(set) var isVoiceMode = false
    /// True while `voiceLoop.start()` runs (permission prompts, model download). The loop stays `.off` until then.
    public private(set) var isStartingVoice = false
    /// Counts the times voice mode was turned off, so `setVoiceMode(_:)` can tell when a quick off-and-on
    /// cancelled the start it is waiting on. Tests read it to tell whether voice mode was turned off again.
    @ObservationIgnored package private(set) var voiceModeOffCount = 0
    /// The chat push-to-talk was entered in. While it is set, what voice mode hears is sent there rather
    /// than to the current chat, so a hold still being sent when another chat opens (a notification
    /// tapped meanwhile) reaches the bot it was said to. Set by `setPushToTalk(true)`, and kept after
    /// leaving push-to-talk, so the utterance the loop sends as it stops still goes there. Cleared when
    /// hands-free voice mode starts, and with the session.
    @ObservationIgnored private var pushToTalkChat: ChatID?
    /// Seconds the transcript must stay unchanged before voice mode sends it. Persisted.
    public var pauseThreshold: Double {
        didSet {
            defaults.set(pauseThreshold, forKey: StorageKey.pauseThreshold)
            logSettingChange(StorageKey.pauseThreshold, from: oldValue, to: pauseThreshold)
            applyVoiceSettings()
        }
    }
    /// The `VoiceOption.id` to speak with, or nil for VoiceLoop's default. Persisted.
    public var voiceIdentifier: String? {
        didSet {
            defaults.set(voiceIdentifier, forKey: StorageKey.voiceIdentifier)
            logSettingChange(StorageKey.voiceIdentifier, from: oldValue ?? "default", to: voiceIdentifier ?? "default")
            applyVoiceSettings()
        }
    }
    /// Which Kokoro model speaks the Kokoro voices, or nil for none, as `VoiceLoop.kokoroModelVariant`.
    /// Persisted, none as `noKokoroModel`.
    public var kokoroModelVariant: KokoroModelVariant? {
        didSet {
            defaults.set(kokoroModelVariant?.rawValue ?? Self.noKokoroModel, forKey: StorageKey.kokoroModelVariant)
            logSettingChange(
                StorageKey.kokoroModelVariant,
                from: oldValue?.rawValue ?? Self.noKokoroModel,
                to: kokoroModelVariant?.rawValue ?? Self.noKokoroModel
            )
            applyVoiceSettings()
        }
    }
    /// How `kokoroModelVariant` is saved when no model is chosen. With nothing saved, the default
    /// model is chosen.
    private static let noKokoroModel = "none"
    /// How fast replies are spoken, as a `VoiceLoop.speechRate`. Persisted.
    public var speechRate: Float {
        didSet {
            defaults.set(speechRate, forKey: StorageKey.speechRate)
            logSettingChange(StorageKey.speechRate, from: oldValue, to: speechRate)
            applyVoiceSettings()
        }
    }
    /// How high replies are spoken, as a `VoiceLoop.speechPitch` multiplier (1 is normal). Persisted.
    public var speechPitch: Float {
        didSet {
            defaults.set(speechPitch, forKey: StorageKey.speechPitch)
            logSettingChange(StorageKey.speechPitch, from: oldValue, to: speechPitch)
            applyVoiceSettings()
        }
    }
    /// Whether voice mode may pause or turn down other apps' audio, such as music. Persisted.
    public var pausesOtherAudio: Bool {
        didSet {
            defaults.set(pausesOtherAudio, forKey: StorageKey.pausesOtherAudio)
            logSettingChange(StorageKey.pausesOtherAudio, from: oldValue, to: pausesOtherAudio)
            applyVoiceSettings()
        }
    }
    /// Words said differently, as `VoiceLoop.pronunciations`, in the order settings lists them: a Say As
    /// entry by every voice, an IPA entry by the Kokoro voices only (the system voices say its word as
    /// written). Persisted, and synced between Adam's devices (see `pronunciationRecords`).
    public var pronunciations: [Pronunciation] {
        didSet {
            if !isApplyingSyncedPronunciations {
                recordPronunciationChanges()
            }
            applyVoiceSettings()
        }
    }
    /// Every pronunciation as saved and synced, each with when it was last written: the live ones
    /// in `pronunciations`' order, and tombstones for the ones removed, anywhere among them.
    @ObservationIgnored private var pronunciationRecords: [PronunciationRecord]
    /// When this device first launched a build that syncs pronunciations: the time a
    /// pronunciation saved before then was last written.
    @ObservationIgnored private let pronunciationsFirstLaunch: Date
    /// Where the pronunciations sync between Adam's devices. Nil in tests that don't sync, and
    /// in previews.
    @ObservationIgnored private let pronunciationSyncStore: (any PronunciationSyncStore)?
    /// True while records from another device are set as `pronunciations`, which then neither
    /// stamps nor saves them.
    @ObservationIgnored private var isApplyingSyncedPronunciations = false
    /// A user-facing error from the last action. The chat screen shows it in an alert.
    public var errorMessage: String? {
        didSet { if errorMessage != nil { cancelVoiceModeLaunch() } }
    }

    /// Nil without credentials, and in previews. One instance for the app's lifetime: once started it must
    /// never be deallocated, because TDLib's client manager blocks while tearing down.
    private let link: TelegramLink?
    /// Suggests phonemes for an IPA pronunciation's word in settings.
    private let pronunciationSuggester: any PronunciationSuggester
    /// Where the settings persist.
    @ObservationIgnored private let defaults: UserDefaults
    /// The time, for when a chat is closed. Tests pass a fixed one.
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var started = false
    @ObservationIgnored private var isLoadingChats = false
    @ObservationIgnored private var reloadChatsForNotification = false
    /// Set when a new message reopens a closed chat, so the chats load again to show it, after the
    /// load under way if there is one.
    @ObservationIgnored private var reloadChatsForReopenedChat = false
    /// The messages deleted while the chats load, by chat, so a history TDLib read before a deletion
    /// doesn't put them back.
    @ObservationIgnored private var deletedWhileLoading: [ChatID: Set<MessageID>] = [:]
    @ObservationIgnored private var pendingNotification: TelegramNotification?
    @ObservationIgnored private var sessionGeneration = 0
    /// Whether the app is in the foreground, which TDLib's `online` option follows once logged in.
    @ObservationIgnored private var isAppActive = false
    /// The latest request to set TDLib's `online` option. Each waits for the one before, so they
    /// reach TDLib in the order the app came and went.
    @ObservationIgnored private var onlineStatusTask: Task<Void, Never>?
    /// The observers of the app coming and going, removed with the model (the tests make many).
    @ObservationIgnored private var lifecycleObservers: [any NSObjectProtocol] = []

    /// The app's model: a Telegram session if `Secrets.xcconfig` supplied credentials, the real voice loop,
    /// the standard user defaults, on iOS the share extension's outbox in the App Group container, and
    /// the pronunciations synced through iCloud.
    public convenience init() {
        self.init(
            voiceLoop: VoiceLoop(),
            defaults: .standard,
            shareOutbox: Self.appShareOutbox(),
            pronunciationSyncStore: ICloudPronunciationStore()
        )
    }

    /// The app's model with a Telegram session if `Secrets.xcconfig` supplied credentials. Tests pass a voice
    /// loop on a test bed and defaults of their own, so the real Kokoro model and settings are left alone,
    /// and no sync store, so iCloud's is too.
    package convenience init(
        voiceLoop: VoiceLoop,
        defaults: UserDefaults,
        shareOutbox: ShareOutbox? = nil,
        pronunciationSyncStore: (any PronunciationSyncStore)? = nil
    ) {
        self.init(
            link: AppSecrets.load().map { TelegramLink(config: Self.telegramConfig($0)) },
            voiceLoop: voiceLoop,
            defaults: defaults,
            openedFileInboxes: Self.appOpenedFileInboxes,
            shareOutbox: shareOutbox,
            pronunciationSyncStore: pronunciationSyncStore
        )
    }

    /// Tests pass a link over a fake TDLib, a voice loop on offline audio, defaults of their own,
    /// a fake pronunciation suggester, folders of their own as the inboxes for opened files, a
    /// share outbox in a folder of their own, a fake sync store or none, and a clock of their own
    /// for when a chat is closed, or none. `hasCredentials` defaults to whether there is a link;
    /// only previews have one without the other.
    package init(
        link: TelegramLink?,
        voiceLoop: VoiceLoop,
        defaults: UserDefaults,
        hasCredentials: Bool? = nil,
        pronunciationSuggester: any PronunciationSuggester = OnDevicePronunciationSuggester(),
        openedFileInboxes: [URL] = [],
        shareOutbox: ShareOutbox? = nil,
        pronunciationSyncStore: (any PronunciationSyncStore)? = nil,
        now: @escaping @MainActor () -> Date = { .now }
    ) {
        self.now = now
        self.link = link
        pushRegistration = PushRegistration(link: link)
        self.voiceLoop = voiceLoop
        self.defaults = defaults
        self.hasCredentials = hasCredentials ?? (link != nil)
        self.pronunciationSuggester = pronunciationSuggester
        self.openedFileInboxes = openedFileInboxes
        openedFileFolder = URL.temporaryDirectory.appending(path: "OpenedFiles", directoryHint: .isDirectory)
        self.shareOutbox = shareOutbox
        selectedChatID = (defaults.object(forKey: StorageKey.selectedChatID) as? Int64).map(ChatID.init)
        closedChats = Self.savedClosedChats(in: defaults)
        pauseThreshold = defaults.object(forKey: StorageKey.pauseThreshold) as? Double ?? 1.2
        voiceIdentifier = defaults.string(forKey: StorageKey.voiceIdentifier)
        kokoroModelVariant = Self.savedKokoroModelVariant(in: defaults)
        speechRate = defaults.object(forKey: StorageKey.speechRate) as? Float ?? VoiceLoop.defaultSpeechRate
        speechPitch = defaults.object(forKey: StorageKey.speechPitch) as? Float ?? VoiceLoop.defaultSpeechPitch
        pausesOtherAudio = defaults.object(forKey: StorageKey.pausesOtherAudio) as? Bool ?? true
        pronunciationsFirstLaunch = Self.pronunciationsFirstLaunch(in: defaults)
        pronunciationRecords = Self.savedPronunciationRecords(in: defaults, unstampedAt: pronunciationsFirstLaunch)
        pronunciations = Self.livePronunciations(pronunciationRecords)
        self.pronunciationSyncStore = pronunciationSyncStore
        applyVoiceSettings()
        if let pronunciationSyncStore {
            mergeSyncedPronunciations()
            pronunciationSyncStore.onExternalChange { [weak self] in
                self?.mergeSyncedPronunciations()
            }
        }
        // After the saved voice is set: a Kokoro voice keeps its model.
        voiceLoop.removeUnusedKokoroModel()
        observeAppActivation()
        // A device change ends hands-free voice mode. Push-to-talk stays open.
        voiceLoop.onStoppedForDeviceChange = { [weak self] in
            self?.leaveVoiceMode()
        }
        voiceLoop.onPushToTalkStartFailed = { [weak self] error in
            self?.leaveVoiceMode()
            self?.errorMessage = userMessage(for: error)
        }
    }

    isolated deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    #if DEBUG
    /// A model with sample data and no Telegram session, for SwiftUI previews.
    public convenience init(previewChats: [BotChat], messages: [ChatID: [ChatMessage]], authState: AuthState) {
        self.init(previewChats: previewChats, messages: messages, authState: authState, voiceLoop: VoiceLoop(), defaults: .standard)
    }

    /// The same, on the voice loop and defaults a test passes.
    package convenience init(
        previewChats: [BotChat],
        messages: [ChatID: [ChatMessage]],
        authState: AuthState,
        voiceLoop: VoiceLoop,
        defaults: UserDefaults
    ) {
        self.init(link: nil, voiceLoop: voiceLoop, defaults: defaults, hasCredentials: true)
        self.authState = authState
        chats = previewChats
        chatsLoaded = true
        self.messages = messages
        selectedChatID = previewChats.first?.id
    }
    #endif

    /// Logs a voice setting changed to `value`, by its storage key, so the logs say what a reply
    /// or preview was spoken with. Nothing if it is unchanged. A slider logs each step it passes.
    private func logSettingChange<Value: Equatable & CustomStringConvertible>(_ setting: String, from old: Value, to value: Value) {
        guard value != old else { return }
        Self.log.info("setting changed", ["setting": setting, "from": old, "to": value])
    }

    private func applyVoiceSettings() {
        voiceLoop.pauseThreshold = .seconds(pauseThreshold)
        // Before the voice: choosing a Kokoro voice loads the model chosen by then.
        voiceLoop.kokoroModelVariant = kokoroModelVariant
        voiceLoop.voiceIdentifier = voiceIdentifier
        voiceLoop.speechRate = speechRate
        voiceLoop.speechPitch = speechPitch
        voiceLoop.pausesOtherAudio = pausesOtherAudio
        voiceLoop.pronunciations = pronunciations
    }

    /// The Kokoro model saved in `defaults`: nil if none was chosen, and the default model if
    /// nothing is saved or it names no model.
    private static func savedKokoroModelVariant(in defaults: UserDefaults) -> KokoroModelVariant? {
        let saved = defaults.string(forKey: StorageKey.kokoroModelVariant)
        if saved == noKokoroModel { return nil }
        return saved.flatMap(KokoroModelVariant.init(rawValue:)) ?? VoiceLoop.defaultKokoroModelVariant
    }

    /// The pronunciation records saved in `defaults`, or none if there are none or they can't be
    /// read. One saved before sync was last written at `unstampedAt`.
    private static func savedPronunciationRecords(in defaults: UserDefaults, unstampedAt: Date) -> [PronunciationRecord] {
        guard let data = defaults.data(forKey: StorageKey.pronunciations) else { return [] }
        do {
            return try PronunciationRecord.decoded(from: data, unstampedAt: unstampedAt)
        } catch {
            log.error("saved pronunciations unreadable; starting with none", error.logCodes())
            return []
        }
    }

    /// When this device first launched a build that syncs pronunciations: saved in `defaults` at
    /// that launch, and kept.
    private static func pronunciationsFirstLaunch(in defaults: UserDefaults) -> Date {
        if let saved = defaults.object(forKey: StorageKey.pronunciationsFirstLaunch) as? Date {
            return saved
        }
        let now = Date()
        defaults.set(now, forKey: StorageKey.pronunciationsFirstLaunch)
        return now
    }

    /// The pronunciations of `records` that aren't tombstones, in order.
    private static func livePronunciations(_ records: [PronunciationRecord]) -> [Pronunciation] {
        records.filter { !$0.deleted }.map(\.pronunciation)
    }

    /// Brings `pronunciationRecords` up to date with an edit in settings: a pronunciation that is
    /// new or changed is stamped now, and one removed becomes a tombstone. Saves them, here and
    /// to the sync store, if any record changed.
    private func recordPronunciationChanges() {
        let now = Date()
        let recordsByID = Dictionary(pronunciationRecords.map { ($0.id, $0) }) { first, _ in first }
        var records = pronunciations.map { pronunciation in
            if let record = recordsByID[pronunciation.id], !record.deleted, record.pronunciation == pronunciation {
                return record
            }
            return PronunciationRecord(pronunciation, updatedAt: now)
        }
        let liveIDs = Set(pronunciations.map(\.id))
        for record in pronunciationRecords where !liveIDs.contains(record.id) {
            records.append(record.deleted ? record : .tombstone(id: record.id, updatedAt: now))
        }
        records = PronunciationSync.pruned(records, now: now)
        guard records != pronunciationRecords else { return }
        pronunciationRecords = records
        savePronunciationRecords(syncing: true)
    }

    /// Merges the records in the sync store into this device's, at launch, each time the app comes
    /// back to the foreground, and each time another device's arrive: for each pronunciation the
    /// record written last wins. The first merge that brings in pronunciations this device hasn't
    /// seen also keeps one per word (see `PronunciationSync.deduplicatedByWord`). Writes the
    /// result back to the store only if it has other records than the store, order aside, so two
    /// devices stop once they agree.
    private func mergeSyncedPronunciations() {
        guard let pronunciationSyncStore else { return }
        var synced: [PronunciationRecord] = []
        if let data = pronunciationSyncStore.data {
            do {
                synced = try PronunciationRecord.decoded(from: data, unstampedAt: pronunciationsFirstLaunch)
            } catch {
                // Perhaps saved by a newer build. Written over, it would only be written back.
                Self.log.error("synced pronunciations unreadable; not merged", error.logCodes())
                return
            }
        }
        let now = Date()
        var merged = PronunciationSync.merged(pronunciationRecords, synced)
        let localIDs = Set(pronunciationRecords.map(\.id))
        if !defaults.bool(forKey: StorageKey.pronunciationsMergedFromICloud),
           synced.contains(where: { !localIDs.contains($0.id) }) {
            merged = PronunciationSync.deduplicatedByWord(merged, now: now)
            defaults.set(true, forKey: StorageKey.pronunciationsMergedFromICloud)
        }
        merged = PronunciationSync.pruned(merged, now: now)
        let changedHere = merged != pronunciationRecords
        let storeDiffers = Set(merged) != Set(PronunciationSync.pruned(synced, now: now))
        if changedHere {
            pronunciationRecords = merged
            isApplyingSyncedPronunciations = true
            pronunciations = Self.livePronunciations(merged)
            isApplyingSyncedPronunciations = false
        }
        guard changedHere || storeDiffers else { return }
        savePronunciationRecords(syncing: storeDiffers)
        Self.log.info("pronunciations merged", [
            "pronunciations": pronunciations.count,
            "tombstones": merged.count - pronunciations.count,
            "changedHere": changedHere,
            "wroteBack": storeDiffers,
        ])
    }

    /// Saves `pronunciationRecords` in the user defaults and, when `syncing`, to the sync store.
    private func savePronunciationRecords(syncing: Bool) {
        let data: Data
        do {
            data = try PronunciationRecord.encoded(pronunciationRecords)
        } catch {
            Self.log.error("saving pronunciations failed", error.logCodes())
            return
        }
        defaults.set(data, forKey: StorageKey.pronunciations)
        guard syncing, let pronunciationSyncStore else { return }
        if data.count > PronunciationSync.storeLimit {
            Self.log.error("pronunciations too large to sync", ["bytes": data.count])
        }
        pronunciationSyncStore.save(data)
    }

    /// Each activation, and each time the app leaves the foreground (to the background on iOS, or
    /// to another app on macOS), goes to `appDidBecomeActive()` or `appDidLeaveForeground()` as
    /// the system posts it. Main-queue observers keep them in the order they came, which an
    /// activation's slower work below must not hold up.
    ///
    /// Each activation also removes unused Kokoro models and, on iOS, logs the alerts in
    /// Notification Center and refreshes notification permission, requesting the current APNs
    /// token. Scene-based apps post these notifications even though they don't call the
    /// UIApplicationDelegate methods.
    private func observeAppActivation() {
        #if os(iOS)
        let becameActive = UIApplication.didBecomeActiveNotification
        let leftForeground = UIApplication.didEnterBackgroundNotification
        #elseif os(macOS)
        let becameActive = NSApplication.didBecomeActiveNotification
        let leftForeground = NSApplication.didResignActiveNotification
        #endif
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: becameActive, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appDidBecomeActive() }
            },
            center.addObserver(forName: leftForeground, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appDidLeaveForeground() }
            },
        ]
        let activations = center.notifications(named: becameActive)
        Task { [weak self] in
            for await _ in activations {
                guard let self else { return }
                self.voiceLoop.removeUnusedKokoroModel()
                #if os(iOS)
                await self.logAlertsInNotificationCenter()
                await self.notificationAccess.refresh()
                #endif
            }
        }
    }

    /// The app came to the foreground. Package so the tests can call it in place of the system's
    /// notification, which would reach every test's model.
    package func appDidBecomeActive() {
        Self.log.notice("app became active", [
            "authState": authState.logName,
            "chatsLoaded": chatsLoaded,
            "newestShownIDs": newestShownIDs,
        ])
        isAppActive = true
        sendOnlineStatus()
        openSharedFiles()
        // Another device may have changed them while this one was away.
        pronunciationSyncStore?.refresh()
        mergeSyncedPronunciations()
    }

    /// The app left the foreground. Package for the tests, as `appDidBecomeActive()` is.
    package func appDidLeaveForeground() {
        Self.log.notice("app left the foreground", [
            "authState": authState.logName,
            "newestShownIDs": newestShownIDs,
        ])
        isAppActive = false
        cancelVoiceModeLaunch()
        sendOnlineStatus()
    }

    /// Tells TDLib whether the app is in the foreground (see `TelegramLink.setOnline(_:)`), so
    /// that coming back replaces a dead connection at once and TDLib fetches what arrived
    /// meanwhile. Only once logged in: TDLib's account status needs an account.
    private func sendOnlineStatus() {
        guard let link, authState == .ready else { return }
        let isOnline = isAppActive
        let previous = onlineStatusTask
        onlineStatusTask = Task {
            await previous?.value
            do {
                try await link.setOnline(isOnline)
                Self.log.notice("telegram online status set", ["online": isOnline])
            } catch {
                Self.log.error("setting telegram online status failed", error.logContext(["online": String(isOnline)]))
            }
        }
    }

    #if os(iOS)
    /// Logs each Telegram alert still in Notification Center: what arrived while the app was away,
    /// when, and whether its message is shown yet. A tapped alert leaves Notification Center, and
    /// `openNotification(_:)` logs it instead. Not in `appDidBecomeActive()`: a test process has no
    /// app bundle for `UNUserNotificationCenter`.
    private func logAlertsInNotificationCenter() async {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        Self.log.notice("alerts in notification center", ["count": delivered.count])
        for notification in delivered {
            guard let target = TelegramNotification(userInfo: notification.request.content.userInfo) else {
                Self.log.info("alert in notification center", ["chatID": "notPrivate"])
                continue
            }
            Self.log.info("alert in notification center", [
                "chatID": target.chatID,
                "messageID": target.messageID?.description ?? "none",
                "deliveredSecondsAgo": Int(-notification.date.timeIntervalSinceNow),
                "botChat": isBotChat(target.chatID),
                "messageShown": target.messageID.map { isShown($0, in: target.chatID) }?.description ?? "unknown",
            ])
        }
    }
    #endif

    /// Says a sample sentence in the chosen voice, speed and pitch, for the settings voice picker and the
    /// speed and pitch sliders. Says nothing for a Kokoro voice whose model isn't ready yet, rather than
    /// name it in another voice; settings shows the model's download instead. Either way it cuts off the
    /// preview before.
    public func previewVoice() {
        // A voice not on offer in this language isn't used: the best system voice speaks instead.
        let voice = voiceLoop.chosenVoice ?? voiceLoop.voices.first { $0.engine == .system }
        if voice?.engine == .kokoro, voiceLoop.kokoroModelState != .ready {
            // The preview before would carry on in the voice just replaced.
            voiceLoop.stopPreview()
            return
        }
        let name = voice?.name ?? "default"
        voiceLoop.preview("This is how I sound with the \(name) voice.")
    }

    /// Deletes every stored Kokoro model, for settings, and chooses no model, so none downloads
    /// again until one is chosen. Until then the best system voice speaks for a Kokoro voice.
    public func deleteKokoroModels() {
        // First, so the deletion finds no model to download again.
        kokoroModelVariant = nil
        voiceLoop.deleteKokoroModels()
    }

    /// Where iOS puts the copy of a file it opens in Winston, as LSSupportsOpeningDocumentsInPlace
    /// is NO: Documents/Inbox, or tmp/<bundle ID>-Inbox for some imports from Files. None on the
    /// Mac, which hands over the file itself, Adam's own, which stays.
    private static var appOpenedFileInboxes: [URL] {
        #if os(iOS)
        var inboxes = [URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)]
        if let bundleID = Bundle.main.bundleIdentifier {
            inboxes.append(URL.temporaryDirectory.appending(path: "\(bundleID)-Inbox", directoryHint: .isDirectory))
        }
        return inboxes
        #else
        []
        #endif
    }

    /// The share extension's outbox in the App Group container, on iOS only. The Mac app has no share
    /// extension, and reading another app group's container there would make macOS ask Adam for access.
    private static func appShareOutbox() -> ShareOutbox? {
        #if os(iOS)
        ShareOutbox.appGroup()
        #else
        nil
        #endif
    }

    /// Where TDLib keeps its data, and how the app describes itself to Telegram.
    static func telegramConfig(_ secrets: AppSecrets) -> TelegramConfig {
        let directory = URL.applicationSupportDirectory.appending(path: "Telegram", directoryHint: .isDirectory)
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        #if os(iOS)
        let deviceModel = UIDevice.current.model
        let systemVersion = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #else
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let deviceModel = "Mac"
        let systemVersion = "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        #endif
        return TelegramConfig(
            apiID: secrets.apiID,
            apiHash: secrets.apiHash,
            databaseDirectory: directory.appending(path: "db", directoryHint: .isDirectory),
            filesDirectory: directory.appending(path: "files", directoryHint: .isDirectory),
            deviceModel: deviceModel,
            systemVersion: systemVersion,
            applicationVersion: "\(version) (\(build))"
        )
    }

    // MARK: - Startup

    /// Starts consuming the Telegram and voice streams, then starts TDLib. Only the first call does anything:
    /// `TelegramLink.start()` runs once per instance, and TelegramLink restarts itself after a logout.
    public func start() {
        guard let link, !started else { return }
        started = true
        removeOpenedFileLeftovers()
        Task {
            for await state in link.authStates {
                handle(state)
            }
        }
        Task {
            for await event in link.events {
                handle(event)
            }
        }
        Task {
            for await utterance in voiceLoop.utterances {
                // To the chat push-to-talk was entered in, if it was (see `pushToTalkChat`).
                guard let chat = pushToTalkChat ?? currentChat?.id else { continue }
                await sendText(utterance.messageText, to: chat)
            }
        }
        Task {
            do {
                try await link.start()
            } catch {
                Self.log.error("Telegram start failed", error.logContext())
                startError = userMessage(for: error)
                voiceModeRequested = false
            }
        }
    }

    /// Closes the Telegram session cleanly before the app quits. See `TelegramLink.closeForTermination()`.
    public func closeForQuit() async {
        voiceLoop.stop()
        await link?.closeForTermination()
    }

    /// The same, for `applicationWillTerminate`, which must finish before it returns. Waits at
    /// most `timeout`. TelegramLink isn't main-actor isolated, so blocking here can't deadlock it.
    public func closeForQuitBlocking(timeout: DispatchTimeInterval = .seconds(3)) {
        voiceLoop.stop()
        guard let link else { return }
        let closed = DispatchSemaphore(value: 0)
        Task.detached {
            await link.closeForTermination()
            closed.signal()
        }
        _ = closed.wait(timeout: .now() + timeout)
    }

    // MARK: - Login

    public func submitPhoneNumber(_ phoneNumber: String) async throws {
        try await link?.submitPhoneNumber(phoneNumber)
    }

    public func submitCode(_ code: String) async throws {
        try await link?.submitCode(code)
    }

    public func submitPassword(_ password: String) async throws {
        try await link?.submitPassword(password)
    }

    public func logOut() async {
        // TDLib's closing as the app quits comes as `.loggingOut` too, but keeps what it was sending.
        isLogOutRequested = true
        do {
            try await link?.logOut()
        } catch {
            isLogOutRequested = false
            Self.log.error("log out failed", error.logContext())
            errorMessage = userMessage(for: error)
        }
    }

    private func handle(_ state: AuthState) {
        authState = state
        if state != .starting && state != .ready { cancelVoiceModeLaunch() }
        pushRegistration.setAuthorized(state == .ready)
        switch state {
        case .ready:
            sendOnlineStatus()
            Task { await loadChats() }
        case .loggingOut:
            if isLogOutRequested {
                isLogOutRequested = false
                // Logged out, TDLib drops its pending messages, so these uploads end here. Not as it
                // closes for the app to quit: it sends them on the next launch, from their files.
                loggedOutSessionGeneration = sessionGeneration
                discardOpenedFileUploads()
                // The chats kept and closed were the account's, and the next login may be another
                // one's: a bot's chat has the same ID in each. TDLib forgets the account's chats too.
                shownChatIDs = []
                closedChats = [:]
            }
            clearSession()
        case .closed:
            isLogOutRequested = false
            clearSession()
        default:
            break
        }
    }

    private func clearSession() {
        sessionGeneration += 1
        pendingNotification = nil
        reloadChatsForNotification = false
        notificationErrorMessage = nil
        pushToTalkChat = nil
        if isVoiceMode {
            voiceLoop.stop()
            voiceLoop.isPushToTalk = false
            isVoiceMode = false
        }
        chats = []
        chatsLoaded = false
        chatsError = nil
        messages = [:]
        typingChats = []
        addedThumbsUp = nil
        thumbsUpBeingAdded = nil
        thumbsUpBeingRemoved = nil
        downloadedFiles = [:]
        // Their outcomes won't come to this session. After a logout their files are gone already;
        // closing as the app quits, TDLib keeps its pending messages to send on the next launch,
        // so their files stay until that launch's sweep finds them a day old.
        openedFileUploads = [:]
        earlyUploadOutcomes = [:]
    }

    // MARK: - Chats

    /// A tap can arrive before SwiftUI appears or before Telegram has restored its session.
    /// Keep it until the bot list is loaded; never start voice mode from a notification.
    public func openNotification(_ notification: TelegramNotification) {
        Self.log.notice("opening notification", [
            "chatID": notification.chatID,
            "messageID": notification.messageID?.description ?? "none",
            "authState": authState.logName,
            "chatsLoaded": chatsLoaded,
            // Whether the alert's message is already shown, so a missed one stands out.
            "messageShown": notification.messageID.map { isShown($0, in: notification.chatID) }?.description ?? "unknown",
        ])
        notificationOpenCount += 1
        cancelVoiceModeLaunch()
        notificationErrorMessage = nil
        pendingNotification = notification
        start()
        if authState == .ready {
            Task {
                if isBotChat(notification.chatID) {
                    await openPendingNotification()
                } else {
                    await loadChats()
                }
            }
        }
    }

    private func openPendingNotification() async {
        guard authState == .ready, let notification = pendingNotification, let link else { return }
        let generation = sessionGeneration
        do {
            if let accountID = notification.accountID {
                let currentAccount = try await link.currentUserID()
                guard generation == sessionGeneration, pendingNotification == notification else { return }
                if accountID != currentAccount {
                    pendingNotification = nil
                    notificationErrorMessage = "This notification belongs to a different Telegram account."
                    return
                }
            }
            guard authState == .ready, generation == sessionGeneration,
                  pendingNotification == notification else { return }
            if isBotChat(notification.chatID) {
                pendingNotification = nil
                selectedChatID = notification.chatID
            } else if closedChats[notification.chatID] != nil {
                // Tapping a closed chat's alert opens it again. The tap stays pending for the load
                // that shows the chat, which then opens it: the next one, after any under way.
                markReopened(notification.chatID, by: "notification")
                reloadChatsForReopenedChat = true
                if !isLoadingChats { Task { await loadChats() } }
            } else {
                pendingNotification = nil
                notificationErrorMessage = "This chat isn't available in Winston. Open it in Telegram."
            }
        } catch {
            Self.log.error("opening notification failed", error.tdlibLogCodes())
            guard generation == sessionGeneration, pendingNotification == notification else { return }
            notificationErrorMessage = "Couldn't open the notification. Please try again."
        }
    }

    public var currentChat: BotChat? {
        chats.first { $0.id == selectedChatID }
    }

    /// Once push-to-talk starts, follow the recipient even if a notification changes the selection.
    public var pushToTalkTitle: ChatTitle? {
        guard let chat = chats.first(where: { $0.id == pushToTalkRecipient }) else { return nil }
        return ChatTitle(chat: chat, typingChats: typingChats)
    }

    /// The bot's latest message in the chat push-to-talk sends to, which the sheet's 👍 button
    /// toggles Adam's 👍 on (`toggleThumbsUpOnPushToTalkReply()`). Nil when the bot hasn't written.
    /// The newest by ID, not the last in the list: a history reload puts messages it didn't read
    /// after the ones it did, though they can be older (see `loadChats()`).
    public var pushToTalkLatestReply: ChatMessage? {
        pushToTalkRecipient.flatMap { messages[$0] }?.filter { !$0.isOutgoing }.max { $0.id < $1.id }
    }

    /// The chat push-to-talk sends to: the one it was entered in once it starts (see
    /// `pushToTalkChat`), the one shown until then.
    private var pushToTalkRecipient: ChatID? {
        voiceLoop.isPushToTalk ? pushToTalkChat : selectedChatID
    }

    public var currentMessages: [ChatMessage] {
        currentChat.flatMap { messages[$0.id] } ?? []
    }

    public var isBotTyping: Bool {
        currentChat.map { typingChats.contains($0.id) } ?? false
    }

    /// Tells the voice loop whether the bot in the current chat is typing a reply, for the taps it
    /// plays once when typing starts. Called whenever `typingChats`, `selectedChatID` or `chats`
    /// change. The loop plays nothing while voice mode is off, so this needs no check for it.
    /// Typing ends with the bot's message or TDLib's cancel, which comes once the bot stops
    /// refreshing it.
    private func updateAgentWorking() {
        voiceLoop.isAgentWorking = isBotTyping
    }

    /// The bot's latest message in the current chat.
    public var latestIncomingMessage: ChatMessage? {
        currentMessages.last { !$0.isOutgoing }
    }

    /// Loads the bot chats and their recent history.
    public func loadChats() async {
        guard let link else { return }
        guard !isLoadingChats else {
            // A tap may name a new bot that wasn't in this load's chat-list snapshot.
            // Coalesce those requests into one fresh load after the history work finishes.
            if pendingNotification != nil { reloadChatsForNotification = true }
            return
        }
        let generation = sessionGeneration
        isLoadingChats = true
        // This load shows a chat reopened before now.
        reloadChatsForReopenedChat = false
        deletedWhileLoading = [:]
        Self.log.info("chat load started")
        defer {
            isLoadingChats = false
            deletedWhileLoading = [:]
            let needsReload = (reloadChatsForNotification && pendingNotification != nil)
                || reloadChatsForReopenedChat
                || generation != sessionGeneration
            reloadChatsForNotification = false
            reloadChatsForReopenedChat = false
            if needsReload, authState == .ready {
                Task { await loadChats() }
            }
        }
        chatsError = nil
        do {
            // botChats() lists every bot chat in Telegram's main chat list by recency. Drop @BotFather.
            let listedChats = try await link.botChats()
                .filter { $0.username?.lowercased() != "botfather" }
            let repliedChats = await closedChatsWithReplies(in: listedChats, link: link)
            let kept = await keptChats(missingFrom: listedChats, link: link)
            // Nothing is saved for a session that has ended, as after a logout.
            guard generation == sessionGeneration else { return }
            for chat in repliedChats {
                closedChats[chat] = nil
                Self.log.notice("closed chat reopened", ["chatID": chat, "by": "reply"])
            }
            // Leave out the chats Adam closed, one closed while this load ran included. Sort by title
            // so the picker is stable.
            let loadedChats = (listedChats + kept.chats)
                .filter { closedChats[$0.id] == nil }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            Self.log.info("bot chats loaded", [
                "count": loadedChats.count,
                "kept": kept.chats.count,
                "forgotten": kept.forgottenIDs.count,
            ])
            chats = loadedChats
            // Added to, not replaced: a chat reopened while this load ran was saved meanwhile.
            var saved = shownChatIDs.filter { !kept.forgottenIDs.contains($0) }
            for id in chats.map(\.id) where !saved.contains(id) {
                saved.append(id)
            }
            shownChatIDs = saved
            chatsLoaded = true
            if currentChat == nil {
                selectedChatID = chats.first?.id
            }
            if currentChat == nil { voiceModeRequested = false }
            // Use this fresh snapshot immediately when it contains the tapped bot.
            // Only an unresolved target needs the queued refresh after history loads.
            if !reloadChatsForNotification || pendingNotification.map({ isBotChat($0.chatID) }) == true {
                await openPendingNotification()
            }
        } catch {
            Self.log.error("loading bot chats failed", error.logContext())
            guard generation == sessionGeneration else { return }
            chatsError = userMessage(for: error)
            if currentChat == nil { voiceModeRequested = false }
            return
        }
        guard generation == sessionGeneration else { return }
        for chat in chats {
            do {
                let read = try await link.history(in: chat.id, limit: 50)
                guard generation == sessionGeneration else { return }
                // Closed while its history loaded.
                guard isBotChat(chat.id) else { continue }
                // Not the messages deleted since TDLib read them, as auto-delete does.
                let deleted = deletedWhileLoading[chat.id] ?? []
                let history = read.filter { !deleted.contains($0.id) }
                // Keep anything that arrived as an event while the history was loading.
                let historyIDs = Set(history.map(\.id))
                let shown = messages[chat.id] ?? []
                let newer = shown.filter { !historyIDs.contains($0.id) }
                messages[chat.id] = history + newer
                let shownIDs = Set(shown.map(\.id))
                // Messages the history had that the model didn't show yet, such as one TDLib
                // delivered before the bot chats loaded.
                let added = history.filter { !shownIDs.contains($0.id) }
                Self.log.info("chat history merged", [
                    "chatID": chat.id,
                    "shownBefore": shown.count,
                    "read": history.count,
                    "added": added.count,
                    // The newest few by ID, to match with an alert or an ignored message.
                    "newestAddedIDs": added.suffix(10).map(\.id.description).joined(separator: ","),
                    "keptFromEvents": newer.count,
                    "newestID": messages[chat.id]?.last?.id.rawValue ?? 0,
                ])
            } catch {
                Self.log.error("loading chat history failed", error.logContext(["chatID": chat.id.description]))
                guard generation == sessionGeneration else { return }
                guard isBotChat(chat.id) else { continue }
                errorMessage = "Couldn't load the history for \(chat.title): \(userMessage(for: error))"
            }
        }
    }

    /// The bot chats shown before, as saved, that `listed`, Telegram's main chat list, leaves out.
    /// Telegram takes a chat off its lists once it has no messages, as when auto-delete has removed
    /// them all, but the chat is still there, and its bot's next message comes to it, so Winston
    /// keeps showing it. One TDLib doesn't know, or that is no longer a bot chat, is left out and
    /// forgotten, in `forgottenIDs`. One TDLib couldn't look up for another reason, such as closing
    /// as the app quits, stays saved, and stays shown if it is now.
    private func keptChats(
        missingFrom listed: [BotChat],
        link: TelegramLink
    ) async -> (chats: [BotChat], forgottenIDs: Set<ChatID>) {
        let listedIDs = Set(listed.map(\.id))
        var kept: [BotChat] = []
        var forgottenIDs: Set<ChatID> = []
        for id in shownChatIDs where !listedIDs.contains(id) {
            do {
                if let chat = try await link.botChat(id) {
                    kept.append(chat)
                } else {
                    Self.log.notice("shown chat left out: no longer a bot chat", ["chatID": id])
                    forgottenIDs.insert(id)
                }
            } catch TelegramLinkError.tdlib(let code, _) where code == 400 {
                Self.log.notice("shown chat left out: TDLib doesn't know it", ["chatID": id, "tdlibCode": code])
                forgottenIDs.insert(id)
            } catch {
                Self.log.error("shown chat couldn't be looked up", error.tdlibLogCodes(["chatID": id.description]))
                if let shown = chats.first(where: { $0.id == id }) {
                    kept.append(shown)
                }
            }
        }
        return (kept, forgottenIDs)
    }

    /// Closes a bot chat: Winston stops showing it, now and after a relaunch, even while Telegram
    /// still lists it, until its bot sends a new message or its alert is tapped. Telegram's chat is
    /// left as it is. If it was the chat shown, the first chat left is shown, and voice mode, which
    /// was talking to it, ends.
    public func closeChat(_ chat: ChatID) {
        guard isBotChat(chat) else { return }
        let newestReply = messages[chat]?.filter { !$0.isOutgoing }.map(\.id).max() ?? MessageID(0)
        closedChats[chat] = ClosedChat(
            closedAt: Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)),
            newestReply: newestReply
        )
        Self.log.notice("chat closed", ["chatID": chat, "newestReplyID": newestReply])
        chats.removeAll { $0.id == chat }
        shownChatIDs.removeAll { $0 == chat }
        messages[chat] = nil
        typingChats.remove(chat)
        guard selectedChatID == chat else { return }
        if isVoiceMode { leaveVoiceMode() }
        selectedChatID = chats.first?.id
    }

    /// Whether `message` brings back a `closed` chat: a message from its bot sent after the close,
    /// or in the same second (Telegram dates messages to the second) and newer than the ones shown
    /// then. Not one of Adam's own, sent from Winston before the close or from another Telegram app.
    private static func reopens(_ message: ChatMessage, closed: ClosedChat) -> Bool {
        guard !message.isOutgoing else { return false }
        return message.date > closed.closedAt || (message.date == closed.closedAt && message.id > closed.newestReply)
    }

    /// How many of a closed chat's newest messages a load looks through for a reply since the close:
    /// as many as a chat's history shows.
    private static let closedChatMessagesChecked = 50

    /// The chats in `listed`, Telegram's main chat list, that Adam closed and whose bot has written
    /// since, as while Winston wasn't running. One whose messages can't be read stays closed.
    private func closedChatsWithReplies(in listed: [BotChat], link: TelegramLink) async -> [ChatID] {
        var replied: [ChatID] = []
        for chat in listed {
            guard let closed = closedChats[chat.id] else { continue }
            do {
                let newest = try await link.history(in: chat.id, limit: Self.closedChatMessagesChecked)
                if newest.contains(where: { Self.reopens($0, closed: closed) }) {
                    replied.append(chat.id)
                }
            } catch {
                Self.log.error("closed chat's messages unread", error.tdlibLogCodes(["chatID": chat.id.description]))
            }
        }
        return replied
    }

    /// Opens a closed chat again, and loads the chats to show it.
    private func reopen(_ chat: ChatID, by reason: String) {
        markReopened(chat, by: reason)
        reloadChatsForReopenedChat = true
        Task { await loadChats() }
    }

    /// Takes a chat off the closed chats, for the next load to show. It is saved as shown at once,
    /// so a load finds it by ID even if Telegram doesn't list it, as when the chat is archived or has
    /// no messages left, or if that load fails and its messages expire before the next one.
    private func markReopened(_ chat: ChatID, by reason: String) {
        closedChats[chat] = nil
        if !shownChatIDs.contains(chat) { shownChatIDs.append(chat) }
        Self.log.notice("closed chat reopened", ["chatID": chat, "by": reason])
    }

    /// The IDs of the bot chats shown, as saved, with any TDLib couldn't look up at the last load.
    private var shownChatIDs: [ChatID] {
        get { (defaults.array(forKey: StorageKey.shownChatIDs) as? [Int64] ?? []).map(ChatID.init) }
        set { defaults.set(newValue.map(\.rawValue), forKey: StorageKey.shownChatIDs) }
    }

    /// The closed chats as `closedChats` saves them.
    private static func savedClosedChats(in defaults: UserDefaults) -> [ChatID: ClosedChat] {
        guard let data = defaults.data(forKey: StorageKey.closedChats) else { return [:] }
        let saved: [String: ClosedChat]
        do {
            saved = try JSONDecoder().decode([String: ClosedChat].self, from: data)
        } catch {
            log.error("reading closed chats failed", error.logContext())
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: saved.compactMap { chat, closed in
            Int64(chat).map { (ChatID($0), closed) }
        })
    }

    private func isBotChat(_ chat: ChatID) -> Bool {
        chats.contains { $0.id == chat }
    }

    private func isShown(_ message: MessageID, in chat: ChatID) -> Bool {
        messages[chat]?.contains { $0.id == message } ?? false
    }

    /// Each bot chat's newest shown message ID, as `chatID:messageID` pairs, for the lifecycle
    /// logs: comparing them before and after the app was away shows what arrived meanwhile.
    private var newestShownIDs: String {
        chats.map { "\($0.id):\(messages[$0.id]?.last?.id.description ?? "none")" }.joined(separator: ",")
    }

    private func handle(_ event: ChatEvent) {
        switch event {
        case .newMessage(let message):
            guard isBotChat(message.chatID) else {
                if let closed = closedChats[message.chatID], Self.reopens(message, closed: closed) {
                    reopen(message.chatID, by: "reply")
                } else {
                    logIgnoredMessage(message)
                }
                return
            }
            let isNew = upsert(message, replacing: message.id)
            Self.log.info(isNew ? "message delivered" : "message already shown, replaced", [
                "chatID": message.chatID,
                "messageID": message.id,
                "outgoing": message.isOutgoing,
                "pending": message.sendState == .pending,
                "currentChat": message.chatID == currentChat?.id,
            ])
            if !message.isOutgoing {
                if typingChats.remove(message.chatID) != nil {
                    Self.log.info("bot typing ended by its message", [
                        "chatID": message.chatID,
                        "messageID": message.id,
                    ])
                }
                if isNew, isVoiceMode, message.chatID == currentChat?.id {
                    speak(message)
                }
            }
        case .reactionsChanged(let chat, let id, let reactions):
            var botAddedReaction = false
            var showsMyThumbsUp = false
            updateMessage(id, in: chat) { message in
                let before = message.othersReactionCounts
                message.reactions = reactions
                botAddedReaction = message.othersReactionCounts.contains { $0.value > before[$0.key, default: 0] }
                showsMyThumbsUp = message.hasMyThumbsUp
            }
            // In voice mode Adam may not be looking, so the bot's reaction in the chat he's in chimes. Every
            // emoji plays the same chime.
            if botAddedReaction, isVoiceMode, chat == currentChat?.id {
                voiceLoop.play(.reaction)
            }
            if showsMyThumbsUp, let adding = thumbsUpBeingAdded, adding == (chat, id) {
                thumbsUpBeingAdded = nil
                if chat == currentChat?.id {
                    addedThumbsUp = AddedThumbsUp(messageID: id, number: (addedThumbsUp?.number ?? 0) + 1)
                }
            }
            if !showsMyThumbsUp, let removing = thumbsUpBeingRemoved, removing == (chat, id) {
                thumbsUpBeingRemoved = nil
            }
        case .typing(let chat, let isTyping):
            guard isBotChat(chat) else { return }
            let changed = isTyping ? typingChats.insert(chat).inserted : typingChats.remove(chat) != nil
            if changed {
                Self.log.info(isTyping ? "bot typing started" : "bot typing stopped", [
                    "chatID": chat,
                    "currentChat": chat == currentChat?.id,
                ])
            }
        case .titleChanged(let chat, let title):
            // The picker is sorted by title, so keep it sorted after a rename.
            guard let index = chats.firstIndex(where: { $0.id == chat }), chats[index].title != title else { return }
            var renamed = chats
            renamed[index].title = title
            chats = renamed.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .sendSucceeded(let chat, let oldID, let message):
            settleUpload(of: PendingMessage(chat: chat, id: oldID), .sent)
            guard isBotChat(chat) else { return }
            let isNew = upsert(message, replacing: oldID)
            Self.log.info("sent message confirmed", [
                "chatID": chat,
                "oldID": oldID,
                "messageID": message.id,
                // False means the pending message wasn't shown, so the sent one was added.
                "replacedPending": !isNew,
            ])
        case .sendFailed(let chat, let id, let error):
            updateMessage(id, in: chat) { $0.sendState = .failed(error) }
            settleUpload(of: PendingMessage(chat: chat, id: id), .failed(error))
        case .messagesDeleted(let chat, let ids):
            // Auto-delete removes each message as it expires. The chat stays, with "No Messages"
            // once the last one goes.
            if isLoadingChats {
                deletedWhileLoading[chat, default: []].formUnion(ids)
            }
            guard var shown = messages[chat] else { return }
            let deleted = Set(ids)
            let before = shown.count
            shown.removeAll { deleted.contains($0.id) }
            guard shown.count != before else { return }
            messages[chat] = shown
            Self.log.info("messages deleted", ["chatID": chat, "count": before - shown.count, "left": shown.count])
        }
    }

    /// Logs a new message the model ignores because its chat isn't a loaded bot chat. Until the
    /// bot chats first load, that ignores a bot's message too (the history load should pick it up
    /// again), so those go where the log file keeps them; later ones, from other chats, only at debug.
    private func logIgnoredMessage(_ message: ChatMessage) {
        let metadata: [String: CustomStringConvertible] = [
            "chatID": message.chatID,
            "messageID": message.id,
            "outgoing": message.isOutgoing,
        ]
        if chatsLoaded {
            Self.log.debug("message ignored: not a bot chat", metadata)
        } else {
            Self.log.notice("message ignored: bot chats not loaded yet", metadata)
        }
    }

    /// Replaces the message with ID `oldID`, or appends `message` if there is none. Returns true when appended.
    @discardableResult
    private func upsert(_ message: ChatMessage, replacing oldID: MessageID) -> Bool {
        var list = messages[message.chatID] ?? []
        let isNew: Bool
        if let index = list.firstIndex(where: { $0.id == oldID }) {
            list[index] = message
            isNew = false
        } else {
            list.append(message)
            isNew = true
        }
        messages[message.chatID] = list
        return isNew
    }

    private func updateMessage(_ id: MessageID, in chat: ChatID, _ change: (inout ChatMessage) -> Void) {
        guard var list = messages[chat], let index = list.firstIndex(where: { $0.id == id }) else { return }
        change(&list[index])
        messages[chat] = list
    }

    // MARK: - Sending

    /// Sends `text` exactly as given to the current chat. Returns false and sets `errorMessage` on failure.
    @discardableResult
    public func sendText(_ text: String) async -> Bool {
        guard let chat = currentChat else { return false }
        return await sendText(text, to: chat.id)
    }

    /// The same, to `chat` whichever chat is shown: for what push-to-talk heard (see `pushToTalkChat`).
    @discardableResult
    private func sendText(_ text: String, to chat: ChatID) async -> Bool {
        guard let link else { return false }
        do {
            try await link.sendText(text, to: chat)
            return true
        } catch {
            Self.log.error("sending text failed", error.logContext(["chatID": chat.description]))
            errorMessage = userMessage(for: error)
            return false
        }
    }

    /// Sends a picked photo, downscaled and re-encoded as JPEG, with an optional caption.
    /// `loadData` loads the picked photo's data; in the app it is `PhotosPickerItem.loadTransferable`, which
    /// returns nil when the photo can't be read. Returns false and sets `errorMessage` on failure.
    public func sendPhoto(caption: String, loadData: () async throws -> Data?) async -> Bool {
        guard let link, let chat = currentChat else { return false }
        isSendingAttachment = true
        defer { isSendingAttachment = false }
        do {
            guard let data = try await loadData() else {
                throw PhotoFiles.Failure.unreadableImage
            }
            // TDLib uploads after sendPhoto returns, and the sent message's photo can keep pointing at this
            // file, so it stays in the temporary directory for the system to clean up.
            let fileURL = try await PhotoFiles.jpegForSending(from: data)
            try await link.sendPhoto(fileURL: fileURL, caption: caption.isEmpty ? nil : caption, to: chat.id)
            return true
        } catch {
            // Codes only: a picked photo's load error can name the file, and a TDLib upload error's
            // message can hold the local path.
            Self.log.error("sending photo failed", error.tdlibLogCodes(["chatID": chat.id.description]))
            errorMessage = userMessage(for: error)
            return false
        }
    }

    /// Sends files as documents to the current chat, one message each in order, under their own names,
    /// with an optional caption on the first. `fileURLs` are the file picker's URL, or the files dropped
    /// on the window. Sets `errorMessage` on failure.
    ///
    /// Each file is copied first (see `DocumentFiles.copyForSending`), and if any can't be, none is
    /// sent. If TDLib turns one down, the ones after it aren't sent. Returns whether the first file, and
    /// so the caption, was sent: true when all were, and also when a later one was turned down.
    public func sendDocuments(caption: String, fileURLs: [URL]) async -> Bool {
        // The chat is the one shown now, even if Adam switches chats while the files are copied.
        guard let link, let chat = currentChat, !fileURLs.isEmpty else { return false }
        isSendingAttachment = true
        defer { isSendingAttachment = false }
        var copies: [URL] = []
        do {
            for fileURL in fileURLs {
                copies.append(try await DocumentFiles.copyForSending(from: fileURL))
            }
        } catch {
            // Nothing will upload the copies made so far, and they can be large.
            copies.forEach(DocumentFiles.removeCopy)
            showDocumentError(error, chat: chat)
            return false
        }
        for (index, copy) in copies.enumerated() {
            do {
                // TDLib uploads after sendDocument returns, and the sent message's document can keep
                // pointing at its copy, so a sent copy stays in the temporary directory for the system
                // to clean up.
                try await link.sendDocument(fileURL: copy, caption: index == 0 && !caption.isEmpty ? caption : nil, to: chat.id)
            } catch {
                // TDLib turned it down, so nothing will upload it or the ones after it.
                copies[index...].forEach(DocumentFiles.removeCopy)
                showDocumentError(error, chat: chat)
                return index > 0
            }
        }
        return true
    }

    private func showDocumentError(_ error: any Error, chat: BotChat) {
        // Codes only: a file error's description names the file, and a TDLib upload error's
        // message can hold the local path.
        Self.log.error("sending document failed", error.tdlibLogCodes(["chatID": chat.id.description]))
        errorMessage = userMessage(for: error)
    }

    // MARK: - Opened files

    /// Whether the agent sheet shows: a file was opened, or couldn't be sent, and Winston is
    /// logged in with its bot chats, the agents it lists. Until then the file waits, through a
    /// login if need be. The sheet also waits for whatever else is showing to close.
    public var isPickingAgentForOpenedFiles: Bool {
        (!openedFiles.isEmpty || openedFileError != nil) && authState == .ready && chatsLoaded
    }

    /// How many opened files are still being copied.
    public var openedFilesBeingCopied: Int {
        openedFiles.count(where: \.isBeingCopied)
    }

    /// A file opened in Winston from another app: Copy to Winston from the iOS share sheet, which
    /// hands over a copy in one of `openedFileInboxes`, or Open With or a drop on the Dock icon on
    /// the Mac, which hands over the file itself. It takes its place in `openedFiles` at once, for
    /// the agent sheet, and Winston copies it off the main actor (see `makeCopy(of:)`). The chat
    /// shown stays the same.
    public func openFile(at url: URL) {
        openFile(at: url, sharedFolder: nil)
    }

    /// A URL Winston was handed (`onOpenURL`): the share extension's (`ShareOutbox.openURL`),
    /// which opens Winston once it has saved files for it, or a file from another app, which
    /// goes to `openFile(at:)`. The extension's scans the outbox here too, not only on
    /// activation: Winston may be active already, beside the app shared from on an iPad.
    public func open(_ url: URL) {
        if ShareOutbox.isWinstonURL(url) {
            Self.log.notice("opened by the share extension")
            openSharedFiles()
        } else {
            openFile(at: url)
        }
    }

    /// Opens the files the iOS share extension saved for Winston in the App Group (see
    /// `ShareOutbox`), each as `openFile(at:)` opens one from Open in: it takes its place in the
    /// agent sheet, which asks which agent it goes to. Each activation does, the one at launch
    /// included, and so does the URL the extension opens Winston with (`open(_:)`). A file
    /// already opened, still being copied or waiting for Try Again, isn't opened again. Once
    /// Winston's copy is made, or on Cancel, the extension's goes. Also removes what an
    /// interrupted or cancelled save left, a day old or more. The outbox is read off the main
    /// actor, one scan after another, so two scans close together, as that URL's and its
    /// activation's are, don't both open a file. Package for the tests, which call it as an
    /// activation does (see `waitForSharedFiles()`).
    package func openSharedFiles() {
        guard let shareOutbox else { return }
        let previous = sharedFilesScan
        sharedFilesScan = Task {
            await previous?.value
            // Taken before the outbox is read: one cancelled meanwhile, its folder gone, isn't
            // opened again from what the read found.
            let alreadyOpened = Set(openedFiles.map(\.source))
            let found = await shareOutbox.files()
            // Checked here, on the main actor, where files are opened.
            let waiting = found.filter { file in
                !alreadyOpened.contains(file) && !openedFiles.contains { $0.source == file }
            }
            if !waiting.isEmpty {
                Self.log.notice("shared files found", ["count": waiting.count])
            }
            for file in waiting {
                openFile(at: file, sharedFolder: file.deletingLastPathComponent())
            }
            // A day, as for opened files' leftovers: a share still being copied, as while an
            // iCloud Drive file downloads, is in Staging too.
            await shareOutbox.removeLeftovers(before: Date(timeIntervalSinceNow: -24 * 60 * 60))
        }
    }

    /// Waits until the scans `openSharedFiles()` started are done, for the tests.
    package func waitForSharedFiles() async {
        await sharedFilesScan?.value
    }

    /// `openFile(at:)`, for a file in `sharedFolder` if the share extension saved it.
    private func openFile(at url: URL, sharedFolder: URL?) {
        guard url.isFileURL else {
            Self.log.notice("opened URL ignored: not a file", ["scheme": url.scheme ?? "none"])
            return
        }
        Self.log.notice("file opened", [
            "type": Self.logType(of: url),
            "shared": sharedFolder != nil,
            "authState": authState.logName,
            "chatsLoaded": chatsLoaded,
            "waiting": openedFiles.count,
        ])
        openedFileCount += 1
        // Its place now, so a file opened later but copied sooner, such as a local one after an
        // iCloud Drive download, can't go ahead of it.
        let file = OpenedFile(
            name: url.lastPathComponent,
            sequence: nextOpenedFileSequence,
            source: url,
            inboxes: openedFileInboxes,
            sharedFolder: sharedFolder
        )
        nextOpenedFileSequence += 1
        openedFiles.append(file)
        makeCopy(of: file)
    }

    /// Try Again on an opened file whose copy failed.
    public func retryCopy(of id: OpenedFile.ID) {
        guard let index = openedFiles.firstIndex(where: { $0.id == id }),
              openedFiles[index].copyError != nil else { return }
        Self.log.notice("retrying opened file copy")
        openedFiles[index].copyError = nil
        makeCopy(of: openedFiles[index])
    }

    /// Makes Winston's working copy of an opened file, off the main actor (see
    /// `DocumentFiles.copyForSending`, which turns down a folder). If it can't, as with the disk
    /// full, the file keeps its place with the error, and what was handed over stays, for Try
    /// Again or Cancel. The other files can go meanwhile.
    private func makeCopy(of file: OpenedFile) {
        let folder = openedFileFolder
        openedFileCopies[file.id] = Task {
            defer { openedFileCopies[file.id] = nil }
            let result: Result<OpenedFile.Copied, any Error>
            do {
                result = .success(try await OpenedFile.copy(file.source, into: folder))
            } catch {
                result = .failure(error)
            }
            guard let index = openedFiles.firstIndex(where: { $0.id == file.id }) else {
                // Cancelled while it was being copied.
                if case .success(let copied) = result {
                    DocumentFiles.removeCopy(copied.copy)
                }
                return
            }
            switch result {
            case .success(let copied):
                openedFiles[index].copy = copied.copy
                openedFiles[index].isPhoto = copied.isPhoto
                if let shared = openedFiles[index].sharedFolder {
                    // Winston's copy is made, so the share extension's is done with, and the next
                    // activation won't open it again. If Winston ends before the file is sent, it is
                    // gone, as a file from Open in is.
                    OpenedFile.remove(shared)
                    openedFiles[index].sharedFolder = nil
                }
                Self.log.notice("opened file copied", ["as": openedFiles[index].logKind, "waiting": openedFiles.count])
            case .failure(let error):
                // Codes only: a file error's description names the file.
                Self.log.error("copying opened file failed", error.logCodes())
                openedFiles[index].copyError = userMessage(for: error)
            }
        }
    }

    /// Waits until every opened file's copy is done, for the tests: one dropped by a cancel leaves
    /// nothing else to wait on.
    package func waitForOpenedFileCopies() async {
        while let copy = openedFileCopies.values.first {
            await copy.value
        }
    }

    /// Sends the opened files to the agent `chat`, whichever chat is shown, in the order they came,
    /// with no caption: a still image as a photo, as the + button's Photos sends one, anything else
    /// as a document under its own name, as its Files does. Each one TDLib takes leaves
    /// `openedFiles`, and comes back if its upload fails (see `finishUpload(of:_:)`). At the first
    /// TDLib turns down, it and the rest stay, with the error in `openedFileError`, for another
    /// pick or Cancel. One whose copy failed stays too, for Try Again. Does nothing while a file is
    /// still being copied or the files are being sent.
    public func sendOpenedFiles(to chat: ChatID) async {
        guard let link, isPickingAgentForOpenedFiles, let agent = chats.first(where: { $0.id == chat }),
              openedFiles.contains(where: \.isCopied), openedFilesBeingCopied == 0,
              openedFilesSendingTo == nil else { return }
        openedFilesSendingTo = chat
        defer {
            openedFilesSendingTo = nil
            // The rest were for messages sent some other way meanwhile.
            earlyUploadOutcomes = [:]
        }
        openedFileError = nil
        // The batch belongs to this session: a logout, or TDLib closing, ends it.
        let generation = sessionGeneration
        // The files there now: one opened meanwhile waits for a pick of its own.
        for file in openedFiles {
            guard let copy = file.copy else { continue }
            let handedOff: (pending: MessageID, uploadFile: URL)
            do {
                handedOff = try await handOff(file, copy: copy, to: chat, over: link, in: generation)
            } catch {
                guard generation == sessionGeneration else {
                    Self.log.notice("opened files batch ended with its session", ["chatID": chat])
                    return
                }
                openedFileError = Self.sendFailure(of: file, to: agent.title, reason: userMessage(for: error))
                return
            }
            guard generation == sessionGeneration else {
                // TDLib took it for the session that ended meanwhile. The file stays, for a pick once
                // logged in again.
                Self.log.notice("opened files batch ended with its session", ["chatID": chat])
                if loggedOutSessionGeneration == generation {
                    // Logged out: TDLib dropped the message. Closing as the app quits, it keeps it to
                    // send on the next launch, from this file.
                    Self.removeUploadFile(handedOff.uploadFile, of: file)
                }
                return
            }
            openedFiles.removeAll { $0.id == file.id }
            let message = PendingMessage(chat: chat, id: handedOff.pending)
            openedFileUploads[message] = OpenedFileUpload(file: file, agent: agent.title, uploadFile: handedOff.uploadFile)
            Self.log.notice("opened file handed to telegram", [
                "chatID": chat,
                "as": file.logKind,
                "waiting": openedFiles.count,
            ])
            // TDLib answers sendMessage before it can finish the upload, but its outcome can still
            // reach the model first.
            if let outcome = earlyUploadOutcomes.removeValue(forKey: message) {
                finishUpload(of: message, outcome)
            }
        }
    }

    /// Hands one opened file to TDLib for `chat`, from Winston's working copy: a photo as a JPEG
    /// made from it, as `sendPhoto` makes one, and a document as a copy of its own (a clone, on
    /// APFS), so Winston's can go once it is sent while the sent message keeps its file. Returns
    /// the pending message's ID and the file TDLib uploads. Throws what failed, logged, leaving
    /// only Winston's copy, for another try; and throws without sending if the session
    /// `generation` ended while the file was being made.
    private func handOff(
        _ file: OpenedFile,
        copy: URL,
        to chat: ChatID,
        over link: TelegramLink,
        in generation: Int
    ) async throws -> (pending: MessageID, uploadFile: URL) {
        do {
            let uploadFile = if file.isPhoto {
                try await PhotoFiles.jpegForSending(fromFileAt: copy)
            } else {
                try await DocumentFiles.copyForSending(from: copy)
            }
            do {
                guard generation == sessionGeneration else { throw CancellationError() }
                let pending = if file.isPhoto {
                    try await link.sendPhoto(fileURL: uploadFile, caption: nil, to: chat)
                } else {
                    try await link.sendDocument(fileURL: uploadFile, caption: nil, to: chat)
                }
                return (pending, uploadFile)
            } catch {
                // Turned down, or not sent, so nothing will upload it, and another try makes another.
                Self.removeUploadFile(uploadFile, of: file)
                throw error
            }
        } catch {
            // The caller logs the session ending.
            if generation == sessionGeneration {
                // Codes only: a file error's description names the file, and a TDLib upload
                // error's message can hold the local path.
                Self.log.error("sending opened file failed", error.tdlibLogCodes([
                    "chatID": chat.description,
                    "as": file.logKind,
                ]))
            }
            throw error
        }
    }

    /// Removes the file TDLib was to upload for an opened file: a photo's JPEG, or a document's
    /// copy and its folder.
    private static func removeUploadFile(_ url: URL, of file: OpenedFile) {
        if file.isPhoto {
            OpenedFile.remove(url)
        } else {
            DocumentFiles.removeCopy(url)
        }
    }

    /// TDLib's outcome for a pending message, which finishes an opened file's upload. While the
    /// opened files are being handed off, it is kept for a message not known yet, whose handoff
    /// may not have returned. Nothing for any other message.
    private func settleUpload(of message: PendingMessage, _ outcome: UploadOutcome) {
        if openedFileUploads[message] != nil {
            finishUpload(of: message, outcome)
        } else if openedFilesSendingTo != nil {
            earlyUploadOutcomes[message] = outcome
        }
    }

    /// Ends an opened file's upload. Once sent, the file is done with: Winston's copy and what iOS
    /// handed over go, and the file TDLib uploaded stays, as the sent message's file. If it
    /// failed, TDLib's file goes and the opened file is back in the agent sheet, in its place,
    /// with an error naming the agent, for another pick or Cancel. Nothing closes for it: the sheet
    /// waits for whatever Adam has open.
    private func finishUpload(of message: PendingMessage, _ outcome: UploadOutcome) {
        guard let upload = openedFileUploads.removeValue(forKey: message) else { return }
        let file = upload.file
        switch outcome {
        case .sent:
            Self.log.notice("opened file sent", ["chatID": message.chat, "as": file.logKind])
            file.removeFiles()
        case .failed(let reason):
            // Not TDLib's message, which can hold the local path.
            Self.log.error("opened file upload failed", ["chatID": message.chat, "as": file.logKind])
            Self.removeUploadFile(upload.uploadFile, of: file)
            let index = openedFiles.firstIndex { $0.sequence > file.sequence } ?? openedFiles.endIndex
            openedFiles.insert(file, at: index)
            openedFileError = Self.sendFailure(of: file, to: upload.agent, reason: reason)
        }
    }

    /// At logout, which ends TDLib's pending messages: removes the opened files' uploads with
    /// their files, Winston's copies, what iOS handed over, and the files TDLib was uploading.
    private func discardOpenedFileUploads() {
        guard !openedFileUploads.isEmpty else { return }
        Self.log.notice("opened file uploads discarded", ["count": openedFileUploads.count])
        for upload in openedFileUploads.values {
            upload.file.removeFiles()
            Self.removeUploadFile(upload.uploadFile, of: upload.file)
        }
        openedFileUploads = [:]
    }

    /// Clears out, at launch, what opened files left in an earlier run, at least a day old (see
    /// `OpenedFile.removeLeftovers`): uploads aren't followed across launches.
    private func removeOpenedFileLeftovers() {
        let folder = openedFileFolder
        let inboxes = openedFileInboxes
        let cutoff = Date(timeIntervalSinceNow: -24 * 60 * 60)
        Task {
            let removed = await OpenedFile.removeLeftovers(in: folder, inboxes: inboxes, before: cutoff)
            Self.log.notice("opened file leftovers removed", ["count": removed])
        }
    }

    /// The agent sheet's error for a file that couldn't be sent. It names the file: the sheet
    /// shows names, which the logs never do.
    private static func sendFailure(of file: OpenedFile, to agent: String, reason: String) -> String {
        "Couldn't send \(file.name) to \(agent): \(reason)"
    }

    /// Cancel in the agent sheet: removes the opened files, Winston's copies and the ones iOS
    /// handed over, and the sheet's error. A copy still being made is removed once it is. Not
    /// while the files are being sent.
    public func cancelOpenedFiles() {
        guard openedFilesSendingTo == nil else { return }
        Self.log.notice("opened files cancelled", [
            "count": openedFiles.count,
            "beingCopied": openedFilesBeingCopied,
        ])
        openedFiles.forEach { $0.removeFiles() }
        openedFiles = []
        openedFileError = nil
    }

    /// A file's type by its extension, for the logs, which never hold its name. A type the system
    /// doesn't know is "unknown": its dynamic identifier would spell out the extension.
    private static func logType(of url: URL) -> String {
        guard let type = UTType(filenameExtension: url.pathExtension), !type.isDynamic else { return "unknown" }
        return type.identifier
    }

    /// Adds Adam's 👍 to `message`, or removes it. An added 👍 becomes `addedThumbsUp` once it shows.
    public func toggleThumbsUp(on message: ChatMessage) async {
        guard let link else { return }
        // Noted before the request: TDLib's update can arrive before toggleReaction returns.
        if message.hasMyThumbsUp {
            thumbsUpBeingRemoved = (message.chatID, message.id)
        } else {
            thumbsUpBeingAdded = (message.chatID, message.id)
        }
        do {
            try await link.toggleReaction("👍", on: message.id, in: message.chatID)
        } catch {
            Self.log.error("toggling reaction failed", error.logContext([
                "chatID": message.chatID.description,
                "messageID": message.id.description,
            ]))
            errorMessage = userMessage(for: error)
            if let adding = thumbsUpBeingAdded, adding == (message.chatID, message.id) {
                thumbsUpBeingAdded = nil
            }
            if let removing = thumbsUpBeingRemoved, removing == (message.chatID, message.id) {
                thumbsUpBeingRemoved = nil
            }
        }
    }

    /// The push-to-talk sheet's 👍 button: adds Adam's 👍 to `pushToTalkLatestReply` with the
    /// first note of the bot's chime (`SoundCue.pushToTalkThumbsUp`), or removes it with that
    /// note falling a fifth (`SoundCue.pushToTalkThumbsUpRemoved`). The sound plays at once,
    /// not when TDLib shows the change, so the tap is heard straight away. Like any cue, it
    /// doesn't sound while the button is held (see `VoiceLoop.play(_:)`). A tap while the last
    /// one's change hasn't shown yet is ignored: it would sound again for the same change, and
    /// Telegram, which may have made it already, would undo it. Does nothing when the bot hasn't
    /// written.
    public func toggleThumbsUpOnPushToTalkReply() async {
        guard link != nil, let reply = pushToTalkLatestReply else { return }
        let message = (reply.chatID, reply.id)
        if reply.hasMyThumbsUp {
            if let removing = thumbsUpBeingRemoved, removing == message { return }
            voiceLoop.play(.pushToTalkThumbsUpRemoved)
        } else {
            if let adding = thumbsUpBeingAdded, adding == message { return }
            voiceLoop.play(.pushToTalkThumbsUp)
        }
        await toggleThumbsUp(on: reply)
    }

    /// Marks an incoming message read so Adam's other Telegram apps don't show it as unread.
    public func markRead(_ message: ChatMessage) {
        guard let link, !message.isOutgoing else { return }
        Task {
            do {
                try await link.markRead([message.id], in: message.chatID)
            } catch {
                Self.log.error("marking message read failed", error.logContext([
                    "chatID": message.chatID.description,
                    "messageID": message.id.description,
                ]))
            }
        }
    }

    // MARK: - Files

    /// The local URL of a file, if it's already downloaded.
    public func localURL(for file: FileRef) -> URL? {
        downloadedFiles[file.id] ?? file.localPath.map { URL(filePath: $0) }
    }

    public func isDownloading(_ file: FileRef) -> Bool {
        downloadingFiles.contains(file.id)
    }

    /// Downloads a file if needed and caches its local URL.
    public func download(_ file: FileRef) async throws -> URL {
        if let url = localURL(for: file) { return url }
        guard let link else { throw TelegramLinkError.notStarted }
        downloadingFiles.insert(file.id)
        defer { downloadingFiles.remove(file.id) }
        let url = try await link.downloadFile(file)
        downloadedFiles[file.id] = url
        return url
    }

    // MARK: - Voice

    /// On a cold launch Siri can reach the model before Telegram restores the selected chat.
    @discardableResult
    public func requestVoiceMode() -> Bool {
        voiceModeRequested = false
        guard hasCredentials, startError == nil, authState == .starting || authState == .ready,
              !voiceModeRequestBlocked, currentChat != nil || (!chatsLoaded && chatsError == nil) else { return false }
        voiceModeOpenCount += 1
        Self.log.notice("voice mode shortcut requested")
        // A second invocation during the same hands-free start is already being served.
        voiceModeRequested = !isStartingVoiceFromShortcut
        return true
    }

    /// The file recipient sheet and chat error alert need a decision from the user.
    public var voiceModeRequestBlocked: Bool {
        !openedFiles.isEmpty || openedFileError != nil || errorMessage != nil
    }

    public var canStartRequestedVoiceMode: Bool {
        voiceModeRequested && authState == .ready && currentChat != nil && !voiceModeRequestBlocked
            && !voiceLoop.isPushToTalk && !isStartingVoice && (voiceLoop.state == .off || voiceLoop.hasRunningPipeline)
    }

    /// The foreground chat calls this after any settings, picker or push-to-talk sheet closes.
    public func startRequestedVoiceMode(whileSceneIsReady isReady: @escaping @MainActor () -> Bool = { true }) async {
        guard canStartRequestedVoiceMode, isReady() else { return }
        voiceModeRequested = false
        guard !voiceLoop.hasRunningPipeline else { return }
        shortcutSceneIsReady = isReady
        defer { shortcutSceneIsReady = nil }
        await setVoiceMode(true)
        if isStartingVoiceFromShortcut && isVoiceMode && !voiceLoop.hasRunningPipeline {
            // An interruption took the audio session before the first start completed. End its
            // automatic resume as well; a future call ending mustn't start this first recording.
            cancelVoiceModeLaunch()
            errorMessage = "Voice mode was interrupted before listening started. Please try again."
        }
    }

    private func cancelVoiceModeLaunch() {
        voiceModeRequested = false
        if isStartingVoiceFromShortcut && !voiceLoop.hasRunningPipeline {
            shortcutSceneIsReady = nil
            if isVoiceMode { leaveVoiceMode() }
        }
    }

    /// Switches between text and voice mode. Starting voice mode can fail, for example without mic permission.
    /// Turning it on again while already in voice mode resumes a loop that turned itself off.
    public func setVoiceMode(_ on: Bool) async {
        if on {
            if !voiceLoop.isPushToTalk {
                // Hands-free, what is heard goes to the chat shown.
                pushToTalkChat = nil
            }
            isVoiceMode = true
            // A running loop needs no start. Toggled back on while the first start() is still running: that
            // one owns the flag, and starts again below if a quick off cancelled it.
            guard voiceLoop.state == .off, !isStartingVoice else { return }
            isStartingVoice = true
            defer { isStartingVoice = false }
            var offCount: Int
            repeat {
                offCount = voiceModeOffCount
                let startedFromShortcut = isStartingVoiceFromShortcut
                do {
                    #if os(iOS)
                    if let shortcutSceneIsReady {
                        do {
                            try await voiceLoop.startForShortcut {
                                self.isStartingVoiceFromShortcut && self.isVoiceMode && shortcutSceneIsReady()
                            }
                        } catch is ShortcutSceneUnavailable {
                            // The scene can go inactive while permissions or speech recognition load.
                            // A request explicitly cancelled meanwhile stays cancelled.
                            if isStartingVoiceFromShortcut && isVoiceMode {
                                cancelVoiceModeLaunch()
                                voiceModeRequested = true
                            }
                        }
                    } else {
                        try await voiceLoop.start()
                    }
                    #else
                    try await voiceLoop.start()
                    #endif
                } catch {
                    // A newer off-and-on gets its own attempt even if the old start failed.
                    if isVoiceMode && voiceModeOffCount != offCount { continue }
                    // A cancelled Siri request may already be showing another alert. Its
                    // caller handles an interruption that occurred before listening started.
                    if startedFromShortcut && (!isStartingVoiceFromShortcut || voiceLoop.state != .off) { return }
                    #if os(iOS)
                    // Siri arrived while a manual mic tap was still starting. Let the pending
                    // shortcut take over the handoff once the foreground chat is ready.
                    if voiceModeRequested && !startedFromShortcut && VoiceLoop.isAudioHandoffError(error) {
                        isVoiceMode = false
                        return
                    }
                    #endif
                    Self.log.error("starting voice mode failed", error.logContext())
                    voiceLoop.isPushToTalk = false
                    isVoiceMode = false
                    errorMessage = userMessage(for: error)
                    return
                }
            } while isVoiceMode && voiceModeOffCount != offCount
            // Voice mode may have been turned off while start() waited for permission.
            if !isVoiceMode { voiceLoop.stop() }
        } else {
            voiceModeRequested = false
            shortcutSceneIsReady = nil
            leaveVoiceMode()
        }
    }

    /// Turns voice mode off, push-to-talk included, for `setVoiceMode(false)` and for when the
    /// loop ended it because the audio devices changed.
    private func leaveVoiceMode() {
        voiceModeOffCount += 1
        voiceLoop.stop()
        voiceLoop.isPushToTalk = false
        isVoiceMode = false
    }

    /// Enters or leaves push-to-talk, for the push-to-talk sheet, which opens from text mode.
    /// Entering starts voice mode, as `setVoiceMode(true)` does, with the loop in push-to-talk:
    /// it hears only what is said while `voiceLoop.beginTalking()` to `voiceLoop.endTalking()`
    /// hold the button, and sends it after the release. Replies are spoken as in voice mode.
    /// Leaving stops voice mode and returns to text mode. Push-to-talk ends whenever voice mode
    /// does, so a failed start leaves it off.
    ///
    /// What it hears goes to the chat shown when it was entered, even once another chat is shown
    /// (see `pushToTalkChat`).
    public func setPushToTalk(_ on: Bool) async {
        if on {
            pushToTalkChat = currentChat?.id
            voiceLoop.isPushToTalk = true
            await setVoiceMode(true)
        } else {
            // A failed start can already have ended voice mode before the sheet closes.
            guard isVoiceMode || voiceLoop.isPushToTalk else { return }
            // A shortcut may be waiting for this sheet to close before starting hands-free.
            leaveVoiceMode()
        }
    }

    private func speak(_ message: ChatMessage) {
        let text = message.spokenText
        guard !text.isEmpty else { return }
        voiceLoop.speak(text)
    }

    /// Says `message` again, for the message list's Speak menu item: in the chosen voice, Kokoro model,
    /// speed and pitch, cutting off whatever was being said, with voice mode on or off, as a voice preview
    /// does. A Kokoro voice whose model isn't ready yet speaks with the system voice, as a reply would.
    public func readAloud(_ message: ChatMessage) {
        let text = message.spokenText
        guard !text.isEmpty else { return }
        voiceLoop.preview(text)
    }

    /// Plays one side of a pronunciation in settings, its word or its replacement, trimmed but otherwise
    /// exactly as written, as `readAloud(_:)` plays a message. Played as written, the word comes out as
    /// the voice would say it with no pronunciation, so it can be compared with its replacement. Nothing
    /// when `text` is blank, so whatever is being said carries on.
    public func previewPronunciation(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        voiceLoop.preview(asWritten: text)
    }

    /// Plays `word` said with `phonemes`, both trimmed, as `previewPronunciation(_:)` plays text: for an
    /// IPA pronunciation's phonemes in settings, saved or not. A Kokoro voice whose model is ready says the
    /// phonemes; any other voice says the word as written, as it would in a reply. Nothing when either is
    /// blank, so whatever is being said carries on.
    public func previewPronunciation(word: String, phonemes: String) {
        let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let phonemes = phonemes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !phonemes.isEmpty else { return }
        voiceLoop.preview(word: word, phonemes: phonemes)
    }

    /// Whether the suggestion list's play buttons can tell its suggestions apart: a Kokoro voice is
    /// chosen and its model is ready, so each plays its phonemes. Any other voice would say the
    /// same written word for every one.
    public var canPlaySuggestions: Bool {
        suggestionPlayback == .plays
    }

    /// Whether the suggestion list's play buttons play, and if not, what would let them: for the
    /// list's note.
    public var suggestionPlayback: SuggestionPlayback {
        if voiceLoop.saysPhonemes {
            return .plays
        }
        guard voiceLoop.chosenVoice?.engine == .kokoro else { return .needsKokoroVoice }
        guard voiceLoop.kokoroModelVariant != nil else { return .needsVoiceModel }
        switch voiceLoop.kokoroModelState {
        case .failed:
            return .voiceModelFailed
        case .notLoaded, .loading, .downloading, .ready:
            // A chosen Kokoro voice with a model chosen loads it: not loaded is about to.
            return .waitsForVoiceModel
        }
    }

    /// The suggested pronunciations of `word`, trimmed, for the list the Suggest button opens. It
    /// asks nothing until its `start()` or `generate()` is called, and then says why when the
    /// suggester can't run now (without Apple Intelligence, while it is turned off, or while its
    /// model downloads). Its candidates are checked against the phoneme symbols the Kokoro voices
    /// can say now (`VoiceLoop.kokoroPhonemeSymbols`), each time they are read.
    public func pronunciationSuggestions(for word: String) -> PronunciationSuggestions {
        PronunciationSuggestions(word: word, suggester: pronunciationSuggester) { [voiceLoop] in
            voiceLoop.kokoroPhonemeSymbols
        }
    }

    /// Fills the pronunciation with `id` with `candidate`'s phonemes, as IPA, and saves it, for the
    /// suggestion list's Use button. Returns whether it did: not for a candidate with a symbol
    /// Kokoro doesn't have now, whatever it had when the candidate was made, nor once the
    /// pronunciation is gone.
    @discardableResult
    public func use(_ candidate: PronunciationCandidate, forPronunciation id: Pronunciation.ID) -> Bool {
        let checked = PronunciationCandidate(candidate.suggestion, symbols: voiceLoop.kokoroPhonemeSymbols)
        guard checked.isUsable, let index = pronunciations.firstIndex(where: { $0.id == id }) else { return false }
        pronunciations[index].replacement = candidate.suggestion.phonemes
        pronunciations[index].mode = .phonetic
        return true
    }
}

/// A message TDLib is sending, by its chat and its temporary ID.
private struct PendingMessage: Hashable {
    let chat: ChatID
    let id: MessageID
}

/// An opened file TDLib is uploading, in `AppModel.openedFileUploads`.
private struct OpenedFileUpload {
    let file: OpenedFile
    /// The agent's name, for the error if the upload fails.
    let agent: String
    /// What TDLib uploads: a photo's JPEG, or a document's copy of its own.
    let uploadFile: URL
}

/// What TDLib said of a pending message.
private enum UploadOutcome {
    case sent
    case failed(String)
}

/// Whether the suggestion list's play buttons play: `AppModel.suggestionPlayback`. Only a ready
/// Kokoro voice says a suggestion's phonemes; any other voice says the same written word for each.
public enum SuggestionPlayback: Equatable, Sendable {
    /// A Kokoro voice is chosen and its model is ready.
    case plays
    /// A system voice is chosen: choosing a Kokoro voice would play them.
    case needsKokoroVoice
    /// A Kokoro voice is chosen, but no voice model ("No Model"): choosing one would.
    case needsVoiceModel
    /// The Kokoro voice model is downloading or loading: they play once it is ready.
    case waitsForVoiceModel
    /// The Kokoro voice model couldn't download or load: retrying it would.
    case voiceModelFailed
}

/// A 👍 Adam added from this app, once it shows on its message: what `AppModel.addedThumbsUp` holds.
public struct AddedThumbsUp: Equatable, Sendable {
    public let messageID: MessageID
    /// Counts the 👍s added, so adding one to the same message again is a change too.
    let number: Int
}

extension ChatMessage {
    /// What voice mode says for this message: its attachment, if any ("Photo", or "File: " and its
    /// name), then its text. Empty for a message with neither.
    public var spokenText: String {
        let label: String? = switch attachment {
        case nil: nil
        case .photo: "Photo"
        case .document(_, let fileName, _, _): "File: \(fileName)"
        }
        return [label, text]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ". ")
    }

    /// Whether Adam's own 👍 is on this message: what `AppModel.toggleThumbsUp(on:)` flips.
    public var hasMyThumbsUp: Bool {
        reactions.contains { $0.emoji == "👍" && $0.isChosen }
    }

    /// How many of each emoji on this message aren't Adam's: in a bot chat, the bot's. An emoji only
    /// Adam chose counts 0.
    package var othersReactionCounts: [String: Int] {
        Dictionary(reactions.map { ($0.emoji, $0.count - ($0.isChosen ? 1 : 0)) }, uniquingKeysWith: +)
    }
}

/// A short, plain description of an error for the UI.
public func userMessage(for error: any Error) -> String {
    if let error = error as? TelegramLinkError {
        switch error {
        case .tdlib(_, let message): return message
        case .notStarted: return "Telegram hasn't started yet."
        }
    }
    if let error = error as? VoiceLoopError {
        switch error {
        case .microphonePermissionDenied:
            return "Winston can't use the microphone. Turn on microphone access for Winston in Privacy & Security settings."
        case .speechPermissionDenied:
            return "Winston can't use speech recognition. Turn on speech recognition for Winston in Privacy & Security settings."
        case .speechModelUnavailable:
            return "The on-device speech model for your language isn't available."
        }
    }
    if let error = error as? PhotoFiles.Failure {
        switch error {
        case .unreadableImage: return "Winston couldn't read that photo."
        case .encodingFailed: return "Winston couldn't convert that photo to JPEG."
        }
    }
    if let error = error as? DocumentFiles.Failure {
        switch error {
        case .folder: return "Winston can send files, but not folders."
        }
    }
    if let error = error as? PronunciationSuggestionError {
        // Where Apple Intelligence's switch lives differs between OS versions (Apple Intelligence &
        // Siri on iOS 26), so the messages name Settings and the setting, not the pane.
        #if os(macOS)
        let settings = "System Settings"
        #else
        let settings = "Settings"
        #endif
        switch error {
        case .unavailable(.deviceNotEligible):
            return "Suggestions need Apple Intelligence, which this device doesn't support."
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Suggestions need Apple Intelligence, which is turned off. Turn it on in \(settings) (search for Apple Intelligence), then try again."
        case .unavailable(.modelNotReady):
            return "Apple Intelligence isn't ready yet: its model may still be downloading, which can take a while on Wi-Fi. Try again later."
        case .unavailable(.other):
            return "Apple Intelligence isn't available right now. Check that it is turned on in \(settings), then try again."
        case .declined: return "The model declined to suggest pronunciations for this word."
        case .busy: return "The model is busy. Try again in a moment."
        case .timedOut: return "Apple Intelligence didn't answer in time. Try again."
        case .failed: return "Couldn't get suggestions. Try again."
        }
    }
    return error.localizedDescription
}
