#if os(iOS)
import AppIntents
import Foundation
import WinstonCore

// Hands-free mode plays a listening cue and speaks replies. Let Siri yield audio to it.
struct OpenVoiceModeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Open Voice Mode"
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Dependency private var model: AppModel

    @MainActor
    func perform() async throws -> some IntentResult {
        guard model.requestVoiceMode() else {
            throw model.voiceModeRequestBlocked ? VoiceModeUnavailable.pendingDecision : .needsChat
        }
        return .result()
    }
}

private enum VoiceModeUnavailable: LocalizedError {
    case pendingDecision, needsChat

    var errorDescription: String? {
        switch self {
        case .pendingDecision: String(localized: "Finish the open dialog in Winston, then try again.")
        case .needsChat: String(localized: "Open a bot chat in Winston and try again.")
        }
    }
}

struct WinstonShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenVoiceModeIntent(),
            phrases: [
                "Open \(.applicationName) in voice mode",
                "Start voice mode in \(.applicationName)",
            ],
            shortTitle: "Voice Mode",
            systemImageName: "mic"
        )
    }
}
#endif
