# Push-to-talk: why the start of what Adam says was lost

Status: findings and fix, 2026-12-16. Adam reported that with push-to-talk on,
the microphone seemed to take half a second to a second to turn on after he
pressed and held the button, so the start of what he said was lost.

Nothing here was measured on an iPhone. The agent sandbox can't load audio
components, reach the speech service or reach a device, so each finding below
says whether it was **measured** (and where) or **read from the code**.

## The path from the press to the recognizer

1. **The touch.** The sheet's hold area used SwiftUI's
   `DragGesture(minimumDistance: 0)`; `.onChange(of: isPressing)` called
   `VoiceLoop.beginTalking()`.
2. **`beginTalking()`** stopped any reply (`silence`), read the host clock, and
   opened `MicrophoneGate` from that time. Without echo cancellation it opened
   it 0.47 s later instead (the 170 ms start cue plus a 0.3 s margin).
3. **The microphone tap** judges each frame by its capture time: frames
   captured before the gate's start are zeroed, the rest pass to the
   analyzer. A buffer reaches the tap a buffer length or more after its first
   frame was captured.
4. **The recognizer** turns what passes into words; `Transcript` keeps words
   timed after the audio consumed at the press.

What is *not* on the path (read from the code): while the sheet is open the
audio session, the engine with voice processing, and the recognizer are
already running (`AppModel.setPushToTalk(_:)` starts voice mode with
`VoiceLoop.isPushToTalk` on; README, "Push-to-talk"). A press creates nothing,
activates nothing and waits for no connection. It only opens a gate in
software.

## Where the time went

| Step | Cost | How we know |
|---|---|---|
| SwiftUI `DragGesture(minimumDistance: 0)` reporting the touch | 85 to 101 ms after the touch landed (5 presses: 87 and 93 in a sheet; 86, 93 and 101 without one) | **Measured**, iOS 27.0 simulator, a replica of the sheet's layout and gesture, with and without a sheet |
| UIKit delivering the touch to the app | 1 to 11 ms, once 36 ms | **Measured**, same replica (`UIApplication.sendEvent`) |
| Main-thread work before `.onChange` runs | Unknown; adds to the above | Not measured on a device |
| `silence()` stopping a reply before the clock was read | Unknown; only when a reply was playing | Read from the code |
| The gate opening at `beginTalking()`'s time | Everything above is cut off the first word | Read from the code |
| Without echo cancellation: waiting for the start cue | 470 ms | Read from the code. Adam's iPhone logs have always had echo cancellation on (docs/research/echo-cancellation-regression.md), so this isn't his case |

A release, by contrast, reached the handler about 2 ms after the finger lifted
(measured, same replica), so the end of a hold was never clipped.

The 85 to 101 ms is less than "half a second to a second", but it falls on the
first word's onset, and a word that loses its onset is often not recognized at
all, so losing the first word or two is the likely result. That is an
inference: the speech service can't run in the sandbox, so how the transcriber
treats a clipped onset wasn't measured.

## The fix

- **A UIKit recognizer for the hold (iOS).** `PushToTalkSheet` uses a
  `UIGestureRecognizerRepresentable` that begins as the finger lands. In the
  replica it reached its handler 2, 7 and 14 ms after the touch (3 presses),
  against 85 to 101 ms for `DragGesture`. A drag in the hold area still holds
  rather than pulling the sheet down, and a drag on the strip at the top still
  pulls it down (checked in the replica). macOS keeps `DragGesture`.
- **The hold begins at the touch.** `beginTalking(pressedAt:)` takes the
  touch's own timestamp (`UITouch.timestamp`, seconds on the clock
  `CACurrentMediaTime()` reads; a test checks it converts to the host clock
  within 1 ms) and opens the gate from then. Because the tap is a buffer
  behind, frames captured between the touch and the press reaching the loop
  are kept whenever the tap hasn't got to them yet. Only when the press takes
  longer to arrive than the tap's lag can some of the start still be lost.
- **Nothing is captured earlier than before.** The engine already ran while
  the sheet was open (the system's microphone indicator was already on), and
  nothing captured before the touch is ever kept or passed to the recognizer.

Not done: a look-back buffer that delays the tap while no hold is under way, so
a press delivered late (a busy main thread) could still claim the audio from its
touch. It would hold up to a few hundred milliseconds of audio from before the
press in memory, zeroed unless a touch inside it arrives. Whether it is needed
depends on the device numbers below.

## Reading a device log

`grep label=voice.timeline` and look at each hold:

- `talk started`: `pressDelayMs` is how long the press took to reach the loop
  from the touch. Expect a few milliseconds; tens or more mean the main thread
  was busy. `holdDelayMs` is 0 unless echo cancellation is off.
- `hold audio started`: dated when the hold's first kept frame was captured.
  `lateMs` is how much of the hold's start the tap had already muted before the
  press reached it. It should be 0; anything above 0 is speech lost to a late
  press, and the case for a look-back buffer.
- `voice started` and `first result` (`wordStartMs`) then say when the
  microphone heard Adam and where the first word the recognizer kept starts.
  A first word that starts well after `hold audio started` while voice started
  right at it means the recognizer dropped the start.
