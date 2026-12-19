# Changelog

## 1.4

- **Equalizer.** "EQ" at the bottom right of the panel opens CD's equalizer: three knobs (Bass, Body, Presence), an on/off switch and a level trim that keeps boosts from clipping. It works on every app's sound and its filters add no delay. Each output device keeps its own settings, on or off, and they come back when you switch to it. It starts off.
- Panel content hangs from the top and the window clips it. A taller content no longer forces the window to its new height ahead of the resize animation, so opening and closing the equalizer slide together with the window. The panel's content view has a top-left origin, so the content never moves when it grows: opening the equalizer no longer makes the whole panel jump down for a frame. The content hangs in a view of fixed height, so nothing in AppKit resizes under SwiftUI's animation, and the window starts resizing in the same pass as the content. Closing glides in one movement: while the equalizer closes, the window follows the height SwiftUI draws, once per screen refresh, instead of running its own animation. That one ran ahead of the content, and its bottom edge, moving in steps, cut into the EQ button, which seemed to hop up. Updates arriving while the panel is already resizing no longer restart its animation. The EQ label is dimmed with an opacity rather than a fainter colour: when the pointer left it halfway through the closing, the colour change redrew the text at its final place, ahead of the rest.
- **Excluded Apps.** Right-click the menu bar icon to get a checklist of apps that bypass Levels. Checked apps play straight to their device, with no added delay. The list has the apps playing sound, the music apps that are excluded by default (Logic Pro, MainStage, GarageBand, Ableton Live…) if installed, and the apps you excluded. Lume starts checked.
- While the equalizer changes the sound on a device, excluded apps playing there go through it too. That costs them the delay of a tap. With the equalizer off or flat they go back to direct.
- **Shorter delay for every tapped app on built-in and USB devices: about 26 ms instead of 45 ms** (Scarlett Solo, 48 kHz; 27.5 ms on a MacBook Pro's speakers). Other devices (HDMI displays, Bluetooth…) keep the old path and its 45 ms: on an HDMI display the new one ran dry every second or two. The tap's sound now goes through a ring buffer to an IOProc of Levels on the output device itself, instead of through the aggregate device's output, whose safety offset alone was about 20 ms. Buffers are 64 frames instead of 128. The ring buffer keeps no margin unless the tap's thread comes late; the meter log counts the times it did.

- **Levels driver (optional).** `scripts/install-driver.sh` adds an output device named Levels. Choose it as the output in an app (an amp simulator, say) and Levels plays it on your output with the equalizer, about 4 ms later instead of 26. Levels asks for the microphone permission to read it.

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
