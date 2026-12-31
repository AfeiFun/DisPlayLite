# DisPlayLite

[简体中文](README.md)

<img src="docs/icon.png" width="88" align="right" />

> Control the volume and brightness of external displays from your Mac, including displays that **reject volume commands**.

## Why

When a Mac plays sound through an HDMI or DisplayPort display, the volume keys often stop working and the slider is greyed out.

Tools such as MonitorControl ask the display to change its own volume over DDC/CI. Some displays accept brightness commands but answer "unsupported" for volume. DisPlayLite adjusts the audio on the Mac before sending it, so the display does not need to cooperate.

## Features

- **Volume**: slider, keyboard volume keys and mute, remembered per device
- **Brightness**: real backlight control over DDC/CI; brightness keys act on the display under the pointer
- **Every display**: external, built-in and mirrored displays are all listed and update as you plug and unplug; pick which one plays sound from the menu
- **Fine steps**: hold Option + Shift for quarter steps
- **Repair Sound**: brings the sound back automatically when a display goes silent after plugging or waking, without touching the picture. If that is not enough it switches the refresh rate, which blacks out the screen for a second or two; that step can be kept manual
- **No driver**: uses the built-in Core Audio process tap instead of a virtual sound card
- **Stays out of the way**: volume keys are left to macOS when the output device has its own volume control

## Requirements

- Apple silicon Mac, macOS 14.2 or later
- Xcode (Swift 6 toolchain) to build from source

So far it has only been tested on an M2 Max running macOS 27.2 with a TCL R32U81. The interface is in Simplified Chinese only.

## Install

```bash
git clone https://github.com/AfeiFun/DisPlayLite.git
cd DisPlayLite
./build.sh
open /Applications/DisPlayLite.app
```

No signing certificate is required, but you may have to grant permissions again after each rebuild. If you have one, run `SIGN_IDENTITY="certificate name" ./build.sh`.

## Permissions

| Permission | Purpose |
|---|---|
| System Audio Recording | Intercepts audio headed for the display and changes its level. Processed in memory only, never saved or uploaded. The app contains no networking code |
| Accessibility | Receives the keyboard volume and brightness keys |

## Known limitations

- The display's own volume is the ceiling, so set it to the loudest level you need first
- With several displays connected, Repair Sound may leave another display without sound
- Repair Sound is unavailable on displays with a single refresh rate; reconnect the video cable instead
- No Intel support, and no software volume for aggregate devices
- Uses private APIs (`IOAVService`, TCC queries), so it cannot ship on the Mac App Store and may need changes after major macOS updates
- After a period of silence, the very start of the next sound may be cut off
- Volume keys stop working if another app intercepts them first, such as a tool that takes over headset remote buttons
- Do not run it alongside MonitorControl or BetterDisplay, which compete for the same keys

If audio misbehaves, quit DisPlayLite to restore the system's normal output.

## License

[MIT](LICENSE)
