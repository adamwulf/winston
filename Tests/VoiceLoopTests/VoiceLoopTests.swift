import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import Speech
import Testing
@testable import VoiceLoop

@Suite struct UtteranceMessageTextTests {
    @Test func plainTextGetsVoicePrefix() {
        #expect(Utterance(text: "hello").messageText == "🎙️ hello")
    }

    @Test func oneDifferingAlternate() {
        let utterance = Utterance(text: "mark that red", alternatives: ["mark that read"])
        #expect(utterance.messageText == "🎙️ mark that red (alt: mark that read)")
    }

    @Test func twoDifferingAlternates() {
        let utterance = Utterance(text: "mark that red", alternatives: ["mark that read", "mark the red"])
        #expect(utterance.messageText == "🎙️ mark that red (alt: mark that read; mark the red)")
    }

    @Test func atMostTwoAlternates() {
        let utterance = Utterance(text: "a", alternatives: ["b", "c", "d"])
        #expect(utterance.messageText == "🎙️ a (alt: b; c)")
    }

    @Test func alternatesMatchingTextAreDropped() {
        let utterance = Utterance(text: "Mark that red", alternatives: ["  mark THAT red ", "Mark that red"])
        #expect(utterance.messageText == "🎙️ Mark that red")
    }

    @Test func matchingAlternatesDontUseUpTheTwoSlots() {
        let utterance = Utterance(text: "red", alternatives: ["Red", "read", "", "READ", "rad", "rid"])
        #expect(utterance.messageText == "🎙️ red (alt: read; rad)")
    }

    @Test func alwaysOneLine() {
        let utterance = Utterance(text: "first line\nsecond  line\n", alternatives: ["other\nreading"])
        #expect(utterance.messageText == "🎙️ first line second line (alt: other reading)")
        let hasNewline = utterance.messageText.contains { $0.isNewline }
        #expect(!hasNewline)
    }
}

@Suite struct SpokenTextTests {
    @Test func dropsFencedCodeBlocks() {
        let text = "Here is the fix:\n```swift\nlet x = 1\nprint(x)\n```\nThat's it."
        #expect(SpokenText.speakable(text) == "Here is the fix:\nThat's it.")
    }

    @Test func dropsTildeFencesAndUnclosedFences() {
        #expect(SpokenText.speakable("Before\n~~~\ncode\n~~~\nAfter") == "Before\nAfter")
        #expect(SpokenText.speakable("Before\n```\ncode that never ends") == "Before")
    }

    @Test func dropsOneLineFence() {
        #expect(SpokenText.speakable("Run\n```ls -la```\nthen continue") == "Run\nthen continue")
    }

    @Test func stripsEmphasisKeepingWords() {
        let text = "**bold** and *italic* and __strong__ and _em_ and ~~gone~~"
        #expect(SpokenText.speakable(text) == "bold and italic and strong and em and gone")
    }

    @Test func leavesLoneAsterisksAndSnakeCaseAlone() {
        #expect(SpokenText.speakable("2 * 3 * 4 is 24") == "2 * 3 * 4 is 24")
        #expect(SpokenText.speakable("set my_var_name to 3") == "set my_var_name to 3")
    }

    @Test func stripsHeadingsAndBullets() {
        let text = "## Summary\n- first item\n* second item\n+ third item\n  - nested item"
        #expect(SpokenText.speakable(text) == "Summary\nfirst item\nsecond item\nthird item\nnested item")
    }

    @Test func keepsInlineCodeContents() {
        #expect(SpokenText.speakable("Run `swift test` now") == "Run swift test now")
    }

    @Test func linksBecomeTheirText() {
        #expect(SpokenText.speakable("See [the docs](https://example.com/a/b).") == "See the docs.")
    }

    @Test func bareURLsBecomeALink() {
        #expect(SpokenText.speakable("Open https://example.com/a?b=c.") == "Open a link.")
        #expect(SpokenText.speakable("(see http://x.org/y)") == "(see a link)")
    }

    @Test func absolutePathsBecomeLastComponent() {
        let text = "Edited /Users/adam/Developer/winston/Sources/VoiceLoop/VoiceLoop.swift today."
        #expect(SpokenText.speakable(text) == "Edited VoiceLoop.swift today.")
        #expect(SpokenText.speakable("Saved to ~/notes/todo.md") == "Saved to todo.md")
        #expect(SpokenText.speakable("Look in /tmp/build/") == "Look in build")
        #expect(SpokenText.speakable("Wrote `/tmp/out/report.txt`") == "Wrote report.txt")
    }

    @Test func leavesSlashCommandsAndRelativePathsAlone() {
        #expect(SpokenText.speakable("/compact") == "/compact")
        #expect(SpokenText.speakable("and/or") == "and/or")
        #expect(SpokenText.speakable("in Sources/VoiceLoop") == "in Sources/VoiceLoop")
    }

    @Test func collapsesWhitespace() {
        #expect(SpokenText.speakable("  a   b\t c\n\n\n d  \n") == "a b c\nd")
    }

    @Test func leavesEmojiPrefixAlone() {
        #expect(SpokenText.speakable("✅ **Done**: shipped") == "✅ Done: shipped")
        #expect(SpokenText.speakable("👀 looking") == "👀 looking")
    }

    @Test func plainTextIsUnchanged() {
        #expect(SpokenText.speakable("The build passed. Want me to merge it?") == "The build passed. Want me to merge it?")
    }
}

@Suite struct VoiceActivityDetectorTests {
    @Test func firstBufferOnlySetsTheNoiseFloor() {
        var detector = VoiceActivityDetector()
        let isVoice = detector.process(rms: 0.5)
        #expect(!isVoice)
        #expect(detector.noiseFloor == 0.5)
    }

    @Test func speechWellAboveTheNoiseFloorIsVoice() {
        var detector = VoiceActivityDetector()
        for _ in 0..<20 { _ = detector.process(rms: 0.004) }
        let speechStart = detector.process(rms: 0.05)
        let speech = detector.process(rms: 0.05)
        let roomNoise = detector.process(rms: 0.005)
        #expect(!speechStart)
        #expect(speech)
        #expect(!roomNoise)
    }

    @Test func aSingleLoudBufferLikeAKeyClickIsNotVoice() {
        var detector = VoiceActivityDetector()
        for _ in 0..<20 { _ = detector.process(rms: 0.004) }
        let click = detector.process(rms: 0.08)
        let after = detector.process(rms: 0.004)
        #expect(!click)
        #expect(!after)
    }

    @Test func nearSilenceIsNeverVoice() {
        var detector = VoiceActivityDetector()
        _ = detector.process(rms: 0.0001)
        let isVoice = detector.process(rms: 0.002)
        #expect(!isVoice)
    }

    @Test func aLouderRoomIsLearned() {
        var detector = VoiceActivityDetector()
        _ = detector.process(rms: 0.004)
        // A steady fan or TV at 0.02: voice at first, then the floor catches up.
        var stillVoice = true
        for _ in 0..<400 { stillVoice = detector.process(rms: 0.02) }
        #expect(!stillVoice)
    }

    @Test func peakLevelIsTheLoudestBufferSinceLastTaken() {
        let activity = VoiceActivity()
        let quiet = [Float](repeating: 0.01, count: 256)
        let loud = [Float](repeating: -0.1, count: 256)
        _ = quiet.withUnsafeBufferPointer { activity.process($0.baseAddress!, count: $0.count) }
        _ = loud.withUnsafeBufferPointer { activity.process($0.baseAddress!, count: $0.count) }
        _ = quiet.withUnsafeBufferPointer { activity.process($0.baseAddress!, count: $0.count) }
        #expect(activity.takePeakDecibels() == -20)
        // Taking it starts over; nothing heard since reads as silence.
        #expect(activity.takePeakDecibels() == -120)
    }
}

@Suite struct SoundCueSynthesisTests {
    private let sampleRate = 48_000.0

    /// Sign changes in `samples`, a measure of pitch for audio of the same length.
    private func zeroCrossings(_ samples: ArraySlice<Float>) -> Int {
        zip(samples, samples.dropFirst()).count { ($0 < 0) != ($1 < 0) && $0 != 0 && $1 != 0 }
    }

    /// The pitch of `samples` in Hz, from how often they cross zero while a note plays: a tone
    /// crosses twice per cycle. A note's samples are only exactly 0 at its ends, and between notes,
    /// so the nonzero samples are the time notes play, however quiet they get.
    private func pitch(_ samples: [Float]) -> Double {
        let playing = samples.count { $0 != 0 }
        return Double(zeroCrossings(samples[...])) / 2 / (Double(playing) / sampleRate)
    }

    /// How many separate sounds `samples` holds: runs of sound with at least 20 ms of silence
    /// between them.
    private func soundCount(_ samples: [Float]) -> Int {
        let gap = Int(0.02 * sampleRate)
        var count = 0
        var silent = gap
        for sample in samples {
            if abs(sample) >= 0.001 {
                if silent >= gap { count += 1 }
                silent = 0
            } else {
                silent += 1
            }
        }
        return count
    }

    @Test func eachCueIsShortAndStartsAndEndsInSilence() {
        for cue in SoundCue.allCases {
            let samples = cue.samples(sampleRate: sampleRate)
            let longest: Duration = switch cue {
            case .listeningStarted, .listeningStopped: .milliseconds(300)
            case .agentWorking, .pushToTalkThumbsUp: .milliseconds(350)
            case .reaction, .pushToTalkThumbsUpRemoved: .milliseconds(450)
            }
            #expect(cue.duration < longest)
            // The loop waits this long for the stop cue to play.
            #expect(samples.count == Int((cue.duration / .seconds(1) * sampleRate).rounded()))
            // No click at either end.
            #expect(samples.first == 0)
            #expect(samples.last == 0)
        }
    }

    @Test func eachCueButTheWorkingCueIsAudibleButWellBelowFullScale() {
        for cue in SoundCue.allCases where cue != .agentWorking {
            let peak = cue.samples(sampleRate: sampleRate).map(abs).max() ?? 0
            // Audible, but well below full scale and the speech it plays beside.
            #expect(peak > 0.1)
            #expect(peak < 0.3)
        }
    }

    @Test func theThumbsUpStrikeFadesWhileTheBotChimeStrikesAgain() {
        let tap = SoundCue.pushToTalkThumbsUp.samples(sampleRate: sampleRate)
        let bot = SoundCue.reaction.samples(sampleRate: sampleRate)
        let first = Int(0.1 * sampleRate)
        #expect(tap.prefix(first) == bot.prefix(first))
        #expect(!tap.dropFirst(first).contains { abs($0) > 0.08 })
        #expect(bot.dropFirst(first).contains { abs($0) > 0.08 })
    }

    @Test func takingTheThumbsUpBackStrikesTheSameNoteThenFallsWhereTheBotChimeRises() {
        let add = SoundCue.pushToTalkThumbsUp.samples(sampleRate: sampleRate)
        let remove = SoundCue.pushToTalkThumbsUpRemoved.samples(sampleRate: sampleRate)
        let bot = SoundCue.reaction.samples(sampleRate: sampleRate)
        // The same strike as adding it, so the two are heard as a pair.
        let first = Int(0.1 * sampleRate)
        #expect(remove.prefix(first) == add.prefix(first))
        // Then a second strike, as loud as the bot's, where adding only fades.
        #expect(remove.dropFirst(first).contains { abs($0) > 0.08 })
        // Once the first note has ended (300 ms), only the second rings: F5, a fifth below
        // the first note, C6, where the bot's second note, G6, is a fifth above it.
        let tail = Int(0.3 * sampleRate)..<Int(0.4 * sampleRate)
        let falling = pitch(Array(remove[tail]))
        let rising = pitch(Array(bot[tail]))
        let struck = pitch(Array(add.prefix(first)))
        #expect(abs(struck - 1046.5) < 15)
        #expect(abs(falling - 698.46) < 15)
        #expect(abs(rising - 1567.98) < 15)
    }

    @Test func theWorkingCueIsThreeTaps() {
        #expect(soundCount(SoundCue.agentWorking.samples(sampleRate: sampleRate)) == 3)
    }

    @Test func theWorkingCueIsLowAndWellBelowEveryOtherCue() {
        let working = SoundCue.agentWorking.samples(sampleRate: sampleRate)
        let peak = working.map(abs).max() ?? 0

        // Its taps are at 310 to 330 Hz.
        #expect((300...340).contains(pitch(working)))
        #expect(peak > 0.02)
        for cue in SoundCue.allCases where cue != .agentWorking {
            let samples = cue.samples(sampleRate: sampleRate)
            // At least an octave lower, and a quarter as loud.
            #expect(pitch(working) < pitch(samples) / 2)
            #expect(peak < (samples.map(abs).max() ?? 0) / 4)
        }
    }

    @Test func theStartTapsRiseInPitchAndTheStopTapsFall() {
        let started = SoundCue.listeningStarted.samples(sampleRate: sampleRate)
        let stopped = SoundCue.listeningStopped.samples(sampleRate: sampleRate)
        let half = started.count / 2

        #expect(stopped.count == started.count)
        #expect(zeroCrossings(started[..<half]) < zeroCrossings(started[half...]))
        #expect(zeroCrossings(stopped[..<half]) > zeroCrossings(stopped[half...]))
    }

    @Test func aCueBufferHoldsItsSamplesInTheSpeechFormat() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(SoundCue.reaction.buffer(in: format))
        let samples = SoundCue.reaction.samples(sampleRate: 48_000)

        #expect(buffer.format == format)
        #expect(Int(buffer.frameLength) == samples.count)
        let channel = try #require(buffer.floatChannelData)[0]
        #expect(Array(UnsafeBufferPointer(start: channel, count: samples.count)) == samples)
    }
}

@Suite struct PauseDetectorTests {
    let start = ContinuousClock.Instant.now

    func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        start.advanced(by: .milliseconds(milliseconds))
    }

    @Test func emptyTextNeverCompletes() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        #expect(!detector.isComplete(at: at(10_000)))
        detector.update(text: "   ", at: at(0))
        #expect(!detector.isComplete(at: at(10_000)))
    }

    @Test func completesOnceTextIsUnchangedForThreshold() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "hello.", at: at(0))
        #expect(!detector.isComplete(at: at(1199)))
        #expect(detector.isComplete(at: at(1200)))
    }

    @Test func unfinishedSentenceWaitsTwiceAsLong() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "It does seem I'm able to talk, but it's uh", at: at(0))
        #expect(!detector.isComplete(at: at(2399)))
        #expect(detector.isComplete(at: at(2400)))
    }

    @Test func closingPunctuationRestartsTheShorterPause() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "if I can talk over you", at: at(0))
        detector.update(text: "if I can talk over you?", at: at(500))
        #expect(!detector.isComplete(at: at(1699)))
        #expect(detector.isComplete(at: at(1700)))
    }

    @Test func voiceKeepsTheUtteranceOpenWhileTheTranscriptLags() {
        // The paragraph case: the transcript stalls after a sentence while the speaker keeps talking.
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "Yeah, let me see if it'll understand this.", at: at(0))
        detector.heardVoice(at: at(1000))
        detector.heardVoice(at: at(2000))
        #expect(!detector.isComplete(at: at(3000)))
        #expect(detector.isComplete(at: at(3200)))
    }

    @Test func endlessVoiceStillCompletesAfterFourPauses() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "turn it down.", at: at(0))
        for time in stride(from: 100, through: 6000, by: 100) {
            detector.heardVoice(at: at(time))
        }
        #expect(!detector.isComplete(at: at(4799)))
        #expect(detector.isComplete(at: at(4800)))
    }

    @Test func resetForgetsVoice() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.heardVoice(at: at(1000))
        detector.reset()
        detector.update(text: "next.", at: at(0))
        #expect(detector.isComplete(at: at(1200)))
    }

    @Test func sentenceEndingsIgnoreClosingQuotesAndBrackets() {
        #expect(PauseDetector.endsSentence("He said \"done.\""))
        #expect(PauseDetector.endsSentence("(really!) "))
        #expect(PauseDetector.endsSentence("wait…"))
        #expect(!PauseDetector.endsSentence("Great. I want"))
        #expect(!PauseDetector.endsSentence("one, two,"))
    }

    @Test func sameTextDoesNotRestartThePause() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "hello.", at: at(0))
        detector.update(text: "hello.", at: at(1000))
        #expect(detector.isComplete(at: at(1200)))
    }

    @Test func changedTextRestartsThePause() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "hello.", at: at(0))
        detector.update(text: "hello there.", at: at(1000))
        #expect(!detector.isComplete(at: at(2199)))
        #expect(detector.isComplete(at: at(2200)))
    }

    @Test func resetForgetsText() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "hello", at: at(0))
        detector.reset()
        #expect(detector.text.isEmpty)
        #expect(!detector.isComplete(at: at(5000)))
    }

    @Test func thresholdChangesApply() {
        var detector = PauseDetector(pauseThreshold: .milliseconds(1200))
        detector.update(text: "hello.", at: at(0))
        detector.pauseThreshold = .milliseconds(500)
        #expect(detector.isComplete(at: at(500)))
    }
}

/// Where a push-to-talk hold begins when no start cue plays, and when its start cue sounds, on
/// the host clock, from when the button was touched.
@MainActor
@Suite struct HoldStartTests {
    let now = AVAudioTime.hostTime(forSeconds: 1_000)

    func seconds(_ seconds: Double) -> UInt64 {
        AVAudioTime.hostTime(forSeconds: seconds)
    }

    @Test func aHoldBeginsWhenTheButtonWasTouchedNotWhenThePressReachesTheLoop() {
        let touched = now - seconds(0.09)
        #expect(VoiceLoop.holdStart(pressedAt: touched, now: now) == touched)
    }

    @Test func withoutATouchTimeOrWithOneStillToComeTheHoldBeginsNow() {
        #expect(VoiceLoop.holdStart(pressedAt: nil, now: now) == now)
        #expect(VoiceLoop.holdStart(pressedAt: now + seconds(0.01), now: now) == now)
    }

    @Test func theStartCueSoundsTheSetDelayAfterTheTouchHoweverLongThePressTookToGetThere() {
        let delay = VoiceLoop.pressCueDelay / .seconds(1)
        // Scheduled 120 ms after the touch: it waits out the rest.
        let leadIn = VoiceLoop.startCueLeadIn(pressedAt: now - seconds(0.12), now: now, engineRestarted: false)
        #expect(abs(leadIn - (delay - 0.12)) < 0.000_001)
        // Scheduled at the touch, or for a touch time still to come: the whole delay.
        #expect(abs(VoiceLoop.startCueLeadIn(pressedAt: now, now: now, engineRestarted: false) - delay) < 0.000_001)
        #expect(abs(VoiceLoop.startCueLeadIn(pressedAt: now + seconds(0.01), now: now, engineRestarted: false) - delay) < 0.000_001)
        // Once the delay has gone by, as when the session change was slow: at once.
        #expect(VoiceLoop.startCueLeadIn(pressedAt: now - seconds(delay + 0.2), now: now, engineRestarted: false) == 0)
    }

    @Test func onAnOutputEngineJustRestartedTheStartCueWaitsForItsOutputToo() {
        let settle = VoiceLoop.startCueDelay / .seconds(1)
        // However long since the touch, a new engine's output takes this long to be heard.
        #expect(VoiceLoop.startCueLeadIn(pressedAt: now, now: now, engineRestarted: true) == max(settle, VoiceLoop.pressCueDelay / .seconds(1)))
        #expect(VoiceLoop.startCueLeadIn(pressedAt: now - seconds(2), now: now, engineRestarted: true) == settle)
    }

    @Test func aTouchsTimestampIsOnTheHostClock() {
        // UITouch.timestamp and NSEvent.timestamp count seconds of uptime on the clock
        // CACurrentMediaTime() reads.
        // Read between two host clock reads, so a pause between the reads can't fail it.
        let before = mach_absolute_time()
        let uptime = CACurrentMediaTime()
        let after = mach_absolute_time()
        let converted = VoiceLoop.hostTime(forUptime: uptime)
        // A few ticks either way for the conversions' rounding.
        #expect(converted + 10 >= before)
        #expect(converted <= after + 10)
    }
}

/// The gate on its own, with buffers of 0.1 s at 48 kHz captured at host times the tests choose,
/// and an analyzer timeline at 16 kHz.
@Suite struct MicrophoneGateTests {
    let frames: AVAudioFrameCount = 4_800
    let rate = 48_000.0
    let base = AVAudioTime.hostTime(forSeconds: 1_000)

    /// The host time `seconds` after the test's start.
    func host(_ seconds: Double) -> UInt64 {
        base + AVAudioTime.hostTime(forSeconds: seconds)
    }

    /// The frames `gate` keeps of the buffer captured at `seconds`, which starts `seconds` into
    /// the analyzer's timeline.
    func kept(by gate: MicrophoneGate, capturedAt seconds: Double) -> Range<Int> {
        gate.keptFrames(
            frames,
            sampleRate: rate,
            capturedAt: host(seconds),
            audioStart: CMTime(value: CMTimeValue(seconds * 16_000), timescale: 16_000)
        )
    }

    func audio(_ seconds: Double) -> CMTime {
        CMTime(value: CMTimeValue(seconds * 16_000), timescale: 16_000)
    }

    @Test func whilePushToTalkIsOffEverythingIsKept() {
        let gate = MicrophoneGate()
        gate.open(at: host(0.15))
        gate.close(at: host(0.16))

        #expect(kept(by: gate, capturedAt: 0.1) == 0..<4_800)
        #expect(gate.takeHeldThrough() == nil)
    }

    @Test func onlyTheFramesCapturedDuringAHoldAreKept() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        #expect(kept(by: gate, capturedAt: 0).isEmpty)

        // Pressed halfway through a buffer that reaches the tap later.
        gate.open(at: host(0.15))
        #expect(kept(by: gate, capturedAt: 0.1) == 2_400..<4_800)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)
        // Released a quarter of the way into a buffer still to come.
        gate.close(at: host(0.325))
        #expect(gate.takeHeldThrough() == nil)
        #expect(kept(by: gate, capturedAt: 0.3) == 0..<1_200)
        // Where it ended on the analyzer's timeline, once.
        #expect(gate.takeHeldThrough() == audio(0.325))
        #expect(gate.takeHeldThrough() == nil)
        #expect(kept(by: gate, capturedAt: 0.4).isEmpty)
    }

    @Test func aHoldWithinOneBufferKeepsJustItsFrames() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.open(at: host(0.12))
        gate.close(at: host(0.17))

        #expect(kept(by: gate, capturedAt: 0.1) == 960..<3_360)
        #expect(gate.takeHeldThrough() == audio(0.17))
    }

    @Test func aPressBeforeTheTapReachesTheLastReleaseStartsANewHoldAfterIt() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.open(at: host(0.1))
        gate.close(at: host(0.15))
        gate.open(at: host(0.16))

        // The first hold ends as released, and the next begins with the next buffer. The loop
        // carries the first one's utterance on, so it needs no end.
        #expect(kept(by: gate, capturedAt: 0.1) == 0..<2_400)
        #expect(gate.takeHeldThrough() == nil)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)
        gate.close(at: host(0.35))
        #expect(kept(by: gate, capturedAt: 0.3) == 0..<2_400)
        #expect(gate.takeHeldThrough() == audio(0.35))
    }

    @Test func aPressAndReleaseBeforeTheTapReachesTheLastReleaseAreDropped() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.open(at: host(0.1))
        gate.close(at: host(0.15))
        gate.open(at: host(0.16))
        gate.close(at: host(0.17))

        #expect(kept(by: gate, capturedAt: 0.1) == 0..<2_400)
        #expect(gate.takeHeldThrough() == audio(0.15))
        #expect(kept(by: gate, capturedAt: 0.2).isEmpty)
    }

    @Test func endingTheHoldMutesAndTurningPushToTalkOffKeepsEverything() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.open(at: host(0.1))
        gate.endHold()
        #expect(kept(by: gate, capturedAt: 0.2).isEmpty)

        gate.open(at: host(0.1))
        gate.setEnabled(false)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)
        gate.setEnabled(true)
        #expect(kept(by: gate, capturedAt: 0.3).isEmpty)
    }

    @Test func whileMutedNothingIsKeptButAHoldStillEndsWhereItWasReleased() {
        let gate = MicrophoneGate()
        gate.setMuted(true)
        #expect(kept(by: gate, capturedAt: 0).isEmpty)
        // Push-to-talk changes leave the mute on.
        gate.setEnabled(true)
        gate.open(at: host(0.1))
        gate.close(at: host(0.15))
        #expect(kept(by: gate, capturedAt: 0.1).isEmpty)
        #expect(gate.takeHeldThrough() == audio(0.15))

        gate.setMuted(false)
        gate.setEnabled(false)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)
    }

    @Test func aHoldSaysOnceWhereItsAudioBegan() throws {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        // Pressed at 0.15 s, before the tap reached the buffer it falls in.
        gate.open(at: host(0.15))
        #expect(gate.takeHoldStarts().isEmpty)
        #expect(kept(by: gate, capturedAt: 0.1) == 2_400..<4_800)

        let start = try #require(gate.takeHoldStarts().first)
        #expect(start.requested == host(0.15))
        #expect(TimelineClock.milliseconds(from: start.requested, to: start.captured) == 0)
        #expect(start.audioTime == audio(0.15))
        #expect(gate.takeHoldStarts().isEmpty)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)
        #expect(gate.takeHoldStarts().isEmpty)
    }

    @Test func aPressTheTapHadAlreadyPassedBeginsWithTheNextBufferAndSaysHowLate() throws {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        // The buffer the press falls in reached the tap before the press reached the gate.
        #expect(kept(by: gate, capturedAt: 0.1).isEmpty)
        gate.open(at: host(0.15))
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)

        let start = try #require(gate.takeHoldStarts().first)
        #expect(TimelineClock.milliseconds(from: start.requested, to: start.captured) == 50)
        #expect(start.audioTime == audio(0.2))
    }

    @Test func eachHoldSaysWhereItsAudioBeganEvenOnePressedBeforeTheLastReleaseWasReached() throws {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.open(at: host(0.12))
        gate.close(at: host(0.14))
        #expect(kept(by: gate, capturedAt: 0.1) == 960..<1_920)
        #expect(try #require(gate.takeHoldStarts().first).audioTime == audio(0.12))

        // Released and pressed again before the tap reached the release: the next hold begins
        // with the buffer after it.
        gate.open(at: host(0.25))
        gate.close(at: host(0.27))
        gate.open(at: host(0.28))
        #expect(kept(by: gate, capturedAt: 0.2) == 2_400..<3_360)
        #expect(try #require(gate.takeHoldStarts().first).audioTime == audio(0.25))
        #expect(kept(by: gate, capturedAt: 0.3) == 0..<4_800)
        let carriedOn = try #require(gate.takeHoldStarts().first)
        #expect(carriedOn.requested == host(0.28))
        #expect(carriedOn.audioTime == audio(0.3))
    }

    @Test func whileMutedAHoldsAudioHasNotBegunUntilTheMuteLetsItThrough() throws {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.setMuted(true)
        gate.open(at: host(0.15))
        #expect(kept(by: gate, capturedAt: 0.1).isEmpty)
        #expect(gate.takeHoldStarts().isEmpty)

        gate.setMuted(false)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)
        let start = try #require(gate.takeHoldStarts().first)
        #expect(TimelineClock.milliseconds(from: start.requested, to: start.captured) == 50)
        #expect(start.audioTime == audio(0.2))
    }

    @Test func holdsThatReachTheTapBeforeTheLoopTakesThemEachSayWhereTheyBegan() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        gate.open(at: host(0.12))
        gate.close(at: host(0.14))
        gate.open(at: host(0.15))
        gate.close(at: host(0.17))
        gate.open(at: host(0.18))
        // The second hold was pressed before the tap reached the first release, so it begins
        // with the next buffer.
        #expect(kept(by: gate, capturedAt: 0.1) == 960..<1_920)
        #expect(kept(by: gate, capturedAt: 0.2) == 0..<4_800)

        #expect(gate.takeHoldStarts().map(\.audioTime) == [audio(0.12), audio(0.2)])
        #expect(gate.takeHoldStarts().isEmpty)
    }

    @Test func aHoldBeginsAtTheFirstFrameCapturedAtOrAfterTheTouch() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        // A third of a frame into the buffer: the frame captured just before the touch stays out.
        gate.open(at: host(0.1 + 0.3 / 48_000))
        #expect(kept(by: gate, capturedAt: 0.1) == 1..<4_800)
    }

    @Test func aHoldThatKeepsNothingSaysNothing() {
        let gate = MicrophoneGate()
        gate.setEnabled(true)
        #expect(kept(by: gate, capturedAt: 0.1).isEmpty)
        // Pressed and released inside a buffer the tap has already passed.
        gate.open(at: host(0.12))
        gate.close(at: host(0.15))
        #expect(kept(by: gate, capturedAt: 0.2).isEmpty)
        #expect(gate.takeHoldStarts().isEmpty)
    }

    @Test func zeroingFramesSilencesAllButTheKeptOnes() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8))
        buffer.frameLength = 8
        let samples = try #require(buffer.int16ChannelData?[0])
        for frame in 0..<8 {
            samples[frame] = 100
        }

        zeroFrames(of: buffer, outside: 2..<5)
        #expect((0..<8).map { samples[$0] } == [0, 0, 100, 100, 100, 0, 0, 0])
        zeroFrames(of: buffer, outside: 3..<3)
        #expect((0..<8).allSatisfy { samples[$0] == 0 })
    }
}

@Suite struct TranscriptTests {
    /// A result whose runs carry word timings in seconds. Its range starts at `start`, or else at
    /// its first word.
    func piece(
        _ words: [(String, Double)],
        start: Double? = nil,
        end: Double,
        final: Bool = false,
        alternatives: [[(String, Double)]] = []
    ) -> TranscriptPiece {
        let start = start ?? words.first?.1 ?? end
        return TranscriptPiece(
            text: timed(words, end: end),
            alternatives: alternatives.map { timed($0, end: end) },
            range: CMTimeRange(start: time(start), end: time(end)),
            isFinal: final
        )
    }

    func timed(_ words: [(String, Double)], end: Double) -> AttributedString {
        var result = AttributedString()
        for (index, (word, start)) in words.enumerated() {
            let wordEnd = index + 1 < words.count ? words[index + 1].1 : end
            var run = AttributedString(index == 0 ? word : " " + word)
            run.audioTimeRange = CMTimeRange(start: time(start), end: time(wordEnd))
            result += run
        }
        return result
    }

    func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    @Test func volatileResultsReplaceEachOtherAndFinalsAccumulate() {
        var transcript = Transcript()
        var applied = transcript.apply(piece([("mark", 0)], end: 0.4))
        #expect(applied)
        #expect(transcript.text == "mark")
        applied = transcript.apply(piece([("mark", 0), ("that", 0.4)], end: 0.8))
        #expect(applied)
        #expect(transcript.text == "mark that")
        applied = transcript.apply(piece([("Mark", 0), ("that", 0.4), ("red.", 0.8)], end: 1.2, final: true))
        #expect(applied)
        #expect(transcript.text == "Mark that red.")
        applied = transcript.apply(piece([("then", 2)], end: 2.3))
        #expect(applied)
        #expect(transcript.text == "Mark that red. then")
        #expect(transcript.wordCount == 4)
    }

    @Test func takeReturnsTextWithDifferingAlternatesAndClears() {
        var transcript = Transcript()
        _ = transcript.apply(piece(
            [("mark", 0), ("that", 0.4), ("red", 0.8)], end: 1.2, final: true,
            alternatives: [[("mark", 0), ("that", 0.4), ("red", 0.8)], [("mark", 0), ("that", 0.4), ("read", 0.8)]]
        ))
        let utterance = transcript.take()
        #expect(utterance == Utterance(text: "mark that red", alternatives: ["mark that read"]))
        #expect(utterance.messageText == "🎙️ mark that red (alt: mark that read)")
        #expect(transcript.isEmpty)
    }

    @Test func alternatesTakeEachPhrasesNextBestReadingFirst() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("one", 0)], end: 1, final: true,
                                   alternatives: [[("one", 0)], [("won", 0)], [("wan", 0)]]))
        _ = transcript.apply(piece([("two", 1)], end: 2, final: true,
                                   alternatives: [[("two", 1)], [("too", 1)]]))
        #expect(transcript.take().alternatives == ["won", "too", "wan"])
    }

    @Test func alternatesThatOnlyChangePunctuationFillersOrLengthAreDropped() {
        var transcript = Transcript()
        // From a real session: none of these is another reading of the same words.
        _ = transcript.apply(piece([("Uh,", 0), ("still", 0.2), ("just", 0.4)], end: 0.6, final: true,
                                   alternatives: [[("Still,", 0), ("just", 0.4)]]))
        _ = transcript.apply(piece([("Great.", 1)], end: 1.5, final: true,
                                   alternatives: [[("Great,", 1)], [("Great", 1)]]))
        _ = transcript.apply(piece([("checking", 2), ("if", 2.3), ("it", 2.5), ("works.", 2.7)], end: 3, final: true,
                                   alternatives: [[("works?", 2.7)]]))
        let utterance = transcript.take()
        #expect(utterance.alternatives.isEmpty)
        #expect(utterance.messageText == "🎙️ Uh, still just Great. checking if it works.")
    }

    @Test func rereadingsAreRecognizedIgnoringCaseAndPunctuation() {
        #expect(Utterance.isRereading("mark that read.", of: "Mark that red"))
        #expect(!Utterance.isRereading("Mark, that red?", of: "mark that red."))
        // From a real session: spelling variants aren't other readings.
        #expect(!Utterance.isRereading("Im", of: "I'm"))
        #expect(!Utterance.isRereading("OK, great.", of: "Okay, great."))
        #expect(!Utterance.isRereading("uh mark that red", of: "mark that red"))
        #expect(!Utterance.isRereading("works?", of: "checking if it works."))
        #expect(!Utterance.isRereading("", of: "red"))
    }

    @Test func messageTextDropsAlternatesThatOnlyChangePunctuation() {
        let utterance = Utterance(text: "hopefully.", alternatives: ["hopefully..", "Hopefully!"])
        #expect(utterance.messageText == "🎙️ hopefully.")
    }

    @Test func lateResultsForTakenAudioAreIgnored() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("mark", 0), ("that", 0.4), ("red", 0.8)], end: 1.2))
        _ = transcript.take()
        // The final for the same audio arrives after the utterance was sent.
        var applied = transcript.apply(piece([("Mark", 0), ("that", 0.4), ("red.", 0.8)], end: 1.5, final: true))
        #expect(!applied)
        #expect(transcript.isEmpty)
        // A refined volatile result for the old audio is ignored too.
        applied = transcript.apply(piece([("mark", 0), ("that", 0.4), ("read", 0.8)], end: 1.1))
        #expect(!applied)
        #expect(transcript.isEmpty)
    }

    @Test func straddlingResultKeepsOnlyNewWords() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("mark", 0), ("that", 0.4), ("red", 0.8)], end: 1.2))
        _ = transcript.take()
        // The next result still covers the old phrase plus new speech.
        let applied = transcript.apply(piece(
            [("mark", 0), ("that", 0.4), ("red", 0.8), ("and", 3), ("archive", 3.3)], end: 3.8,
            alternatives: [[("mark", 0), ("that", 0.4), ("read", 0.8), ("and", 3), ("archive", 3.3)],
                           [("mark", 0), ("that", 0.4), ("red", 0.8), ("and", 3), ("achieve", 3.3)]]
        ))
        #expect(applied)
        #expect(transcript.text == "and archive")
        // The alternate that only differed in already-sent words now matches and is dropped.
        #expect(transcript.take() == Utterance(text: "and archive", alternatives: ["and achieve"]))
    }

    @Test func newResultsAfterTakeAreKept() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("hello", 0)], end: 1, final: true))
        _ = transcript.take()
        let applied = transcript.apply(piece([("again", 2)], end: 2.5))
        #expect(applied)
        #expect(transcript.text == "again")
    }

    @Test func discardConsumesAudioLikeTake() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("not", 0), ("this", 0.3)], end: 0.8))
        transcript.discard()
        #expect(transcript.isEmpty)
        var applied = transcript.apply(piece([("Not", 0), ("this.", 0.3)], end: 1.0, final: true))
        #expect(!applied)
        applied = transcript.apply(piece([("but", 0.3), ("this", 2)], end: 2.4))
        #expect(applied)
        #expect(transcript.text == "this")
    }

    @Test func volatileFinalizedWithoutResendIsKept() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("hello", 0)], end: 1))
        // The next phrase starts after the first ends, so the first was finalized as-is.
        _ = transcript.apply(piece([("world", 1.5)], end: 2))
        #expect(transcript.text == "hello world")
        // A refinement of the second phrase still replaces only that phrase.
        _ = transcript.apply(piece([("world", 1.5), ("again", 1.9)], end: 2.4))
        #expect(transcript.text == "hello world again")
        #expect(transcript.take().text == "hello world again")
    }

    @Test func volatileFinalizedWithoutResendIsKeptBeforeALaterFinal() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("hello", 0)], end: 1))
        _ = transcript.apply(piece([("there.", 1.2)], end: 1.8, final: true))
        #expect(transcript.text == "hello there.")
    }

    @Test func emptyVolatileResultEmptiesTheTranscript() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("uh", 0)], end: 0.5))
        #expect(!transcript.isEmpty)
        // The transcriber revokes its guess for the same audio.
        let applied = transcript.apply(TranscriptPiece(
            text: AttributedString(),
            alternatives: [],
            range: CMTimeRange(start: time(0), end: time(0.8)),
            isFinal: false
        ))
        #expect(applied)
        #expect(transcript.isEmpty)
    }

    @Test func consumeIgnoresLaterResultsForThatAudio() {
        var transcript = Transcript()
        // Echo heard while speaking was ignored; its audio is consumed when speech ends.
        transcript.consume(through: time(5.4))
        var applied = transcript.apply(piece([("the", 5)], end: 5.8, final: true))
        #expect(!applied)
        #expect(transcript.isEmpty)
        applied = transcript.apply(piece([("the", 5), ("real", 7)], end: 7.5))
        #expect(applied)
        #expect(transcript.text == "real")
        // Consuming never moves backwards.
        transcript.consume(through: time(1))
        #expect(transcript.consumedThrough == time(5.4))
    }

    @Test func fedAudioClockTracksTheAnalyzerTimeline() {
        let clock = FedAudioClock(sampleRate: 16_000)
        #expect(clock.time == .zero)
        clock.add(frames: 8_000)
        clock.add(frames: 8_000)
        #expect(clock.time == time(1))
        // Consuming through the fed time drops the echo tail whose result arrives late.
        var transcript = Transcript()
        transcript.consume(through: clock.time)
        let applied = transcript.apply(piece([("done", 0.7)], end: 1.0, final: true))
        #expect(!applied)
    }

    @Test func closedAudioLeavesOutTheWordsStartingFromItWhenTheirResultsArrive() {
        var transcript = Transcript()
        transcript.consume(through: time(1))
        transcript.close(at: time(3))
        // A result straddling both ends keeps only the words between them.
        var applied = transcript.apply(piece([("before", 0.5), ("hello", 1.2), ("there", 2), ("mhm", 3.1)], end: 3.5))
        #expect(applied)
        #expect(transcript.text == "hello there")
        // Its final, however late, the same.
        applied = transcript.apply(piece(
            [("before", 0.5), ("Hello", 1.2), ("there.", 2), ("Mhm.", 3.1)], end: 3.5, final: true,
            alternatives: [[("before", 0.5), ("Hello", 1.2), ("their.", 2), ("Mhm.", 3.1)]]
        ))
        #expect(applied)
        // A result wholly after the closed time is left out.
        applied = transcript.apply(piece([("Yeah.", 4)], end: 4.5, final: true))
        #expect(!applied)
        #expect(transcript.take() == Utterance(text: "Hello there.", alternatives: ["Hello their."]))
    }

    @Test func aWordTakenBackPastTheClosedAudioIsDropped() {
        var transcript = Transcript()
        transcript.close(at: time(2))
        _ = transcript.apply(piece([("Hello.", 0.5)], end: 1, final: true))
        _ = transcript.apply(piece([("uh", 1.2)], end: 1.8))
        #expect(transcript.text == "Hello. uh")

        // The transcriber takes the word back, in a result reaching past the closed audio.
        var applied = transcript.apply(piece([], start: 1.2, end: 2.5))
        #expect(applied)
        #expect(transcript.text == "Hello.")
        #expect(!transcript.hasVolatileText)

        // A final one does the same.
        _ = transcript.apply(piece([("uh", 1.2)], end: 1.8))
        applied = transcript.apply(piece([], start: 1.2, end: 2.5, final: true))
        #expect(applied)
        #expect(transcript.text == "Hello.")
    }

    @Test func aWordMovedPastTheClosedAudioIsDropped() {
        var transcript = Transcript()
        transcript.close(at: time(2))
        _ = transcript.apply(piece([("Hello.", 0.5)], end: 1, final: true))
        _ = transcript.apply(piece([("uh", 1.8)], end: 2))
        #expect(transcript.text == "Hello. uh")
        #expect(transcript.hasVolatileText)

        // Its correction times it after the end, from the same start: none of it is kept.
        let applied = transcript.apply(piece([("uh", 2.1)], start: 1.8, end: 2.4))
        #expect(applied)
        #expect(transcript.text == "Hello.")
    }

    @Test func aResultPastTheClosedAudioLeavesWhatItDoesNotOverlap() {
        var transcript = Transcript()
        transcript.close(at: time(2))
        _ = transcript.apply(piece([("Hello", 0.5)], end: 1.5))

        // Wholly after the volatile result, so it was finalized without being sent again.
        let applied = transcript.apply(piece([("Mhm.", 2.5)], end: 3, final: true))
        #expect(!applied)
        #expect(transcript.text == "Hello")
    }

    @Test func outsideClosedAudioAnEmptyLateResultStillChangesNothing() {
        var transcript = Transcript()
        _ = transcript.apply(piece([("one", 0)], end: 1, final: true))
        _ = transcript.take()
        _ = transcript.apply(piece([("two", 2)], end: 2.5))

        // It covers only taken audio, so as before it doesn't replace the volatile result.
        let applied = transcript.apply(piece([("one", 0)], start: 0, end: 2.6))
        #expect(!applied)
        #expect(transcript.text == "two")
    }

    @Test func takingKeepsTheAudioClosedUntilItIsOpened() {
        var transcript = Transcript()
        transcript.close(at: time(2))
        _ = transcript.apply(piece([("one", 1)], end: 1.5, final: true))
        _ = transcript.take()
        transcript.consume(through: time(2))
        // Closed at the consumed audio: nothing new is kept.
        var applied = transcript.apply(piece([("two", 2.5)], end: 3, final: true))
        #expect(!applied)

        transcript.open()
        applied = transcript.apply(piece([("two", 2.5)], end: 3, final: true))
        #expect(applied)
        #expect(transcript.text == "two")
    }

    @Test func wordsWithoutTimingAreDroppedWhenTrimming() {
        #expect(Transcript.words(of: AttributedString("untimed words"), startingAt: time(1)) == "")
    }

    @Test func whereTheKeptWordsStartIsReadFromTheirTiming() {
        let text = timed([("mark", 0), ("that", 0.4), ("red", 0.8)], end: 1.2)
        #expect(Transcript.start(of: text, startingAt: .zero) == time(0))
        #expect(Transcript.start(of: text, startingAt: time(0.3)) == time(0.4))
        #expect(Transcript.start(of: text, startingAt: time(1)) == nil)
        #expect(Transcript.start(of: AttributedString("untimed words"), startingAt: .zero) == nil)
    }
}
