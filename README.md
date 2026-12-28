# Moonwave: Wi-Fi Baby Monitor

A baby monitor made of two iPhones or iPads. One stays in the child's room as the **child unit**, the
other comes along as the **parent unit**. It's one app, and each device picks its role on first launch.
The two devices talk to each other directly, over Wi-Fi or Bluetooth. For the times away from home there's an
internet connection to turn on: a small relay passes the encrypted sound on, and can't listen to it. No account,
nothing is recorded.

Privacy policy: [PRIVACY.md](PRIVACY.md). Questions and problems: open an issue on this repository.

## What it does

Child unit (iPad or a spare iPhone):
- Streams the microphone without pause (16 kHz mono PCM, ~32 KB/s) to every parent unit that connects.
- Turns the camera on only while a parent unit has Video on: about 4 JPEGs a second at 640×480, front camera by default.
- Black screen that dims itself to zero brightness after 30 s; a tap wakes it. Optional warm "night light".
- Sends its battery level, charging state and volume.
- Plays a parent's voice through its speaker while they hold Talk, and shows "Parent is talking".
- To leave child mode you hold "Hold to stop" for 2 s, so a toddler can't end it with a tap.
- Shows its pairing code (a QR code) until the first parent unit has connected, and again under
  **Pair a parent unit**. **New code** there unpairs every parent unit.

Parent unit (iPhone):
- Pairs once by scanning the child unit's code, or by pasting it (Copy code on the child unit,
  Universal Clipboard) on a Mac or iPad without a usable camera. It can pair with several child units
  and switch between them in the ⋯ menu.
- Then finds the child unit by itself (Bonjour) and reconnects by itself.
- **Always on**: you hear the room all the time. **Only on noise**: silent until the room gets louder
  than the white mark, then the sound stays on for 15 s after the last loud moment.
- Noise events: three loud chunks within 1.5 s vibrate the phone, log the time, and post a notification
  if the app is in the background. One long cry counts as one event (30 s of quiet separates events).
- **Connection-lost alarm**: no audio for 10 s brings up a beeping siren, vibration and a notification.
  It stops by itself when sound comes back. "Silence alarm" stops the beeping and leaves the red banner up.
  When someone ends child mode with "Hold to stop", the parent unit gets a normal notification and no siren. An app that's
  swiped away, a crash or an empty battery still sounds the alarm.
- Keeps running with the phone locked. The audio engine stays on the whole time, even when it only
  plays silence, because that is what keeps iOS from suspending the app.
- Video on or off, with a rotate button. Video pauses while the phone is locked.
- Volume boost (0.5× to 12×) and the alarm threshold are sliders; the meter shows where the threshold is.
- Close to the child unit it turns itself down, so the two don't howl, and says so on the screen. Back
  in another room your volume comes back within about 15 seconds.
- **Hold to talk** (bottom of the screen): your voice comes out of the child unit's speaker. It's half
  duplex like a walkie-talkie. While you talk, and for 1.5 s after, the child's sound is muted on the phone
  and doesn't count as noise, because the child unit's mic hears your voice from its own speaker.
  The phone only switches to recording while you hold the button, so the orange mic dot goes away
  when you let go.
- Shows the child unit's volume, which is how loud your voice is there, and changes it with a slider.
  When it's off or low, a warning with **Turn up** appears above the talk button.

Connections (on the start screen, or tap the status line on either unit):
- **Wi-Fi**, on by default: both units on the same network. A phone's hotspot counts too.
- **Bluetooth**, on by default: from device to device, even with Wi-Fi off. Reaches a room or two. Sound only. It takes
  over when the Wi-Fi fails or keeps the devices apart.
- **Direct Wi-Fi**, off by default: from device to device without a router, like AirDrop. For networks that keep
  devices apart, like many guest Wi-Fis. Reaches a few rooms, uses more battery and can slow down the normal Wi-Fi.
- **Internet**, off by default: from anywhere, end-to-end encrypted through a relay (`relay/`), up to 15 MB an hour.
  Sound only. Turn it on before you leave home. While it's off, the app contacts neither the relay nor GitHub.
- Moonwave tries them from top to bottom and uses the first one that works. Drag to change the order.
- Below the list are the pros and cons of each (`Route` in `Shared/Routes.swift`).
- When a better one works again, it switches over without a gap.
- The status line says which one is in use.
- When the parent unit finds nothing for 15 s, it shows what it tried, why it didn't work, and the switches.
- Both units need the same switches. The pairing code carries them, and while connected each unit passes changes on.

## Using it

1. iPad: open Moonwave, pick **Child unit**, allow microphone, local network and Bluetooth. Plug it in. It runs all night.
2. iPhone: open Moonwave, pick **Parent unit**, allow local network, Bluetooth and notifications, tap **Scan code** and
   point the camera at the code on the iPad. It connects within a second or two, and by itself from then on.
3. With the room quiet, drag the alarm slider so the white mark sits a bit above the meter.
4. Lock the phone and take it with you. Keep the phone's volume up, since the siren can't be louder than
   the volume you set.

Tips:
- Turn on **Guided Access** on the iPad (Settings > Accessibility > Guided Access, then triple-click
  the side button). That locks the iPad into the app, so a 3-year-old can't leave it.
- Don't swipe the parent app away in the app switcher. That ends monitoring, and nothing can warn you.
- A phone call on the iPhone interrupts the audio. The app restarts it once the call ends.
- Talk-back is only as loud as the child unit's volume. You can set that from the parent unit. It's the
  volume of the whole device, so a white noise app there gets louder or quieter with it.
- Music on the parent phone keeps playing, and the child's sound and the alarm play on top of it.
  While you hold Talk the music gets quieter. "Only on noise" is the mode to use with music.
  A white noise app on the child phone keeps playing too.
- In the dark the iPad camera sees very little. Audio is the reliable part.

## How it works

```
iPad (child)                                   iPhone (parent)
NWListener  _moonwave._tcp  <─── Bonjour ───  NWBrowser   (TXT: id, check)
mic ─ AVAudioEngine tap ─ 16 kHz Int16 ──TLS──> AVAudioPlayerNode (gain, mute gate)
camera ─ JPEG (only on request)  ────────TLS──> Image
battery, volume, name (JSON)     ────────TLS──> header, volume slider
                                 <───────TLS─── {"wantsVideo": true, "volume": 0.5}
speaker <── 16 kHz Int16         <───────TLS─── mic, only while holding Talk
```

Frames are `type (1 byte) | length (4 bytes BE) | payload`, see `Shared/Wire.swift`. The audio
stream doubles as the heartbeat. The parent counts a link as dead after 4 s without audio and reconnects,
and sounds the alarm after 10 s. The child restarts its microphone if it stops delivering for 3 s. TCP
keepalive is on, so a vanished peer is noticed in seconds. When a parent can't keep up, the child drops
frames instead of building up delay, and the parent drops audio that falls more than 1 s behind.

Audio is one `AVAudioEngine` per app (`Shared/AudioIO.swift`). Two engines in one process kept
triggering configuration changes in each other, and the restart that followed crashed on a stale mic
format. Any change, such as talk on or off, an interruption or a route change, tears the engine down and
builds a fresh one. The child unit runs `.playAndRecord` with the speaker on. The parent runs
`.playback`, the same as before talk-back existed, and switches to `.playAndRecord` only while you hold Talk.

Howling (`Shared/FeedbackGuard.swift`): with both units in one room, the parent unit's speaker reaches
the child unit's microphone and the sound goes around, louder each time. While you hold Talk the same happens
the other way round. iOS echo cancellation doesn't help, because it only removes what the same device
plays. So each unit looks for its own last 1.5 s of output in the incoming sound (cross-correlation,
every 85 ms), works out how much of it comes back, and caps its volume so that each round is 12 dB
quieter. While something plays and nothing comes back, the cap goes up again, and after a few seconds it's gone.
What matters:

- It howls at one pitch, on iPhones around 3 kHz, where all of the sound comes back while the average over all pitches
  looks harmless. So the worst of twelve bands counts. Up to build 3 it was the average, and real phones still howled.
- The output is shifted up by 8 Hz. Without that, anything that repeats in the room (a fan, a music box, a
  heartbeat app) looks like the unit's own output, and the child would get quieter for no reason.
- It also compares at walking speeds, because walking in with the phone in your hand changes the pitch
  of the echo.
- A match over all pitches has to be there three times in a row, in a room that repeats itself five times. Within one band
  it has to stay at exactly the same delay for 0.7 s, which crying and voices never do. Then the volume drops for
  about a second: an echo is gone with it, a music box isn't. The app remembers how loud the music box was, and
  only checks again when something louder turns up at that pitch.
- Known limit: a drum loop in the child's room can hide a faint ringing.

`tests/feedback/run.sh` runs the guard on the Mac in a simulated room: crying, speech, hum, music and
noise, with the units apart, close, walking in and leaving. "Real phones" is the part that sounds like iPhones do. Run it
after any change to the guard, with a few different `SEED=1`, `SEED=2`, … and once with `--long`. It takes some ten
minutes; `ONLY=apart`, `close`, `phones`, `walk` or `leave` runs one part. With the units apart nothing may get
quieter, since that could hide a crying child.

Child unit's volume (`Child/SystemVolume.swift`): iOS lets an app read the device volume but has no
official call to set it. The child unit keeps an almost invisible `MPVolumeView` on the screen and moves
the slider inside it. That isn't documented and could stop working with an iOS update. So the parent unit
always shows what the child unit reports, and if that isn't what you set after 3 s, it says so. While
that view is on the screen iOS doesn't show its own volume display, so the child unit's screen shows the
volume itself. On a Mac `outputVolume` always says 100 %, so there the volume is read from the slider.
`volume` is optional in both messages, so units on 1.0.1 and later versions still work together, only
without the slider.

Picking a route (`Parent/Chain.swift`): the parent unit tries the routes in the chosen order. Each gets a head start of
1.5 s before the next one is tried as well, and the first one that delivers sound is used. While a lower one is in use,
the better ones are tried again next to it, and the old connection goes only once the new one delivers sound. A route
that fails, or doesn't last a minute, is tried less and less often, or the edge of the Wi-Fi would make it jump back and
forth. Everything goes through one interface (`Pipe`), so the units don't care what they're connected over.

- **Wi-Fi** and **direct Wi-Fi**: Bonjour and TLS. Direct Wi-Fi is Network.framework's peer-to-peer Wi-Fi
  (`includePeerToPeer`). It has its own interface, `awdl0`, and the parent unit pins a direct connection to it, because
  the system would take the Wi-Fi whenever it can.
- **Bluetooth** (`Shared/Bluetooth.swift`): the child unit offers an L2CAP channel. Its number is in a characteristic,
  with a proof that only a unit with the pairing key can recognise, so the signal can't be used to follow anybody.
- **Internet** (`Shared/Relay.swift`): both units connect out to the relay and meet in a room named after a hash of the
  pairing key. The child unit always has one quiet connection waiting there.
- Bluetooth and internet are encrypted in the app (`SealedPipe`): fresh Curve25519 keys for every connection,
  authenticated with the pairing key, then ChaChaPoly with a counter. The sound is Opus at about 21 kbit/s
  (`Shared/Voice.swift`), and each side reports what arrived, so a slow network never builds up delay.

The switches and the order are a `RouteChoice` with the time of the last change, and the latest one wins. The child unit
never cuts a connection because of its route. The parent unit moves away from a route that was turned off. On mobile
data a lost connection raises a message after 60 s instead of the siren after 10.

Pairing (`Shared/Pairing.swift`): on first launch the child unit makes a random id and a random 256-bit
key and keeps them in the keychain. Its QR code is `moonwave://pair?id=…&k=<key, base64url>&n=<name>`,
plus `&c=wifi,-direct,…&t=<time>` once someone changed the connections (in order, a minus for off).
The parent unit stores the codes it scanned in its keychain. A connection over Wi-Fi is TLS 1.2 with that key
as pre-shared key (`TLS_PSK_WITH_AES_128_GCM_SHA256`, Network.framework), so both sides prove they
have the key, nobody without it can connect, and the stream is encrypted. A Mac build signed only to
run locally has no keychain access and keeps the keys in its preferences instead.

The child unit advertises its id and a key check value (the first 8 bytes of an HMAC-SHA256 of a
fixed string under the key) in its Bonjour TXT record. The parent unit only connects to child units
whose id it knows and whose check matches its key. That check is needed because a TLS handshake that
fails on a wrong key doesn't come back as an error: the connection stays in `.preparing` and Bonjour
keeps resolving. When the check doesn't match, the parent unit says the child unit has a new code.

## Layout

```
BabyMonitor/
  App/BabyMonitorApp.swift     entry, role picker
  Shared/Wire.swift            framing, messages, PCM helpers
  Shared/AudioIO.swift         the audio engine: mic chunks, playback with jitter cushion, siren
  Shared/FeedbackGuard.swift   keeps two units in one room from howling
  Shared/Pairing.swift         pairing code, QR image, key check value, keychain
  Shared/Routes.swift          the four routes, which are on and in which order
  Shared/Pipe.swift            one connection, whatever it runs over, and the encryption for Bluetooth and internet
  Shared/Bluetooth.swift       the Bluetooth route
  Shared/Relay.swift           the internet route
  Shared/Voice.swift           compressed sound for the slow routes
  Parent/Chain.swift           picks the connection
  Shared/ConnectionsView.swift the connection screen of both units
  Child/                       ChildUnit (server), CameraCapture, SystemVolume, ChildView, pairing sheet
  Parent/                      ParentUnit (client, alarms, talk), ParentView, QRScanner
  Assets.xcassets              icon, drawn by make-icon.swift
project.yml                    xcodegen spec, Info.plist comes from here
ship.sh                        build + install on the devices and the Mac
release.sh                     archive + upload to App Store Connect (STORE.md)
asc-store.mjs                  App Store listing, screenshots, review notes, submit
tests/feedback/                the howling test: a simulated room, runs on the Mac
store/                         screenshots, the demo camera picture and its generator
PRIVACY.md                     privacy policy (the App Store links to it)
asc-register-device.mjs        register a device UDID on the developer account
```

## Build and install

```sh
./ship.sh --build      # compile and sign, no device needed
./ship.sh              # install on the parent iPhone and the child device
./ship.sh iphone       # or just one of them
./ship.sh child
./ship.sh mac          # this Mac, see below
```

Signing uses the App Store Connect API key (`.env`, gitignored, same IDs as switchbot). Install goes
through `pymobiledevice3` over USB or Wi-Fi. The iPhone 15 Pro is already paired (see
`~/IT-Projects/iphone-delta/README.md`).

New child device (the iPad or a spare iPhone, once):
1. Plug it in with a data cable, unlock it, tap Trust.
2. `uvx --from pymobiledevice3 pymobiledevice3 usbmux list` shows its UDID. Put it in `.env` as `CHILD_UDID=…`.
3. `uvx --from pymobiledevice3 pymobiledevice3 lockdown pair --udid <udid>`, then
   `... lockdown wifi-connections on --udid <udid>` for later installs over Wi-Fi.
4. `node asc-register-device.mjs <udid> "<name>"`, so the provisioning profile includes it. Xcode keeps
   reusing its cached wildcard profile: move
   `~/Library/Developer/Xcode/UserData/Provisioning Profiles/<uuid>.mobileprovision` (the one named
   "iOS Team Provisioning Profile: *") aside and rebuild.
5. Turn on Developer Mode on the device (Settings > Privacy & Security > Developer Mode, it restarts).
6. `./ship.sh child`.

Deployment target is iOS 15, so older iPads work too.

### On the Mac

`./ship.sh mac` builds the same app with Mac Catalyst, signs it to run locally (no profile, no
device registration) and installs it as `/Applications/Moonwave.app`. It refuses while Moonwave
is running on the Mac, because that copy may be monitoring.

- Either role works. A Mac child unit starts out named "Mac", not "Kids room", so the two don't get
  mixed up in a parent unit's list.
- A Mac parent unit pairs by pasting the code the child unit copied. Scanning with the FaceTime camera
  should work too, but is untested.
- While a role is open the app keeps the Mac from idle sleep. Closing the lid still sleeps it, and
  a sleeping Mac neither listens nor plays.
- Vibration and screen dimming do nothing on a Mac.

## Testing on simulators

An iPad simulator as child and an iPhone simulator as parent work. They use the Mac's microphone and
speakers (or headphones), so a lost connection between them sounds the siren on the Mac. A simulator
parent only connects to a child unit it has paired with, so the real child phone at home is safe from it.

Simulators have no camera, so Debug builds take the pairing code from the environment. `-role` skips
the role picker:

```sh
SIMCTL_CHILD_BABYPHONE_PRINT_CODE=1 xcrun simctl launch $PAD com.bersling.babymonitor -role child
CODE=$(xcrun simctl spawn $PAD log show --last 2m --style compact \
  --predicate 'process == "BabyMonitor" AND eventMessage CONTAINS "pairing code"' | grep -o 'moonwave://pair[^ ]*' | tail -1)
SIMCTL_CHILD_BABYPHONE_PAIR="$CODE" xcrun simctl launch $PHONE com.bersling.babymonitor -role parent
```

Simulators can't press a button, so a Debug build holds Talk for 4 s once connected when launched with
`SIMCTL_CHILD_BABYPHONE_TALK_TEST=1 xcrun simctl launch $PHONE com.bersling.babymonitor`.

Simulators have no volume slider either, and always report 60 %. `SIMCTL_CHILD_BABYPHONE_VOLUME=0` on the
child unit starts with a pretend volume that can be changed. Add `SIMCTL_CHILD_BABYPHONE_VOLUME_FIXED=1` for
one that ignores the parent. `SIMCTL_CHILD_BABYPHONE_VOLUME_TEST=0.6` on the parent unit sets the child
unit's volume 15 s after connecting. Whether the real volume follows only shows on a real device.

`SIMCTL_CHILD_BABYPHONE_STOP_TEST=12` ends child mode after 12 s, as if someone had held "Hold to stop".

Connections: `tests/connections/run.sh` tests on this Mac which route is picked, the encryption, the compressed sound
and the pairing code. In simulators, `SIMCTL_CHILD_BABYPHONE_ROUTES=internet,wifi,-direct` starts either unit with this
order and these switched on, `SIMCTL_CHILD_BABYPHONE_RELAY=ws://127.0.0.1:8090` uses a relay on this Mac,
`SIMCTL_CHILD_BABYPHONE_RELAY_FILE=https://…` reads another `relay.json`, every 5 s,
`SIMCTL_CHILD_BABYPHONE_SHEET=1` opens the connection screen, and `SIMCTL_CHILD_BABYPHONE_ROUTE_OFF_TEST=wifi` on the
parent unit turns that route off 10 s after connecting. Two simulators on one Mac find each other over direct Wi-Fi but can't
connect: they share the Mac's address, so the system uses the loopback interface. `ParentUnit` in a command-line
program on the Mac (built for `arm64-apple-ios17.0-macabi`) does connect to a child unit in the simulator.

### Store screenshots

`store/screenshots/` comes from an iPhone 17 Pro Max simulator (1320x2868) and an iPad Pro 13-inch
simulator (2064x2752), in dark appearance, with the status bar set by
`xcrun simctl status_bar $SIM override --time 9:41 …`. Two more Debug hooks:

- `SIMCTL_CHILD_BABYPHONE_DEMO_PICTURE=$PWD/store/demo-picture.jpg` on the child unit sends that
  picture in place of the camera, and doesn't ask for camera access.
- `SIMCTL_CHILD_BABYPHONE_DEMO=1` on the parent unit plays no sound, not even the siren, doesn't ask
  for notifications and lists three noise events from last night.

Launch the parent with `-parent.video YES -parent.mode onNoise`, and quit the child unit to get the
alarm screen. The demo picture is a teddy bear in a crib, rendered by
`swift store/demo-picture.swift store/demo-picture.jpg`. The screenshots are saved without an alpha
channel.

## Ideas not built

- Lullaby or white noise played on the child unit.
