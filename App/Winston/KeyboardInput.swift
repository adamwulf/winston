#if os(iOS)
import UIKit

/// What the system keyboard is still doing in the text field being edited.
@MainActor
enum KeyboardInput {
    /// Ends the editing of the text field being edited and makes it the one being edited again straight
    /// away, without animation, so the keyboard stays up. Ending the editing stops dictation (the keyboard's
    /// microphone), keeping the words it has written, so it can't write them back into the field once it is
    /// cleared. It also commits text an input method such as Pinyin is still composing, as the keyboard
    /// commits it, which can differ from what it showed. In the simulator, that commit had reached the
    /// field's binding by the time this returned.
    ///
    /// Nothing public stops dictation or says whether it is running, so this ends the editing every time.
    /// Nor can it tell whether dictation still has words on the way for the last thing said: any that
    /// arrive after this returns land in the field afterwards.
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
