# Kerf

A lossless video cutter for macOS, built with SwiftUI and AVFoundation.
Inspired by [LosslessCut](https://github.com/mifi/lossless-cut).

Kerf trims and splits videos by copying the existing audio and video streams
instead of re-encoding them, so exports are fast and keep the original quality.

## Features

- Open videos by drag & drop, the Open dialog, or from Finder
- Frame-accurate playback with frame, second, and keyframe stepping
- Keyframe markers on the timeline
- Multiple segments: set start/end, split, enable/disable, trim by dragging handles
- Export each segment as a separate file, or merge them into one file
- Keyframe cut (most compatible) or precise cut (edit list)
- Keep the source container, or write MOV / MP4
- Save the current frame as PNG or JPEG
- Localized in English, French, German, Spanish, Portuguese, Simplified Chinese, and Japanese

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| Space | Play / Pause |
| ← / → | Previous / next frame |
| ⇧← / ⇧→ | Back / forward 1 second |
| ↑ / ↓ | Previous / next keyframe |
| Home / End | Go to start / end |
| I / O | Set cut start / end |
| N | New segment at playhead |
| S | Split segment at playhead |
| [ / ] | Go to segment start / end |
| ⌫ | Delete segment |
| ⌘E | Export |
| ⇧⌘S | Save snapshot |

## Requirements

- macOS 14 Sonoma or later
- Xcode 16 or later to build

## Limitations

Kerf uses AVFoundation, so it handles the containers and codecs macOS can play
(MOV, MP4, M4V with H.264, HEVC, ProRes, AAC, …). MKV, WebM, and other formats
that need FFmpeg are not supported.

## Building

Prebuilt binaries are not distributed. Build Kerf from source:

1. Clone this repository.
2. Open `Kerf.xcodeproj` in Xcode.
3. Run the **Kerf** scheme.

You don't need an Apple Developer account: Kerf is signed to run locally on
your Mac. To sign with your own team instead, create `Config/Local.xcconfig`
(it is ignored by Git) with these two lines, replacing `YOUR_TEAM_ID` with your
team ID:

```
DEVELOPMENT_TEAM = YOUR_TEAM_ID
CODE_SIGN_IDENTITY = Apple Development
```

The build number (`CFBundleVersion`) is set to the build date (`YYYYMMDD`)
by the *Set Build Number to Date* run script phase on every build.

## Testing

Unit tests use Swift Testing and live in `KerfTests`. Run them with
**Product › Test** (⌘U) in Xcode, or from the terminal:

```sh
xcodebuild test -project Kerf.xcodeproj -scheme Kerf -destination 'platform=macOS'
```

The tests generate short H.264 clips on the fly, so no sample media is needed.

## License

MIT
