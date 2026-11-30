# DimMachine

A tiny macOS menu bar app that dims and warms your screens at sunset. Built because I wanted my external monitors dark at night and found the existing apps bloated.

- About 9 MB of RAM, 0% CPU when idle. One timer, no polling.
- Brightness for **external monitors** over DDC (Apple Silicon).
- Warm color (blue light reduction) on **all** displays, like f.lux.
- Dims at sunset, restores at sunrise, or at times you pick.

## Use

- **Left click:** brightness slider and warmth slider.
- **Right click:** night dimming on/off, auto schedule, dim and restore times, night brightness, night warmth, launch at login, rescan displays, quit.

The sliders edit the night values while night mode is on, and the day values otherwise.

## Install

Needs macOS 13+, an Apple Silicon Mac, and Xcode command line tools (`xcode-select --install`).

```
git clone https://github.com/dssdave/DimMachine.git
cd DimMachine
./build.sh
```

The app lands in `~/Applications/DimMachine.app`. Tick "Launch at Login" in the right-click menu.

## Set your location (for sunrise and sunset)

Nothing is sent anywhere. Set your coordinates once:

```
defaults write co.getcashflow.dimmachine lat -float 40.7
defaults write co.getcashflow.dimmachine lon -float -74.0
```

Without it, "Sunset" falls back to 7 PM and "Sunrise" to 7 AM.

## Notes

- Your monitor must have DDC/CI enabled (check its on-screen menu). Some docks and adapters block DDC.
- The built-in display gets warmth only, not brightness (macOS already handles that).
- Brightness uses the private IOAVService API, the same approach as m1ddc. It can break in a future macOS release.
- Quitting DimMachine restores normal color. Don't run it alongside f.lux or Night Shift warmth.

## License

MIT
