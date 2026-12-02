# Volume Mixer

A lightweight, native per-app volume mixer for macOS 27 that lives in your menu bar.

Built exclusively with Apple frameworks (native Core Audio process taps and real Liquid Glass), with zero third-party dependencies, no kernel extensions, and no virtual audio drivers to install or select.

<p align="center">
  <img src="docs/screenshot.png" alt="Volume Mixer panel on macOS 27" width="460" />
</p>

## Features

- **Per-app volume (0–200%)** with a soft-clipped boost zone above 100% and a haptic detent at unity.
- **Per-app mute and output routing**: send individual apps to any connected audio output device while everything else follows the system default.
- **System output control**: adjust master volume, mute, or switch the default output device inline.
- **Live stereo level meters**: active only while the panel is open.
- **Lightweight by design**: ~0% CPU with zero timers running when idle and every app is at 100%; audio is only tapped for apps that are actively adjusted, muted, rerouted, or being metered.
- **Safe teardown**: if you quit Volume Mixer, every process tap is released and all apps immediately return to normal audio.
- **Native macOS 27 Liquid Glass UI**: respects Reduce Transparency, Increase Contrast, Reduce Motion, Dynamic Type, and full keyboard/VoiceOver navigation.
- **Remembers your settings**: per-app volume, mute, and routing persist across launches, and **Open at Login** is built in.

## Requirements

- **macOS 27.0 or later**
- **Apple silicon** (`arm64`)

## Installation

1. Download the latest `Volume-Mixer-<version>-arm64.zip` from [Releases](https://github.com/Braylindorf/Mac-Volume-Mixer/releases).
2. Unzip it and move **Volume Mixer.app** to `/Applications`.
3. **Remove the macOS quarantine attribute** (required because releases are ad-hoc signed, not notarized through an Apple Developer account):

   ```sh
   xattr -dr com.apple.quarantine "/Applications/Volume Mixer.app"
   ```

4. Launch **Volume Mixer** from `/Applications` and click **Allow Audio Access** when prompted.

> **Why does macOS ask for System Audio Recording permission?**
> macOS gates Core Audio process taps behind the *System Audio Recording* privacy permission (`NSAudioCaptureUsageDescription`). Volume Mixer processes audio strictly locally in memory to apply volume, mute, and routing. Nothing is ever recorded to disk or sent over the network.
>
> Because builds are ad-hoc signed, macOS ties the permission to each exact binary signature, so updating to a new release will prompt you to re-enable access in **System Settings → Privacy & Security → Screen & System Audio Recording**.

## Controls & Shortcuts

| Action | Control |
| --- | --- |
| Toggle panel from anywhere | `⌥⌘M` (or click the menu bar icon) |
| Adjust master volume quickly | Scroll / two-finger swipe over the menu bar icon |
| Adjust any slider | Drag, or scroll over the slider |
| Reset an app to 100% | Double-click or `⌥`-click its slider (or press `Return` while focused) |
| Keyboard navigation | `Tab` to move focus, `←` / `→` (`↑` / `↓`) to nudge 5%, `⇧` + Arrow for 25% |
| Mute focused row | `M` |
| Close panel | `Esc` or click outside |
| Context menu (version, Launch at Login, Quit) | Right-click or Control-click the menu bar icon |

## How It Works

Volume Mixer uses macOS Core Audio **process taps** (`CATapDescription` / `AudioHardwareCreateProcessTap`):

- When every app is at 100%, unmuted, on the default output, and the panel is closed, no audio is intercepted.
- Adjusting an app creates a muted process tap for that app's audio processes and plays back the gain-adjusted copy through a private aggregate device (~26 ms latency).
- Returning a playing app to 100% holds it cleanly at unity gain until it goes quiet or stops, avoiding audible gaps or doubled audio on handoff.

## Building from Source

Requires **Xcode 27.2+** (Swift 6.2+) on macOS 27 (Apple silicon).

```sh
# Build the release .app bundle, versioned .zip, and SHA-256 checksum into dist/
Scripts/build-app.sh
```

Other useful development commands:

```sh
# Run the test suite
swift test

# Preview the Liquid Glass UI against sample data (no audio permission needed)
swift run MixerGallery

# Run the real Core Audio engine CLI probe
swift run MixerProbe help
```

You can optionally sign with your own certificate:

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" Scripts/build-app.sh
```

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
