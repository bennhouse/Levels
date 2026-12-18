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

It is a small native app (Swift, AppKit and SwiftUI). It uses Core Audio process taps, so no audio driver is installed. It makes no network connections.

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

### Menu bar

- The icon is the speaker of the system Sound menu. It never changes, so it never changes width and the panel always opens in the same place.
- Click the icon to open the panel. Press <kbd>Esc</kbd> or click outside it to close it.
- At the bottom of the panel, the gear opens Levels Settings and the speaker opens System Settings › Sound.
- Right-click the icon for **Mute Microphone**, **Reset All App Volumes**, **Launch at Login** (on by default), **Settings…** and **Quit**.

## Permission

The first time you change an app's volume, macOS asks to allow Levels to record system audio. This is how process taps work: Levels takes the app's sound, changes its level and plays it on the output. Nothing is recorded or saved.

If you deny it, the panel says so and links to **System Settings › Privacy & Security › Screen & System Audio Recording**. Device volumes and the microphone don't need the permission.

## Requirements

- macOS 15 Sequoia or later. Process taps first appeared in macOS 14.2, and Levels is built for 15.

## Installation

### Download

1. Download `Levels-1.1.dmg` from [Releases](../../releases) and drag Levels to Applications.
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
| App volume, mute | A private process tap (`CATapDescription`, muted while tapped) on the app's processes, inside a private aggregate device with the output device. The aggregate's IOProc copies the tap to the output, times the gain. The gain glides sample by sample (12 ms time constant), so changes never click or step. |
| App output | The same aggregate device, built around the chosen output instead of the system's. The app's stereo goes to the device's stereo pair (System Settings › Sound › Configure Speakers). |
| Device volume, mute | The HAL's virtual main volume and mute properties, the ones the volume keys use. |
| Permission | The TCC service for system audio recording, checked and requested through the TCC framework. |
| Panel | ScreenControl's window, material, slider and animations: a non-activating panel 2 pt under the menu bar, faded out over 0.22 s on close. |

**When an app is tapped.** An app gets its tap as soon as it starts playing, at 100%. Taking over an app's sound leaves a gap of a few milliseconds: macOS mutes the original at once, and the copy through Levels arrives a little later. Doing it when playback starts means a later volume change only changes a number, and the sound doesn't jump. An app at the default settings loses its tap 30 seconds after it goes quiet. Apps you have changed keep theirs. When a tap has to be rebuilt (a browser starts a new helper process, the output changes), the old and new taps cross-fade. Before the permission is granted, apps at the default settings are never tapped.

**Cost.** A tapped app adds about 25 ms of latency: 128-frame buffers plus the output device's safety offsets. On a USB interface such as a Scarlett, the safety offsets are most of that. That is below what you notice as a lip-sync error. The work per buffer is one multiplication per sample.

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
| `open -n Levels.app --args --tap-test afplay 0.25 4` | Taps every process named `afplay` at 25% for 4 seconds. It writes the tap format, latency and peak levels in and out to `~/Library/Logs/Levels-tap-test.log`, then checks that the output is 25% of the input. Run it from the app bundle, so the permission belongs to Levels. |
| `open -a Levels --env LEVELS_METER_LOG=/path/log` | Once a second, appends every app, its settings and its tap's levels to the log. |
| `open -a Levels --env LEVELS_OPEN_PANEL=1` | Opens the panel at launch (`LEVELS_APPEARANCE=dark` for dark mode). |
| `Levels --snapshot out.png [--dark] [--collapsed] [--many] [--volume <0…1>]` | Renders the panel with sample data. |
| `Levels --selftest-rows` | Checks that rows keep their place while the panel is open, and the order the next time it opens. |

## License

[MIT](LICENSE)

Levels is not affiliated with or endorsed by Apple. macOS is a trademark of Apple Inc.
