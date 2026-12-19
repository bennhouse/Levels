<p align="center">
  <img src="Resources/icon-preview.png" width="128" alt="Levels icon">
</p>

<h1 align="center">Levels</h1>

<p align="center"><b>Status:</b> Stable · part of <a href="https://github.com/bennhouse">Selfmade Utilities</a></p>

<p align="center">
  A volume mixer for the macOS menu bar:<br>
  your output and input devices, and a volume, mute and output for every app.
</p>

<p align="center">
  <img src="Resources/panel-light.png" width="298" alt="Levels panel in light mode">
  &nbsp;
  <img src="Resources/panel-dark.png" width="298" alt="Levels panel in dark mode">
</p>

Levels lives in the menu bar. Its panel looks and behaves like Control Center on macOS 15, with the same material, sliders and metrics as ScreenControl. It gives you:

- **Output and input devices.** Switch devices in two clicks, set the output volume and the microphone level, and mute the microphone with one click or a shortcut.
- **Per-app volume.** Every app that plays sound gets a slider from 0 to 100% (up to 200% with boost), a mute button and its own output device.
- **Equalizer.** A three-band equalizer for everything you hear, saved for each output device.

It is a small native app (Swift, AppKit and SwiftUI). It uses Core Audio process taps, so it needs no audio driver (there is an [optional one](#levels-device-optional-driver) for instruments). It makes no network connections.

## Features

### Output

- The section is titled with the current output device. The ⌃⌄ button next to it lists every output device, with a check mark on the current one. Choosing a device also moves system sounds to it, as Control Center does.
- The slider sets the device's volume and follows the volume keys while the panel is open.
- Some devices have no volume control that macOS can set: HDMI and DisplayPort monitors, and many USB audio interfaces. For those the slider is greyed out, as in the system menu, and you use the device's own control.

### Input

- The section is titled with the current input device. The ⌃⌄ button lists every input device.
- The slider sets the microphone level.
- **Mute Microphone:** the microphone button, or <kbd>⌃</kbd><kbd>⌥</kbd><kbd>⌘</kbd><kbd>M</kbd> from anywhere. The button turns red while the microphone is muted.
  - Levels uses the device's own mute when it has one. For a microphone without one, it sets the level to 0, and unmuting puts the earlier level back.
  - You can change the shortcut in Settings. Levels registers it exclusively, so while Levels runs the keys go to the microphone, ahead of other apps.

### Apps

Every app that is playing sound, or that played in the last 30 seconds, has a row:

- **Slider:** the app's volume, 0–100%. The speaker glyph never moves: its three waves light up with the level, as in Control Center. It glides to each new level instead of jumping, and grabbing the knob off-centre doesn't move it. With **Allow boost up to 200%** turned on in Settings, the slider goes up to 200%. Loud peaks are then softened, not clipped. The slider sticks briefly at 100%, so the default is easy to find again.
- **Mute:** the speaker button.
- **Output:** the device button sends the app to another output, for example music on the speakers and a call on headphones. **Same as System Output** goes back to following the system. If the chosen device is disconnected, the app plays on the system output until the device comes back.
- **Reset:** right-click a row and choose **Reset Volume and Output**. To reset every app, right-click the menu bar icon.

Apps that play from helper processes appear once, under the app's own name and icon. This covers Safari and Safari web apps, Chrome and other Chromium browsers, and Electron apps. Background parts of macOS, such as the volume feedback sound and the charging chime, are not listed.

**Hiding the mixer.** The chevron next to **Apps** shows or hides the apps that are at their default settings.

- **Changed apps are always visible.** An app whose volume, mute or output you have changed stays in the panel whether the list is expanded or not.
- **While hidden,** the chevron shows how many apps are hidden.
- The choice is remembered.

Settings are remembered for each app and come back the next time it plays.

**Rows stay put while the panel is open.** Changing an app doesn't move its row, and an app that stops playing or that you reset stays in place. Next time the panel opens, changed apps come first, then the others, by name.

### Equalizer

**EQ** at the bottom right of the panel opens the equalizer above it. The panel grows to make room. It is CD's equalizer:

- **Bass** (shelf at 105 Hz), **Body** (bell at 500 Hz) and **Presence** (shelf at 5 kHz), ±6 dB each. Drag a knob right or up to turn it clockwise, hold <kbd>⌥</kbd> to turn it slowly, scroll over it, or double-click it to go back to 0 dB. Turning a knob while the equalizer is off turns it on.
- **Level trim.** Boosts lower the overall level by the response's highest point, so nothing clips. The trim shows next to the switch.
- **Per device.** Each output device keeps its own on/off state and bands. Switching the output brings back that device's settings. A device starts with the equalizer off.
- **No added delay.** The filters are biquads (IIR) and run inside each app's tap, before its volume. Changes glide over about 30 ms, so they never click. Off or flat, the sound is untouched, bit for bit.
- **EQ** is lit in the accent colour while the equalizer changes the sound.

The equalizer needs the System Audio Recording permission, like app volumes. Excluded apps go through it only while it changes the sound on their device (see below). System sounds that have no app behind them are not equalized.

### Excluded apps

Right-click the menu bar icon and open **Excluded Apps**. Checked apps bypass Levels: they are never tapped or listed, and their sound goes straight to their device with no added delay. Uncheck an app to bring it back.

- The list shows the apps playing sound, the apps you excluded, and the music apps excluded by default if they are installed: Logic Pro, MainStage, GarageBand, Ableton Live, Pro Tools, Cubase, Reaper, Bitwig, Studio One and others. **Lume** starts checked.
- **With the equalizer on.** While the equalizer changes the sound on a device, excluded apps playing on that device are tapped too, on the device they chose. A tap adds delay: about 26 ms on a Scarlett Solo and 28 ms on a MacBook Pro's speakers, about 45 ms on other devices (see Cost below). On Bluetooth headphones it has not been measured yet. Turn the equalizer off, or set it flat, and they go back to direct within a moment.

### Levels device (optional driver)

For an instrument played through an app (an amp simulator, a synth), 26 ms is too much. The optional Levels driver adds an output device named **Levels**: choose it as the output in the app, keep your interface as its input, and Levels plays it on the system output (or, while the system output is Levels itself, the last other one) with that device's equalizer, about 4 ms later. Measured with a test tone on a Scarlett Solo at 48 kHz: 3.5 to 4.2 ms, steady for a minute, with no gaps.

- Install it with `scripts/install-driver.sh`, remove it with `scripts/uninstall-driver.sh`. Both ask for your password (the driver goes in `/Library/Audio/Plug-Ins/HAL`) and restart Core Audio, so every app's sound stops for a moment.
- Levels needs the microphone permission to read the Levels device: macOS counts it as a microphone because it has an input. No microphone is used.
- The app may add a buffer of its own when its input and output are different devices.
- Apps only use it when you choose it. Making Levels the system output, with the volume keys passed on to the real device, is not done yet.

### Menu bar

- The icon is the speaker of the system Sound menu. It never changes, so it never changes width and the panel always opens in the same place.
- Click the icon to open the panel. Press <kbd>Esc</kbd> or click outside it to close it.
- At the bottom of the panel, the gear opens Levels Settings and the speaker opens System Settings › Sound.
- Right-click the icon for **Mute Microphone**, **Reset All App Volumes**, **Excluded Apps**, **Launch at Login** (on by default), **Settings…** and **Quit**.

## Permission

The first time you change an app's volume, macOS asks to allow Levels to record system audio. This is how process taps work: Levels takes the app's sound, changes its level and plays it on the output. Nothing is recorded or saved.

If you deny it, the panel says so and links to **System Settings › Privacy & Security › Screen & System Audio Recording**. Device volumes and the microphone don't need the permission.

With the Levels driver installed, Levels also asks for the microphone, to read what apps play to the Levels device (see above).

## Requirements

- macOS 15 Sequoia or later. Process taps first appeared in macOS 14.2, and Levels is built for 15.

## Installation

### Download

1. Download `Levels-1.4.dmg` from [Releases](../../releases) and drag Levels to Applications.
2. Levels is not notarized, so macOS blocks it the first time. Open System Settings › Privacy & Security, scroll down and click **Open Anyway**. You can also clear the quarantine flag from Terminal:
   ```sh
   xattr -dr com.apple.quarantine /Applications/Levels.app
   ```

### Build from source

You need the Xcode command line tools (`xcode-select --install`), but not Xcode itself.

```sh
git clone https://github.com/bennhouse/Levels.git
cd Levels
scripts/setup-signing.sh
scripts/build-app.sh
```

`setup-signing.sh` creates a local, self-signed code signing identity in `signing/`, which is not in the repository. Every build is signed with it, so macOS keeps the System Audio Recording permission across rebuilds. `build-app.sh` builds a release binary with SwiftPM, assembles and signs `Levels.app`, installs it in `/Applications` (replacing the copy there) and launches it.

Options:

- `NO_INSTALL=1 scripts/build-app.sh` only builds `build/Levels.app`.
- `UNIVERSAL=1 scripts/build-app.sh` builds for Apple silicon and Intel.
- `ADHOC=1 scripts/build-app.sh` signs ad hoc instead. macOS then asks for the permission again after every build.
- `scripts/make-dmg.sh` builds the universal installer, `build/Levels-<version>.dmg`, without installing anything.

## How it works

| Feature | How it works |
| --- | --- |
| App list | Core Audio's process objects (`kAudioHardwarePropertyProcessObjectList`), each with its "running output" flag. Helper processes are grouped under the app responsible for them. |
| App volume, mute | A private process tap (`CATapDescription`, muted while tapped) on the app's processes, read through a private aggregate device clocked by the output device. The aggregate's IOProc applies the equalizer and the gain and puts the result in a ring buffer; an IOProc of Levels on the output device itself plays it. That holds for built-in and USB devices; on others (HDMI displays, Bluetooth, AirPlay, virtual devices) the aggregate plays it as its own output. The gain glides sample by sample (12 ms time constant), so changes never click or step. |
| App output | The same, with the chosen output instead of the system's. The app's stereo goes to the device's stereo pair (System Settings › Sound › Configure Speakers). |
| Equalizer | CD's three biquad filters and level trim, run in every tap's IOProc on the app's left and right, before the gain. The targets are atomics, one set per output device. The audio thread glides to them. Excluded apps are tapped for it only while it is active on their device (`kAudioProcessPropertyDevices` gives that device). |
| Device volume, mute | The HAL's virtual main volume and mute properties, the ones the volume keys use. |
| Permission | The TCC service for system audio recording, checked and requested through the TCC framework. |
| Panel | ScreenControl's window, material, slider and animations: a non-activating panel 2 pt under the menu bar, faded out over 0.22 s on close. |

**When an app is tapped.** An app gets its tap as soon as it starts playing, at 100%. Taking over an app's sound leaves a gap of a few milliseconds: macOS mutes the original at once, and the copy through Levels arrives a little later. Doing it when playback starts means a later volume change only changes a number, and the sound doesn't jump. An app at the default settings loses its tap 30 seconds after it goes quiet. Apps you have changed keep theirs. When a tap has to be rebuilt (a browser starts a new helper process, the output changes), the old and new taps cross-fade. Before the permission is granted, apps at the default settings are never tapped.

**Cost.** A tapped app adds about 26 ms of latency on a Scarlett Solo at 48 kHz, measured from the time stamps of the tap's input to those of the device's output (the tap test logs each part): the tap's sound is about 1,040 frames old when it arrives, it waits 64 in the ring buffer, and the device plays it 138 ahead. The first part is set by macOS, whatever the buffer size or the device: the aggregate device a tap is read through has a safety offset of about 975 frames on its input. On a MacBook Pro's speakers it is about 27.5 ms. Levels used to play through the aggregate's output too, which has the same safety offset again; that was about 45 ms in all, and it still is on devices other than built-in and USB. On an HDMI display the device's time stamps jumped against the aggregate's and the ring buffer ran dry every second or two, so those devices keep the old path; Bluetooth headphones have not been tried. `LEVELS_DIRECT=1` or `0` forces one path, for tests. Buffers are 64 frames; 32 would save another 1.5 ms but make the device run that small for every app. The ring buffer starts with no margin and doubles one (from 32 frames) each time the tap's thread comes late; under full CPU load it never did. The work per buffer is one multiplication per sample.

**Levels driver.** `Driver/LevelsDriver.c` is an Audio Server plug-in written from `AudioServerPlugIn.h`. Its one device loops its output back to its input through a ring buffer indexed by sample time, with no safety offsets. Levels reads that input, runs the equalizer, and plays it on the output device through a small ring buffer of its own (32-frame buffers). The driver's clock follows the output device: twice a second Levels measures that device's rate from its time stamps and sets it in the driver's custom property `lvrt`, nudged so its own ring buffer stays a few frames above empty. The driver's property `lvdg` reports its IO counters, for tests.

**If Levels quits,** it removes its taps and aggregate devices. Both are private to Levels, which Core Audio documents as tied to the process that created them, so a crash should leave every app playing normally too.

## Limitations

- **No software master volume.** For devices without a volume control (HDMI, DisplayPort, many USB interfaces), the output slider is disabled, and the volume keys behave as macOS makes them behave.
- **No AirPods noise control.** Reading or changing an AirPods listening mode goes through the Bluetooth daemon, which answers only apps carrying Apple's private entitlements (`com.apple.bluetooth.system`, `com.apple.AudioAccessoryServices`). A locally signed app can't carry them. IOBluetooth's `setListeningMode:` is there, but from an app it only changes a local copy, and nothing reaches the AirPods.
- **Stereo.** Taps take each app's stereo mix. A surround app played through Levels is mixed down to two channels.
- **Private interfaces.** Checking and requesting the permission uses the TCC framework, and grouping helper processes uses `responsibility_get_pid_responsible_for_pid`. Both are looked up at run time. If a future macOS version removes one, Levels assumes the permission can be asked for, or lists helpers under their own names.

## Development

```
Sources/Levels/
  AppDelegate.swift          status item, panel, context menu, login item
  Audio/                     HAL helpers, devices, process list and app grouping, taps, mixer, permission
  System/                    hot keys, shortcuts, the microphone shortcut
  UI/                        panel view, controls, material, window, menu bar icon, Settings
scripts/
  setup-signing.sh           local signing identity (once)
  build-app.sh               build, sign, install
  make-dmg.sh                universal installer (DMG)
  make-dmg-background.swift  draws the installer window's background
  make-icon.swift            draws the app icon (generated by the suite's IconKit)
```

Development aids:

| Command | What it does |
| --- | --- |
| `open -n Levels.app --args --driver-test 10` | Plays a quiet tone to the Levels device and runs the loop from it to the output (`LEVELS_OUTPUT` uid, or the system output) for 10 seconds. It writes the delay in parts, the driver's clock against the nominal rate, the driver's IO counters and the levels to `~/Library/Logs/Levels-driver-test.log`, then checks the level comes through unchanged with no gaps. |
| `scripts/build-driver.sh` | Runs the driver's C tests (`Driver/Tests`) and builds `build/LevelsDriver.driver`. |
| `open -n Levels.app --args --tap-test afplay 0.25 4` | Taps every process named `afplay` at 25% for 4 seconds. It writes the tap format, the delay (in parts) and peak levels in and out to `~/Library/Logs/Levels-tap-test.log`, then checks that the output is 25% of the input. Run it from the app bundle, so the permission belongs to Levels. |
| `open -a Levels --env LEVELS_METER_LOG=/path/log` | Once a second, appends every app, its settings and its tap's levels to the log. |
| `open -a Levels --env LEVELS_OPEN_PANEL=1 --env LEVELS_EQ_ANIMATION_LOG=/path/log` | Opens the panel, then opens and closes the equalizer, logging the window's height every 10 ms and the equalizer's height as SwiftUI draws it. With `LEVELS_EQ_REAL_CLOSE=1` it turns the equalizer on first and off before closing (`LEVELS_EQ_OFF_AT`, seconds after launch plus the delay, default 2.6). Restores nothing: the equalizer stays off. |
| `open -a Levels --env LEVELS_OPEN_PANEL=1` | Opens the panel at launch (`LEVELS_APPEARANCE=dark` for dark mode). |
| `Levels --snapshot out.png [--dark] [--collapsed] [--many] [--volume <0…1>]` | Renders the panel with sample data. |
| `Levels --selftest-rows` | Checks that rows keep their place while the panel is open, and the order the next time it opens. |

## License

[MIT](LICENSE)

Levels is not affiliated with or endorsed by Apple. macOS is a trademark of Apple Inc.
