# Offline Timecode Sample Fixture

`scripts/fixtures/timecode_sample.py` generates a synthetic, locally seekable 120-second MP4 (24 fps, 2880 frames) with centered high-contrast bitmap `MM:SS` timecode (`00:00` through `01:59`, advancing once per second). It uses no real media and no network.

## Prerequisites

- `ffmpeg` must already be installed and available on `PATH`.
- The generator does not download or install any tools or packages.

## Usage

Run from the repository root and write the MP4 to a path **outside the repository** (do not commit generated video files):

```bash
python3 scripts/fixtures/timecode_sample.py /tmp/timecode-sample.mp4
```

- **No output argument**: exits nonzero and prints usage. There is no default output path inside the repository.
- **Existing output path**: exits nonzero and leaves the existing file's bytes unchanged.
- **Missing `ffmpeg`**: names `ffmpeg` on stderr, exits nonzero, and does not invoke any installer or downloader.

## Automated Tests

```bash
python3 -B Tests/fixtures/test_timecode_sample.py
```

## Manual Visual Check

Open the generated local MP4 in an isolated test window, seek near 60 seconds, pause, and confirm that the centered timecode (`01:00` at 60 seconds) is clearly readable and does not move while paused.

This manual look checks readability of the synthetic fixture only. It is not acceptance of the fourth window-wiring item. This fixture utility is not one of the four approved items, and it does not change that item's start conditions.
