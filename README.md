<h1 align="center">SoloDisplay</h1>

<p align="center">
  <em>Turn off the internal display without closing the lid</em>
  <br>
  <a href="https://solodisplay.app/">solodisplay.app</a>
</p>

<p align="center">
  <a href="https://github.com/fanckush/SoloDisplay/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/fanckush/SoloDisplay/actions/workflows/ci.yml/badge.svg"></a>
  <a href="https://github.com/fanckush/SoloDisplay/actions/workflows/ci.yml"><img alt="Test coverage" src="https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Ffanckush%2FSoloDisplay%2Fbadges%2Fcoverage.json"></a>
  <a href="https://github.com/fanckush/SoloDisplay/releases"><img alt="Release" src="https://img.shields.io/github/v/release/fanckush/SoloDisplay?include_prereleases&sort=semver"></a>
  <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/badge/License-GPLv3-blue.svg"></a>
  <img alt="Platform" src="https://img.shields.io/badge/macOS%2015%2B-Apple%20Silicon-black?logo=apple">
</p>

<p align="center">
  <img src="docs/assets/app-screenshot.webp" alt="The SoloDisplay menu bar panel, with All Monitors and External Only" width="600">
</p>


Windows has External Display only mode, macOS does not have this, this little app adds that functionality. SoloDisplay actually turns the internal panel off when an external monitor is connected. Simple as that.

## Installation

<p align="center">
  <a href="https://github.com/fanckush/SoloDisplay/releases/latest/download/SoloDisplay.dmg">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/assets/download-mac-dark.svg">
      <img alt="Download the macOS app" src="docs/assets/download-mac-light.svg" width="200">
    </picture>
  </a>
</p>

or 

```sh
brew install --cask fanckush/solodisplay/solodisplay
```

Either way, the app checks for new versions itself. You can also use **Check for Updates…** in
the menu.

## Usage

There are two choices:

- **All Monitors** keeps your laptop screen on.
- **External Only** turns it off whenever a monitor is connected, and back on when
  you unplug.

**Brightness Keys**
Brightness follows your cursor. The brightness keys change whichever screen the cursor is on:
point at your monitor to adjust it, or at the laptop screen to adjust that. Works on monitors
that support DDC and needs Accessibility permission.

**Sharp Text**
Sharp Text uses a matching hidden HiDPI mode when available, including at the monitor's native
resolution. It keeps the selected desktop size and refresh rate. With **Launch at Login** enabled,
SoloDisplay reapplies Sharp Text when you sign in.

**Input Detection (Experimental)**
It detects monitor input changes and internally turns off a monitor showing another computer.

**Hide Menu Bar Icon**
SoloDisplay keeps running with no icon in the menu bar. To get the menu back, open SoloDisplay
again from Spotlight or Finder. The icon also comes back on its own if something needs your
attention.

**Shortcuts and Spotlight**
"Toggle Arrangement" and "Set Arrangement" are available in the Shortcuts app and Spotlight.
Add one to a shortcut and give it a keyboard shortcut to switch modes from the keyboard.

## Build from source

Requires Xcode with Swift 6.3. The app runs on macOS 15+ on Apple Silicon. The Swift package
has no external dependencies. The app adds [Sparkle](https://sparkle-project.org)
for updates, which Xcode fetches on first build.

```sh
swift build
swift test
swift run solodisplay-lab observe   # read-only; reports displays/session/lid state
swift run solodisplay-lab modes     # read-only; whether each monitor can render its size at 2x

open SoloDisplay.xcodeproj           # Scheme "SoloDisplay" then Run
```

Account-independent app tests (ad-hoc signed):

```sh
xcodebuild -project SoloDisplay.xcodeproj -scheme SoloDisplay -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  test -only-testing:SoloDisplayTests
```

## Support

SoloDisplay is free. If it's useful to you, you can support it on
[GitHub Sponsors](https://github.com/sponsors/fanckush).

## Credits

- [RonaldPark89/InternalDisplayOff](https://github.com/RonaldPark89/InternalDisplayOff),
  reference for the disable technique.
- [BetterDisplay](https://github.com/waydabber/BetterDisplay), prior art that
  proved the feature is possible.

## License

[GPL-3.0-or-later](LICENSE). SoloDisplay is free and open. If you distribute a
modified version, it has to stay free and open too.
