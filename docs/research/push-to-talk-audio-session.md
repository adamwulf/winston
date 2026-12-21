# Push-to-talk: always-on output, microphone only while held

Status: design and implementation, 2026-12-20. **Nothing here has run on an
iPhone.** The agent sandbox can't load audio components or reach a device, and
Apple's pages couldn't be opened (search summaries only). The package tests
cover the logic with offline engines and a stand-in for the audio session;
what iOS itself does is listed under "To check on a device".

How sure each claim is: **[Code]** read from Winston's source. **[Doc]**
Apple's documentation as quoted in search results. **[Known]** long-standing
API behavior, not re-checked. **[Report]** a developer's forum or GitHub
report. **[Test]** unknown until tried on a device.

## What Adam asked for

Push-to-talk only; hands-free voice mode is not to change.

- Output is on for as long as the sheet is open, so replies and cues are
  instant.
- The microphone is on only while the button is held. Between holds Siri and
  other apps have it. (In the first push-to-talk, whose recording engine ran
  the whole time behind a gate, "Hey Siri" didn't work between holds.)
- Replies keep being spoken in the background and on the lock screen.
- Other apps' audio carries on, except while Winston speaks or the button is
  held.
- On a press the rising taps play first and recording starts after them; on a
  release the recording closes first and the falling taps play after it. No
  haptic. The cues are never played while the microphone is open.
- On AirPods a hold records from the iPhone's microphone.
- No CallKit.

## What it replaced

Every press built a recording session from nothing (`.playAndRecord`,
`.voiceChat`, a new engine with voice processing, a new recognizer), and every
reply built a playback session and an engine from nothing. Between them no
session was active, so nothing could sound, and iOS could suspend the app in
the background. [Code, before this change]

## What iOS permits

- **Ducking begins when a session activates and ends when it deactivates.** A
  session that never deactivates leaves other apps ducked. [Doc] [Report]
- **Other apps resume only on a deactivation that notifies them.** [Known]
- **Deactivating with running audio fails** (`isBusy`) and stops the engine.
  [Doc] So the engine is paused first.
- **From the background an app can only activate a mixable session.** A
  non-mixable one fails with `cannotInterruptOthers`. [Doc] [Report] So from
  the lock screen Winston can turn music down and pause spoken audio, but not
  pause music outright.
- **An app can't start recording from the background.** A press is always a
  foreground touch. [Report]
- **The microphone indicator follows input I/O, not the category.** [Report]
- **An engine's input can't be given back once used.** The reported fix is two
  engines, one to record and one to play. [Report]
- **Bluetooth.** `.playAndRecord` with `.allowBluetoothHFP` moves AirPods to
  the hands-free profile, for every app, and the switch from A2DP takes about
  two seconds (one report: 20 to 36 s on iOS 27 with Spatial Audio while
  another unit renders). `.allowBluetoothA2DP` without HFP keeps the output on
  A2DP and records from the iPhone's microphone. [Doc] [Report]
- **Siri** interrupts the session and reports the end, sometimes late.
  Activating while she records fails with `siriIsRecording`. [Report] [Code]
- **Voice processing** needs input and output on one engine and is slow to
  start. A hold doesn't need it: nothing plays while it records.

## The design as built

Two engines and one session state machine, all push-to-talk only.

- `PushToTalkAudio`: one engine that only plays (speech player, pitch shift,
  cue player), running from when the sheet opens until it closes, and the
  session behind it.
- `HoldCapture`: an engine per hold with only the microphone tap, no voice
  processing, feeding the recognizer through the existing `MicrophoneGate`.
- `PushToTalkSession`: the seam to `AVAudioSession`, in `VoiceEnvironment`.
  Tests record every call it gets. On the Mac it does nothing.

| State | Category, mode, options | Other apps | Microphone |
|---|---|---|---|
| Idle | `.playback`, `.spokenAudio`, `[.mixWithOthers]` | Playing | Off |
| Speaking | `.playback`, `.spokenAudio`, `[.duckOthers, .interruptSpokenAudioAndMixWithOthers]` | Music down, spoken audio paused | Off |
| Holding | `.playAndRecord`, `.default`, `[.defaultToSpeaker, .allowBluetoothA2DP]` | Paused | On |

With Pause Other Audio off, speaking is the idle session (no call at all) and
a hold adds `.mixWithOthers`. A hold being recorded and a reply being said
keep the setting they began with: a cue, the end of an interruption or the app
coming to the foreground makes the output ready again without changing what
the session is set up for. A change to the setting applies from the next reply
or press. A press right after a hold begun under the other setting finds the
session still set up for that hold, during its last audio or its falling taps,
and changes it in place; other audio the earlier hold paused then comes back
when the new one has ended.

Once the session has paused or turned down other apps' audio, it owes them a
deactivation, however it is changed in place afterwards: the next idle pays
it. So does an idle that follows a change iOS refused, since what the session
is set up for isn't known then.

| Change | Session calls | Engine |
|---|---|---|
| Sheet opens | Activate idle (after ending a hands-free stop cue still playing, and deactivating its session) | Output starts; a recognizer is made ahead |
| Idle to speaking | Activate speaking, in place, before the reply is rendered | None expected [Test] |
| Speaking to idle, 500 ms after the last reply | Deactivate, activate idle | Output paused, then started |
| To holding, at a press | Activate holding, in place | Microphone engine starts; output restarted if the change stopped it |
| Holding to idle, after the stop cue, when no other cue remains and no reply is ready to start | Deactivate, activate idle, if the session has taken other apps' audio since it was last deactivated; otherwise activate idle, in place | Microphone already stopped; output paused, then started, around a deactivation, and otherwise left running |
| Holding to speaking, after the stop cue, for a reply ready to start, with Pause Other Audio on | Activate speaking, in place | None expected [Test] |
| Holding to holding, at a press right after a hold, with Pause Other Audio changed | Activate holding with the new setting, in place | As for any press |
| Sheet closes | Deactivate | Both stopped |

**A press.** The session changes to holding, and the rising taps are
scheduled on the output engine at once, to sound 300 ms after the touch
(`VoiceLoop.pressCueDelay`, Adam's choice on 2026-12-21). Then the recognizer
made ahead is taken (if it isn't ready yet, as while the speech model
installs, the press waits for it here, but the taps don't) and the microphone
engine starts, behind the closed gate, while the taps are on their way and
while they play. The recognizer starts after it and reads what the microphone
has queued for it. When the taps' completion comes back, the gate opens 60 ms
later, and the recording begins then or once the microphone runs, whichever is
later. With sound cues off the gate opens at the touch. The taps wait for the
session change alone: it can stop the output engine, and a sound playing then
would be cut off. If it stopped the engine, the engine is restarted and the
taps wait 330 ms for its output, as the hands-free start cue does on a new
engine. If the output engine stops later, while the taps wait or play, they
play again in full once it has restarted, after the same 330 ms.

Before 2026-12-21 the taps waited for the microphone, so its start time was
part of the wait from touch to taps. Now the microphone has 300 ms plus the
taps' 170 ms and their 60 ms tail to be running before the recording is due
to begin. If it takes longer, the taps end before it runs, and what is said
until then is lost: `microphoneLateMs` below says by how much.

**A release.** The gate closes at the release time. The microphone runs on
until its tap has handed the analyzer the buffer that moment fell in (polled
every 5 ms, 300 ms at most), then stops; 250 ms of silence go to the
recognizer, and the falling taps play. Words count only if they start before
the release: the rest of that buffer is muted and left out, like the silence.
Where the release fell is known only as the recording closes, so results that
come between the release and that moment wait for it, and are applied once the
transcript is closed there. A hold released while its recognizer is still
starting keeps its audio, and the recognizer finishes with it once it has
started.

A reply that arrived during the hold waits for two things: the falling taps to
have played, and the message to be sent. The session goes back to idle when
nothing is held, said or played, so when no other cue remains: working taps
queued behind the falling taps keep the hold's session until they have played
too. What the reply starts from depends on which comes first:

- The reply can start before the session has gone idle: the message was sent
  before the falling taps ended, or before a cue after them did. It starts at
  once on the hold's session. With Pause Other Audio on, that session is
  changed in place to speaking. There is no idle between the two, and other
  audio the hold paused comes back with the idle after the reply. With the
  setting off, a reply plays on the idle session, so the hold's session is
  changed to idle and the reply plays on that.
- The cues end first, while the recognizer still works on its last result.
  The session goes back to idle then, which gives the microphone back, and
  the reply starts from idle once the message is sent.

Which of the two is the common one on an iPhone isn't known yet.

With no reply waiting, the session goes back to idle when the falling taps
have played and no other cue remains.

**Failures.**

- The session refused as the sheet opens (a call): the sheet stays, and the
  next reply, cue or press, an interruption ending, or the app coming to the
  foreground tries again.
- A press that can't start (session, microphone or recognizer): push-to-talk
  ends and the app says why, as when hands-free can't start. The same when the
  recognizer fails to start for a hold already released, whether its recording
  has closed or not: what was said is lost, so it isn't dropped in silence.
- The output engine stops itself: restarted in place, up to 8 times in 10 s; a
  reply cut off starts over and unfinished cues play again. If it won't start
  again, the session still goes back to idle once nothing is held, so other
  apps' audio comes back; the reply stays queued for the next attempt.
- A reply the session refuses: retried three times if Siri has the audio.
  Otherwise, and after the retries, the session goes back to idle (deactivated
  first if it held other apps' audio). The reply stays queued until the next
  reply, a cue that has played, or the app coming to the foreground tries
  again. A press drops it, as it drops every queued reply. A cue still playing
  at the refusal keeps the session until it has played. If the output engine
  stops itself under that cue, before the refusal or after it, nothing starts
  the engine again on a session iOS refused, so the cue would never finish: it
  is forgotten and doesn't keep the session from idle, and working taps among
  them play again later.
- Going back to idle refused: a session that had taken other apps' audio was
  deactivated first. One changed in place, after a hold with Pause Other
  Audio off, would still be active and perhaps still set up for the hold,
  which can record, so it is given up: the output engine is paused and the
  session deactivated. That happens only once nothing is held, said or
  played, so no cue is paused under it. Either way the session stays inactive
  until the next reply, cue or press, or the app coming to the foreground,
  sets it up again, and the output engine starts again with it.
- A reply waiting to try again (Siri had the audio) that is dropped, by
  stopping speech or by a preview with nothing to say: its next try would
  have set the session up or sent it back to idle, so dropping it sends the
  session back to idle then, unless a cue still plays, whose end does.
- The microphone engine stops itself during a hold: restarted up to 3 times
  with the same recognizer, then the hold is cancelled.
- A device change during a hold cancels it with the stop cue; between holds it
  does nothing. On the Mac the devices a hold records through are read as its
  microphone starts, after any wait for the recognizer, and checked every
  100 ms from then on, whether or not the recognizer has started.
- An interruption cancels a hold and requeues the reply it cut off. The output
  comes back when it ends, or at the next foreground. If iOS says not to
  resume, queued replies are dropped.
- The system's audio services restarting: the output is built again.

## Where it differs from the plan

- **No phase-zero device spike.** Adam was away from his Mac, so the whole
  design was built on the recommended defaults, to be tried in a TestFlight
  build.
- **Start signal.** The plan had a haptic at the touch. Adam chose the taps
  first, then recording.
- **A reply's session change comes before its audio**, not after it is
  scheduled, so a reply never starts on a session that then refuses it.
- **The session is changed on the main actor**, in a task after the press, so
  the button shows the press first. The plan had it off the main thread. If a
  change proves slow on the iPhone, this is the first thing to revisit.
- **The release wait is capped at 300 ms**, not 150.

## To check on a device

None of these can be learned from the tests.

| # | Do | Expect |
|---|---|---|
| 1 | Press and talk, on the speaker | Taps 300 ms after the touch, then recording; whether the microphone was ready by the end of the taps (`microphoneLateMs` 0), and how long the session change took (`sessionMs`, under 300 ms for the taps to keep their time) |
| 2 | Sheet open, not holding: "Hey Siri" and the side button | Siri answers; Winston's replies work again after her |
| 3 | Sheet open, not holding, Music playing | Music at full volume and quality; no microphone indicator |
| 4 | A reply arrives with Music, then with a podcast | Music turns down, the podcast pauses; both come back half a second after the reply |
| 5 | Hold with Music playing | Music pauses; it comes back after the falling taps |
| 6 | AirPods: hold and talk | Taps and replies in the AirPods at full quality; no two-second switch; the iPhone's microphone records |
| 7 | Lock the iPhone with the sheet open, wait 15 minutes, have a bot reply | The reply is spoken |
| 8 | Lock screen, Music playing, a reply arrives | Music turns down and comes back; no error in the log |
| 9 | A phone call, and an alarm, with the sheet open | Replies work again afterwards |
| 10 | Connect and remove AirPods between holds | The next reply plays on the new output |
| 11 | Release right at the last word | The last word is in the message |
| 12 | Talk in a noisy place | Recognition is no worse than before (holds no longer have noise suppression) |

## Risks

1. **Press latency.** The category change at each press is the price of
   leaving the microphone free, and it is unmeasured.
2. **A category change may stop the output engine.** It is restarted, but the
   taps then wait 330 ms.
3. **The moment after each reply and hold when the engine is paused** to give
   other apps their audio back. A cue arriving then waits for it.
4. **Activating from the background can fail** even for a mixable session (one
   report, under CarPlay). The retries and the next foreground are the
   fallback.
5. **Battery.** Audio I/O runs for as long as the sheet is open.
6. **No echo cancellation or noise suppression in a hold.** On the Mac other
   apps' audio is no longer turned down during a hold, so music from its
   speakers can reach the microphone.
7. **App Store.** A silent engine that keeps an app alive can be rejected in
   review. Only matters if Winston is ever distributed that way.

## Known issue, older than this change

Coming back to the foreground during an interruption clears push-to-talk's
"replies interrupted" mark before the output is known to be back. If that
attempt fails and iOS then ends the interruption saying not to resume, the
queued replies aren't dropped, and a later reply can be followed by stale
ones. Both reviewers of this change found it; it is in `main` as well and was
left alone here.

## Reading a device log

`grep label=voice.loop`:

- `push-to-talk session changed`: `from`, `to` and `ms`, how long the session
  call and any engine restart took, with the session's category and route.
  `from` and `to` both `holding` is a press right after a hold with Pause
  Other Audio changed in between; `pausesOtherAudio` has the new setting.
- `push-to-talk session change failed`: the same, with the error. `to` is
  `restored` when the output was only being made ready again, for a cue, the
  end of an interruption or the foreground.
- `push-to-talk session deactivation failed`: iOS reported the deactivation
  as failed. If other apps' audio didn't come back after a reply or a hold,
  look for this line first.
- `push-to-talk session given up`: iOS refused to change the session back to
  idle in place, after a hold with Pause Other Audio off, so it was
  deactivated instead. It follows a `session change failed` line.
- `push-to-talk microphone started`: from the press reaching the loop,
  `sessionMs` to the session being ready, when the taps are scheduled,
  `startCueLeadInMs` the silence put ahead of them (what is left of 300 ms
  since the touch, or 330 ms on a restarted engine), `recognizerMs` to the
  recognizer being in hand (the same as `sessionMs`, unless the press waited
  for it), and `microphoneMs` to the microphone engine running.
- `push-to-talk recording began`: `sincePressMs` from the touch to the
  recording beginning: the gate opening or the microphone running, whichever
  was later. With sound cues on this includes the 300 ms before the taps, the
  taps (170 ms) and their 60 ms tail. `microphoneLateMs` is how long after the
  gate opened the microphone started running: above 0, what was said in that
  time was lost.
- `push-to-talk reply started`: `sessionMs` for the change to speaking.
  `push-to-talk reply played`: `firstAudioMs` from the reply starting to its
  first audio reaching the player.
- `push-to-talk output stopped` and `restarted`: the output engine stopped
  itself; `source` says whether a session change or the hardware did it. With
  `refusedSession` it stopped on a session iOS had refused to change, and is
  left stopped until the session is set up again.
- `push-to-talk hold cancelled`: `reason`.

Each hold also writes a `voice.timeline` session of its own, as before.

## Sources

- [Configuring AVAudioSession to allow "Hey Siri" (Apple forums 724449)](https://developer.apple.com/forums/thread/724449)
- [Disable Input Node for AVAudioEngine (Apple forums 682827)](https://developer.apple.com/forums/thread/682827)
- [AVAudioSession blocks 20–36s on A2DP→HFP switch (Apple forums 853278)](https://developer.apple.com/forums/thread/853278)
- [allowBluetoothA2DP (Apple docs)](https://developer.apple.com/documentation/avfaudio/avaudiosession/categoryoptions/1771735-allowbluetootha2dp)
- [allowBluetoothHFP (Apple docs)](https://developer.apple.com/documentation/avfaudio/avaudiosession/categoryoptions-swift.struct/allowbluetoothhfp)
- [setActive(_:error:) (Apple docs, isBusy on deactivation)](https://developer.apple.com/documentation/avfaudio/avaudiosession/setactive:error:)
- [QA1631: Requesting Audio Session Preferences (ducking ends on deactivation)](https://developer.apple.com/library/archive/qa/qa1631/_index.html)
- [cannotInterruptOthers reports (Apple forums 748239)](https://developer.apple.com/forums/thread/748239)
- [Background-triggered audio: non-mixing activation and CarPlay (Apple forums 850170)](https://developer.apple.com/forums/thread/850170)
- [setActive(true) fails after a phone call in the background (Apple forums 813278)](https://developer.apple.com/forums/thread/813278)
- [CannotStartRecording when recording in the background (Apple forums 120038)](https://developer.apple.com/forums/thread/120038)
- [Interruption-ended arrives only when Siri's answer card is dismissed (Apple forums 849429)](https://developer.apple.com/forums/thread/849429)
- [Spoken audio ducked rather than paused (Apple forums 670691)](https://developer.apple.com/forums/thread/670691)
- [Warm keyboard dictation without an idle microphone indicator (dictus-ios issue 430)](https://github.com/getdictus/dictus-ios/issues/430)
- [iOS recording indicator (Vivox docs)](https://docs.unity.com/en-us/vivox-unity/developer-guide/ios/ios-recording-indicator)
