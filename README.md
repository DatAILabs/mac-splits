# Splits

Window management for macOS: snap zones, a window switcher, an optional infinite row of windows, and sharing part of a screen on a call. Layouts are remembered per display and per Space.

Splits runs from the menu bar. It moves other apps' windows through the Accessibility API.

![An infinite row of windows on an ultrawide display, with its position bar along the bottom](docs/images/infinite-row.png)

## Features

**Snap zones.** Hold Shift while dragging a window to see the display's zones, then drop to snap. Hover a border between two zones to take both. Choose or edit a layout from the menu bar icon or with Control+Option+Shift+Z.

![The zones of a four-column layout, with the middle-left zone highlighted](docs/images/zone-picker.png)

**Window switcher.** Option+Tab. Each display shows its windows grouped by Space, one entry per window, across every Space. Release Option to go to the selected window. Type to search; the backtick key flips to a single strip.

**Infinite mode.** Control+Option+S turns a display's windows into one horizontal row that scrolls without limit. Every window is the full height of the display; only the width differs. Push the mouse against the display's outer edge, or use Control+Option+Left and Right. Shift-drag a window to choose where it joins the row, and tap 1, 2, 3 or 4 to give it 25, 50, 75 or 100% of the width. A bar along the bottom shows your place.

**Share a zone.** Control+Option+Shift+X, then click the area to share. Splits shows a live copy of it in a window; share that window in your call app. A dashed outline marks the area on screen. On a display in infinite mode the choices are its visible columns, named after their apps.

![Choosing a column to share, each labelled with its app](docs/images/share-picker.png)

![The shared area outlined, with a note saying which window to pick in the call](docs/images/share-outline.png)

**Named Spaces.** macOS cannot name Spaces. "Name this Space" in the menu does, and the switcher uses the names.

**Remembered layouts.** Window positions are saved for each set of connected displays and restored when that set returns.

**Windows back on their desktops after an unplug or a replug.** Splits remembers which desktop each window belongs on, by the desktop's name: the desktop you last put it on yourself. Unplugging a display merges its first desktop into another one, windows and all, and plugging it back in can leave some windows behind. When windows are away from their desktop, Splits offers "Put Windows Back" in the menu. It uses the desktop of their name, or adds one with Mission Control when there is none, then drags each window there with Control+Arrow, or moves it across to the display that desktop is on. The pointer moves on its own for a few seconds per window; touching the keyboard, pointer or trackpad stops it and takes you back to the desktop you were on once you let go of any button or Shift, Option or Command key, unless you switch desktops yourself. Minimised windows and windows of a hidden app are left where they are. "Put windows back on their desktops without asking" in Settings, Displays, does this after every display change and whenever Splits sees a window away, but only once the keyboard, pointer and trackpad have been left alone for two minutes, so never while you work (nor while the screen is locked, when nothing can be moved), and removes a desktop it added once a display brings back its own desktop of that name and the added one is empty. With it on, Splits also keeps an empty desktop first on each external display: whenever the first desktop there holds windows, it adds a desktop on the built-in display with Mission Control's "+" and drags it to the front of that display, so an unplug, which merges an external display's first desktop into the laptop's, takes nothing with it. It also learns which screen you keep each named desktop on, for each set of screens, and when a display change leaves one on another screen (a desktop added on the laptop while a display was away stays there at the replug) it drags it back to the end of that screen in Mission Control, while you are not on it. Neither of these happens while "Automatically rearrange Spaces based on most recent use" is on or the displays share their Spaces. A window left wholly off every screen, which makes Mission Control shrink every window of its desktop to specks, is brought onto its desktop's screen when that desktop shows, and goes back where it was at the replug unless you moved it; tiny helper windows apps keep off screen are left alone, and nothing is moved while the displays share their Spaces. That setting is experimental and off by default: the removal clicks a close button in Mission Control, found from a picture of the screen (Splits' Screen Recording permission), and stops if the desktop bar moves between two pictures; should it ever close the wrong desktop, it says so and removes no more until the setting is turned off and on again.

Shortcuts, spacing and the snap modifier are in Settings.

## Install

Requires macOS 26 or later.

### From a release

Download `Splits-<version>.dmg` from the [latest release](https://github.com/datailabs/mac-splits/releases/latest), open it, drag Splits into Applications and open it from there. Releases are signed with a Developer ID certificate and notarised by Apple, so macOS only asks once whether to open an app downloaded from the internet. The `.zip` beside the disk image is the file installed copies update from.

### From source

A copy you build yourself needs no Apple developer account. Needs the Swift toolchain from the Command Line Tools. Xcode is not needed.

```bash
scripts/make-signing-cert.sh   # once: a local signing certificate, so permissions survive rebuilds
scripts/build-app.sh           # builds build/Splits.app
scripts/install.sh             # copies it to /Applications and starts it
```

Always build with a certificate: the Splits Dev one, or a Developer ID certificate, which `build-app.sh` prefers when your keychain has one. It gives every build the same identity, so the Accessibility grant you make once survives rebuilds and updates. An ad hoc signature makes macOS treat each build as a new app, and the permissions stop matching even though they show as on.

### Permissions and settings

Grant Accessibility under System Settings, Privacy and Security. Screen Recording is optional: it adds window titles from other Spaces to the switcher, and is required to share a zone.

To keep Spaces in a fixed order, turn off "Automatically rearrange Spaces based on most recent use" in System Settings, Desktop and Dock.

## Updating

A downloaded copy of Splits checks for updates daily. An update found by the daily check waits in the menu as "Update to x.y.z…" until you choose it; "Install Updates Automatically" in the menu installs them without asking, and "Check for Updates Automatically" turns the daily check on or off. "Check for Updates…" does it on demand. A copy built from source updates with `scripts/update.sh`, which pulls, rebuilds, reinstalls into /Applications and restarts.

## Develop

```bash
scripts/test.sh
```

Tests run inside the binary against throwaway databases. State lives in SQLite under `~/Library/Application Support/Splits/`.

Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). Splits is released under the [Apache License 2.0](LICENSE).

## Diagnostics

Splits keeps a rolling record of what it does to windows (moves, desktop changes, drags, timings, and once a minute how much of the Mac it and the window server are using) in `~/Library/Logs/Splits/latest.txt`, rewritten every few seconds. It holds app names and window numbers, never window titles, and stays on your Mac. "Save Diagnostics…" in the menu writes a dated copy; attach one to a bug report.

## Limits

- macOS has no interface for moving another app's window to another Space. Restoring merged desktops drags each window instead, so it needs the system shortcuts "Move left a space" and "Move right a space" left on Control+Arrow. A carried window passes full-screen Spaces by, so they are not counted.
- Mission Control's "+" was measured on a 1728 by 1117 built-in display, so a desktop is added only on a display of that size; on others, restoring merged desktops only uses desktops that already have the right names. Removing an added desktop finds it from a picture, on any display.
- Infinite mode does not start in a full-screen app.
- Space handling uses private macOS interfaces that can change between releases. Where they fail, each display is treated as one Space.

## Support

Splits is free and open source. If it is useful to you, you can support it with a tip on [Ko-fi](https://ko-fi.com/datailabs).
