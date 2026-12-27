# HoverShot

`HoverShot` is a macOS menu bar utility for floating screenshots and lightweight screen recording workflows.

[한국어 문서](README.ko.md)

It is a floating screenshot and recording workflow tool for:
- capture an area or a window
- keep shots floating above other apps
- annotate, search, copy, export, and organize shots
- record an area or a window
- trim recordings and export GIFs

## Requirements

- **macOS 14 (Sonoma)+** for area/window/timed screenshots, floating shots, annotations, and OCR search
- **macOS 15 (Sequoia)+** required for built-in screen recording (`SCRecordingOutput`), trimming, and GIF export

## Download

Download the latest packaged `.zip` from [GitHub Releases](https://github.com/hyeonse-swing/hovershot-macos/releases/latest).

## Features

- Area, window, and timed capture (with recapture last area)
- Floating shots with opacity, visibility mode, click-through, resize, fit-to-screen, and reset-size
- Shots browser with OCR, metadata editing, batch delete, and export actions
- Annotation tools: highlight, redaction, arrow, step, text
- Area and window recording (macOS 15+)
- Recordings browser with trim and GIF export
- Configurable global shortcuts from `Settings...`

## In this source build

- **Find Sensitive Text…** suggests opaque masks for email addresses, phone numbers and possible card numbers. Review the preview before applying. OCR can miss details. Applying masks clears searchable text. Use **Replace Original with Redacted Image** in More Actions to replace the stored original after reviewing the masks.
- Select two shots and choose **Compare Shots…** for a side-by-side view. Equal pixel dimensions also enable a difference image.
- **Storage…** shows image usage and previews recoverable cleanup. Automatic cleanup is off by default. See the [user guide](docs/user-guide.md) for exclusions and recovery.
- GIF export offers a size limit, target frame rate and estimated file size. Video trims use the chosen MOV or MP4 extension and replace the destination only after encoding succeeds.
- Window movement is saved in batches. If the original PNG is missing, select the shot and use **Show Original** to locate it.

CI targets Xcode 16.4 on macOS 15 with the macOS 15.5 SDK.

## 0.2.x usability improvements

- Search counts, clear-filter recovery, and helpful empty states
- Scrollable details at smaller window sizes and easier-to-reach shot actions
- Unsaved metadata preserved when switching items, searching, and refreshing
- Save confirmation on window close and app quit; failed annotation saves retain edits
- Shortcut capture stays inside Settings, with assignment feedback

## Quick Start

Run directly during development:

```bash
swift run HoverShotMac
```

Build a local app bundle:

```bash
./scripts/build-app-bundle.sh debug
open dist/HoverShot.app
```

Create a distributable app package:

```bash
./scripts/package-team-build.sh
```

Outputs:
- `dist/HoverShot.app`
- `dist/HoverShot-macOS.zip`
- `dist/HoverShot-macOS.sha256`
- `dist/HoverShot User Guide.md`
- `dist/HoverShot User Guide (KO).md`

## Distribution

The simplest working setup is:
1. keep the full source in GitHub
2. build a tested package with `./scripts/package-team-build.sh`
3. attach `dist/HoverShot-macOS.zip` to a GitHub Release
4. ask non-developers to use the packaged app instead of building from source

This keeps one source of truth for code, one tested binary for users, and bundled setup guides for first-run setup.

## Docs

- English end-user usage guide: [docs/user-guide.md](docs/user-guide.md)
- Korean end-user usage guide: [docs/user-guide.ko.md](docs/user-guide.ko.md)
- English licensing notes: [docs/licensing.md](docs/licensing.md)
- Korean licensing notes: [docs/licensing.ko.md](docs/licensing.ko.md)

## Notes

- The build uses an ad-hoc signature unless you set `HOVERSHOT_CODESIGN_IDENTITY` to an explicit identity. It never selects the first signing key from the keychain.
- For a public notarized build, select your personal `Developer ID Application: …` identity. The script enables the hardened runtime and adds a timestamp. Submit with Apple’s notary service, staple the ticket to the app, then make the final ZIP and checksum from that app. [Apple’s notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
- The source code in this repository is licensed under the MIT License.
