import SwiftUI
#if os(iOS)
import UIKit
#endif
import VoiceLoop
import WinstonCore

/// Push-to-talk, opened by a long press on the mic button: one big button that listens while
/// it is held, with a line under it saying what is going on. A hold anywhere below a strip at
/// the top holds the button; the strip keeps the chat title, Close, a 👍 for the bot's latest
/// message under Close, and room to pull down. The bottom bar puts voice mode in push-to-talk while this shows
/// (`AppModel.setPushToTalk(_:)`);
/// `VoiceLoop` does the rest.
///
/// On iOS the hold starts on touch down, so the recording session can start right away.
struct PushToTalkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    /// True from mouse down to mouse up, and back to false if the drag is cancelled.
    @GestureState private var isPressing = false
    #endif

    /// The strip at the top that a hold doesn't cover, so a drag there still pulls the sheet
    /// down instead of talking.
    private static let pullDownStripHeight: CGFloat = 72

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .trailing, spacing: 12) {
                HStack {
                    if let title = model.pushToTalkTitle {
                        title.label
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer()
                    Button("Close") {
                        dismiss()
                    }
                    .fixedSize()
                }
                thumbsUpButton
                    .padding(.top, 16)
                    .padding(.trailing, 8)
            }
            .padding()
            .frame(minHeight: Self.pullDownStripHeight, alignment: .top)
            holdArea
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        .onChange(of: isPressing) { _, isPressing in
            if isPressing {
                model.voiceLoop.beginTalking()
            } else {
                model.voiceLoop.endTalking()
            }
        }
        #endif
    }

    /// Everything below the strip at the top: a hold anywhere in it holds the button.
    private var holdArea: some View {
        let transcript = model.voiceLoop.pushToTalkTranscript
        return VStack(spacing: 24) {
            Spacer()
            talkButton
            Text(transcript ?? status)
                .font(.title3)
                .foregroundStyle(transcript == nil ? .secondary : .primary)
                .multilineTextAlignment(.center)
                .lineLimit(4, reservesSpace: true)
                .padding(.horizontal)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        #if os(iOS)
        .gesture(HoldGesture(isEnabled: canTalk) { touchedAt in
            model.voiceLoop.beginTalking(pressedAt: touchedAt)
        } released: {
            model.voiceLoop.endTalking()
        })
        #else
        .gesture(
            DragGesture(minimumDistance: 0).updating($isPressing) { _, isPressing, _ in
                isPressing = true
            },
            isEnabled: canTalk
        )
        #endif
    }

    private var talkButton: some View {
        let isTalking = model.voiceLoop.isTalking
        return Circle()
            .fill(isTalking ? Color.red : Color.accentColor)
            .frame(width: 180, height: 180)
            .overlay {
                Image(systemName: isTalking ? "mic.fill" : "mic")
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .scaleEffect(isTalking ? 1.12 : 1)
            .animation(.spring(duration: 0.2), value: isTalking)
            .opacity(canTalk ? 1 : 0.4)
            .accessibilityElement()
            .accessibilityLabel("Talk")
            .accessibilityValue(isTalking ? recordingStatus : canTalk ? "" : notReadyStatus)
            .accessibilityHint(
                isTalking ? "Activate to stop talking and send." : canTalk ? "Activate to start talking." : ""
            )
            .accessibilityAddTraits(.isButton)
            // VoiceOver can't hold: one activation starts talking, the next ends it.
            .accessibilityAction {
                if model.voiceLoop.isTalking {
                    model.voiceLoop.endTalking()
                } else {
                    model.voiceLoop.beginTalking()
                }
            }
            // Like the hold, VoiceOver's action waits until the loop can talk, and says so.
            .disabled(!canTalk)
    }

    /// Adds Adam's 👍 to the bot's latest message, or takes it off, each with its own chime: filled
    /// while it's on. In the strip, so a tap never starts talking, and it works during a hold too.
    private var thumbsUpButton: some View {
        let reply = model.pushToTalkLatestReply
        let isOn = reply?.hasMyThumbsUp == true
        return Button(isOn ? "Remove 👍" : "React 👍", systemImage: isOn ? "hand.thumbsup.fill" : "hand.thumbsup") {
            Task.immediate { await model.toggleThumbsUpOnPushToTalkReply() }
        }
        .buttonStyle(RingButtonStyle())
        .disabled(reply == nil)
    }

    /// Keep the gesture enabled while recording starts, so even a short tap releases it.
    private var canTalk: Bool {
        model.voiceLoop.canTalk || model.voiceLoop.isTalking
    }

    private var recordingStatus: String {
        model.voiceLoop.hasRunningPipeline ? "Listening…" : "Starting…"
    }

    private var status: String {
        let loop = model.voiceLoop
        if loop.state == .speaking { return "Speaking…" }
        if loop.isTalking { return recordingStatus }
        if loop.canTalk { return "Hold to talk" }
        return notReadyStatus
    }

    /// Why the button can't be held yet. Off while not starting means the loop gave up, such as
    /// after an interruption it can't resume from.
    private var notReadyStatus: String {
        model.voiceLoop.state == .off && !model.isStartingVoice ? "Not listening" : "Starting…"
    }
}

/// An icon in a tinted ring, for the sheet's 👍.
private struct RingButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: 26))
            .foregroundStyle(.tint)
            .frame(width: 50, height: 50)
            .overlay {
                Circle().strokeBorder(.tint, lineWidth: 2)
            }
            .contentShape(Circle())
            .opacity(configuration.isPressed ? 0.5 : isEnabled ? 1 : 0.4)
    }
}

#if os(iOS)
/// A hold on a view: `pressed` as the first finger lands, with that touch's timestamp (seconds of
/// uptime, `UITouch.timestamp`), and `released` when it lifts or the system cancels it. Other
/// fingers are ignored. Disabled during a hold, it cancels the hold, which releases it.
private struct HoldGesture: UIGestureRecognizerRepresentable {
    var isEnabled: Bool
    var pressed: (_ touchedAt: TimeInterval) -> Void
    var released: () -> Void

    func makeUIGestureRecognizer(context: Context) -> HoldRecognizer {
        HoldRecognizer()
    }

    func updateUIGestureRecognizer(_ recognizer: HoldRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: HoldRecognizer, context: Context) {
        switch recognizer.state {
        case .began:
            pressed(recognizer.touchedAt ?? CACurrentMediaTime())
        case .ended, .cancelled:
            released()
        default:
            break
        }
    }
}

/// Begins as the first finger lands, and ends when that finger lifts. Having begun, it keeps the
/// sheet's own pull-down from taking the drag, as SwiftUI's `DragGesture` did.
private final class HoldRecognizer: UIGestureRecognizer {
    /// When the finger that began the hold landed, in seconds of uptime. Nil between holds.
    private(set) var touchedAt: TimeInterval?
    private var touch: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // The set is unordered; two fingers can land in one delivery.
        if touch == nil, let first = touches.min(by: { $0.timestamp < $1.timestamp }) {
            touch = first
            touchedAt = first.timestamp
            state = .began
        }
        for other in touches where other !== touch {
            ignore(other, for: event)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch, touches.contains(touch) {
            state = .ended
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch, touches.contains(touch) {
            state = .cancelled
        }
    }

    override func reset() {
        super.reset()
        touch = nil
        touchedAt = nil
    }
}
#endif
