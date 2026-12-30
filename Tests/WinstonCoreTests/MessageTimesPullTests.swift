import Foundation
import Testing
import TelegramLink
import WinstonCore

/// The pull that shows the chat's times on iOS: which drags start it, how far the bubbles slide,
/// and when the times show.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MessageTimesPullTests {
    // MARK: - Which drags are a pull

    @Test func aDragMostlyTowardTheLeadingEdgeIsAPull() {
        #expect(MessageTimesPull.begins(towardLeading: 12, down: 0))
        #expect(MessageTimesPull.begins(towardLeading: 12, down: 11))
        #expect(MessageTimesPull.begins(towardLeading: 12, down: -11))
    }

    @Test func aDragUpDownOrBackIsTheListsToScroll() {
        // Straight down, up, or as far down as across.
        #expect(!MessageTimesPull.begins(towardLeading: 0, down: 12))
        #expect(!MessageTimesPull.begins(towardLeading: 3, down: -12))
        #expect(!MessageTimesPull.begins(towardLeading: 12, down: 12))
        // Toward the trailing edge.
        #expect(!MessageTimesPull.begins(towardLeading: -12, down: 0))
        #expect(!MessageTimesPull.begins(towardLeading: 0, down: 0))
    }

    @Test func leftIsTowardTheLeadingEdgeUnlessTheLayoutIsRightToLeft() {
        #expect(MessageTimesPull.towardLeading(-30, rightToLeft: false) == 30)
        #expect(MessageTimesPull.towardLeading(30, rightToLeft: false) == -30)
        #expect(MessageTimesPull.towardLeading(30, rightToLeft: true) == 30)
        #expect(MessageTimesPull.towardLeading(-30, rightToLeft: true) == -30)
    }

    @Test func theLeadingEdgeIsLeftToTheBackSwipe() {
        #expect(!MessageTimesPull.mayStart(atDistanceFromLeadingEdge: 0))
        #expect(!MessageTimesPull.mayStart(atDistanceFromLeadingEdge: MessageTimesPull.leadingEdgeMargin - 1))
        #expect(MessageTimesPull.mayStart(atDistanceFromLeadingEdge: MessageTimesPull.leadingEdgeMargin))
        #expect(MessageTimesPull.mayStart(atDistanceFromLeadingEdge: 200))
    }

    // MARK: - How far the bubbles slide

    @Test func theBubblesSlideFarEnoughToShowTheWidestTimeBesideThem() {
        #expect(MessageTimesPull.fullyRevealed(widestTime: 50) == 50 + MessageTimesPull.spacing)
        // With no time showing they only stretch.
        #expect(MessageTimesPull.fullyRevealed(widestTime: 0) == 0)
    }

    @Test func pullingBackToOrPastTheStartLeavesTheBubblesInPlace() {
        #expect(MessageTimesPull.slide(forPull: 0, fullyRevealed: 66) == 0)
        #expect(MessageTimesPull.slide(forPull: -40, fullyRevealed: 66) == 0)
    }

    @Test func eachPointOfDragMovesTheBubblesLessFromTheStart() {
        let fullyRevealed: CGFloat = 66
        let pulls: [CGFloat] = [0, 15, 30, 50, 65, 66, 67, 80, 100, 150, 300, 1000, 100_000]
        let slides = pulls.map { MessageTimesPull.slide(forPull: $0, fullyRevealed: fullyRevealed) }
        #expect(slides[1] > 0.9 * pulls[1])
        var lastStep: CGFloat = 1
        for index in 1..<slides.count {
            #expect(slides[index] < fullyRevealed + MessageTimesPull.maxStretch)
            #expect(slides[index] > slides[index - 1])
            let step = (slides[index] - slides[index - 1]) / (pulls[index] - pulls[index - 1])
            #expect(step < lastStep)
            lastStep = step
        }
        #expect(MessageTimesPull.slide(forPull: 90, fullyRevealed: fullyRevealed) >= fullyRevealed)
        // Even a time taking half a 320-point window can be revealed within one swipe.
        #expect(MessageTimesPull.slide(forPull: 270, fullyRevealed: 176) >= 176)
    }

    @Test func withNoTimeShowingTheBubblesOnlyStretch() {
        let slide = MessageTimesPull.slide(forPull: 40, fullyRevealed: 0)
        #expect(slide > 0 && slide < 40 && slide < MessageTimesPull.maxStretch)
    }

    @Test(arguments: [20.0, 66.0, 140.0])
    func theSpringTakesTheSpeedOfTheBubblesInEitherDirection(distance: CGFloat) {
        let before = MessageTimesPull.slide(forPull: distance - 0.01, fullyRevealed: 66)
        let after = MessageTimesPull.slide(forPull: distance + 0.01, fullyRevealed: 66)
        for speed: CGFloat in [-200, 0, 200] {
            let pull = MessageTimesPull()
            pull.begin(at: 0)
            pull.timeMeasured(MessageID(1), width: 50)
            pull.move(to: distance)
            let release = pull.release(panVelocity: speed)
            #expect(release.slide(at: 0) == pull.slide)
            let expected = speed * (after - before) / 0.02
            let delta = 0.000001
            let initialSpeed = (release.slide(at: delta) - pull.slide) / delta
            #expect(abs(initialSpeed - expected) < 0.05)
        }
    }

    @Test func aFastFlickNearRestDoesNotLaunchTheListAcrossTheScreen() {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.move(to: 2)
        let release = pull.release(panVelocity: 2000)
        #expect(release.slide(at: 0.02) > pull.slide)
        #expect(release.slide(at: 0.02) < 3)
    }

    @Test(arguments: [false, true])
    func anInwardFlickNeverCrossesRestAndReduceMotionAlsoIgnoresOutwardMomentum(reduceMotion: Bool) {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        // With a measured time the drag still moves fast enough to overshoot without the limit.
        pull.timeMeasured(MessageID(1), width: 50)
        pull.move(to: 80)
        let release = pull.release(panVelocity: reduceMotion ? 3000 : -3000, reduceMotion: reduceMotion)
        var previous = pull.slide
        for frame in 1...90 {
            let elapsed = Double(frame) / 120
            let position = release.slide(at: elapsed)
            #expect(position >= 0 && position <= previous)
            previous = position
        }
        #expect(previous < 0.05)
    }

    // MARK: - A pull

    @Test func theTimesShowFromTheStartOfAPullUntilTheBubblesAreBack() {
        let pull = MessageTimesPull()
        #expect(!pull.showsTimes && pull.slide == 0)
        // UIKit begins the pan some points into the drag: the bubbles follow it from there.
        pull.begin(at: 10)
        #expect(pull.showsTimes && pull.slide == 0)
        pull.timeMeasured(MessageID(1), width: 50)
        pull.move(to: 40)
        let distance = MessageTimesPull.slide(forPull: 30, fullyRevealed: 66)
        #expect(pull.slide == distance)
        let release = pull.release()
        #expect(pull.slide == distance && pull.showsTimes)
        #expect(pull.springBack(elapsed: 0.1, after: release))
        #expect(pull.slide > 0 && pull.slide < distance && pull.showsTimes)
        #expect(!pull.springBack(elapsed: 0.8, after: release))
        #expect(!pull.showsTimes && pull.slide == 0)
    }

    @Test func theWidestTimeShowingSetsHowFarTheBubblesCanSlide() {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 40)
        pull.timeMeasured(MessageID(2), width: 90)
        pull.move(to: 500)
        let wide = MessageTimesPull.fullyRevealed(widestTime: 90)
        #expect(pull.slide == MessageTimesPull.slide(forPull: 500, fullyRevealed: wide))
        #expect(pull.slide > wide && pull.slide < wide + MessageTimesPull.maxStretch)
    }

    @Test func scrollingAcrossDatesKeepsTheBubblesUnderAStationaryFinger() {
        let pull = MessageTimesPull()
        pull.begin(at: 10)
        pull.timeMeasured(MessageID(1), width: 80)
        pull.move(to: 105)
        let before = pull.slide
        pull.move(to: 106)
        let distance = pull.slide
        pull.timeMeasured(MessageID(2), width: 150)
        #expect(pull.slide == distance)
        pull.move(to: 106)
        #expect(abs(pull.slide - distance) < 0.001)
        pull.timeHidden(MessageID(2))
        #expect(abs(pull.slide - distance) < 0.001)
        pull.move(to: 107)
        #expect(pull.slide > distance && pull.slide - distance < distance - before)
        // If the longer time comes back, the rest of the drag can reveal it.
        pull.timeMeasured(MessageID(2), width: 150)
        pull.move(to: 320)
        #expect(pull.slide > MessageTimesPull.fullyRevealed(widestTime: 150))
        pull.move(to: 105)
        #expect(pull.slide == before)
        pull.move(to: 10)
        #expect(pull.slide == 0)
    }

    @Test(arguments: [false, true])
    func aWiderTimePreservesDragAndReleaseSpeed(catchSpring: Bool) {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 80)
        if catchSpring {
            pull.move(to: 120)
            let first = pull.release()
            #expect(pull.springBack(elapsed: 0.1, after: first))
            pull.begin(at: 0)
        }
        pull.move(to: 95.99)
        let before = pull.slide
        pull.move(to: 96)
        let distance = pull.slide
        let slope = (distance - before) / 0.01
        pull.timeMeasured(MessageID(2), width: 150)
        pull.move(to: 96.01)
        let nextSlope = (pull.slide - distance) / 0.01
        #expect(abs(nextSlope - slope) < 0.001)
        let release = pull.release(panVelocity: 500)
        let speed = (release.slide(at: 0.000001) - pull.slide) / 0.000001
        #expect(abs(speed - 500 * slope) < 0.1)
    }

    @Test func aDragBackPastWhereItBeganLeavesTheBubblesInPlace() {
        let pull = MessageTimesPull()
        pull.begin(at: 12)
        pull.timeMeasured(MessageID(1), width: 50)
        pull.move(to: 30)
        #expect(pull.slide == MessageTimesPull.slide(forPull: 18, fullyRevealed: 66))
        pull.move(to: -20)
        #expect(pull.slide == 0 && pull.showsTimes)
    }

    @Test(arguments: [[MessageID(1), MessageID(2)], [MessageID(2), MessageID(1)]])
    func eachPullGoesByItsOwnTimesWhicheverOrderTheLastOnesHid(hideOrder: [MessageID]) {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 90)
        pull.timeMeasured(MessageID(2), width: 40)
        pull.settled(after: pull.release())
        for id in hideOrder {
            pull.timeHidden(id)
        }
        // Until this pull's times are measured (in the layout right after it begins), nothing of
        // the last pull's sets how far the bubbles go.
        pull.begin(at: 0)
        pull.move(to: 60)
        let distance = MessageTimesPull.slide(forPull: 60, fullyRevealed: 0)
        #expect(pull.slide == distance)
        pull.timeMeasured(MessageID(3), width: 50)
        #expect(pull.slide == distance)
        pull.move(to: 140)
        #expect(pull.slide > MessageTimesPull.fullyRevealed(widestTime: 50))
    }

    @Test func losingTheLastTimeMidPullKeepsTheBubblesInPlace() {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 90)
        pull.move(to: 80)
        let distance = MessageTimesPull.slide(forPull: 80, fullyRevealed: 106)
        #expect(pull.slide == distance)
        // Its row scrolls away, leaving only messages without a time.
        pull.timeHidden(MessageID(1))
        #expect(pull.slide == distance)
    }

    @Test func aPullDuringTheSpringBackKeepsTheTimesShowing() {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 50)
        pull.move(to: 40)
        let first = pull.release()
        // Catch the spring in flight, then continue from the position on screen.
        #expect(pull.springBack(elapsed: 0.1, after: first))
        let caught = pull.slide
        pull.begin(at: 10)
        #expect(pull.slide == caught)
        pull.move(to: 30)
        let resumed = pull.slide
        #expect(resumed > caught && resumed < caught + 20)
        #expect(!pull.springBack(elapsed: 0.2, after: first))
        pull.settled(after: first)
        #expect(pull.showsTimes && pull.slide == resumed)
        let second = pull.release()
        // The first spring back's end, late, doesn't hide the second's times either.
        pull.settled(after: first)
        #expect(pull.showsTimes)
        pull.settled(after: second)
        #expect(!pull.showsTimes)
    }

    @Test func aTimeMeasuredDuringTheSpringBackLeavesTheBubblesGoingBack() {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 50)
        pull.move(to: 40)
        let distance = pull.slide
        _ = pull.release()
        pull.timeMeasured(MessageID(2), width: 120)
        pull.timeHidden(MessageID(2))
        pull.move(to: 90)
        #expect(pull.slide == distance)
    }

    @Test func catchingTheSpringAfterTheWidestRowScrolledAwayKeepsTheDisplayedPosition() {
        let pull = MessageTimesPull()
        pull.begin(at: 0)
        pull.timeMeasured(MessageID(1), width: 90)
        pull.move(to: 200)
        let release = pull.release()
        pull.timeHidden(MessageID(1))
        #expect(pull.springBack(elapsed: 0.04, after: release))
        let caught = pull.slide
        #expect(caught > MessageTimesPull.maxStretch)
        pull.begin(at: 10)
        #expect(pull.slide == caught)
        pull.timeMeasured(MessageID(2), width: 40)
        #expect(pull.slide == caught)
        pull.timeHidden(MessageID(2))
        #expect(pull.slide == caught)
        pull.timeMeasured(MessageID(3), width: 120)
        #expect(pull.slide == caught)
        pull.move(to: 11)
        #expect(pull.slide > caught && pull.slide < caught + 1)
    }
}
