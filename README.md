# StarPause for macOS

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift & SwiftUI](https://img.shields.io/badge/Swift-5.9%20%7C%20SwiftUI-F05138?logo=swift&logoColor=white)](https://swift.org)
[![0% Idle CPU](https://img.shields.io/badge/Idle%20CPU-0%25-34C759)](#features)
[![Zero Safari Extensions](https://img.shields.io/badge/Safari%20Extensions-Zero-007AFF)](#architecture--why-not-macos-screen-time-api)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Mindful screen-time blocker for macOS — pause before opening distracting websites in Safari and macOS apps, enforce daily limits and overnight schedules, and track active unlock sessions from a MacBook Notch Dynamic Island timer.

<p align="center">
  <img src="docs/screenshots/limits.png" alt="StarPause Limits view" width="46%" />
  &nbsp;&nbsp;
  <img src="docs/screenshots/schedules.png" alt="StarPause Schedules view" width="46%" />
</p>

## Features

- **Mindful pause before unlocking**: Intercepts blocked websites and macOS apps with a floating glass pause overlay and configurable countdown before you can choose a short unlock duration.
- **Daily limits by duration or opens**: Cap distracting websites and apps by minutes per day or number of opens, or set a `0` limit for always-blocked targets.
- **Overnight & daytime schedules**: Lock targets during wind-down hours or deep-work blocks with automatic overnight wraparound and 3-step confirmation friction to prevent impulsive weakening.
- **MacBook Notch Dynamic Island timer**: Displays a live countdown ring tucked seamlessly against the MacBook notch (automatically hidden in full-screen video) alongside a menu bar timer.
- **Zero Safari extensions**: Enforces website blocks cleanly at the system level via `/etc/hosts` and a lightweight root daemon (`starpause-daemon`), with zero browser extensions to maintain.
- **0% idle CPU & tiny footprint**: Pure native Swift/SwiftUI with event-driven monitoring and static materials — no Electron, no background polling loops.

## Architecture & Why Not macOS Screen Time API?

- **Why not Apple's `FamilyControls` / Screen Time API?** It requires a paid Apple Developer account and manual Apple entitlement approval, which prevents anyone from cloning and building an open-source macOS app locally.
- **Why not a Safari Extension?** Without Supervised MDM, browser extensions are trivial to toggle off in Safari Settings in two clicks.
- **How StarPause for macOS works instead:** A root `LaunchDaemon` (`starpause-daemon`) enforces atomic IPv4+IPv6 `/etc/hosts` blocks with conditional DNS flushes and a fail-closed heartbeat, paired with a lightweight SwiftUI `LaunchAgent` (`StarPause.app`) that handles `NSWorkspace` app monitoring, Safari Automation tab interception, the floating glass `NSPanel` pause overlay, and the MacBook Notch Dynamic Island countdown at ~0% idle CPU.

## Quick Install

Clone the repository and run the installer (builds release binaries, installs `StarPause.app` to `/Applications`, and registers the background LaunchDaemon):

```bash
git clone https://github.com/Romain-Jochum/starpause-mac.git
cd starpause-mac
sudo ./scripts/install.sh
```

## Uninstall

To cleanly stop the daemon, remove `/etc/hosts` entries managed by StarPause, and uninstall the app:

```bash
sudo ./scripts/uninstall.sh
```

## Setup Notes

- **Safari Automation permission**: On first launch, macOS will prompt you to allow StarPause to control Safari so it can detect blocked tabs and display the mindful pause overlay. You can manage this anytime in **System Settings → Privacy & Security → Automation**.
- **iCloud Private Relay**: Because StarPause blocks websites via `/etc/hosts`, disable **iCloud Private Relay** (or turn off "Limit IP Address Tracking" for your network) so Safari resolves domains locally through `/etc/hosts`.

## Shoutout & Credits

Huge thanks to the **StarPause** iOS/iPadOS team for the original inspiration and mindful-friction design philosophy that sparked this macOS app! If you want StarPause on your iPhone or iPad, check out the official [StarPause app on the App Store](https://apps.apple.com/app/starpause) and [starpause.app](https://starpause.app).

## License

This project is licensed under the [MIT License](LICENSE).
