# DimMachine

A tiny macOS menu bar app that dims and warms your screens at sunset. Built because I wanted my external monitors dark at night and found the existing apps bloated.

- About 30 MB of memory (Activity Monitor), 0% CPU when idle. One timer set for the next change, no polling (a once-a-minute step only while fading).
- Brightness for **external monitors** over DDC (Apple Silicon). Monitors that ignore DDC brightness (LG UltraFine does) can be dimmed in software instead: turn it on per monitor under "Software dimming" in the right-click menu.
- Warm color (blue light reduction) on **all** displays, like f.lux.
- Dims at sunset, restores at sunrise, or at times you pick, with a gradual fade (default 45 min).
- Pause button (1 hour) for color-sensitive work.
- Optional bedtime step: even dimmer and warmer after a time you choose.

## Use

- **Left click:** brightness slider and warmth slider.
- **Right click:** night dimming on/off, pause for 1 hour, auto schedule, dim and restore times, fade duration, night brightness, night warmth, match warmth per display, bedtime step, software dimming per monitor, launch at login, rescan displays, quit.

The sliders edit the night values while night mode is on, and the day values otherwise.

## Install

Needs macOS 13+, an Apple Silicon Mac, and Xcode command line tools (`xcode-select --install`).

```
git clone https://github.com/dssdave/DimMachine.git
cd DimMachine
./build.sh
```

The app lands in `~/Applications/DimMachine.app`. Tick "Launch at Login" in the right-click menu.

## Location

DimMachine asks for macOS location permission once, only to calculate sunrise and sunset. It takes one approximate reading at launch and after wake, stores it on your Mac, and sends it nowhere. If you decline, "Sunset" falls back to 7 PM and "Sunrise" to 7 AM (or pick fixed times in the right-click menu).

## Releasing a signed build

`release.sh` builds a Developer ID signed, notarized zip. It needs your own `SIGN_ID`, and an App Store Connect API key (`ASC_KEY_PATH`, `ASC_KEY_ID`, `ASC_ISSUER`) for notarization.

## Notes

- Your monitor must have DDC/CI enabled (check its on-screen menu). Some docks and adapters block DDC.
- The built-in display gets warmth only, not brightness (macOS already handles that).
- Brightness uses the private IOAVService API, the same approach as m1ddc. It can break in a future macOS release.
- Quitting DimMachine restores normal color. Don't run it alongside f.lux or Night Shift warmth.

## License

MIT
