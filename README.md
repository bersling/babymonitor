# Moonwave: Wi-Fi Baby Monitor

A baby monitor made of two iPhones or iPads on the same Wi-Fi. One stays in the child's room as the
**child unit**, the other comes along as the **parent unit**. It's one app, and each device picks its
role on first launch. No account, no cloud, no server: the two devices talk to each other directly.

Privacy policy: [PRIVACY.md](PRIVACY.md). Questions and problems: open an issue on this repository.

## What it does

Child unit (iPad or a spare iPhone):
- Streams the microphone without pause (16 kHz mono PCM, ~32 KB/s) to every parent unit that connects.
- Turns the camera on only while a parent unit has Video on: about 4 JPEGs a second at 640×480, front camera by default.
- Black screen that dims itself to zero brightness after 30 s; a tap wakes it. Optional warm "night light".
- Sends its battery level and charging state.
- Plays a parent's voice through its speaker while they hold Talk, and shows "Parent is talking".
- To leave child mode you hold "Hold to stop" for 2 s, so a toddler can't end it with a tap.

Parent unit (iPhone):
- Finds the child unit by itself (Bonjour) and reconnects by itself.
- **Always on**: you hear the room all the time. **Only on noise**: silent until the room gets louder
  than the white mark, then the sound stays on for 15 s after the last loud moment.
- Noise events: three loud chunks within 1.5 s vibrate the phone, log the time, and post a notification
  if the app is in the background. One long cry counts as one event (30 s of quiet separates events).
- **Connection-lost alarm**: no audio for 10 s brings up a beeping siren, vibration and a notification.
  It stops by itself when sound comes back. "Silence alarm" stops the beeping and leaves the red banner up.
- Keeps running with the phone locked. The audio engine stays on the whole time, even when it only
  plays silence, because that is what keeps iOS from suspending the app.
- Video on or off, with a rotate button. Video pauses while the phone is locked.
- Volume boost (0.5× to 12×) and the alarm threshold are sliders; the meter shows where the threshold is.
- **Hold to talk** (bottom of the screen): your voice comes out of the child unit's speaker. It's half
  duplex like a walkie-talkie. While you talk, and for 1.5 s after, the child's sound is muted on the phone
  and doesn't count as noise, because the child unit's mic hears your voice from its own speaker.
  The phone only switches to recording while you hold the button, so the orange mic dot goes away
  when you let go.

## Using it

1. iPad: open Babyphone, pick **Child unit**, allow microphone and local network. Plug it in. It runs all night.
2. iPhone: open Babyphone, pick **Parent unit**, allow local network and notifications. It connects within a second or two.
3. With the room quiet, drag the alarm slider so the white mark sits a bit above the meter.
4. Lock the phone and take it with you. Keep the phone's volume up, since the siren can't be louder than
   the volume you set.

Tips:
- Turn on **Guided Access** on the iPad (Settings > Accessibility > Guided Access, then triple-click
  the side button). That locks the iPad into the app, so a 3-year-old can't leave it.
- Don't swipe the parent app away in the app switcher. That ends monitoring, and nothing can warn you.
- A phone call on the iPhone interrupts the audio. The app restarts it once the call ends.
- Talk-back is only as loud as the child unit's volume, so set that before bedtime.
- Music on the parent phone keeps playing, and the child's sound and the alarm play on top of it.
  While you hold Talk the music gets quieter. "Only on noise" is the mode to use with music.
  A white noise app on the child phone keeps playing too.
- In the dark the iPad camera sees very little. Audio is the reliable part.

## How it works

```
iPad (child)                                   iPhone (parent)
NWListener  _babymonitor._tcp  <── Bonjour ──  NWBrowser
mic ─ AVAudioEngine tap ─ 16 kHz Int16 ──TCP──> AVAudioPlayerNode (gain, mute gate)
camera ─ JPEG (only on request)  ────────TCP──> Image
battery, name (JSON)             ────────TCP──> header
                                 <───────TCP─── {"wantsVideo": true}
speaker <── 16 kHz Int16         <───────TCP─── mic, only while holding Talk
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

There is no pairing code. Anyone on the same Wi-Fi with this app could listen in. That's fine on the home
network, but don't use it on a hotel or guest network.

## Layout

```
BabyMonitor/
  App/BabyMonitorApp.swift     entry, role picker
  Shared/Wire.swift            framing, messages, PCM helpers
  Shared/AudioIO.swift         the audio engine: mic chunks, playback with jitter cushion, siren
  Child/                       ChildUnit (server), CameraCapture, ChildView
  Parent/                      ParentUnit (client, alarms, talk), ParentView
  Assets.xcassets              icon, drawn by make-icon.swift
project.yml                    xcodegen spec, Info.plist comes from here
ship.sh                        build + install on the devices and the Mac
release.sh                     archive + upload to App Store Connect (STORE.md)
asc-store.mjs                  App Store listing, screenshots, review notes, submit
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
device registration) and installs it as `/Applications/Babyphone.app`. It refuses while Babyphone
is running on the Mac, because that copy may be monitoring.

- Either role works. A Mac child unit starts out named "Mac", not "Kids room": parents find their
  child by name.
- While a role is open the app keeps the Mac from idle sleep. Closing the lid still sleeps it, and
  a sleeping Mac neither listens nor plays.
- Vibration and screen dimming do nothing on a Mac.

## Testing on simulators

An iPad simulator as child and an iPhone simulator as parent work, but they share the Mac's Wi-Fi.
**A simulator parent connects to the real child phone at home if it's on.** So give the simulator child
another name, and pin the simulator parent to it. The app's own preferences file wins over a plain
`defaults write <bundle id>`, so write to the container:

```sh
xcrun simctl spawn $PAD defaults write com.bersling.babymonitor child.name "Sim room"
C=$(xcrun simctl get_app_container $PHONE com.bersling.babymonitor data)/Library/Preferences/com.bersling.babymonitor
xcrun simctl spawn $PHONE defaults write "$C" parent.target "Sim room"
```

Simulators can't press a button, so a Debug build holds Talk for 4 s once connected when launched with
`SIMCTL_CHILD_BABYPHONE_TALK_TEST=1 xcrun simctl launch $PHONE com.bersling.babymonitor`.

## Ideas not built

- Lullaby or white noise played on the child unit.
- A pairing code, for networks you don't trust.
