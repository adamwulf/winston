#if os(iOS)
import UIKit

/// What the system keyboard still holds for the text field being edited.
@MainActor
enum KeyboardInput {
    /// Has the keyboard hand over everything it holds for the text field being edited, and stop adding to
    /// it. Dictation (the keyboard's microphone) stops, keeping the words it has written. Text an input
    /// method such as Pinyin is still composing is committed as the keyboard would commit it, which can
    /// differ from what it showed. The field stays the one being edited, with the keyboard up, and its
    /// binding holds the committed text when this returns.
    ///
    /// Clearing the field doesn't stop dictation, which writes what it heard back into the cleared field.
    /// Nothing public stops dictation or says whether it is running, so this ends the field's editing and
    /// starts it again straight away, which is what stops it.
    static func finish() {
        guard let field = UIResponder.current as? UIView & UITextInput else { return }
        UIView.performWithoutAnimation {
            field.resignFirstResponder()
            field.becomeFirstResponder()
        }
    }
}

private extension UIResponder {
    private static weak var found: UIResponder?

    /// The app's first responder, if any: an action sent to no target goes to it.
    static var current: UIResponder? {
        found = nil
        defer { found = nil }
        UIApplication.shared.sendAction(#selector(reportAsCurrent), to: nil, from: nil, for: nil)
        return found
    }

    @objc(winston_reportAsCurrent)
    private func reportAsCurrent() {
        UIResponder.found = self
    }
}
#endif
