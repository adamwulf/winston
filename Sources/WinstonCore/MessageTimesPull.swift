import Foundation
import Observation
import TelegramLink

/// The pull that shows the chat's times on iOS, as in Messages: dragging the list toward the
/// leading edge slides all the bubbles over together, showing each message's time in a column
/// along the trailing edge, and letting go slides them back and hides the times again.
///
/// Each point of drag moves the bubbles a little less. On release the view feeds the spring's
/// position back into `slide` so another pull can pick it up in flight. Once the bubbles are back,
/// `settled(after:)` hides the times.
///
/// Only `slide` and `showsTimes` are observed, so a drag redraws only what reads them: the one
/// view that slides the bubbles, the days' headers that slide back to hold still, and the times'
/// slots when they show or hide.
@MainActor @Observable
public final class MessageTimesPull {
    /// How far from the leading edge of the window a drag has to start to be a pull. That edge is
    /// left to the system's back swipe.
    nonisolated public static let leadingEdgeMargin: CGFloat = 24
    /// Between the end of a row and the time beside it: the list's padding, so the times wait just
    /// past the edge of the list, and once the bubbles have slid all the way the widest time ends
    /// where the rows do.
    nonisolated public static let spacing: CGFloat = 16
    /// The most of the list's width a time can take. A longer one, as at the largest text sizes,
    /// shrinks to fit whole (on one line, so it is never taller than its bubble), so the bubbles
    /// never slide more than about this far.
    nonisolated public static let widestTimeFraction: CGFloat = 0.5
    /// The furthest the bubbles stretch past showing the widest time, however far the drag goes.
    nonisolated public static let maxStretch: CGFloat = 60

    /// How far the bubbles have slid toward the leading edge, in points.
    public private(set) var slide: CGFloat = 0
    /// Whether the times show: from the start of a pull until the bubbles are back.
    public private(set) var showsTimes = false

    /// The width of each time showing, by message. A pull's times show once it begins and are
    /// measured as they lay out; until then the bubbles only stretch, and each measurement slides
    /// them again for where the drag is.
    @ObservationIgnored private var timeWidths: [MessageID: CGFloat] = [:]
    /// Keep the drag curve through the spring, even if the widest row scrolls away.
    @ObservationIgnored private var reveal: CGFloat = 0
    @ObservationIgnored private var caughtSpring = false
    /// The drag position that corresponds to zero slide. Nil between pulls.
    @ObservationIgnored private var start: CGFloat?
    /// How far the drag has gone, including any pull picked up during the return.
    @ObservationIgnored private var pulled: CGFloat = 0
    /// How many pulls have been let go, so the end of a spring back that a newer pull came after
    /// doesn't hide that pull's times.
    @ObservationIgnored private var releases = 0

    public init() {}

    // MARK: - The drag

    /// `dx`, a movement to the right on screen, as a movement toward the leading edge: left in a
    /// left-to-right layout, right in a right-to-left one.
    nonisolated public static func towardLeading(_ dx: CGFloat, rightToLeft: Bool) -> CGFloat {
        rightToLeft ? dx : -dx
    }

    /// Whether a touch `distance` points from the window's leading edge may start a pull.
    nonisolated public static func mayStart(atDistanceFromLeadingEdge distance: CGFloat) -> Bool {
        distance >= leadingEdgeMargin
    }

    /// Whether a drag that has moved `towardLeading` points toward the leading edge and `down`
    /// points down is a pull: it went toward the leading edge more than up or down. Any other drag
    /// is the list's to scroll.
    nonisolated public static func begins(towardLeading: CGFloat, down: CGFloat) -> Bool {
        towardLeading > 0 && towardLeading > abs(down)
    }

    // MARK: - How far the bubbles slide

    /// How far the bubbles slide to show a time `width` wide whole, `spacing` from its bubble.
    /// With no time showing, 0: the bubbles only stretch.
    nonisolated public static func fullyRevealed(widestTime width: CGFloat) -> CGFloat {
        width > 0 ? width + spacing : 0
    }

    /// Start at finger speed, then smoothly approach the widest time plus the stretch allowance.
    /// There's no change of slope when the time comes fully into view.
    nonisolated public static func slide(forPull pull: CGFloat, fullyRevealed: CGFloat) -> CGFloat {
        guard pull > 0 else { return 0 }
        let limit = fullyRevealed + maxStretch
        return pull / hypot(1, pull / limit)
    }

    private var measuredReveal: CGFloat {
        Self.fullyRevealed(widestTime: timeWidths.values.max() ?? 0)
    }

    /// A critically damped spring. Sampling the exact solution from release time keeps its
    /// motion independent of the display refresh rate, even if a frame is missed.
    public struct Release {
        fileprivate let number: Int
        fileprivate let distance: CGFloat
        fileprivate let velocity: CGFloat
        fileprivate let angularFrequency: CGFloat

        public func slide(at elapsed: TimeInterval) -> CGFloat {
            let rate = velocity + angularFrequency * distance
            return (distance + rate * elapsed) * exp(-angularFrequency * elapsed)
        }
    }

    /// The slope of the drag curve is the cube of slide / pull. Bound the inward speed so
    /// the spring cannot cross zero, and the outward speed by the room left to stretch.
    private func releaseVelocity(panVelocity: CGFloat, angularFrequency: CGFloat) -> CGFloat {
        guard pulled > 0 else { return 0 }
        let scale = slide / pulled
        let velocity = panVelocity * scale * scale * scale
        let room = min(slide, reveal + Self.maxStretch - slide)
        return min(max(velocity, -slide * angularFrequency), room * angularFrequency)
    }

    // MARK: - A pull

    /// A pull began, with the drag `position` points toward the leading edge. The times show, and
    /// the bubbles follow the drag from here.
    public func begin(at position: CGFloat) {
        caughtSpring = slide > 0
        reveal = max(reveal, measuredReveal)
        resume(at: position)
        if !showsTimes { showsTimes = true }
    }

    /// Invert the drag curve so the current finger position corresponds to the displayed slide.
    private func resume(at position: CGFloat) {
        let fraction = slide / (reveal + Self.maxStretch)
        pulled = slide / sqrt(1 - fraction * fraction)
        start = position - pulled
    }

    /// The drag moved on, to `position` points toward the leading edge.
    public func move(to position: CGFloat) {
        guard let start else { return }
        pulled = position - start
        updateSlide()
    }

    /// Keep the last position until the spring moves it, even if a time changes width.
    public func release(panVelocity: CGFloat = 0, reduceMotion: Bool = false) -> Release {
        // Reduce Motion returns more quickly, without carrying the flick forward.
        let frequency = 2 * CGFloat.pi / (reduceMotion ? 0.22 : 0.32)
        let velocity = reduceMotion ? 0 : releaseVelocity(panVelocity: panVelocity, angularFrequency: frequency)
        start = nil
        pulled = 0
        releases += 1
        return Release(number: releases, distance: slide, velocity: velocity, angularFrequency: frequency)
    }

    /// Returns whether the display should request another frame.
    public func springBack(elapsed: TimeInterval, after release: Release) -> Bool {
        guard release.number == releases, start == nil, showsTimes else { return false }
        let position = release.slide(at: elapsed)
        guard position > 0.05 else {
            settled(after: release)
            return false
        }
        slide = position
        return true
    }

    /// The bubbles are back after the release numbered `release`. The times hide, unless another
    /// pull began since.
    public func settled(after release: Release) {
        guard release.number == releases, start == nil, showsTimes else { return }
        slide = 0
        reveal = 0
        showsTimes = false
    }

    // MARK: - The times' widths

    /// The time beside message `id` shows `width` points wide, or changed width.
    public func timeMeasured(_ id: MessageID, width: CGFloat) {
        timeWidths[id] = width
        widthsChanged()
    }

    /// The time beside message `id` went away: the times hid, or its row was unloaded.
    public func timeHidden(_ id: MessageID) {
        guard timeWidths.removeValue(forKey: id) != nil else { return }
        widthsChanged()
    }

    private func widthsChanged() {
        guard let start else { return }
        let width = measuredReveal
        if caughtSpring {
            // Keep the curve we caught as rows scroll away. A wider time needs more range,
            // but its arrival shouldn't move the bubbles under a stationary finger.
            guard width > reveal else { return }
            reveal = width
            if pulled > 0 { resume(at: start + pulled) }
        } else {
            reveal = width
            updateSlide()
        }
    }

    private func updateSlide() {
        let slide = Self.slide(forPull: pulled, fullyRevealed: reveal)
        if slide != self.slide { self.slide = slide }
    }
}
