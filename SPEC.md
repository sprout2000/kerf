# Kerf Specification

This document describes how Kerf 0.1.11, a video cutter for macOS, currently behaves.
See [README.md](README.md) for how to build and test it.

## 1. Overview

- Choose the parts of a video to keep (**segments**) and export them without re-encoding.
- Video and audio data is copied as it is, so the quality doesn't change.
- The original file is never modified.

| Item | Details |
| --- | --- |
| System | macOS 14 or later |
| Technologies | SwiftUI, AppKit, and AVFoundation, with no third-party libraries |
| Languages | English, French, German, Spanish, Portuguese, Simplified Chinese, Japanese |
| Windows | One. Closing it quits the app |
| App Sandbox | Not used (the hardened runtime is enabled) |

### Terms

| Term | Meaning |
| --- | --- |
| Segment | A range to export. It has a start, an end, a color, and can be included in or excluded from the export |
| Playhead | The time currently shown |
| Keyframe | A frame that can be shown on its own. Other frames also need data from frames around them |
| Edit list | Information in a file that hides parts of it during playback |

### Out of scope

- Formats that macOS can't play, such as MKV and WebM
- Files with only audio
- Re-encoding or changing the picture
- Undoing edits, or saving them as a project
- Opening several videos at once, or joining different videos

## 2. Opening a video

### Ways to open

- Drag and drop onto the window
- **Open…** (⌘O), or **Open Video…** on the first screen
- From the Finder

Kerf opens videos that macOS can play, such as MOV, MP4, M4V, and TS files, including those of camcorders that end in `.m2t` or `.mod`. A Finder alias opens its original.

### Behavior

- If several files are given, only one is opened, and a message says if other videos were ignored. It's the first whose name is that of a video macOS can play, or else that of any other video, or else the first that may be a video, such as an alias.
- If opening takes longer than 0.4 seconds, “Opening…” appears. After 5 more seconds, it also says why that may be.
- The previous video can still be used in the meantime. If another video is opened, the latest one wins.
- A newly opened video has one segment that covers all of it.
- If segments would be lost, Kerf asks first (see [Protecting edits](#7-protecting-edits)).
- No video can be opened while the export options, an export, or a question about losing segments or quitting is open, or while Kerf is quitting.

### If a file can't be opened

| Cause | Message |
| --- | --- |
| Unsupported format, no video track, or an invalid duration | Lists the supported formats |
| The file is empty or contains only zeros | Says that it has no content. Of a large file, Kerf only checks parts, and says that it seems to have none |
| Anything else | Shows the error from macOS |

### Scanning

After opening a video, Kerf scans the whole file in the background. Editing and exporting are possible meanwhile.

- **Keyframes** are shown as ticks on the timeline.
- **Missing parts**, such as after a download that stopped early, can't be exported. Neither can segments that include them.
- **Damaged parts** are H.264 or HEVC frames that are clearly broken. They can be exported, but stay damaged. Small damage isn't detected. In TS files, macOS sometimes can't read all pictures after damage. The part from there to the end is marked as damaged, too. If H.264 frames that others need are gone from a TS file, the part up to the next keyframe is marked as well. Some of these gaps look the same as frames that were never recorded, such as those right before a keyframe, and aren't marked. Some TS files are filled up with zeros to keep their data rate. Frames followed by more than 184 zeros aren't marked, as damage leaves fewer. But exports contain the zeros, too, and are marked as damaged when opened, as the zeros look like a gap in a download.

Missing and damaged parts are hatched on the timeline, with lines in opposite directions, and a notice appears in the sidebar.

## 3. Window

| Area | Contents |
| --- | --- |
| Video | The picture, with its aspect ratio kept |
| Timeline | Keyframe ticks, segments, hatched parts, and the playhead (a red line) |
| Control bar | Current time and duration, playback and navigation, **Start** and **End**, volume, snapshot, and the list of shortcuts. In a narrow window, only icons are shown |
| Sidebar | The segment list, video details (codecs, resolution, frame rate), number of keyframes, total marked length, and **Export** |

- Times are shown as `HH:MM:SS.mmm`, such as `00:01:02.345`.
- The content area is at least 960 × 600 points.
- VoiceOver can read the playhead, segments, and missing and damaged parts of the timeline. It reads times in words, such as “1 minute, 2.345 seconds”, also in the control bar and the sidebar.

### Timeline

| Action | Result |
| --- | --- |
| Click | Moves the playhead and selects the segment there |
| Drag | Moves the playhead |
| Drag a handle of the selected segment | Changes its start or end, and the picture follows |

- Moving less than 3 points counts as a click.
- On the ruler at the top, only the playhead moves.
- Even very short segments can be clicked in an area at least 8 points wide. The playhead stays within the segment.

### Segment list

- Clicking a row selects the segment and moves to its start.
- The checkbox includes the segment in the export or excludes it.
- The context menu can go to the start or end, include or exclude the segment, and delete it.

## 4. Playback and navigation

- The playhead can move by a frame, a second, or a keyframe. This pauses playback, but going to the start or end of the video doesn't.
- Playing from the end starts again from the beginning.
- The display stays awake during playback.
- The speaker button in the control bar opens a slider for the volume. It's kept for other videos and the next launch, and doesn't affect exports.
- Frame steps use the actual times of the frames, so they also work with variable frame rates.
- Kerf beeps if there is no previous or next keyframe.

### Keyboard shortcuts

| Key | Action |
| --- | --- |
| Space | Play / Pause |
| ← / → | Previous / next frame |
| ⇧← / ⇧→ | Back / forward 1 second |
| ↑ / ↓ | Previous / next keyframe |
| Home / End | Go to start / end |
| I / O | Set cut start / end |
| N (or +) | New segment at playhead |
| S | Split segment at playhead |
| [ / ] | Go to segment start / end |
| ⌫ (or Forward Delete) | Delete segment |
| E | Include in / exclude from export |
| ⌘O | Open |
| ⌘E | Export |
| ⇧⌘S | Save snapshot |

- Holding a key down repeats only navigation, not playback or edits.
- While the volume slider or the list of shortcuts is open, Space is the only shortcut without ⌘ that works.
- The letter shortcuts also work with non-Latin keyboard layouts, such as Japanese kana or Russian.
- If keyboard navigation is turned on in macOS and a control in the window has the focus, Space presses that control.

## 5. Editing segments

| Action | Result |
| --- | --- |
| Set cut start | Moves the start of the selected segment to the playhead. Without a selection, adds a segment |
| Set cut end | Moves the end of the selected segment to the playhead |
| New segment | Goes from the playhead to the start of the next segment, or to the end of the video |
| Split | Divides the selected segment at the playhead. Both parts stay included or excluded |
| Delete | Removes the selected segment and selects one next to it |

- Segments are listed by start time and numbered in that order (#1, #2, …).
- Segments may overlap.
- A segment lasts at least one frame. Kerf beeps and does nothing if an action would make it shorter. Dragging a handle stops at the shortest length.
- Segments use eight colors in turn. Kerf avoids the colors of adjacent and overlapping segments where possible, and draws a line where segments of the same color touch.

## 6. Export

**Export** (⌘E) opens the options if at least one segment is included.

### Options

| Option | Choices (default first) |
| --- | --- |
| Output | Separate file for each segment / Merge segments into one file |
| Format | Same as source / QuickTime (.mov) / MPEG-4 (.mp4) |
| Cut | Keyframe cut / Precise cut |
| Save to | The folder of the video / a chosen folder |

- Output, format, and cut are remembered after quitting. The folder is reset when another video is opened.
- **Same as source** keeps MOV, MP4, and M4V. Other formats, such as TS, are saved as MOV.

### Cut modes

| | Keyframe cut | Precise cut |
| --- | --- | --- |
| Starts at | The last keyframe before the marked start | Exactly the marked start |
| Advantage | Plays the same everywhere | Doesn't play anything extra, except as described below |
| Drawback | May begin earlier than marked; the options show by how much | The hidden frames stay in the file and appear in software that ignores edit lists |

Both end where marked. A keyframe cut also starts exactly where marked in these cases:

- The keyframe scan hasn't finished, or it failed.
- There is no usable keyframe before the start.
- In a merge, moving the start back would play the same frames twice.

In HEVC videos with open GOPs, as x265 makes them by default, the few frames just before a keyframe also need the keyframe before it. Files from FFmpeg don't mark such keyframes, so macOS leaves these frames out of the export. If a segment would start with one of these, it starts up to a few frames earlier instead, whatever the cut mode. The same goes for H.264 videos with such frames. The options say so. In a merge, it doesn't start before the end of the previous segment, so that no frames play twice.

Some MOV files, such as those from some camcorders, mark keyframes as partial: a few frames shown just before one also need it. Kerf cuts there too, but the file then contains some hidden frames from before the cut, as with a precise cut.

### AV1 videos

Some AV1 files, such as those that FFmpeg makes with SVT-AV1, say of some frames that no others need them, although they do. If an export starts between two keyframes, macOS leaves these frames out, and nothing can be shown up to the next keyframe. Kerf checks this before saving. If pictures are missing or wrong, it saves nothing and suggests starting at a keyframe.

### Missing pictures

Before saving, Kerf checks that the pictures aren't missing from the exported file and don't end more than 0.1 seconds too early. Otherwise, it tries another way to export them. If that doesn't work either, it saves nothing and says that the export failed. TS files are treated differently; see [Damaged TS files](#damaged-ts-files).

### Merging

- The included segments are joined in order of their start times.
- If a keyframe cut would start inside the previous segment, or right at its end, the two are joined and everything between them plays. The options show how much extra will play in total.
- If segments overlap, the overlapping part plays once for each of them.
- Before saving, Kerf checks the file for unexpected gaps and for later pictures that appear too early. If it finds any, it tries other ways to join the segments.
- If an early picture can't be avoided, the file is still saved. Kerf shows the time and suggests exporting separate files.
- Gaps of up to 0.1 seconds in total are ignored. So are early pictures in place of one that should be shown for 0.1 seconds or less: they are neither avoided nor mentioned.

### Damaged TS files

After damage in a TS file, macOS sometimes leaves out the last pictures of an exported part without an error, and the last one before them stands still. The file is still saved, and a message says from what time on. Up to 0.1 seconds are ignored.

A segment inside a part that macOS can't read may contain pictures from another part of the video, or none that can be played. Kerf only marks the part as damaged; there may be no message after the export.

### Changed speed

macOS often exports the wrong pictures if a part of the video plays faster or slower than it was recorded. Kerf compares the pictures in the exported file with those of such a video before saving. If they differ, it tries another way to export them. If that doesn't work either, it saves nothing and says why. Segments that leave out the part can be exported.

Only pictures are compared. Where sound was slowed down, it may play up to about 0.3 seconds too early if it's compressed, such as AAC, or if it slows down in many short steps. The file is still saved, and a message says so.

### Sound of TS files

When a TS file with AAC sound is exported, macOS leaves out up to about 0.05 seconds of sound at the end of each separate file, or at the end of the first range in a merged file. The pictures aren't affected, and no message appears. The same video as a MOV file doesn't have this problem.

### AC-3 sound in merged files

macOS plays the AC-3 sound of a merged file about 6 milliseconds too early after each join between ranges that weren't next to each other. This adds up: after 11 such joins, it's about 0.07 seconds. The file has the sound in the right place, and no message appears. Separate files don't have this problem.

### What is kept

- All tracks are kept, including subtitles and alternate audio, unless the format can't hold them or macOS can't read them.
- Sound that macOS can't read, such as MP3 in MP4 files or DTS, can't be played and is left out. The sidebar and the options say so.
- **Timecode** is kept only in MOV files, and not if merged ranges have gaps or overlap.
- **Chapters** are kept in MOV and M4V files, but not in MP4. The additional list of chapters that FFmpeg writes is kept with the right times.
- **The recording date** is kept, even if it's only in the header of the file. If the file has a recording date that is incomplete, such as a year, only that one is kept. A release date, as in M4V files, counts as well if it's complete.
- The options say so if timecode or chapters will be left out.

### H.264 videos with open GOPs

In some H.264 videos, such as those made by x264 with `open-gop`, frames shown before a keyframe are stored after it and need earlier ones. macOS can only play such videos from a keyframe without these (an IDR frame), often just the first one. Exports that start anywhere else and go on past such a keyframe are complete, but QuickTime Player shows hardly any picture from them. The options warn about it. Until the keyframe scan has finished, or if it failed, they say that this isn't known. Some of these videos play anyway.

### File names

| Output | Name |
| --- | --- |
| Separate files | `name-start-end.ext`, such as `Trip-00.00.05.000-00.00.12.500.mp4` |
| Merged file | `name-cut.ext` |

- The times are those marked, whatever the cut mode.
- Existing files are never overwritten: ` 2`, ` 3`, and so on is added instead.
- If a name is too long, the part from the video's name is shortened. The limit is 255 UTF-16 units, or 255 bytes on network drives.

### Progress, cancelling, and errors

- The progress is shown during an export, and nothing can be edited.
- The Mac doesn't go to sleep on its own during an export, but its display can turn off.
- Files are written to a temporary folder and moved to their destination when complete, so unfinished files never appear there.
- Cancelling discards the unfinished file and keeps those already completed.
- If only some of the separate files fail, the others are still exported. A message then lists the failed segments and the reasons. Problems that affect all segments, such as a full disk, end the export.
- Afterwards, **Show in Finder** selects the saved files.
- Temporary folders left behind by a crash are removed at the next launch, or when their disk is connected.

### Snapshots

- The current frame can be saved as PNG or JPEG (quality 0.95).
- The suggested name is `name-time.png`, in the folder of the video.
- In H.264 videos with open GOPs, macOS often can't read a frame on its own. Kerf then reads the video from the last keyframe that can be played from, if that is at most 10 minutes earlier. This can take a while.
- In HEVC videos with open GOPs whose keyframes aren't marked as such (see [Cut modes](#cut-modes)), macOS can't show the few frames just before a keyframe after moving there. The picture of an earlier frame stays on screen, although the playhead is in the right place. If playback starts there, it goes on at the keyframe. Playback from an earlier frame shows them, and snapshots and exports contain the right pictures.

## 7. Protecting edits

Edits can't be undone and aren't saved, so Kerf asks before they are lost.

- **What counts:** any segment that is neither as it was when the video was opened nor already exported. Segments changed after their export count too, and so do merged ones if Kerf suggested exporting separate files because of an early picture.
- **Opening another video:** choose **Discard and Open** or **Cancel**.
- **Quitting or closing the window:** choose **Discard and Quit** or **Cancel**.
- **Quitting during an export:** choose **Continue Exporting** or **Stop and Quit**. The window can't be closed during an export.
- When quitting, Kerf waits up to 5 seconds for an export to clean up and for snapshots to be saved.

## 8. Disks and network drives

| Situation | Behavior |
| --- | --- |
| The video's disk is disconnected | A message says so. The segments and playhead are kept |
| The disk is connected again and the same video is opened | Editing continues where it stopped. If the file has changed, it's treated as another video |
| A disk is renamed | Editing and exporting continue with the new location, even if an export is running |
| A disk doesn't respond | The app stays usable. Kerf stops waiting for a cancelled export after 5 seconds |
| The destination folder is missing | A message says so before anything is exported |
| Another disk has taken the place of the one with the destination folder | The same message, even if it has a folder with the same name. During an export, the remaining segments aren't exported |

### Known limitations

- Renaming the disk during a keyframe scan can make it fail.
- If a chosen folder is on a separate disk that is disconnected, connected again, and then renamed, the folder has to be chosen again.
- Kerf can't tell network drives, and other disks without a UUID, from others that take their place.

## 9. Code structure

| Location | Purpose |
| --- | --- |
| `Kerf/KerfApp.swift` | Launching, quitting, menus, and receiving key presses |
| `Kerf/Model/EditorModel.swift` | State and actions for the video, playback, segments, and exports |
| `Kerf/Model/Segment.swift` | Segments and time formats |
| `Kerf/Services/Exporter.swift` | Exporting, merging, and file names |
| `Kerf/Services/KeyframeScanner.swift` | Finds keyframes and missing parts |
| `Kerf/Services/FrameChecker.swift` | Finds damaged frames |
| `Kerf/Services/ChapterList.swift` | Adapts the list of chapters in some files to an export |
| `Kerf/Services/FrameStepper.swift` | Exact frame times |
| `Kerf/Services/SnapshotReader.swift` | Reads the picture of a frame for a snapshot |
| `Kerf/Services/MediaSummary.swift` | Describes the codecs, size, and frame rate |
| `Kerf/Services/KeyboardLayout.swift` | Makes shortcuts work with different keyboard layouts |
| `Kerf/Services/WorkFolders.swift` | Temporary folders for exports |
| `Kerf/Services/FollowedItem.swift` | Finds files and folders again after their disk was renamed |
| `Kerf/Services/BlockingIO.swift` | Keeps the app responsive when a disk isn't |
| `Kerf/Views/` | User interface |
| `Kerf/Localizable.xcstrings` | Texts in seven languages |
| `KerfTests/` | Automated tests |
