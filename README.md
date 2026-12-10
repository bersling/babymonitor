# Babyphone

A baby monitor for two of our own devices on the home Wi-Fi. The iPad (or a spare iPhone) stays in the
child's room as the **child unit**, the iPhone comes along as the **parent unit**. It's one app, and each device picks its
role on first launch.

## What it does

Child unit (iPad or a spare iPhone):
- Streams the microphone without pause (16 kHz mono PCM, ~32 KB/s) to every parent unit that connects.
- Turns the camera on only while a parent unit has Video on: about 4 JPEGs a second at 640×480, front camera by default.
- Black screen that dims itself to zero brightness after 30 s; a tap wakes it. Optional warm "night light".
- Sends its battery level and charging state.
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
- In the dark the iPad camera sees very little. Audio is the reliable part.

## How it works

```
iPad (child)                                   iPhone (parent)
NWListener  _babymonitor._tcp  <── Bonjour ──  NWBrowser
mic ─ AVAudioEngine tap ─ 16 kHz Int16 ──TCP──> AVAudioPlayerNode (gain, mute gate)
camera ─ JPEG (only on request)  ────────TCP──> Image
battery, name (JSON)             ────────TCP──> header
                                 <───────TCP─── {"wantsVideo": true}
```

Frames are `type (1 byte) | length (4 bytes BE) | payload`, see `Shared/Wire.swift`. The audio
stream doubles as the heartbeat. The parent counts a link as dead after 4 s without audio and reconnects,
and sounds the alarm after 10 s. The child restarts its microphone if it stops delivering for 3 s. TCP
keepalive is on, so a vanished peer is noticed in seconds. When a parent can't keep up, the child drops
frames instead of building up delay, and the parent drops audio that falls more than 1 s behind.

There is no pairing code. Anyone on the same Wi-Fi with this app could listen in. That's fine on the home
network, but don't use it on a hotel or guest network.

## Layout

```
BabyMonitor/
  App/BabyMonitorApp.swift     entry, role picker
  Shared/Wire.swift            framing, messages, PCM helpers
  Child/                       ChildUnit (server), MicCapture, CameraCapture, ChildView
  Parent/                      ParentUnit (client, alarms), Playback (engine, siren), ParentView
  Assets.xcassets              icon, drawn by make-icon.swift
project.yml                    xcodegen spec, Info.plist comes from here
ship.sh                        build + install on the devices
asc-register-device.mjs        register a device UDID on the developer account
```

## Build and install

```sh
./ship.sh --build      # compile and sign, no device needed
./ship.sh              # install on the parent iPhone and the child device
./ship.sh iphone       # or just one of them
./ship.sh child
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

## Ideas not built

- Talk back: hold a button on the phone to speak into the room.
- Lullaby or white noise played on the iPad.
- A pairing code, for networks you don't trust.
