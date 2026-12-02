#if os(iOS)
import AppIntents
import Foundation
import WinstonCore

struct OpenVoiceModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Voice Mode"
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Dependency private var model: AppModel

    @MainActor
    func perform() async throws -> some IntentResult {
        guard model.requestVoiceMode() else { throw VoiceModeUnavailable() }
        return .result()
    }
}

private struct VoiceModeUnavailable: LocalizedError {
    var errorDescription: String? { String(localized: "Open a bot chat in Winston and try again.") }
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
