#!/usr/bin/env python3
"""Tests for the offline timecode sample MP4 generator."""

from fractions import Fraction
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from typing import Dict, List, Optional, Tuple
import unittest


TEST_DIR = Path(__file__).resolve().parent
REPO_ROOT = TEST_DIR.parent.parent
GENERATOR = REPO_ROOT / "scripts" / "fixtures" / "timecode_sample.py"

EXPECTED_FPS = Fraction(24, 1)
EXPECTED_FRAMES = 2880
EXPECTED_DURATION = 120.0
DURATION_TOLERANCE = 1.0 / 24.0

CHECKED_FRAMES: Tuple[Tuple[int, str], ...] = (
    (0, "00:00"),
    (239, "00:09"),
    (240, "00:10"),
    (1439, "00:59"),
    (1440, "01:00"),
    (2879, "01:59"),
)

# Independent copy of the 0-9 and colon bitmap templates for pixel matching.
TEMPLATES: Dict[str, Tuple[str, ...]] = {
    "0": (
        ".###.",
        "#...#",
        "#..##",
        "#.#.#",
        "##..#",
        "#...#",
        ".###.",
    ),
    "1": (
        "..#..",
        ".##..",
        "..#..",
        "..#..",
        "..#..",
        "..#..",
        "#####",
    ),
    "2": (
        ".###.",
        "#...#",
        "....#",
        "..##.",
        ".#...",
        "#....",
        "#####",
    ),
    "3": (
        "####.",
        "....#",
        "....#",
        ".###.",
        "....#",
        "....#",
        "####.",
    ),
    "4": (
        "#...#",
        "#...#",
        "#...#",
        "#####",
        "....#",
        "....#",
        "....#",
    ),
    "5": (
        "#####",
        "#....",
        "####.",
        "....#",
        "....#",
        "#...#",
        ".###.",
    ),
    "6": (
        "..##.",
        ".#...",
        "#....",
        "####.",
        "#...#",
        "#...#",
        ".###.",
    ),
    "7": (
        "#####",
        "....#",
        "...#.",
        "..#..",
        ".#...",
        ".#...",
        ".#...",
    ),
    "8": (
        ".###.",
        "#...#",
        "#...#",
        ".###.",
        "#...#",
        "#...#",
        ".###.",
    ),
    "9": (
        ".###.",
        "#...#",
        "#...#",
        ".####",
        "....#",
        "...#.",
        ".##..",
    ),
    ":": (
        "..",
        "##",
        "##",
        "..",
        "##",
        "##",
        "..",
    ),
}

TEMPLATE_HEIGHT = 7
MIN_CONTRAST = 80
MIN_MATCH_SCORE = 0.90
MIN_SCORE_MARGIN = 0.08
MAX_ASPECT_ERROR = 0.25


class TimecodeReadError(ValueError):
    """Raised when a frame cannot be decoded unambiguously into MM:SS."""


def _find_foreground_bounds(
    pixels: bytes, width: int, height: int
) -> Tuple[float, float, int, int, List[Tuple[int, int]]]:
    if len(pixels) != width * height or width <= 0 or height <= 0:
        raise TimecodeReadError("invalid pixel buffer dimensions")

    min_val = min(pixels)
    max_val = max(pixels)
    contrast = max_val - min_val
    if contrast < MIN_CONTRAST:
        raise TimecodeReadError(f"blank or low-contrast frame (contrast={contrast})")

    threshold = (min_val + max_val) / 2.0
    # Determine polarity from top and bottom border rows.
    border_sum = sum(pixels[:width]) + sum(pixels[(height - 1) * width :])
    border_mean = border_sum / (2.0 * width)
    light_on_dark = border_mean < threshold

    def is_fg(value: int) -> bool:
        return value >= threshold if light_on_dark else value <= threshold

    top: Optional[int] = None
    bottom: Optional[int] = None
    for y in range(height):
        row_start = y * width
        row = pixels[row_start : row_start + width]
        if any(is_fg(v) for v in row):
            if top is None:
                top = y
            bottom = y

    if top is None or bottom is None:
        raise TimecodeReadError("blank frame with no foreground pixels")

    text_height = bottom - top + 1
    if text_height < TEMPLATE_HEIGHT * 2:
        raise TimecodeReadError(f"foreground region too small (height={text_height})")

    col_active = [False] * width
    for y in range(top, bottom + 1):
        row_start = y * width
        for x in range(width):
            if is_fg(pixels[row_start + x]):
                col_active[x] = True

    runs: List[Tuple[int, int]] = []
    in_run = False
    run_start = 0
    for x, active in enumerate(col_active):
        if active and not in_run:
            run_start = x
            in_run = True
        elif not active and in_run:
            runs.append((run_start, x - 1))
            in_run = False
    if in_run:
        runs.append((run_start, width - 1))

    if len(runs) != 5:
        raise TimecodeReadError(f"expected 5 character blobs, found {len(runs)}")

    bg_level = float(min_val if light_on_dark else max_val)
    fg_level = float(max_val if light_on_dark else min_val)
    return bg_level, fg_level, top, bottom, runs


def _score_blob_against_template(
    pixels: bytes,
    width: int,
    x0: int,
    x1: int,
    top: int,
    bottom: int,
    bg_level: float,
    fg_level: float,
    grid: Tuple[str, ...],
) -> float:
    bw = x1 - x0 + 1
    bh = bottom - top + 1
    tw = len(grid[0])
    th = len(grid)

    if abs((bw / bh) - (tw / th)) > MAX_ASPECT_ERROR:
        return 0.0

    span = fg_level - bg_level
    total_agreement = 0.0
    for cy in range(th):
        py0 = top + int((cy + 0.2) * bh / th)
        py1 = top + int((cy + 0.8) * bh / th)
        if py1 < py0:
            py1 = py0
        for cx in range(tw):
            px0 = x0 + int((cx + 0.2) * bw / tw)
            px1 = x0 + int((cx + 0.8) * bw / tw)
            if px1 < px0:
                px1 = px0

            acc = 0.0
            count = 0
            for y in range(py0, py1 + 1):
                row_start = y * width
                for x in range(px0, px1 + 1):
                    val = (pixels[row_start + x] - bg_level) / span
                    if val < 0.0:
                        val = 0.0
                    elif val > 1.0:
                        val = 1.0
                    acc += val
                    count += 1
            cell_mean = acc / count
            expected_bit = 1.0 if grid[cy][cx] == "#" else 0.0
            total_agreement += 1.0 - abs(cell_mean - expected_bit)

    return total_agreement / (tw * th)


def read_timecode_from_pixels(pixels: bytes, width: int, height: int) -> str:
    """Read MM:SS strictly from grayscale pixel bytes, with no expected-text hint."""
    bg_level, fg_level, top, bottom, runs = _find_foreground_bounds(pixels, width, height)

    decoded: List[str] = []
    for slot, (x0, x1) in enumerate(runs):
        scored = sorted(
            (
                _score_blob_against_template(
                    pixels, width, x0, x1, top, bottom, bg_level, fg_level, grid
                ),
                symbol,
            )
            for symbol, grid in TEMPLATES.items()
        )
        best_score, best_symbol = scored[-1]
        second_score, second_symbol = scored[-2]

        if best_score < MIN_MATCH_SCORE:
            raise TimecodeReadError(
                f"unreadable glyph at slot {slot}: best={best_symbol!r} score={best_score:.3f}"
            )
        if (best_score - second_score) < MIN_SCORE_MARGIN:
            raise TimecodeReadError(
                f"ambiguous glyph at slot {slot}: {best_symbol!r} ({best_score:.3f}) "
                f"vs {second_symbol!r} ({second_score:.3f})"
            )
        decoded.append(best_symbol)

    reading = "".join(decoded)
    if (
        len(reading) != 5
        or reading[2] != ":"
        or any(reading[i] not in "0123456789" for i in (0, 1, 3, 4))
    ):
        raise TimecodeReadError(f"decoded text is not valid MM:SS: {reading!r}")

    return reading


def verify_frame_timecode(
    frame_index: int, pixels: bytes, width: int, height: int, expected: str
) -> str:
    """Decode pixels first, then compare the reading against the expected MM:SS."""
    try:
        reading = read_timecode_from_pixels(pixels, width, height)
    except TimecodeReadError as exc:
        raise AssertionError(f"frame {frame_index}: unreadable timecode: {exc}") from exc

    if reading != expected:
        raise AssertionError(
            f"frame {frame_index}: expected {expected!r}, read {reading!r}"
        )
    return reading


def render_from_test_templates(
    text: str, width: int, height: int, scale: int = 14, gap_cells: int = 2
) -> bytes:
    """Render synthetic test frames using only this test file's own TEMPLATES."""
    glyphs: List[Tuple[str, ...]] = []
    for ch in text:
        if ch == " ":
            glyphs.append(("..",) * TEMPLATE_HEIGHT)
        else:
            glyphs.append(TEMPLATES[ch])

    total_cells_w = sum(len(g[0]) for g in glyphs) + gap_cells * (len(glyphs) - 1)
    text_w = total_cells_w * scale
    text_h = TEMPLATE_HEIGHT * scale
    x_origin = (width - text_w) // 2
    y_origin = (height - text_h) // 2

    buf = bytearray(width * height)
    cursor_x = x_origin
    for glyph in glyphs:
        gw = len(glyph[0])
        for cy in range(TEMPLATE_HEIGHT):
            for cx in range(gw):
                if glyph[cy][cx] == "#":
                    for dy in range(scale):
                        row_offset = (y_origin + cy * scale + dy) * width
                        px = cursor_x + cx * scale
                        buf[row_offset + px : row_offset + px + scale] = b"\xff" * scale
        cursor_x += (gw + gap_cells) * scale
    return bytes(buf)


def parse_optional_int(value: object) -> Optional[int]:
    if value is None:
        return None
    text = str(value).strip()
    if not text or text.upper() == "N/A":
        return None
    return int(text)


def count_frames_with_decoder(video_path: Path, ffprobe: str) -> int:
    result = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-count_frames",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=nb_read_frames",
            "-of",
            "default=nw=1:nk=1",
            str(video_path),
        ],
        capture_output=True,
        text=True,
        check=True,
        timeout=60,
    )
    return int(result.stdout.strip())


def probe_video_metadata(video_path: Path, ffprobe: str) -> Dict[str, object]:
    result = subprocess.run(
        [
            ffprobe,
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=avg_frame_rate,r_frame_rate,nb_frames,duration,width,height",
            "-show_entries",
            "format=duration",
            "-of",
            "json",
            str(video_path),
        ],
        capture_output=True,
        text=True,
        check=True,
        timeout=30,
    )
    payload = json.loads(result.stdout)
    stream = payload["streams"][0]
    fmt = payload["format"]

    frame_count = parse_optional_int(stream.get("nb_frames"))
    if frame_count is None:
        frame_count = count_frames_with_decoder(video_path, ffprobe)

    duration_raw = stream.get("duration") or fmt.get("duration")
    if duration_raw is None or str(duration_raw).upper() == "N/A":
        raise AssertionError("ffprobe did not report stream or format duration")

    return {
        "width": int(stream["width"]),
        "height": int(stream["height"]),
        "avg_frame_rate": Fraction(stream["avg_frame_rate"]),
        "r_frame_rate": Fraction(stream["r_frame_rate"]),
        "frame_count": frame_count,
        "duration": float(duration_raw),
    }


def extract_frame_by_index(
    video_path: Path, frame_index: int, width: int, height: int, ffmpeg: str
) -> bytes:
    """Seek to frame_index via ffmpeg decoder and return raw 8-bit grayscale pixels."""
    # Floor to microseconds so PTS(frame_index) >= seek_time > PTS(frame_index - 1).
    timestamp = f"{(frame_index * 1_000_000) // int(EXPECTED_FPS) / 1_000_000:.6f}"
    result = subprocess.run(
        [
            ffmpeg,
            "-nostdin",
            "-loglevel",
            "error",
            "-ss",
            timestamp,
            "-i",
            str(video_path),
            "-frames:v",
            "1",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "gray",
            "pipe:1",
        ],
        capture_output=True,
        check=True,
        timeout=30,
    )
    expected_size = width * height
    if len(result.stdout) != expected_size:
        raise AssertionError(
            f"frame {frame_index}: expected {expected_size} decoded bytes, got {len(result.stdout)}"
        )
    return result.stdout


class TimecodeSampleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.assertTrue(GENERATOR.is_file(), f"generator not found at {GENERATOR}")
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.workspace = Path(workspace.name)

    def _make_empty_cwd(self, name: str = "cwd") -> Path:
        cwd = self.workspace / name
        cwd.mkdir()
        return cwd

    def _run_generator(
        self,
        args: List[str],
        cwd: Path,
        env: Optional[Dict[str, str]] = None,
    ) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-B", str(GENERATOR), *args],
            cwd=str(cwd),
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def test_generated_mp4_metadata_seek_pixels_and_negative_checks(self) -> None:
        ffmpeg = shutil.which("ffmpeg")
        ffprobe = shutil.which("ffprobe")
        self.assertIsNotNone(ffmpeg, "ffmpeg must be installed on PATH for pixel verification")
        self.assertIsNotNone(ffprobe, "ffprobe must be installed on PATH for metadata verification")
        assert ffmpeg is not None and ffprobe is not None

        cwd = self._make_empty_cwd("gen_cwd")
        out_dir = self.workspace / "out"
        out_dir.mkdir()
        output_mp4 = out_dir / "sample.mp4"

        run = self._run_generator([str(output_mp4)], cwd=cwd)
        self.assertEqual(run.returncode, 0, f"generator failed: {run.stderr}")
        self.assertTrue(output_mp4.is_file(), "output MP4 was not created")
        self.assertEqual(list(cwd.iterdir()), [], "generator must not write inside cwd")

        # 1. External decoder check: 24 fps, 2880 frames, duration within 1/24 s of 120.
        meta = probe_video_metadata(output_mp4, ffprobe)
        self.assertEqual(meta["avg_frame_rate"], EXPECTED_FPS)
        self.assertEqual(meta["r_frame_rate"], EXPECTED_FPS)
        self.assertEqual(meta["frame_count"], EXPECTED_FRAMES)
        self.assertEqual(
            count_frames_with_decoder(output_mp4, ffprobe),
            EXPECTED_FRAMES,
            "decoder frame count mismatch",
        )
        self.assertLessEqual(
            abs(float(meta["duration"]) - EXPECTED_DURATION),
            DURATION_TOLERANCE,
            f"duration {meta['duration']} not within 1/24s of {EXPECTED_DURATION}",
        )

        width = int(meta["width"])
        height = int(meta["height"])

        # 2. Extract frames by index (including 1440 and 2879) and read MM:SS from pixels only.
        decoded_frames: Dict[int, bytes] = {}
        for frame_index, expected_text in CHECKED_FRAMES:
            pixels = extract_frame_by_index(output_mp4, frame_index, width, height, ffmpeg)
            decoded_frames[frame_index] = pixels
            reading = verify_frame_timecode(frame_index, pixels, width, height, expected_text)
            self.assertEqual(reading, expected_text)

        # Confirm text is centered in the picture and stays put within a second.
        frame_1440 = decoded_frames[1440]
        frame_1452 = extract_frame_by_index(output_mp4, 1452, width, height, ffmpeg)
        verify_frame_timecode(1452, frame_1452, width, height, "01:00")
        _, _, top_a, bottom_a, runs_a = _find_foreground_bounds(frame_1440, width, height)
        _, _, top_b, bottom_b, runs_b = _find_foreground_bounds(frame_1452, width, height)
        self.assertEqual((top_a, bottom_a, runs_a), (top_b, bottom_b, runs_b))
        center_x = (runs_a[0][0] + runs_a[-1][1]) / 2.0
        center_y = (top_a + bottom_a) / 2.0
        self.assertLess(abs(center_x - width / 2.0), width * 0.05)
        self.assertLess(abs(center_y - height / 2.0), height * 0.05)

        # 3a. Tamper check: replace frame 240 pixels with clear 00:18 drawn by test templates.
        tampered_frames = dict(decoded_frames)
        tampered_frames[240] = render_from_test_templates("00:18", width, height)
        self.assertEqual(read_timecode_from_pixels(tampered_frames[240], width, height), "00:18")
        with self.assertRaises(AssertionError) as tamper_err:
            verify_frame_timecode(240, tampered_frames[240], width, height, "00:10")
        self.assertIn("240", str(tamper_err.exception))

        # 3b. Blank-frame check: reject and name its frame index.
        blank_frame = bytes(width * height)
        with self.assertRaises(AssertionError) as blank_err:
            verify_frame_timecode(1440, blank_frame, width, height, "01:00")
        self.assertIn("1440", str(blank_err.exception))

        # Additional reader negative cases: missing colon, digit in colon slot, unreadable glyph.
        missing_colon = render_from_test_templates("00 10", width, height)
        with self.assertRaises(TimecodeReadError):
            read_timecode_from_pixels(missing_colon, width, height)

        digit_instead_of_colon = render_from_test_templates("00810", width, height)
        with self.assertRaises(TimecodeReadError):
            read_timecode_from_pixels(digit_instead_of_colon, width, height)

        corrupted = bytearray(render_from_test_templates("00:10", width, height))
        # Paint a solid white block over the last digit so no digit template matches cleanly.
        _, _, top_c, bottom_c, runs_c = _find_foreground_bounds(bytes(corrupted), width, height)
        x0, x1 = runs_c[4]
        for y in range(top_c, bottom_c + 1):
            row_start = y * width
            corrupted[row_start + x0 : row_start + x1 + 1] = b"\xff" * (x1 - x0 + 1)
        with self.assertRaises(TimecodeReadError):
            read_timecode_from_pixels(bytes(corrupted), width, height)

        # Ambiguous glyph: blend '6' and '8' equally on differing cells so both score > 0.90
        # with near-zero margin.
        ambiguous = bytearray(render_from_test_templates("00:16", width, height))
        _, _, top_m, bottom_m, runs_m = _find_foreground_bounds(bytes(ambiguous), width, height)
        ax0, ax1 = runs_m[4]
        cell_w = (ax1 - ax0 + 1) // 5
        cell_h = (bottom_m - top_m + 1) // TEMPLATE_HEIGHT
        for cy in range(TEMPLATE_HEIGHT):
            for cx in range(5):
                if TEMPLATES["6"][cy][cx] != TEMPLATES["8"][cy][cx]:
                    for dy in range(cell_h):
                        row_start = (top_m + cy * cell_h + dy) * width
                        px = ax0 + cx * cell_w
                        ambiguous[row_start + px : row_start + px + cell_w] = b"\x80" * cell_w
        with self.assertRaises(TimecodeReadError) as amb_err:
            read_timecode_from_pixels(bytes(ambiguous), width, height)
        self.assertIn("ambiguous", str(amb_err.exception).lower())

    def test_no_output_argument_exits_nonzero_and_prints_usage(self) -> None:
        cwd = self._make_empty_cwd("no_arg_cwd")
        run = self._run_generator([], cwd=cwd)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("usage", (run.stdout + run.stderr).lower())
        self.assertEqual(list(cwd.iterdir()), [])

    def test_existing_output_exits_nonzero_and_preserves_bytes(self) -> None:
        cwd = self._make_empty_cwd("exists_cwd")
        out_dir = self.workspace / "exists_out"
        out_dir.mkdir()
        existing = out_dir / "already_here.mp4"
        payload = b"existing-fixture-sentinel-bytes-0123456789\n"
        existing.write_bytes(payload)
        before_hash = hashlib.sha256(existing.read_bytes()).hexdigest()

        run = self._run_generator([str(existing)], cwd=cwd)
        self.assertNotEqual(run.returncode, 0)
        after_hash = hashlib.sha256(existing.read_bytes()).hexdigest()
        self.assertEqual(before_hash, after_hash)
        self.assertEqual(list(cwd.iterdir()), [])

    def test_missing_ffmpeg_names_ffmpeg_and_never_runs_installers(self) -> None:
        cwd = self._make_empty_cwd("no_ffmpeg_cwd")
        out_dir = self.workspace / "no_ffmpeg_out"
        out_dir.mkdir()
        output_mp4 = out_dir / "should_not_exist.mp4"

        stub_bin = self.workspace / "stub_bin"
        stub_bin.mkdir()
        invocation_log = self.workspace / "installer_invocations.log"

        for tool in ("brew", "apt", "apt-get", "curl", "wget", "pip", "pip3", "dnf", "yum", "pacman"):
            stub = stub_bin / tool
            stub.write_text(
                f"#!/bin/sh\necho \"$0 $*\" >> \"{invocation_log}\"\nexit 99\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)

        env = dict(os.environ)
        env["PATH"] = str(stub_bin)

        run = self._run_generator([str(output_mp4)], cwd=cwd, env=env)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("ffmpeg", run.stderr.lower())
        self.assertFalse(
            invocation_log.exists(),
            f"generator unexpectedly executed an installer/downloader: "
            f"{invocation_log.read_text() if invocation_log.exists() else ''}",
        )
        self.assertFalse(output_mp4.exists())
        self.assertEqual(list(cwd.iterdir()), [])

    def test_parse_optional_int_handles_omitted_nb_frames(self) -> None:
        self.assertIsNone(parse_optional_int(None))
        self.assertIsNone(parse_optional_int("N/A"))
        self.assertIsNone(parse_optional_int(""))
        self.assertEqual(parse_optional_int("2880"), 2880)


if __name__ == "__main__":
    unittest.main()
