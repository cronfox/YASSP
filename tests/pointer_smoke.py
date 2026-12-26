"""Verify real pointer delivery behind preview on a disposable test desktop."""

import argparse
from contextlib import contextmanager, nullcontext
import ctypes as c
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import time
import zlib

from gui_smoke import capture, focus_preview, ppm, run


INK = bytes((210, 55, 150))
BACK = bytes((20, 80, 110))


def fixture(root):
    # An internal hole, not just a clear margin. A rectangular input mask fails.
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    pixel = INK + b"\xff"
    solid = b"\0" + pixel * 240
    hole = b"\0" + pixel * 80 + bytes(80 * 4) + pixel * 80
    header = struct.pack(">IIBBBBB", 240, 160, 8, 6, 0, 0, 0)
    (root / "surface0.png").write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) +
        chunk(b"IDAT", zlib.compress(solid * 40 + hole * 80 + solid * 40)) + chunk(b"IEND", b""))
    (root / "descript.txt").write_text("charset,UTF-8\nname,Input mask\nseriko.use_self_alpha,1\n", encoding="ascii")


@contextmanager
def preview(cmd, driver):
    with tempfile.TemporaryFile(buffering=0) as log, subprocess.Popen(cmd, stderr=log) as proc:
        try:
            ready = f"preview: {driver} 240x160".encode()
            deadline = time.monotonic() + 15
            while True:
                log.seek(0)
                output = log.read(65536)
                if ready in output.splitlines():
                    break
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError(f"preview never ready on {driver}: {output!r}")
                time.sleep(0.03)
            yield proc
            if proc.poll() not in (None, 0):
                raise RuntimeError(f"preview failed with {proc.returncode}")
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)


@contextmanager
def receiver(driver, width, height):
    # A separate SDL client underneath preview. Check actual button events, not
    # pointer position, a screenshot of the hole, or the application's hit test.
    sdl = c.CDLL("libSDL3.so.0")

    def bind(name, result, *args):
        fn = getattr(sdl, "SDL_" + name)
        fn.restype, fn.argtypes = result, args
        return fn

    ptr, integer, boolean = c.c_void_p, c.c_int, c.c_bool
    init = bind("Init", boolean, c.c_uint32)
    create = bind("CreateWindow", ptr, c.c_char_p, integer, integer, c.c_uint64)
    surface = bind("GetWindowSurface", ptr, ptr)
    color = bind("MapSurfaceRGB", c.c_uint32, ptr, c.c_uint8, c.c_uint8, c.c_uint8)
    fill = bind("FillSurfaceRect", boolean, ptr, ptr, c.c_uint32)
    update = bind("UpdateWindowSurface", boolean, ptr)
    wait = bind("WaitEventTimeout", boolean, ptr, integer)
    error = bind("GetError", c.c_char_p)
    quit_sdl = bind("Quit", None)
    if not init(0x20):
        raise RuntimeError(error())
    try:
        window = create(b"YASSP input witness", width, height, 0x10)  # borderless
        if not window:
            raise RuntimeError(error())
        if driver == "x11":
            # Xvfb's RandR mode can exceed the real root by hundreds of pixels.
            # Pin the witness origin so its event coordinates match the screenshot.
            move = bind("SetWindowPosition", boolean, ptr, integer, integer)
            if not move(window, 0, 0):
                raise RuntimeError(error())
        dst = surface(window)
        if not dst or not fill(dst, None, color(dst, *BACK)) or not update(window):
            raise RuntimeError(error())
        event = (c.c_uint64 * 16)()

        def pump(block=False):
            deadline = time.monotonic() + 3
            down = None
            while time.monotonic() < deadline:
                if not wait(event, 100 if block else 0):
                    if block:
                        continue
                    return
                kind = struct.unpack_from("=I", event)[0]
                if kind == 0x204 and not update(window):  # uncovered after X11 resize
                    raise RuntimeError(error())
                if kind not in (0x401, 0x402) or bytes(event)[24] != 1:
                    continue
                # SDL_MouseButtonEvent: type at 0, button at 24, float x/y at 28.
                point = struct.unpack_from("=ff", event, 28)
                if not block or (kind == 0x401) != (down is None):
                    raise RuntimeError(f"unexpected button transition {kind:#x} at {point}")
                if kind == 0x401:
                    down = point
                elif down == point:
                    return down
                else:
                    raise RuntimeError(f"button moved during click: {down} to {point}")
            raise RuntimeError("no complete click was delivered through the transparent hole")

        yield pump
    finally:
        quit_sdl()


def locate(driver, zoom, pump):
    # Verify the probe points lie on the displayed ring before injecting input.
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        pump()
        image = capture(driver)
        width, height, start = ppm(image)
        w, h = 240 * zoom // 100, 160 * zoom // 100
        first = image.find(INK * w, start)
        if first >= start:
            y, x = divmod((first - start) // 3, width)
            # At 125% both points reverse their hit result if the mask is stale.
            body = x + 70 * zoom // 100, y + 75 * zoom // 100
            hole = x + 144 * zoom // 100, body[1]
            if (x + w <= width and y + h <= height and
                    image.startswith(INK * w, first + (h - 1) * width * 3) and
                    image.startswith(INK, start + 3 * (body[1] * width + body[0])) and
                    image.startswith(BACK, start + 3 * (hole[1] * width + hole[0]))):
                return body, hole
        time.sleep(0.03)
    raise RuntimeError(f"could not locate {zoom}% ring over the input witness")


def xclick(x, y, width, height):
    run("xdotool", "mousemove", str(x), str(y), "click", "1")


def linux(exe, root, driver):
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ.pop("DISPLAY" if driver == "wayland" else "WAYLAND_DISPLAY", None)
    # The underlay must report the focus-activating click itself, not the next one.
    os.environ.update(GDK_BACKEND=driver, SDL_VIDEO_DRIVER=driver, SDL_RENDER_DRIVER="software",
                      SDL_MOUSE_FOCUS_CLICKTHROUGH="1")
    if driver == "wayland":
        from wayland_pointer import pointer
        device = pointer()
    else:
        os.environ["SDL_FRAMEBUFFER_ACCELERATION"] = "0"
        device = nullcontext(xclick)
    width, height, _ = ppm(capture(driver))
    with device as click, receiver(driver, width, height) as pump:
        if driver == "wayland":
            run("wtype", "-k", "Shift_L")
        # A click through the hole may raise the witness. Start each scale on top.
        for zoom in (100, 125):
            with preview([exe, "preview", root, "0"], driver) as proc:
                if driver == "x11":
                    focus_preview(proc.pid)
                if zoom != 100:
                    locate(driver, 100, pump)
                    run(*(["wtype", "-k"] if driver == "wayland" else ["xdotool", "key"]), "equal")
                body, hole = locate(driver, zoom, pump)
                click(*body, width, height)
                click(*hole, width, height)
                # Delivery is ordered: if the solid click leaked, it arrives first.
                point = pump(block=True)
                if proc.poll() is not None or any(abs(a - b) > 2 for a, b in zip(point, hole)):
                    raise RuntimeError(f"{driver} {zoom}%: first click {point}, expected hole {hole}, body {body}")
                print(f"{driver} {zoom}%: body {body} blocked, hole {hole} delivered at {point}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("driver", choices=("x11", "wayland", "windows"))
    parser.add_argument("--probe", type=Path, help="Windows input witness executable")
    args = parser.parse_args()
    if os.environ.get("YASSP_TEST_DISPLAY") != "1":
        parser.error("use YASSP_TEST_DISPLAY=1 only on a disposable test desktop")
    if os.name != "nt" and not os.environ.get("WAYLAND_DISPLAY" if args.driver == "wayland" else "DISPLAY"):
        parser.error("explicit private display required")
    exe = args.exe.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="yassp-pointer-") as tmp:
        root = Path(tmp)
        fixture(root)
        if args.driver != "windows":
            linux(exe, root, args.driver)
            return
        if not args.probe:
            parser.error("--probe is required for Windows")
        from windows_smoke import windows_path
        launcher = []
        if os.name != "nt":
            prefix = Path(os.environ.get("WINEPREFIX", ""))
            if not prefix.is_absolute() or prefix.resolve() == (Path.home() / ".wine").resolve():
                parser.error("Wine needs a private WINEPREFIX")
            os.environ.pop("WAYLAND_DISPLAY", None)
            os.environ.pop("WAYLAND_SOCKET", None)
            launcher = ["wine"]
        with preview([*launcher, windows_path(exe), "preview", windows_path(root), "0"], "windows"):
            subprocess.run([*launcher, windows_path(args.probe.resolve(strict=True))], check=True, timeout=20)


if __name__ == "__main__":
    main()
