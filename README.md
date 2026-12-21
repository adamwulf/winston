# Winston

A personal iOS and Mac app for talking to Claude bots over Telegram, with a text
mode, a hands-free voice mode, and [push-to-talk](#push-to-talk). See
[PLAN.md](PLAN.md) for the design.

On iPhone and iPad, say “Siri, open Winston in voice mode” to start hands-free
listening in the selected bot chat. Sign in to Telegram and open a bot chat first.

## Layout

- `Package.swift`: library targets `TelegramLink` (TDLibKit wrapper),
  `VoiceLoop` (listening, pause detection, speech, barge-in) and `WinstonCore`
  (the app's state and logic: `AppModel`, `AppSecrets`, `PhotoFiles`,
  `DocumentFiles`, `OpenedFile`), plus
  their tests. `LogSupport` and `WinstonLogging` hold the logging (see
  [Logging](#logging)). `ShareOutbox` is the hand-off to the iOS share
  extension (see [Share extension](#share-extension-ios)).
- `App/Winston.xcodeproj`: the multiplatform SwiftUI app (iOS 26+, macOS 26+).
  `App/Winston/` is a folder-synced group, so new files there join the target
  without project file edits. It holds only SwiftUI views and AppKit/UIKit
  glue, and has no tests. Anything with logic worth testing goes in a package
  target. `App/WinstonShare/` is the same for the iOS share extension target.
- `App/Winston.xcworkspace`: the app project plus the package, so the
  `Winston` scheme can run the package's tests. Open this one to test in
  Xcode. Opened alone, the project sees the package's libraries but not its
  tests. See [Xcode Cloud](#xcode-cloud).

## Setup

Copy `App/Config/Secrets.example.xcconfig` to `App/Config/Secrets.xcconfig`
(gitignored) and fill in `TG_API_ID` / `TG_API_HASH` from
<https://my.telegram.org> → API development tools.

## Chats

The picker at the top lists Adam's private chats with bots (not @BotFather).
A chat stays once shown, across launches, even after every message in it is
deleted, as auto-delete does: TDLib then leaves it out of the main chat list,
so Winston saves the IDs of the chats it shows and looks those up by ID. An
empty chat says No Messages. A message leaves the chat when TDLib reports it
deleted. TDLib doesn't report every auto-deletion: once it has unloaded an
older message from memory, that message can stay on screen until the next
launch.

Only Adam closes a chat: a long press on the picker (a right-click on the Mac)
lists Close for each chat, then asks to confirm. Telegram's chat is left as it
is. A closed chat comes back when Winston sees a new message from its bot
(not one that expired before Winston ran again), or when its alert is tapped.
Logging out forgets which chats were kept and closed.

## iOS push notifications

Settings → Notifications → Enable Notifications asks for permission. Winston requests
the current APNs token at launch and on activation, then registers it with Telegram once
logged in. Each launch, token or environment change, and new login registers again;
an unchanged token already registered or being registered is left alone. A failure offers Retry.
No Winston server is needed: Telegram sends ordinary APNs alerts directly to Apple.[^1]

Alerts follow the account's Telegram notification settings, including non-bot chats.
Winston does not change those cloud settings. Tapping a private bot alert selects its
chat after login and chat loading, opening it again if it was [closed](#chats); other alerts open the app without navigating to a
group or secret chat. If Telegram includes the receiving account ID, Winston checks it
before opening the chat. Single-account payloads can omit that ID.[^2]
The current chat does not show a duplicate foreground banner. Push does not start
voice mode; background speech still requires an already active voice session.

### Provider and signing setup

1. Before signing a device build, open Certificates, Identifiers & Profiles in the Apple
   Developer account. Under Identifiers, select `com.milestonemade.winston`, enable **Push
   Notifications**, and save. Refresh its development and distribution profiles, or let
   automatic signing refresh them. App Store Connect requires no change. Verify that the
   App Store export succeeds with the refreshed distribution profile. [Archive and export
   commands](plans/enable-push.md)
2. Create an **Apple Push Notification service SSL (Sandbox & Production)** certificate
   for that App ID using a certificate signing request from your Mac. Install it in
   Keychain Access, export the certificate with its private key as a `.p12`, then convert
   that identity to PEM with the certificate and unencrypted private key. For example, in
   a private directory outside the repository, run
   `openssl pkcs12 -in Winston-APNs.p12 -nodes -out Winston-APNs.pem`.
   If OpenSSL 3 reports `unsupported` for `RC2-40-CBC`, retry with
   `openssl pkcs12 -legacy -in Winston-APNs.p12 -noenc -out Winston-APNs.pem`
   and enter the same export password. Use the PEM after the command succeeds.
   In the iOS Telegram application that owns `TG_API_ID`, upload the dual-environment PEM
   in both the Development and Production certificate fields. Save and check that both
   uploads were accepted.[^1][^3]
   [Apple certificate instructions](https://developer.apple.com/help/account/capabilities/communicate-with-apns-using-a-tls-certificate/) · [Telegram APNs certificate form](https://my.telegram.org/apps/apns_cert)
3. The iOS app uses `PUSH_ENVIRONMENT` for both `aps-environment` and the environment it
   registers with Telegram. Debug defaults to `development` and Release to `production`.
   Override with `PUSH_ENVIRONMENT=development` for a development-signed Release install
   or `PUSH_ENVIRONMENT=production` for a distributed Debug build. After export, compare
   the signed entitlement with `TelegramPushEnvironment` in the app’s Info.plist. Both
   must be `production` for TestFlight.
4. On an iPhone, log in, choose Settings → Notifications → Enable Notifications, and allow
   alerts. Select a different chat, background Winston, and have an unmuted bot send a
   message. Verify that the alert arrives and tapping it opens the bot chat. Repeat with
   TestFlight to check production delivery.

### Verification

Package tests exercise the real TelegramLink and AppModel with fake TDLib requests:
token/login ordering, token changes during registration, retry, logout, cold-launch
navigation, account checks, and private/group payload parsing.

For a device check, test permission denial and later enabling it in iOS Settings;
tap alerts with Winston running and after termination; verify the current-chat banner
is suppressed in the foreground; and verify a locked-screen voice session separately.
With a photo/file picker or document preview open, tap another bot's alert: the
presentation should close, and a pending picker selection must not send to the new chat.
Repeat with a non-bot alert: its explanation should remain visible inline in the chat
screen after the picker or preview closes, with a working Dismiss button.
Regular APNs alerts are displayed by iOS. There is no notification service extension,
silent-push processing, or new background mode in this implementation.

### Catching up after the background

iOS suspends Winston soon after it leaves the foreground, unless a voice session keeps
it running, so a bot's message that comes while the phone is locked reaches Winston
only as an alert. The alert doesn't use the message up: Telegram keeps every update in
the account's update sequence, and TDLib fetches what it missed
(`updates.getDifference`) at startup, when the server reports a new session, and when
it sees a gap.[^4] What can hold it up is the connection, the likely cause of messages
missing after Adam opened Winston (the logs below are there to confirm it on a
device). Unless TDLib's `online` option is set, TDLib waits about 135 seconds without
hearing from the server before it gives up on a connection,[^5] and after a suspension
the connection is often dead. Winston never set it, so after Adam opened the app,
TDLib could sit on a dead connection for two minutes before catching up.

`AppModel` now sets `online` each time the app becomes active (and on login while
it is), and clears it when the app leaves the foreground: to the background on iOS,
to another app on macOS. Going online makes TDLib ping at once and give up on the
connection if no answer comes within a couple of seconds; it then reconnects and
fetches what it missed. Telegram shows Adam as online meanwhile, as its own apps do.
Each message TDLib catches up arrives as a new message, and `AppModel` shows a
message ID once however often it arrives.

To follow an alert's message through the logs (IDs and counts only), grep a log file
for `alert` (in Notification Center at activation, or the tapped one's response),
`opening notification`, `app became active`, `telegram online status set`,
`connection state changed` (`updating` is TDLib fetching what it missed),
`new message from TDLib`, `message delivered`, `message already shown`,
`message ignored`, and `chat history merged`. An alert's `messageID` is TDLib's ID for
the message, the same one the other lines show.

[^1]: [Telegram push setup](https://core.telegram.org/api/push-updates) and [TDLib device-token requirements](https://core.telegram.org/tdlib/docs/classtd_1_1td__api_1_1_device_token.html).
[^2]: [TDLib maintainer guidance and ordinary APNs payload examples](https://github.com/tdlib/td/issues/2613).
[^3]: [TDLib maintainer's APNs certificate format requirements](https://github.com/tdlib/td/issues/421).
[^4]: [Telegram's update handling](https://core.telegram.org/api/updates) lists when a client must fetch the difference. In TDLib 1.8.69, `Td::init` and `UpdatesManager::init_state` fetch it at startup, and `Session::on_new_session_created` feeds TDLib a fake `updatesTooLong` to fetch it after a new session.
[^5]: TDLib 1.8.69, `td/mtproto/SessionConnection.h`: `read_disconnect_delay()` and `ping_disconnect_delay()` are 135 seconds plus a random delay of up to 5 offline. `OptionManager::set_option` passes `online` to `StateManager::on_online`, and `SessionConnection::set_online` then pings at once and treats the connection as dead without an answer within `rtt()`: 1.5 times the measured round trip plus 1 second, at least 2 seconds.

## Build and test

Building needs Xcode 27 or later: the code uses the iOS 27 and macOS 27 SDKs
(Foundation Models' newer error types, behind availability checks), though it
runs on iOS 26 and macOS 26. The first package resolve downloads
TDLibFramework (about 375 MB).

```sh
swift test --build-path .build

xcodebuild -quiet -project App/Winston.xcodeproj -scheme Winston \
  -destination "generic/platform=iOS Simulator" -derivedDataPath DerivedData \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -quiet -project App/Winston.xcodeproj -scheme Winston \
  -destination "platform=macOS,arch=arm64" -derivedDataPath DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

## Testing

`swift test` needs no network, microphone, speaker or Telegram account.

### What the tests run

The tests run the real code. A test process can't have ten things, and each
is reached through one seam. The seams are `package` declarations, so the app
can't see them.

| A test can't have | Seam | Stand-in, under `Tests/` |
|---|---|---|
| TDLib and a Telegram account | `TDLibRequests` and `TDLibClientSource` in `TelegramLink` | `FakeTDLib`: keeps a pretend account, walks TDLib's login states, and sends updates as TDLib's JSON |
| Permission prompts and the speech model | `requestPermissions` and `makeRecognizer` in `VoiceEnvironment`, and the `Recognizer` it makes: `start(inputs:)`, `results`, `finish()` and `cancel()` | `VoiceTestBed` and `ScriptedRecognizer` let a test say what was heard. Asked to finish, the recognizer reads all input, reports its last volatile result again as final and ends the results stream. It notes where the audio it is fed was loud (`soundHeard`) |
| A microphone and a speaker | `makeEngine` and `enableVoiceProcessing` in `VoiceEnvironment` | `OfflineAudio`: real `AVAudioEngine`s in offline rendering mode, with a meter on what was played |
| The iOS audio session push-to-talk drives | `PushToTalkSession`, as `pushToTalkSession` in `VoiceEnvironment` | `VoiceTestBed`: keeps every call in order (`sessionCalls`), refuses to activate when a test says so, as iOS does during a call, and counts deactivations made while an engine runs, which iOS refuses |
| The Kokoro voices' 335 MB model | `KokoroEngine`, as `kokoro` in `VoiceEnvironment` | `FakeKokoro`: loads when the test says so, renders each sentence as a 0.2 s tone, keeps track of whether its model is stored, and has the dictionary words and phoneme symbols the test gives it |
| Apple's on-device language model | `PronunciationSuggester`, as `pronunciationSuggester` in `AppModel`'s package init | `FakePronunciationSuggester`: available unless the test gives a reason it isn't, answers each request with the next answer the test gave it, can hold each answer back until the test lets it go, and notes which requests were cancelled |
| A system language and installed voices it can change | `languageCode` and `systemVoices` in `VoiceEnvironment` | `VoiceTestBed`: American English and the Mac's own voices unless a test sets others, and a record of each time the loop lists the voices |
| A day going by | `now` in `VoiceEnvironment`, and `now` in `AppModel`'s package init, the time a chat is closed at | `VoiceTestBed.now`: stands still until a test moves it. For `AppModel`, a fixed time a test passes to `Harness` |
| The app's standard user defaults | `kokoroUnchosenSince` and `setKokoroUnchosenSince` in `VoiceEnvironment` | `VoiceTestBed.kokoroUnchosenSince`: kept in memory; a loop made later on the same bed sees it, as after a relaunch |
| iCloud's key-value store | `PronunciationSyncStore`, as `pronunciationSyncStore` in `AppModel`'s package init (nil, no sync, unless a test passes one) | `FakePronunciationSyncStore`: one device's copy of the store, in memory, with every save it made; `receive(_:)` is another device's write arriving, and `arriveUnannounced(_:)` one that came while the app was away, which `refresh()` brings in |

Everything else is the production code: the `TelegramLink` actor with its
update decoding and mapping, the `VoiceLoop` with its pipeline, converter,
player and the real `AVSpeechSynthesizer`, and `AppModel` on top of both.
`TelegramLinkTestSupport` and `VoiceLoopTestSupport` hold the stand-ins, so
every test target shares them.

The push-to-talk suites (`PushToTalkTests`, `PushToTalkAudioTests`,
`PushToTalkModeTests`, `PushToTalkThumbsUpTests`) are skipped where a process can't build audio engines
at all, as in an agent's sandbox (`VoiceTestBed.canBuildAudioEngines`). Check
that a run didn't skip them before trusting it.

`KokoroRealModelTests` runs the real model through the real `VoiceLoop`, but
only once the model is in `.build/kokoro-model` (or `WINSTON_KOKORO_MODEL_DIR`);
otherwise it is skipped. Running `LiveKokoro(directory:)` on that folder once
downloads it.

`OnDevicePronunciationSuggesterRealModelTests` runs Apple's on-device model
and prints what it suggests for a few words, for a person to judge. It is off
by default: it spends about 25 s on the model beside suites that time things,
and its answers differ from run to run. Ask for it where the model is
available, with an environment variable:

```sh
WINSTON_SUGGESTER_REAL_MODEL=1 swift test --filter OnDevicePronunciationSuggesterRealModelTests
```

or, where setting one is awkward, with a file in the package's `.build` folder,
which git ignores; delete it to turn the check off again:

```sh
touch .build/suggester-real-model
swift test --filter OnDevicePronunciationSuggesterRealModelTests
rm .build/suggester-real-model
```

`VoiceLoop.playsSoundCues` is a `package` switch as well. The sound cues (taps
when listening starts and stops, a chime for any reaction from the bot or a 👍
from the push-to-talk sheet, and low taps when the bot starts typing) would add
to `playedFrames`, so
`VoiceTestBed.makeLoop()` and `Harness` leave them off, and the tests of the
cues pass `soundCues: true`. `VoiceLoop.hasPlayedWorkingCue` says whether the
typing taps have played since the bot started typing. With
`OfflineAudio.recordsOutput` on, `OfflineAudio.output` keeps every sample that
came out of the speaker, so a test can tell which sounds played together: the
working cue tests check that the taps never sound with a reply. The offline
engine resamples its output, so they tell the quiet taps from the much louder
replies and cues by level rather than sample for sample.

Rules for new tests:

- Drive the real type through its public API, and assert what it did: the
  requests TDLib received, the state it published, how much was spoken.
- Don't copy production logic into a test, and don't write a test only to run
  lines.
- New logic goes in a package target, not in `App/`.

### Coverage

```sh
Scripts/coverage.sh
```

runs the tests on macOS and prints line coverage for every file in `Sources/`.
[docs/coverage](docs/coverage/README.md) has the dated reports, how to make
one, and the goals for coverage and tests.

Six places stay uncovered on purpose, because they only call into the
system:

- `LiveVoiceEnvironment.swift`: the permission prompts, the speech model, the
  clock and the standard user defaults.
- `ICloudPronunciationStore.swift`: iCloud's key-value store, which the tests
  never touch (see [Pronunciation sync](#pronunciation-sync)).
- `LiveKokoro.swift`: KokoroTTS, which downloads its model. Covered only when
  `KokoroRealModelTests` runs.
- `OnDevicePronunciationSuggester.generatedPronunciations(for:request:started:)`: Apple's
  on-device model. Covered only when
  `OnDevicePronunciationSuggesterRealModelTests` runs.
- `TDLibClientManager.makeClient` and the `TDLibClientManager()` default in
  `TelegramLink.init(config:)`: the real TDLib, which would use the network.
- A few defensive `throw`s that the system never triggers, such as
  `AudioFormatError`.

Keep new code out of `LiveVoiceEnvironment.swift` unless it is a call into
the system.

### iOS

Code inside `#if os(iOS)` isn't compiled by `swift test`: the audio session,
and what the voice loop does when a call or another app interrupts it. Run the
package tests on a simulator to cover it:

```sh
xcodebuild test -scheme Winston-Package \
  -destination "platform=iOS Simulator,name=iPhone 17" \
  -derivedDataPath DerivedData -enableCodeCoverage YES \
  -resultBundlePath DerivedData/ios-tests.xcresult

xcrun xccov view --report --files-for-target VoiceLoop DerivedData/ios-tests.xcresult
```

`Tests/VoiceLoopInterruptionTests` only has tests on iOS. The tests that need a
child process (logging bootstrap, the real `Library` folder) only run on macOS.

### Xcode Cloud

The `Winston` scheme tests with `App/Winston.xctestplan`: every test target,
with code coverage on. Xcode Cloud reaches it through the workspace, so the
workflow uses `App/Winston.xcworkspace`, with a Test action for an iOS
simulator and one for macOS, since some tests only run on one of them. Its
environment needs `TG_API_ID` and `TG_API_HASH` (mark the hash Secret), as
every workflow does: `ci_post_clone.sh` fails without them. The same run,
locally:

```sh
xcodebuild test -workspace App/Winston.xcworkspace -scheme Winston \
  -destination "platform=macOS,arch=arm64" -derivedDataPath DerivedData \
  -resultBundlePath DerivedData/macos-tests.xcresult
```

A test action runs `build-for-testing`, then `test-without-building` in a fresh
environment that has `App/ci_scripts` but not the source code. In that second
phase `ci_post_xcodebuild.sh` prints line coverage by target and file to the
build log. Each test bundle links the package code it tests, so a library's
files are listed under the bundles that test it (`Sources/VoiceLoop/` under
`VoiceLoopTests`), and a bundle's total counts its test files too. The test
action's result bundle, in the build's artifacts, opens in Xcode with the full
report.

## Opening files in Winston

Winston declares document types (`CFBundleDocumentTypes` in
`App/Config/Info.plist`: zip, PDF, images, plain text, and `public.data` for
any other file) at `LSHandlerRank` Alternate, a secondary handler. Launch
Services prefers an app that owns a type or ranks it Default, so Winston
becomes a type's default only if no such app is installed or Adam picks it.
Open in needs nothing set up in the developer portal; the iOS share extension
does (see [Share extension](#share-extension-ios)).

- iOS: Winston shows in the share sheet for a file (Files, Mail and Messages
  attachments), in the app row or under More. iOS hands over a copy
  (`LSSupportsOpeningDocumentsInPlace` is NO on iOS) in `Documents/Inbox`, or
  `tmp/<bundle ID>-Inbox` for some imports from Files. Winston removes that
  file, and only that one, once it is sent or cancelled. The Photos app's
  share sheet lists only share extensions, so photos and screenshots reach
  Winston through its share extension instead.
- Mac: Open With in Finder, or a file dropped on the Dock icon, which brings
  the chat window forward, even from behind Settings. Files dropped on the
  window still go straight to the chat shown, as before.

`AppModel.openFile(at:)` gives the file its place in the sheet at once, so
files go in the order they were opened, and copies it off the main actor into
`tmp/OpenedFiles` as the + button's Files does (security-scoped, coordinated,
so an iCloud Drive file downloads first; a folder is turned down). A file that
can't be copied keeps its place with the error and Try Again, without holding
up the others. Once Winston is logged in with its bot chats a sheet lists the
agents and Cancel, and asks even with one agent. A file opened before then
waits. Picking an agent sends the file there, without changing the chat
shown: a still image as a photo (a JPEG of at most 2560 px), anything else, an
animated GIF included, as a document under its own name, from a copy of
TDLib's own. Files opened together go to the same agent, in order.

A file Adam opens closes Settings and the pickers, as a notification tap does,
but never push-to-talk, which could be in a hold: the sheet waits until
push-to-talk, or an alert, closes.

Winston follows each upload until TDLib says it was sent or failed, even when
TDLib says so before its answer to the send arrives. A failure, whether TDLib
turns the file down at once or its upload fails later, brings the sheet back
with "Couldn't send *name* to *agent*" and the file kept, in its place, for
another pick. A failure in the background closes nothing: the sheet waits for
whatever is showing. Once a file is sent, or cancelled, Winston's copy and the
file iOS handed over go. Uploads aren't followed across launches: a failure
after a relaunch shows only in the chat. Logging out removes the files of
uploads under way; quitting keeps them, for TDLib to send on the next launch.
Each launch removes what opened files left at least a day ago.

The logs (`label=app.model`) say `file opened` with its type, `opened file
copied` with whether it goes as a photo or a document, `opened file handed to
telegram` with the chat, then `opened file sent`, or `opened files cancelled`.
Failures are `copying opened file failed` (then `retrying opened file copy` on
Try Again), `sending opened file failed` (turned down at once) and `opened
file upload failed` (later). At launch, `opened file leftovers removed` gives a
count, and a logout during uploads logs `opened file uploads discarded`. No
file name is logged.

## Share extension (iOS)

Winston shows in the share sheet's app row for photos and screenshots (Photos,
the screenshot editor), whose share sheets list only share extensions, and for
files (Files, Mail): up to 10 images and 10 files at once. The extension
(`App/WinstonShare/`, bundle ID `com.milestonemade.winston.share`) can't run
TDLib, so it only saves them for Winston and opens it, and their agent is
picked in Winston's [Send to Agent sheet](#opening-files-in-winston), as for a
file from Open in:

1. The extension's sheet copies what can be sent at once ("Preparing…"). As
   soon as the copy is done and the sheet is up, it hands the files to Winston,
   opens it with `com.milestonemade.winston://share` (the URL scheme
   `App/Config/Info.plist` registers), and closes, with nothing to tap; Cancel,
   while it copies, removes them, and Winston never sees them. The sheet can't
   be swiped away, so a copy isn't left to be handed over anyway. A folder,
   nothing sendable (a web link alone) or a file it couldn't read says so, with
   Cancel. VoiceOver reads each of those. A share extension can't open its app
   through `NSExtensionContext` (only Today and iMessage extensions can), so the
   extension calls `open(_:options:completionHandler:)` on the `UIApplication`
   it finds up its responder chain. That chain reaches the application only
   from a view in its window, so a file copied before the sheet has appeared
   waits for `viewDidAppear`; and it's walked before the request completes,
   while the view is still there.
2. It goes through the App Group `group.com.milestonemade.winston`, with
   `ShareOutbox`: each file is copied, alone in a folder of its own, into a
   batch folder in `Share/Staging` (a file by its URL, security scoped and
   coordinated, so an iCloud Drive file downloads first, or else its content).
   If one can't be copied, none is. Once all are, the batch moves into
   `Share/Outbox` in one rename, so Winston sees all of a share or none of it,
   never one half copied or cancelled.
3. Each time Winston becomes active, the launch included, and each time it's
   handed the extension's URL, `openSharedFiles()` reads the outbox off the
   main actor and opens each waiting file with
   `openFile`, the path a file from Open in takes: copied into
   `tmp/OpenedFiles`, shown in the Send to Agent sheet once logged in with the
   bot chats, sent to the agent picked (a still image as a photo, anything else,
   an animated GIF included, as a document), with its upload followed. Once
   Winston's copy is made, or on Cancel, the extension's goes, so nothing opens
   twice. A file whose copy fails stays for Try Again.
4. Each activation also removes what an interrupted or cancelled share left in
   `Share/Staging`, a day old or more, well past any copy still under way.

No agent is chosen at share time, so a file saved before a logout goes only to
an agent Adam picks after logging in. As with Open in, a file Winston has copied
but not sent is gone if Winston is ended before the pick.

The logs: the extension's sheet logs to the system log (subsystem
`com.milestonemade.winston.share`, in Console): what the share sheet handed
over, failures, `share handed over` and `share cancelled`, with counts only,
and `opening Winston`,
`opened` or `failed`. `ShareOutbox`'s own lines
(staged, published, a file URL it fell back from) go through swift-log, which
the extension doesn't set up, so they show only in Xcode's console while
debugging it. Winston's say `opened by the share extension` when handed its
URL, `shared files found` with a count, then `file
opened` with `shared=true` and the rest as for Open in, and `share staging
leftovers removed` with a count. No file name is logged.

The Mac app has no share extension: Open With, the Dock icon and drops on the
chat window cover it.

### Signing setup

Both iOS targets sign in the App Group, the app included
(`App/Config/iOS.entitlements`), so a signed iOS build needs two provisioning
profiles that grant it: the app's, for `com.milestonemade.winston`, and the
extension's, for `com.milestonemade.winston.share`. Like push, an entitlement a
profile doesn't grant fails signing and Xcode Cloud's App Store export, the
app's too, not only the extension's. The Mac build, a Simulator build and a
build without signing aren't affected.

Xcode's automatic signing can set this up itself on a Mac, signed in with an
account allowed to edit identifiers. Xcode Cloud didn't add Push to the App ID
by itself (see [Provider and signing setup](#provider-and-signing-setup)), so before an
Xcode Cloud build, set it up by hand:

1. In the Apple Developer account, go to Certificates, IDs & Profiles →
   Identifiers → App Groups, and register `group.com.milestonemade.winston`.
2. In Identifiers → App IDs, open `com.milestonemade.winston`, check App Groups,
   choose that group, and Save.
3. Register a new App ID (App IDs → App) with the explicit bundle ID
   `com.milestonemade.winston.share`. Check App Groups and choose the same group.
4. Xcode Cloud's automatic signing then makes both profiles, with the group, on
   its next build. On a Mac, build to an iPhone with automatic signing.

App Store Connect needs no change: the extension ships inside the app. Both
targets take their version from `App/Config/Shared.xcconfig`, so the build
number `ci_pre_xcodebuild.sh` stamps there reaches the extension too, and the
two always match, as App Store Connect requires.

## Push-to-talk

In text mode, a long press on the mic button (or its Push to Talk accessibility action) opens a sheet. Hold anywhere below the top strip to talk. Close or swipe down to return to text mode.

The 👍 button in the top strip, left of Close, toggles Adam's 👍 on the bot's latest message in the sheet's chat, as a double tap on that message does, without recording anything. Its thumb is an outline while that message has no 👍 from Adam and filled once it has one, so a new message from the bot shows an outline again. It is dimmed until the bot has written. Adding a 👍 plays just the first note of the bot's chime as soon as the button is tapped. Removing it plays that note and then one a fifth below, the bot's chime turned upside down, so the two are heard as a pair, as the rising and falling taps are. Telegram's confirmation is silent. A tap while the last one's change hasn't shown yet is ignored. A tap doesn't stop a reply, and works during a hold. Like the other reaction sounds, the chime plays between holds and with a reply, but not while the button is held.

While the sheet is open, an engine that only plays runs the whole time, so replies and sound cues start at once, also with the app in the background or the iPhone locked. The microphone is on only while the button is held. Between holds the audio session can't record: Siri and other apps have the microphone, no microphone indicator shows, and other apps' audio plays on untouched.

This design hasn't been tried on an iPhone yet. `docs/research/push-to-talk-audio-session.md` has the reasons for it and the list of what to check on a device.

A press stops any reply, changes the session to one that can record, and schedules the rising taps right away, to sound 300 ms after the touch (`VoiceLoop.pressCueDelay`). They wait for nothing else: the microphone starts behind a closed gate, and the recognizer is taken and started, while the taps are on their way and while they play. Only the session change comes first, since it can stop the output engine under a sound playing; when it does, the taps wait 330 ms for the restarted engine's output. Recording begins once the taps have played, 60 ms after their last sound, and the microphone runs, whichever is later, so wait for the taps before speaking. With sound cues off it begins at the touch, or once the microphone runs. Nothing of the taps is recorded. The recognizer reads what the microphone has queued for it, so a hold let go before the recognizer has started is still heard. The recognizer is made ahead of each press; if the first one isn't ready yet, as while the speech model installs, the taps still play, and the recording begins once its microphone runs. Each hold records on an engine of its own, without echo cancellation, since nothing plays while it records. With AirPods connected a hold still records from the iPhone's own microphone: switching the AirPods to theirs would take about two seconds on every press.

If Winston detects an audio device change while you’re holding the button, it cancels the hold without sending it and plays the stop cue. The sheet stays open, and a reply that arrived during the hold is still spoken. Press again to record on the new device. Between holds a device change needs nothing: nothing records, and the engine that plays follows the new output.

A release ends the recording at that moment. The microphone runs on for the instant its last audio takes to arrive, 300 ms at most, and then stops. Once it is off, the falling taps play, so the recording holds neither cue. A release before the rising taps have finished cuts them off and records nothing, and so does one before the microphone runs. Winston appends 250 ms of silence to the captured audio to help the recognizer finish the last word. Only words starting before the release count. Winston sends one 🎙️ message when the results end. If four seconds pass, the sheet closes, or another press starts sooner, Winston sends what it has so far. An empty hold sends nothing.

Replies wait until the message is sent and the falling taps have played. Reaction sounds play between holds and with a reply. The working taps play between holds and never with a reply: they wait while one is said, and one that starts cuts them off. Nothing sounds while the button is held.

With Pause Other Audio on, a reply turns other apps' music down and pauses their spoken audio, such as a podcast, and a hold pauses both. They come back as soon as a hold has ended, and half a second after the last reply, so replies that follow closely turn them down once. iOS brings other apps' audio back only when the session is deactivated, which it refuses while audio is running, so Winston pauses its engine for that moment and starts it again. With the setting off, replies and holds mix with other apps' audio. A change to the setting applies from the next reply or press: a reply being said and a hold being recorded keep the one they began with.

A call, Siri or an alarm that takes the audio cancels a hold, and a reply it cut off starts over when it ends. If a press can't start recording, as while a call has the microphone, push-to-talk ends and the app says why. The same happens if speech recognition fails to start for a hold already let go, since what was said is lost.

## Kokoro voices

All the Kokoro voices share one model, chosen in settings
(`KokoroModelVariant`):

| Model | Graph | Tokens per pass | First audio (Mac) | Marker |
|---|---|---|---|---|
| Soniqo 5 s (the default) | soniqo's `kokoro_5s`, as speech-swift ships it, `aufklarer/Kokoro-82M-CoreML` | about 56 | 0.4 s | `Kokoro-82M-CoreML.downloaded` |
| Masked 5 s | `kokoro_masked_5s_fp16`, `milestonemade/Kokoro-82M-CoreML-Masked` | about 56 | 0.2 s | `Kokoro-82M-Masked.kokoro_masked_5s_fp16.downloaded` |
| Masked 10 s | `kokoro_masked_10s_fp16` | about 125 | 0.4 s | `Kokoro-82M-Masked.kokoro_masked_10s_fp16.downloaded` |
| Masked 15 s | `kokoro_masked_15s_fp16` | about 194 | about 1 s | `Kokoro-82M-Masked.kokoro_masked_15s_fp16.downloaded` |
| FluidAudio 5 s | `kokoro_21_5s` (7.3 s), `FluidInference/kokoro-82m-coreml` | about 90 | 0.5 s | `Kokoro-82M-15s.kokoro_21_5s.downloaded` |
| FluidAudio 10 s | `kokoro_21_10s` | about 130 | 0.9 s | `Kokoro-82M-15s.kokoro_21_10s.downloaded` |
| FluidAudio 15 s | `kokoro_21_15s` | about 200 | 1.3 s | `Kokoro-82M-15s.downloaded` |

Each graph renders up to a fixed length of speech per pass, and a pass costs
the same however short the sentence (the first-audio times are for a short
sentence). A sentence longer than a pass is cut into pieces, and its tone of
voice resets at each cut. FluidAudio's graphs have no speed input, so every
speech rate speaks at speed 1 with them, and they use the voice matched to each
piece's length, where soniqo's uses an average of them.

Soniqo 5 s is the default. FluidAudio's graphs sound warbly: their exports run
every LSTM over the padding as well as the text (soniqo's runs them packed,
over the text only), so a short sentence, mostly padding, speaks about 1.5 times
too fast with an unsteady pitch. The masked models are our own exports, made
with elizaOS's exporter: masked LSTMs like soniqo's, fp16, and a speed input. In
blind tests they sound at least as good as soniqo's, and Masked 15 s speaks a
long sentence in one pass.

The masked models load with `.cpuOnly`: allowing the Neural Engine made their
first load compile for it for over an hour on a Mac, and passes then ran about 5
times slower. The others load with `.cpuAndNeuralEngine`, Core ML picks where
each operation runs, and `LiveKokoro` logs it (`kokoro model placement`):
soniqo's and FluidAudio's graphs run on the CPU anyway. Reading a model's compute
plan for that log is slow (two to four and a half minutes for the masked
graphs), and holds up other loads meanwhile, so it is skipped for CPU-only
models.

`KokoroLoadTimingTests` times loads and renders for the models named in
`WINSTON_KOKORO_TIMING` or in `timing-models.txt` in the real-model folder (for
example `masked5s,masked15s`). On a Mac, with Core ML's cache warm, each masked
model loads in under a second and renders a 14-word sentence in 0.4 to 0.7 s.

`LiveKokoro` downloads the chosen model into `<Application Support>/Kokoro/`
the first time a Kokoro voice uses it, then writes its marker there once the
download is complete. Soniqo 5 s is stored in the `Kokoro-82M-CoreML` folder,
about 335 MB, including all its small voice files. The masked models share the
`Kokoro-82M-Masked` folder with their stored voices and dictionaries: about
245 MB for the first with one voice, 235 MB for each model after. FluidAudio's
models share the `Kokoro-82M-15s` folder (named when it held only the 15 s model):
about 335 MB for the first with one voice, 325 MB for each model after.

Masked and FluidAudio models download and load only the chosen voice (about
2.7 MB, with a style for each sentence length). Choosing another voice reloads
the model with it, downloading that voice if needed. A stored model loads
offline only when `voices/<voice>.json` is stored too; the marker still means
only that the model downloaded. Soniqo loads all its voices, so changing voices
needs no reload. Choosing another model loads it in place of the first, which
stays stored. A load under way finishes before a newly chosen model or voice
loads; until the chosen voice is ready, the system voice speaks.

- iOS: the app container's `Library/Application Support/Kokoro/`.
- macOS: the app is sandboxed, so
  `~/Library/Containers/com.milestonemade.winston/Data/Library/Application Support/Kokoro/`.

Choosing a system voice frees the model's memory but keeps it stored. Once no
Kokoro voice has been chosen for a day, every model's folder and marker are
deleted, and choosing a Kokoro voice again downloads the chosen model again. `KokoroModel`
records when the last Kokoro voice was unchosen in the standard user defaults,
under `kokoroUnchosenSince`. `AppModel` checks it at launch and each time the
app comes back to the foreground. A model with no record (downloaded before the
record was kept) gets a day from the first check.

KokoroTTS can't read digits, and reads an acronym its pronunciation dictionary
doesn't have as if it were a word ("API" as "ay"), so the text Kokoro is given
has numbers written as words (`KokoroNumbers`) and those acronyms spelled out a
letter at a time (`KokoroAcronyms`). An acronym the dictionary has as a word
("NASA"), or a word in capitals for emphasis ("NOT"), stays as it is.
`LiveKokoro` reads the dictionary's words from the loaded model's folder:
`us_gold.json` and `us_silver.json`, the same files in both repositories.
System voices get the text as written, but for compound words and dashes,
which every voice has changed. Compound words are split into their words
(`CompoundWords`), so "CorpusGraph" is said as "Corpus Graph" and "URLSession"
as "URL Session". System voices split only words that start with a capital.
Kokoro also splits an unfamiliar lower camel case identifier such as
`testPencilMenu` into "test Pencil Menu". Hyphens, en dashes and em dashes are spaces
(`SpokenDashes`), so a voice pauses a moment at each: "well-known" is said as
"well known". A lone hyphen or en dash next to a number ("-5", "1-5", "-$20",
"$80k–$120k") stays, since it may be a minus sign, a range or a phone number,
which a system voice reads itself and `KokoroNumbers` reads for Kokoro; two
together ("a while--3 hours") stand for an em dash and are spaces. These
changes only affect speech, so the message as shown and sent keeps them.

Settings → Pronunciations lists words said differently. A pronunciation for
an entire capitalized compound takes priority. Other pronunciations match whole
words after splitting the remaining compounds, so a pronunciation for "Allume"
applies to "AllumeSyncIntegrationTests". Each replacement is final. Kokoro spells out
acronyms after applying pronunciations, so "JSON" said as "Jason" reads as a
name. Each word's Match Case toggle (`Pronunciation.matchesCase`) says whether it matches only with its
case, as every word did before the toggle and as a new one does, or whatever
its case. Where a word that doesn't match case starts with a capital, its Say
As text does too, so Kokoro still finds
the sentence it starts. Of two words that match the same text, the first in
the list counts. A word is either Say As, other text every
voice says in its place, or IPA, Kokoro phonemes in Kokoro's notation (IPA with
capitals for the diphthongs A, I, O, W and Y, as in `kˈOkəɹO` for "Kokoro";
KokoroTTS drops a symbol it doesn't have). IPA is for the Kokoro voices only:
KokoroTTS takes phonemes for single lowercase words and can't forget them, so an
IPA word becomes made-up placeholder words (`PhoneticPlaceholders`), one for
each word of its phonemes so KokoroTTS can cut a long sentence between them, and
each sentence goes to Kokoro with its placeholders' phonemes, which `LiveKokoro`
adds to the loaded model with `addPronunciations` before rendering it. The
system voices get the placeholders back as the word, as written in settings,
even where a word that doesn't match case matched in another. Where sentence
punctuation that ends the word ("Yahoo!") ends a sentence in the message, it
stays after the placeholders, so the sentence still ends there; elsewhere ("Mr.
Smith") the placeholders stand for all of the word. A space keeps placeholders
apart from any letter or digit beside them ("👏👏"). Placeholders are kept by
word and phonemes for the whole run, so a reply queued before its pronunciation
was changed or removed still says what it was queued with, as a Say As reply
does.
`AppModel` saves the pronunciations in the standard user defaults, under
`pronunciations`, and syncs them between devices (see
[Pronunciation sync](#pronunciation-sync)); one saved before IPA existed is
Say As, and one saved before Match Case existed matches case.

An IPA row has a Suggest button (sparkles). It lists a few ways to say the word,
each with its phonemes, a respelling and a note, a play button, and Use, which
fills the row's IPA; Regenerate asks again, even while a request is under way.
The list asks as it shows (`PronunciationSuggestions.start()`), once though its
content shows twice on the iPhone, where the popover becomes a sheet. Its
request stops when the list is closed, replaced by Regenerate, or given up on,
but not when its content disappears: on the iPhone the first content disappears
as the sheet shows, and stopping the request then left the list loading for
good. When the suggester can't run, the
button still shows, and the list says why and what would let it: Apple
Intelligence turned off, its model not ready, or a device without it. A request
that hasn't answered after a minute is cancelled, and the list says so.
The play buttons are on only while a Kokoro voice is ready
(`AppModel.suggestionPlayback`): any other voice would say the same written word
for every suggestion. Otherwise a note says what would turn them on: choosing a
Kokoro voice, choosing a voice model (with No Model), waiting while it loads, or
retrying it after it failed. The suggester is a
`PronunciationSuggester`, so another backend can be added without changing the
settings screen: each says where its suggestions come from (`attribution`), and
the list's footer shows it. The one there is, `OnDevicePronunciationSuggester`, asks
Apple's on-device model (`SystemLanguageModel.default`; no network, no key),
which isn't there without Apple Intelligence, while it is turned off, or while
its model downloads. The model knows standard IPA far better than Kokoro's
notation, so it is asked for IPA for American English, and
`MisakiPhonemes.fromIPA` converts each answer: diphthongs to capitals (the
vowel of "say" is eɪ or eː, and a bare e is the vowel of "bed", ɛ, as the
prompt asks), r to ɹ, g to ɡ, tʃ and dʒ to ʧ and ʤ, ɚ and ɝ to əɹ and ɜɹ, o to
ɔ before an r unless marked long, syllable dots, hyphens, length marks,
slashes, tie bars and other diacritics dropped (ç stays ç), a syllabic
consonant given ᵊ, and each stress mark moved from the start of its syllable to
right before its vowel. A word written without spaces gets one word of
phonemes: a space in its IPA only breaks syllables. An optional sound in
parentheses, such as the (h) of ˈsɪbə(h)n, gives a suggestion without it and
one with it, so both can be heard. Repeats are dropped, and every symbol is
checked against the symbols Kokoro can say now (`VoiceLoop.kokoroPhonemeSymbols`):
the loaded model's `vocab_index.json`, read once as it loads, next to its
dictionary words, or misaki's US symbols while no model is ready. The check is
made each time the list shows them, so it follows the model as it loads and is
freed. A suggestion with a symbol Kokoro doesn't have says so and can't be
used. The model's IPA isn't held to IPA's symbols with a pattern guide: on
macOS 27 the guides take no character classes or anchors, and an alternation of
the symbols made a request take 36 to 104 s rather than about 2.

Each step is logged at notice level, and a failure or a timeout at warning, with
counts, sizes, token counts and error codes, never the word or what the model
wrote. `grep suggestions` on a log file shows a request through. Requests are
numbered across lists (`request=`), in both labels, so a request replaced by
Regenerate, or one still winding down after its list closed, can be told from
the next.

`label=app.suggestions` is the list. `opened` (as Suggest is tapped) has neither
a number nor a time. `shown` comes as the list shows, with `asks`: on the
iPhone a second time, right after `requested`, with `asks=false`, the list's
`latestRequest` and its `ms`. `requested` has the request's number and the
model's availability, and starts its clock. Then one of `listed`, `failed`
(also at once, when the model can't run), `timed out` or `cancelled`, and
`answer dropped` for an answer that came after the list stopped waiting, each
with `request` and `ms`. Regenerate during a request logs no `cancelled`: the
next `requested` names the request it replaced (`replacedRequest`), and that
request's answer, if it comes, is `answer dropped`.

`label=voice.suggestions` is the model, every line with `request` and `ms`
since the request reached it: `model checked`, `session created` with the
prompt's sizes, `request started`, `answer started` and `answer progress` as
the answer streams in, and one of `generated` (then `IPA converted`), `failed`
or `cancelled`.

The suggestions are often wrong, above all for names from other languages, and
change from one request to the next: play each before using it. About 1
request in 35 fails on the model's side, and settings says so; Regenerate asks
again. Its guardrails declined "Nguyen" once and answered it the other times
(nothing turns them off for a structured, `@Generable`, answer), and once it ran
on writing until the token cap cut it off.
`OnDevicePronunciationSuggesterRealModelTests` prints what the model suggests
for a few words, when asked for (see [What the tests run](#what-the-tests-run)).

## Pronunciation sync

The pronunciations sync between Adam's devices that are signed in to the same
Apple Account, through iCloud's key-value store (`NSUbiquitousKeyValueStore`,
in `ICloudPronunciationStore`). The iOS and Mac apps share one bundle ID, so
they share one store. [plans/pronunciation-sync.md](plans/pronunciation-sync.md)
has the design and the steps that are left.

- Each pronunciation is saved as a `PronunciationRecord`: the pronunciation
  plus when it was last written (`updatedAt`) and whether it was removed
  (`deleted`). A removed one is kept as a tombstone, with only its id. The same
  JSON array is saved under `pronunciations` in the user defaults and in the
  store.
- For each id, the record written last wins (`PronunciationSync.merged`), a
  removal included, so a removal stays removed. The order isn't synced.
- An edit in settings stamps only the pronunciations it changed and writes the
  records to the store. Another device's records are merged in at launch, when
  the app comes back to the foreground (after asking the store for news), and
  when the store says they changed. The result is written back only if it has
  other records than the store (order aside), so two devices stop once they
  agree.
- A pronunciation saved before sync takes the time this device first launched
  with sync (`pronunciationsFirstLaunch`) as its `updatedAt`. The first merge
  that brings in another device's pronunciations keeps one per word, the one
  written last (`PronunciationSync.deduplicatedByWord`), and sets
  `pronunciationsMergedFromICloud`. Later merges don't dedupe, so a row being
  typed on the other device isn't removed.
- Tombstones are dropped after 90 days. A store over 1 MB, the most iCloud
  keeps, is logged, as is a quota violation.
- A store value this build can't read, perhaps saved by a newer build, is
  logged and left out of the merge, which writes nothing over it. An edit on
  this device still saves its records over it. The newer build then merges
  that edit and writes its own records back, once per edit.

The costs: device clocks decide close calls. A device that doesn't open
Winston for more than 90 days can bring back a removed pronunciation. And while the second device is
still on a build without sync, its old pronunciations get a later stamp than
the first device's edits from that time: when it updates, the dedupe keeps its
copy of a word the first device edited, and a word the first device removed
comes back. Update both apps before editing pronunciations. A build from
before Match Case saves every word as matching case, with the stamp it had;
a tie goes to the record that doesn't match case, so that alone changes
nothing, but editing a word on that build turns its Match Case back on.

It needs iCloud on the App ID and the
`com.apple.developer.ubiquity-kvstore-identifier` entitlement
(`$(TeamIdentifierPrefix)$(CFBundleIdentifier)`; no iCloud container). A build
without signing (`CODE_SIGNING_ALLOWED=NO`) has no entitlement, and its store is
expected to keep the records on the device only. Signed iOS and Mac builds both
carry the entitlement. As with push, if the App ID doesn't have iCloud, signing
and Xcode Cloud's App Store export fail on both platforms. For the Mac this is
the first entitlement that needs its provisioning profile to grant it. The
entitlement is in both `App/Config/iOS.entitlements` and
`App/Config/macOS.entitlements`. The Mac signs in its own file
(`CODE_SIGN_ENTITLEMENTS[sdk=macosx*]`), and its sandbox still comes from the
`ENABLE_*` build settings. Xcode's Signing & Capabilities editor doesn't follow
these per-platform files. Adding iCloud there made a new, unconditional
`Winston/Winston.entitlements` that only the Mac used. Add an entitlement to
both files by hand.

Logs: `label=app.pronunciations` has `synced pronunciations changed` with the
store's reason, `synced pronunciations over iCloud's quota`, and
`iCloud key-value store unavailable; pronunciations stay on this device` when
the store can't sync, as in a build without the entitlement. That one is
logged at launch and each time the app comes back to the foreground, so on the
Mac at every switch to Winston. `label=app.model` has `pronunciations merged`
with counts, only for a merge that changed something here or wrote back,
`synced pronunciations unreadable; not merged`, and
`pronunciations too large to sync` with its size. No word is logged.

## Logging

Winston logs through [swift-log](https://github.com/apple/swift-log) to a
[logfmt](https://brandur.org/logfmt) file written by
[FellerBuncher](https://github.com/adamwulf/FellerBuncher), and echoes each line
to Console.

### Where the logs live

`<Library>/Logs/Winston/app-yyyy-MM-dd.log`: one file per day (the date is
UTC), `.info` and above, kept for 7 days.

- iOS: the app container's `Library/Logs/Winston/`.
- macOS: the app is sandboxed, so
  `~/Library/Containers/com.milestonemade.winston/Data/Library/Logs/Winston/`.

FellerBuncher prunes every old `.log` file in its folder, so the logs get a
`Winston` folder of their own rather than sharing `Logs/`.

### Voice timing

Voice mode logs each step from the microphone to the transcript, and from a
reply starting to it stopping, under its own label, so
`grep label=voice.timeline` on a log file shows where the time went. Every
line has `tMs`, milliseconds since that listening session started on the
monotonic host clock, and `session`. Some lines are written after what they
describe, so sort a session's lines by `tMs` to read them in time order.
Section 5 of
[the barge-in latency research](docs/research/voice-barge-in-latency.md)
lists the lines and how to read them.

The AirPods mute and media remote command lines under `voice.loop` carry
`sinceVoiceModeStartMs`, milliseconds since voice mode started. On "input mute
changed", "input mute handler called" and "input mute notification without a
mute state", that is when the line was written, and it is their only time. On
the "remote command …" lines, it is when the main actor took the command, the
same on each of that command's lines, so an "input mute changed" between them
can show a later time. They also carry how long after its own timestamp
MediaPlayer handed the command to the app (`eventToReceiptMs`), and how long it
then took to reach the main actor (`receiptToMainMs`). Once a press has
toggled the mute, "remote command handled" adds the times from the receipt and
from the timestamp to `setInputMuted` returning and to the change being
applied: `receiptToSetMutedMs`, `receiptToAppliedMs`, `eventToSetMutedMs` and
`eventToAppliedMs`. The times from the timestamp are
left out, with `eventTimestampOnUptime=false`, when the timestamp is 0 or less
or more than a minute from the receipt: it can't be taken as on the uptime
clock then, and a time from it could give the uptime away. A tap of voice
mode's mute button logs "input mute changed" with `source=button`, and no
remote command lines.

### Getting them out

- Mac: Help → Open Log Folder shows the folder in Finder. Help → Export Debug
  Logs… zips it and asks where to save `Winston-Logs-yyyyMMdd-HHmmss.zip`.
- Settings → Debug Logs → Export Debug Logs… does the same on both platforms:
  a save panel on the Mac (which also has Open Log Folder there), the share
  sheet on iOS (Files, AirDrop, Mail). The zip holds every file in the folder.

### Conventions

- `WinstonLogging` is the only target that imports FellerBuncher.
  `WinstonLog.bootstrap()` runs first in `WinstonApp.init()`. Never call
  `LoggingSystem.bootstrap` yourself: FellerBuncher makes the one call, and a
  second one crashes.
- `TelegramLink`, `VoiceLoop` and `WinstonCore` use swift-log (`Logging`) and
  `LogSupport` only. Under `swift test` their logs go to stderr.
- No `os.Logger`, `NSLog`, or `print`, with one exception: if
  `WinstonLog.bootstrap` fails, FellerBuncher's pre-config buffer never drains,
  so every swift-log line for the rest of the run stays in a 1,000-record
  in-memory ring and reaches neither the file nor Console. `WinstonLog` reports
  that one failure with `os.Logger` at `.fault`. The check for stray logging
  skips that file:

  ```sh
  grep -rn -E "import os|OSLog|os_log|os\.Logger|Logger\(subsystem|NSLog|print\(" --exclude=WinstonLog.swift App/Winston Sources
  ```
- One `private static let log = Logger(label: "<area>.<feature>")` per type,
  such as `app.model`, `telegram.link`, `voice.loop`, or `voice.timeline`. A
  swift-log `Logger` binds to its handler when it's created, so keep loggers
  lazy like this.
- Never log on the audio thread or the speech synthesizer's thread. Record
  times and levels there (in an atomic or a `Mutex`), and write the line on
  the main actor, as `VoiceTimeline` does.
- Log a time only as elapsed milliseconds: since the session started (`tMs`),
  since voice mode started (`sinceVoiceModeStartMs`), or between two events.
  Never a clock reading itself: the uptime (`ProcessInfo.systemUptime`), host
  time (`mach_absolute_time`, `AVAudioTime.hostTime`), a `ContinuousClock`
  instant, or an event's own timestamp such as `MPRemoteCommandEvent`'s. They
  count from the device's start, the system boot time that the privacy
  manifest uses only to measure time within the app (reason 35F9.1), and
  Export Debug Logs shares the logs. Nor a time from an event's timestamp
  that may be 0 or on another clock: that gives the uptime away too.
- Messages are fixed strings. Values go in metadata with lowerCamelCase keys:
  `log.error("sending text failed", error.logContext(["chatID": chat.id.description]))`.
- Log every caught error that isn't rethrown, with `error.logContext(...)`. Use
  `error.logCodes(...)` instead when the description could hold a path or
  something the user typed, such as a file error, and `error.tdlibLogCodes(...)`
  (which keeps TDLib's error code) for TDLib file, upload, and database errors.
- `TelegramLinkError.tdlib` keeps TDLib's message in `logContext`'s `errorCase`
  on purpose: login and send calls return server codes such as
  `PHONE_CODE_INVALID`, which make their failures diagnosable. TDLib calls that
  involve files, uploads, or the database must use `tdlibLogCodes`, because
  their messages can hold a local path.
- Privacy: metadata holds IDs, counts, and states only. Never log message
  text, transcripts, spoken text, phone numbers, login codes, passwords, names,
  usernames, file names, URLs, or the API ID or hash. Identify chats and
  messages by their numeric IDs.
