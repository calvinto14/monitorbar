# MonitorBar

A lightweight native macOS Control Center utility for managing external DDC/CI monitors and the built-in Apple Silicon display.

![MonitorBar popover](screenshot.png)

## Features

- **Control Center Popover UI**: Frosted-glass popover with per-display cards, live resolution/refresh badges, and glowing pill sliders.
- **External Monitor Hardware Control (DDC/CI on Apple Silicon)**:
  - Hardware **Brightness** and **Volume** sliders (`IOAVServiceWriteI2C` / `IOAVServiceReadI2C`).
  - One-click **Input Source (KVM)** switching (`HDMI 1`, `HDMI 2`, `DP 1`, `DP 2`, `USB-C`).
- **Built-in Display Clamshell & Power Control**:
  - **Turn Off Display (True Off)**: Disables the built-in display pipeline via `CGSConfigureDisplayEnabled` while keeping the laptop lid open.
  - **Auto-Wake Safety Watchdog**: Filters out macOS WindowServer's headless fallback display (`unkn`/`virt`) and automatically wakes the built-in screen within ~0.1s if the external monitor is unplugged.
  - **Persistent Card & Emergency Shortcut**: Built-in display card stays visible when off; toggle anytime with **`⌃⌥⌘B`** or wake with the hardware **Brightness Up (`F2`)** key.
- **Night Shift & True Tone**:
  - Live **Night Shift** and **True Tone** toggles plus a Kelvin **Color Temperature** slider (`2700K–6000K`) via `CoreBrightness`.
- **Customizable Menu Bar Icon**: Switch between `Sliders`, `Monitor`, `Dual`, and `Sun` icons directly from the footer.

## Build & Install

```bash
swift build -c release
cp .build/release/MonitorBar MonitorBar.app/Contents/MacOS/MonitorBar
codesign --force --deep --sign - MonitorBar.app
cp -R MonitorBar.app /Applications/
```

## Credits

DDC/CI communication engine adapted from [MonitorControl](https://github.com/MonitorControl/MonitorControl) (MIT License).
