# Privacy Policy: Moonwave

Last updated: 28 December 2026

**Moonwave collects nothing.** There is no account, no sign-in, no analytics, no advertising and
no tracking. Nobody but you can hear or see what the app sends, not even the developer.

## What the app sends, and where

Moonwave connects your own devices to each other:

- The **child unit** sends what its microphone hears to the parent units, and camera pictures
  while a parent unit has video turned on. It also sends its name, its volume, its battery level
  and whether it is charging.
- The **parent unit** sends your voice to the child unit while you hold the talk button, and
  the volume you set for the child unit.

How it gets from one device to the other depends on the connections you have turned on. The app shows which one is
in use:

- **Wi-Fi**, **direct Wi-Fi** and **Bluetooth**: directly from one device to the other.
- **Internet**, off until you turn it on: through a relay, a small server run by the developer that joins the two devices. What passes through
  is encrypted from one device to the other with the pairing key, which the relay doesn't have. It can see the IP
  addresses, when and how much is sent, and a room name made from the pairing key that says nothing about you. It
  stores none of this and keeps no log of it. To find the relay, the app reads a small file from GitHub, which sees
  your IP address like for any web page. With "Internet" turned off, the app contacts neither.

Nothing is recorded: sound and pictures are played or shown
as they arrive and then discarded.

A parent unit has to be paired with the child unit before it can connect: the child unit shows a
code with a random key, and the parent unit scans it. The connection is encrypted with that key
(TLS on Wi-Fi). Other devices on the same network can see that a child unit is there and what it is called,
but they can't connect to it or listen in. Anyone who gets hold of the code can listen, so make a
new code on the child unit if someone else has seen it.

## What is stored on your device

Your settings: the device's role (child or parent), the child unit's name, the volume, the noise
threshold and similar choices. They stay in the app's own storage on the device and are removed
when you delete the app.

Pairing keys: the child unit's key and the keys of the child units a parent unit has paired with.
They are kept in the device's keychain and never leave the device except as the pairing code you
show. iOS may keep keychain entries after the app is deleted, so a reinstalled app can still be paired. The parent unit keeps a list of noise events (times only) while it runs.
That list is not saved.

## Permissions

- **Microphone**: the child unit listens to the room. The parent unit uses the microphone only
  while you hold the talk button.
- **Camera**: the child unit, only while a parent unit has video on. The parent unit, to scan the
  child unit's pairing code.
- **Local network**: to find the other device and connect to it.
- **Bluetooth**: to connect to the other device when the Wi-Fi doesn't work. You can turn it off in the app.
- **Notifications**: the parent unit tells you about noise and a lost connection while it runs in
  the background. Notifications are created on the device itself and are not sent through any server.

## Children

Moonwave is used by parents to watch over children. It collects no data about anyone, including
children.

## Contact

Questions: open an issue at https://github.com/bersling/babymonitor
