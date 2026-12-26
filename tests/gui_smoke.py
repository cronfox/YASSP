"""Exercise preview on a private, scale-1 Xvfb or headless labwc display only."""

import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time

from fetch_examples import example


MAGICK = shutil.which("magick")
BACKGROUND = "#184467"
BACKGROUND_RGB = bytes.fromhex(BACKGROUND[1:])


def run(*args, data=None):
    return subprocess.check_output(args, input=data, timeout=5)


def focus_preview(pid):
    run("xdotool", "search", "--sync", "--onlyvisible", "--all", "--pid", str(pid),
        "--name", "^YASSP", "windowfocus", "--sync")


def capture(driver):
    if driver == "wayland":
        return run("grim", "-t", "ppm", "-")
    return run(*([MAGICK] if MAGICK else []), "import", "-silent", "-window", "root", "-depth", "8", "ppm:-")


def ppm(frame):
    header = re.match(rb"P6\s+(\d+)\s+(\d+)\s+255\s", frame)
    if not header:
        raise RuntimeError("expected an 8-bit PPM screenshot")
    width, height = map(int, header.groups())
    start = header.end()
    if len(frame) - start != width * height * 3:
        raise RuntimeError(f"incomplete {width}x{height} screenshot")
    return width, height, start


def kitsune_pixels(frame, zoom):
    # Sample gold hair and white clothing in the actual desktop image, independent
    # of window placement, transparent background, compositor shadows and cursor.
    width, height, start = ppm(frame)
    gold = white = sum_x = sum_y = 0
    for y in range(0, height, 3):
        row = start + 3 * width * y
        for i in range(row, row + 3 * width, 9):
            r, g, b = frame[i], frame[i + 1], frame[i + 2]
            if r > 180 and g > 120 and g - b > 35:
                gold += 1
                sum_x += (i - row) // 3
                sum_y += y
            if r > 240 and g > 240 and b > 240:
                white += 1

    # Anchor to the hair centroid, not the window manager's choice of position.
    # These points lie inside the window but in clear space beside each arm.
    revealed = 0
    if gold:
        cx, cy = sum_x // gold, sum_y // gold
        for dx in (-72, 72):
            x = cx + round(dx * zoom / 100)
            for dy in (100, 125, 150, 175, 200):
                y = cy + round(dy * zoom / 100)
                if 0 <= x < width and 0 <= y < height:
                    i = start + 3 * (y * width + x)
                    if frame.startswith(BACKGROUND_RGB, i):
                        revealed += 1
    return gold * 9, white * 9, revealed


def actions(iterations, seed):
    # Exercise both directions and reset even with fuzzing disabled. Bound the
    # zoom and never issue a no-op that could hide lost input.
    yield "equal", 125
    yield "0", 100
    yield "minus", 75
    yield "0", 100
    rng = random.Random(seed)
    zoom = 100
    for _ in range(iterations):
        choices = [("equal", zoom + 25), ("minus", zoom - 25), ("0", 100)]
        key, zoom = rng.choice([(k, z) for k, z in choices if 75 <= z <= 150 and z != zoom])
        yield key, zoom
    if zoom != 100:
        yield "0", 100


def exercise(args, proc, log):
    report = f"preview: {args.driver} 187x448".encode()
    deadline = time.monotonic() + 10
    while report not in os.pread(log.fileno(), 65536, 0).splitlines():
        if proc.poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError(f"expected stderr line {report.decode()!r}, exit={proc.poll()}")
        time.sleep(0.05)

    if args.driver == "x11":
        # Keep the preview connected so Xvfb cannot reset when xsetroot exits.
        run("xsetroot", "-solid", BACKGROUND)
        focus_preview(proc.pid)
        press = ["xdotool", "key"]
    else:
        press = ["wtype", "-k"]

    def expect_frame(stage, zoom):
        # Measured on SSP's 187x448 Kitsune surface 0 with default bind 100.
        # Area scales with zoom squared; allow filtering, not adjacent zoom levels.
        expected = [round(n * (zoom / 100) ** 2) for n in (5350, 14000)]
        deadline = time.monotonic() + 5
        while True:
            if proc.poll() is not None:
                raise RuntimeError(f"{stage}: premature exit {proc.returncode}")
            frame = capture(args.driver)
            gold, white, revealed = kitsune_pixels(frame, zoom)
            actual = (gold, white)
            matched = revealed == 10 and all(abs(a - e) <= 0.12 * e for a, e in zip(actual, expected))
            if matched or time.monotonic() >= deadline:
                if args.screenshot and (stage == "startup" or not matched):
                    args.screenshot.write_bytes(run(MAGICK or "convert", "ppm:-", "png:-", data=frame))
                if not matched:
                    raise RuntimeError(f"{stage}: expected Kitsune at {zoom}%, gold/white pixels "
                                       f"about {expected}, saw {actual}; background visible "
                                       f"through {revealed}/10 transparent samples")
                return
            time.sleep(0.04)

    expect_frame("startup", 100)
    for step, (key, zoom) in enumerate(actions(args.iterations, args.seed), 1):
        run(*press, key)
        expect_frame(f"key {step} ({key})", zoom)
    run(*press, "Escape")
    if proc.wait(timeout=5) != 0:
        raise RuntimeError(f"exit {proc.returncode} after Escape")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("driver", choices=("x11", "wayland"))
    parser.add_argument("--iterations", type=int, default=32)
    parser.add_argument("--seed", type=int, default=12345)
    parser.add_argument("--screenshot", type=Path, help="save the initial or failing frame as PNG")
    args = parser.parse_args()
    if not 0 <= args.iterations <= 1000:
        parser.error("--iterations must be in 0..1000")
    if os.environ.get("YASSP_TEST_DISPLAY") != "1":
        parser.error("set YASSP_TEST_DISPLAY=1 only inside a private test display")
    display = "DISPLAY" if args.driver == "x11" else "WAYLAND_DISPLAY"
    if not os.environ.get(display):
        parser.error(f"set {display} explicitly to the private test display")
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ.pop("WAYLAND_DISPLAY" if args.driver == "x11" else "DISPLAY", None)
    os.environ.update(SDL_VIDEO_DRIVER=args.driver, SDL_RENDER_DRIVER="software")

    cmd = [args.exe.resolve(), "preview", example("kitsune") / "shell/master", "0"]
    print(f"{args.driver}: seed={args.seed} iterations={args.iterations}", flush=True)
    if args.driver == "wayland":
        # A fresh headless labwc seat has no keyboard until the first wtype client.
        # Establish it before preview starts, not with the first zoom keystroke.
        run("wtype", "-k", "Shift_L")
    with ExitStack() as stack, tempfile.TemporaryFile() as log, subprocess.Popen(
        cmd, cwd=Path(__file__).resolve().parents[1], stderr=log
    ) as proc:
        try:
            if args.driver == "wayland":
                bg = stack.enter_context(subprocess.Popen(["swaybg", "-c", BACKGROUND]))
                stack.callback(bg.kill)
            exercise(args, proc, log)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            log.seek(0)
            shutil.copyfileobj(log, sys.stderr.buffer)
    print(f"{args.driver}: Kitsune transparency, zoom, reset and Escape passed")


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(f"GUI smoke failed: {exc}")
