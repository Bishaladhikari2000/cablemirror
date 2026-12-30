# WireMirror for Mac

WireMirror, formerly CableMirror.

Mirror your phone screen on your Mac with a cable, with sound, at the lowest
delay a cable can give, for hours.

- **iPhone / iPad:** built in. Native macOS wired capture, picture and sound,
  up to 60 fps, auto-reconnect, Mac stays awake while mirroring.
- **Android:** press the Android button. It uses scrcpy over USB, with sound
  on Android 11 or newer, and you can also control the phone with mouse and
  keyboard in that window.
- **Info button and info line:** device name, picture size, fps, portrait or
  landscape, resolution setting, sound state and session time, always visible,
  with full details and tips behind the Info button (Command-I).
- **Resolution button:** Auto Best, 2160p, 1440p, 1080p, 720p or 540p.
  Lower uses less Mac power and can feel faster. It applies to iPhone at once
  and to Android on its next start.
- **Portrait and landscape detection:** turn the phone sideways and WireMirror
  detects it, shows Landscape, and turns its window wide. Turn back and the
  window goes tall again. The Rotate button still turns the picture by hand.

Honest note on delay: true zero delay is not possible on any screen, because
the phone must send each frame and the Mac must draw it. A cable is the
fastest way and feels near-instant, much faster than Wi-Fi mirroring.

## Download (no Terminal)

1. Go to the [Releases page](https://github.com/Bishaladhikari2000/cablemirror/releases)
   and download **WireMirror-1.2.0.dmg** from the latest release.
2. Open the DMG and drag **WireMirror** into **Applications**.
3. First launch only: right-click **WireMirror** in Applications and choose
   **Open**, then **Open** again. WireMirror is free and not notarized by
   Apple (that needs a paid Apple Developer account), so macOS asks once.
   After that it opens normally, like any other app.

Works on Apple silicon and Intel Macs, macOS 12 or newer.

## Build from source (developers)

1. Clone this repo, or download and unzip it.
2. In Terminal, go into the folder and run:
   `chmod +x Build-WireMirror.command && ./Build-WireMirror.command`
3. Wait for it to finish. It builds the app on your Mac, puts
   **WireMirror** in your Applications folder, and opens it.

You need Apple's free Command Line Tools for the build. If they are missing,
the build file asks macOS to install them. Finish that, then double-click
the build file again. Xcode also works and already includes them.

Releases are built by GitHub Actions: pushing a `v*` tag (or running the
Release workflow) builds the universal app on a Mac runner and publishes
the DMG and ZIP to the Releases page.

## Use with iPhone

1. Open WireMirror.
2. Plug the iPhone into the Mac with a data cable (not a charge-only cable).
3. Unlock the iPhone and tap **Trust** if it asks.
4. Allow **Camera** and **Microphone** when macOS asks. macOS treats the
   wired phone screen like a camera and its sound like a microphone.
   WireMirror only uses the phone you plug in.
5. Picture and sound start by themselves. The top bar shows the phone name,
   picture size, fps, and how long the session has run.

Controls: double-click or Full Screen button for full screen, volume slider
and Mute for phone sound, Always on Top keeps the window above other apps,
Rotate turns the picture if you turn the phone. Shortcuts: Control+Command+F
full screen, Command+T always on top, Command+R rotate, Command+Shift+M mute.

## Use with Android

1. Install scrcpy once in Terminal:
   `brew install scrcpy && brew install --cask android-platform-tools`
2. On the phone, turn on **USB debugging** in Developer options.
3. Plug in the cable, unlock the phone, tap **Allow** for this computer.
4. Open WireMirror and press **Android**.

## For long sessions (hours)

- Keep the Mac plugged into power.
- The cable charges the phone while mirroring, but a bright screen for hours
  makes heat. Lower phone brightness and take the case off if it gets hot.
- WireMirror stops the Mac from sleeping while mirroring, and reconnects by
  itself if the cable is unplugged and plugged back in.
- On iPhone, set Auto-Lock to Never if you do not want the phone screen to
  turn off: Settings > Display & Brightness > Auto-Lock.

## If something does not work

- **Black picture:** unlock the phone, tap Trust, close QuickTime, OBS, or
  other apps using the phone screen, then unplug and plug in again.
- **No phone found:** try another cable or USB port. Some cables only charge.
  Wait a few seconds after plugging in; macOS can be slow to show the phone.
- **No sound:** check the volume slider and Mute button, check Mac sound
  output, and allow Microphone for WireMirror in System Settings >
  Privacy & Security > Microphone.
- **Permission was denied:** turn on WireMirror in System Settings >
  Privacy & Security > Camera and > Microphone, then quit and reopen it.
- **Android stops:** unlock the phone before pressing Android, check USB
  debugging, and tap Allow on the phone. Sound needs Android 11 or newer.

## What is inside

- `Sources/main.swift` - the whole app, plain Swift, no extra packages.
- `Info.plist` - app name and the Camera/Microphone permission messages.
- `icon.svg` - app icon. The build file turns it into the Mac app icon.
- `Build-WireMirror.command` - one-click build and install from source.
- `scripts/build-app.sh` and `scripts/package-release.sh` - build the universal app and DMG used by GitHub Actions releases.

Nothing is recorded, nothing is uploaded, and no account is needed.
