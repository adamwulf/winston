# Push-to-talk: why the start of what Adam says was lost

This study measured the first push-to-talk, whose recording session ran for as long as the sheet was open. Push-to-talk now records each hold on an engine of its own, after the start cue has played (README, "Push-to-talk"; `push-to-talk-audio-session.md`). The touch timing below still applies; the gate and cue timings don't.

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
| UIKit delivering the touch to the app (part of the row above) | 1 to 11 ms, once 36 ms | **Measured**, same replica (`UIApplication.sendEvent`) |
| Extra wait for a busy main thread on a device | Unknown; adds to the above (the replica's main thread was idle) | Not measured on a device |
| `silence()` stopping a reply before the clock was read | Unknown; only when a reply was playing | Read from the code |
| The gate opening at `beginTalking()`'s time | Everything captured from the touch until then was muted | Read from the code. That it cut Adam's first word assumes he started talking as he pressed: inferred |
| Without echo cancellation, when the start cue plays: waiting for it | 470 ms | Read from the code. Only with echo cancellation off and sound cues on. Adam's iPhone logs have always had echo cancellation on (docs/research/echo-cancellation-regression.md), so this isn't his case |

A release, by contrast, reached the handler about 2 ms after the finger lifted
(measured, same replica), so in the replica the release cost next to nothing.
The end of a hold wasn't what Adam reported losing.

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
  between two host clock reads) and opens the gate from then. The exceptions:
  with echo cancellation off and the start cue playing, the hold begins 0.47 s
  after the cue is scheduled; a press without a timestamp (the Mac, VoiceOver)
  begins once the loop has stopped any reply. Because the tap is a buffer
  behind, frames captured between the touch and the gate opening are kept
  whenever the tap hasn't got to them yet. Only when the press, plus the loop's
  work before it opens the gate (stopping a reply), takes longer than the
  tap's lag can some of the start still be lost.
- **Nothing is captured earlier than before.** The engine already ran while
  the sheet was open (the system's microphone indicator was already on), and
  nothing captured before the touch is ever kept or passed to the recognizer.

Not done: a look-back buffer that delays the tap while no hold is under way, so
a press delivered late (a busy main thread) could still claim the audio from its
touch. It would hold up to a few hundred milliseconds of audio from before the
press in memory, zeroed unless a touch inside it arrives. Whether it is needed
depends on the device numbers below.

## Reading a device log

`grep label=voice.timeline`, take one `session` at a time, and sort its lines
by `tMs`: lines are dated when things happened. A hold's `hold audio started`
is dated at its first kept frame, which is the touch when nothing was lost, so
it often sorts before its `talk started`; it sorts after it when the gate
missed the start or waited for the start cue. For each hold:

- `talk started` is dated when the press reached `VoiceLoop.beginTalking`.
  `pressDelayMs` runs from the touch to then: the gesture's delivery and any
  wait for the main thread, not the loop's own work after (stopping a reply,
  the cue). In the simulator replica it was 2 to 14 ms; tens or more mean the
  press waited, in the gesture or for the main thread (the line can't tell
  which). `holdDelayMs` is how long after the touch the hold begins: 0, unless
  echo cancellation is off and the start cue must play first. VoiceOver's
  activation has no touch, so it has no `pressDelayMs`, and its `holdDelayMs`,
  counted from the line, holds stopping a reply.
- `hold audio started` is dated when the first frame the gate let through for
  the hold was captured, and its `audioMs` is where that frame lands on the
  analyzer's timeline. `lateMs` runs from where the hold was to begin to that
  frame. Above 0 means one of:
  - the gate opened after the tap had already muted the start of the hold.
    The gate's opening isn't logged: it comes `pressDelayMs` after the touch
    plus the loop's work before it (stopping a reply; see `speech stop
    requested` and `speech stopped`). A few milliseconds can happen even with a
    fast press, when the touch falls at the end of a buffer the tap reads
    promptly; tens or more mean a slow press or a slow reply stop. That audio
    is lost, and a lot of it is the case for a look-back buffer;
  - the button was pressed again before the tap reached the last release: by
    design that hold begins with the buffer after the release;
  - on the Mac, the hold began muted and the mute was lifted later.
  `holdDelayMs` plus `lateMs` is the touch to the hold's first kept frame. The
  audio it covers may have been silence anyway, if Adam hadn't started
  talking. No line for a hold means the gate let nothing of it through: a hold
  released before the tap reached it, or muted throughout on the Mac. (On iOS
  the AirPods mute silences the input before the gate, so a muted hold still
  gets a line.)
- `first result`, when the hold has one, gives `wordStartMs`, where the first
  word kept starts on the analyzer's timeline. Compare it with `hold audio
  started`'s `audioMs`: a first word that starts well after the hold's audio
  began, when Adam spoke at once, suggests the start of what he said wasn't
  recognized; it is a hint, not proof, since the loop also drops words timed
  in audio it has consumed. `wordStartMs` is left out when the result has no
  word timings. A hold pressed again before the last one was sent carries on
  its transcript, so it has no `first result` of its own. `voice started` is a
  loudness reading per buffer; it says when the microphone got loud, not what
  the recognizer did with it.
