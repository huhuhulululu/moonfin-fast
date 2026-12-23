#!/usr/bin/env python3
"""Generate an offline 120-second 24 fps seekable MP4 timecode sample."""

from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
from typing import Dict, List, Optional, Sequence, Tuple

WIDTH = 640
HEIGHT = 360
FPS = 24
DURATION_SECONDS = 120
TOTAL_FRAMES = FPS * DURATION_SECONDS  # 2880

SCALE = 14
CHAR_GAP_CELLS = 2
GLYPH_HEIGHT = 7
BG_LUMA = 0
FG_LUMA = 255

# High-contrast 5x7 digits and 2x7 colon bitmaps (fixed geometry per slot).
GLYPHS: Dict[str, Tuple[str, ...]] = {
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

USAGE = "usage: python3 scripts/fixtures/timecode_sample.py OUTPUT.mp4"


def render_timecode_frame(text: str) -> bytes:
    """Render centered MM:SS bitmap text into a WIDTH x HEIGHT 8-bit gray frame."""
    glyph_rows = [GLYPHS[ch] for ch in text]
    total_cells_w = sum(len(g[0]) for g in glyph_rows) + CHAR_GAP_CELLS * (len(text) - 1)
    text_w = total_cells_w * SCALE
    text_h = GLYPH_HEIGHT * SCALE
    left_margin = (WIDTH - text_w) // 2
    right_margin = WIDTH - text_w - left_margin
    top_margin = (HEIGHT - text_h) // 2
    bottom_margin = HEIGHT - text_h - top_margin

    bg_row = bytes([BG_LUMA]) * WIDTH
    left_pad = bytes([BG_LUMA]) * left_margin
    right_pad = bytes([BG_LUMA]) * right_margin
    gap_strip = bytes([BG_LUMA]) * (CHAR_GAP_CELLS * SCALE)
    fg_cell = bytes([FG_LUMA]) * SCALE
    bg_cell = bytes([BG_LUMA]) * SCALE

    chunks: List[bytes] = [bg_row * top_margin]
    for row_idx in range(GLYPH_HEIGHT):
        line_parts: List[bytes] = [left_pad]
        for char_idx, glyph in enumerate(glyph_rows):
            if char_idx > 0:
                line_parts.append(gap_strip)
            for pixel in glyph[row_idx]:
                line_parts.append(fg_cell if pixel == "#" else bg_cell)
        line_parts.append(right_pad)
        full_row = b"".join(line_parts)
        chunks.append(full_row * SCALE)
    chunks.append(bg_row * bottom_margin)
    return b"".join(chunks)


def format_mmss(second: int) -> str:
    minutes, seconds = divmod(second, 60)
    return f"{minutes:02d}:{seconds:02d}"


def parse_output_path(argv: Sequence[str]) -> Tuple[Optional[Path], int, Optional[str]]:
    if not argv:
        return None, 2, USAGE
    if len(argv) == 1 and argv[0] in ("-h", "--help"):
        return None, 0, USAGE
    if len(argv) != 1 or argv[0].startswith("-") or not argv[0].strip():
        return None, 2, USAGE
    return Path(argv[0]), 0, None


def generate_mp4(output_path: Path, ffmpeg_path: str) -> None:
    parent = output_path.parent
    if not parent.is_dir():
        raise RuntimeError(f"output directory does not exist: {parent}")

    fd, tmp_name = tempfile.mkstemp(
        dir=str(parent),
        prefix=".timecode_sample.",
        suffix=".mp4",
    )
    os.close(fd)
    tmp_path = Path(tmp_name)

    cmd = [
        ffmpeg_path,
        "-nostdin",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "gray",
        "-s",
        f"{WIDTH}x{HEIGHT}",
        "-framerate",
        str(FPS),
        "-i",
        "pipe:0",
        "-c:v",
        "libx264",
        "-preset",
        "veryfast",
        "-tune",
        "stillimage",
        "-crf",
        "18",
        "-pix_fmt",
        "yuv420p",
        "-g",
        str(FPS),
        "-keyint_min",
        str(FPS),
        "-sc_threshold",
        "0",
        "-bf",
        "0",
        "-movflags",
        "+faststart",
        "-f",
        "mp4",
        str(tmp_path),
    ]

    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        assert proc.stdin is not None
        assert proc.stderr is not None

        pipe_error: Optional[BaseException] = None
        try:
            for second in range(DURATION_SECONDS):
                frame = render_timecode_frame(format_mmss(second))
                for _ in range(FPS):
                    proc.stdin.write(frame)
        except BrokenPipeError as exc:
            pipe_error = exc
        finally:
            try:
                proc.stdin.close()
            except BrokenPipeError:
                pass

        stderr_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
        proc.stderr.close()
        returncode = proc.wait()

        if returncode != 0 or pipe_error is not None:
            detail = stderr_text or f"ffmpeg exited with status {returncode}"
            raise RuntimeError(f"ffmpeg failed: {detail}")

        os.link(str(tmp_path), str(output_path))
    finally:
        try:
            tmp_path.unlink()
        except FileNotFoundError:
            pass


def main(argv: Sequence[str]) -> int:
    output_path, status, message = parse_output_path(argv)
    if message is not None:
        stream = sys.stdout if status == 0 else sys.stderr
        print(message, file=stream)
        return status
    assert output_path is not None

    if os.path.lexists(str(output_path)):
        print(f"error: output path already exists: {output_path}", file=sys.stderr)
        return 1

    ffmpeg_path = shutil.which("ffmpeg")
    if ffmpeg_path is None:
        print(
            "error: ffmpeg was not found on PATH; install ffmpeg before running this tool",
            file=sys.stderr,
        )
        return 1

    try:
        generate_mp4(output_path, ffmpeg_path)
    except FileExistsError:
        print(f"error: output path already exists: {output_path}", file=sys.stderr)
        return 1
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
