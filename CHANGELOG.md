# Changelog

## 1.3

- App taps are built and taken down in the background, so the panel never stutters when an app starts or stops playing. A tap that is no longer wanted by the time it is ready is dropped.
- Launch at Login is no longer turned on by itself at first launch: it is the menu item's to choose.

## 1.2

- Logic Pro (Creator Studio included), MainStage, GarageBand and other music apps (Ableton Live, Pro Tools, Cubase, Reaper, Bitwig, Studio One…) are never tapped or listed: their sound goes straight to the audio interface with no added delay, and Levels never sits between them and the device. Any other app can be bypassed from its row's right-click menu; Settings lists them and takes them back.
- The device rows open the device menu from anywhere, the name included, not just from the chevrons. The microphone's mute button keeps its own click.

- The menu bar icon can be moved with ⌘-drag, like other menu bar items, and keeps its place across launches. Clicks on the icon were all taken before the button saw them, ⌘-clicks included, so the drag never started; ⌘-clicks now go to the button.

## 1.1

- The menu bar icon is the system Sound menu's speaker and never changes, so the panel never moves.
- The speaker glyph in the sliders never moves: its three waves light up with the level, as in Control Center. Muted, it sits in the middle of the knob.
- Changing an app's volume no longer makes the sound jump: apps are tapped at 100% when they start playing, the gain glides sample by sample, and rebuilt taps cross-fade.
- Rows keep their place while the panel is open; the slider knob no longer jumps when grabbed off-centre.

## 1.0

- First version: output and input device selection, output volume, microphone level and mute (⌃⌥⌘M), and per-app volume, mute and output through Core Audio process taps.
- The app list can be hidden; apps whose settings were changed always stay visible.
- Optional boost up to 200% with a soft limiter.
