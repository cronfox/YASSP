"""Exercise generated Balloon artwork and real SHIORI input on a private Xvfb."""

import argparse
import json
import os
from pathlib import Path
import shutil
import tempfile
import time

import loop_smoke
from balloon_smoke import _png
from desktop_smoke import xwindows
from explorer_smoke import event, focus, keys, launch, wait, window
from gui_smoke import MAGICK, ppm, run
from loop_smoke import check, read_events


BODY = bytes.fromhex("e5f2fa")
SECOND = bytes.fromhex("fce8da")
INPUT = bytes.fromhex("dae9cb")
AREA = bytes.fromhex("efdef8")
ONLINE = (bytes.fromhex("32c689"), bytes.fromhex("f049ba"))
UP, DOWN = bytes.fromhex("3459b2"), bytes.fromhex("ce6715")
OK, PRESSED = bytes.fromhex("408634"), bytes.fromhex("7325d8")


def fixture(home, fallback):
    # loop_smoke.install also fetches example packages. Use its executable peer
    # directly so this profile never needs an artwork cache or a network.
    ghost = home / "ghost/loop"
    master = ghost / "ghost/master"
    shell = ghost / "shell/master"
    pack = home / "balloon/live"
    for path in (master, shell, pack):
        path.mkdir(parents=True)
    peer = master / "loop-engine"
    shutil.copyfile(loop_smoke.__file__, peer)
    peer.chmod(0o700)
    (master / "descript.txt").write_text(
        "charset,UTF-8\ntype,ghost\nname,Loop\nsakura.name,Loop\nsakura.seriko.defaultsurface,0\n"
        "kero.seriko.defaultsurface,-1\nshiori,loop-engine\nshiori.transport,shiori-exe\n")
    # Make the first line unique. Every intermediate scroll position looks
    # alike, so the wheel test doesn't depend on a platform's notch distance.
    talk = r"\0\_q\![set,balloontimeout,0]"
    replies = {"OnKeyPress": {"Reference0": {
        "f4": talk + r"\![enter,onlinemode]Online\e",
        "f5": talk + r"\![leave,onlinemode]\![set,autoscroll,disable]First line" + r"\n." * 24 + r"\e",
        "f6": talk + r"\![open,inputbox,short,-1,seed,--option=noclose]\e",
        "f7": talk + r"\b[2]\![open,textareabox,memo,-1,,--placeholder=TYPE HERE,--reference=extra]\e",
    }}}
    (master / "replies.json").write_text(json.dumps(replies))
    (shell / "descript.txt").write_text("charset,UTF-8\ntype,shell\nname,master\nuse_self_alpha,full\n")
    _png(shell / "surface0.png", 128, 240, bytes.fromhex("596e8cff"))
    (pack / "descript.txt").write_text(
        "charset,UTF-8\ntype,balloon\nname,Live\nuse_self_alpha,full\nfont.name,sans-serif\nfont.height,18\n"
        "origin.x,12\norigin.y,10\nvalidrect.left,12\nvalidrect.top,10\nvalidrect.right,250\nvalidrect.bottom,90\n"
        "arrow0.x,268\narrow0.y,12\narrow1.x,268\narrow1.y,84\n"
        "onlinemarker.x,12\nonlinemarker.y,100\nonlinemarker.interval,100\n"
        "communicatebox.x,10\ncommunicatebox.y,10\ncommunicatebox.width,280\ncommunicatebox.height,28\n"
        "communicatebox.placeholder.color.r,255\ncommunicatebox.placeholder.color.g,0\n"
        "communicatebox.placeholder.color.b,0\n")
    for name, color in (("balloons0", BODY), ("balloons2", SECOND), ("balloonc0", BODY),
                        ("balloonc3", INPUT), ("balloonc5", AREA)):
        if not (fallback and name == "balloonc5"):
            _png(pack / (name + ".png"), 300, 48 if name == "balloonc3" else 128, color + b"\xff")
    for name, color in (("online0", ONLINE[0]), ("online1", ONLINE[1]), ("arrow0", UP),
                        ("arrow1", DOWN), ("ok_up", OK), ("ok_down", PRESSED)):
        _png(pack / (name + ".png"), 20, 18, color + b"\xff")
    return master


class Frame:
    def __init__(self, wid):
        # Read just the mapped Balloon, not a full desktop every 100 ms.
        self.raw = run(*([MAGICK] if MAGICK else []), "import", "-silent", "-window", hex(int(wid)),
                       "-depth", "8", "ppm:-")
        self.width, self.height, self.start = ppm(self.raw)

    def point(self, color):
        pos = self.raw.find(color * 12, self.start)
        if pos >= 0:
            y, x = divmod((pos - self.start) // 3, self.width)
            return x + 6, y + 6

    def text(self, top, bottom):
        # Exclude both arrows and the indicator; their animation or visibility
        # must never count as evidence that actual dialogue text scrolled.
        stride = self.width * 3
        rows = range(self.start + top * stride, self.start + bottom * stride, stride)
        return b"".join(self.raw[p:p + 240 * 3] for p in rows)

    def hint(self):
        # Red placeholder ink, including antialiased edges; not the black draft.
        pixels = self.text(8, 48)
        return sum(r > g + 70 and r > b + 70 for r, g, b in zip(*[iter(pixels)] * 3)) > 20


def observe(proc, wid, stage, matches):
    frame = None

    def sample():
        nonlocal frame
        frame = Frame(wid)
        if matches(frame):
            return frame

    try:
        return wait(proc, stage, sample)
    except RuntimeError as exc:
        if frame is None:
            raise
        colors = (BODY, SECOND, INPUT, AREA, *ONLINE, UP, DOWN, OK, PRESSED)
        visible = [color.hex() for color in colors if frame.point(color)]
        raise RuntimeError(f"{stage}: last Balloon {frame.width}x{frame.height}, RGB strips={visible}") from exc


def online_and_scroll(proc, shell, balloon):
    # Require two complete loops, not just a one-shot swap. At the default
    # 500 ms interval even a sample at the very end of frame 0 takes >=1.5 s.
    times = []
    for i in (0, 1, 0, 1, 0):
        observe(proc, balloon, f"online{i} after {len(times)} samples",
                lambda f: f.point(ONLINE[i]) and not f.point(ONLINE[1 - i]))
        times.append(time.monotonic())
    if times[-1] - times[0] >= 1.5:
        raise AssertionError(f"onlinemarker.interval=100 ignored: {[round(t - times[0], 3) for t in times]} s")

    focus(shell)
    keys("F5")
    first = observe(proc, balloon, "top of long dialogue", lambda f: f.point(DOWN) and not f.point(UP))
    page = first.text(10, 90)
    if page == BODY * (240 * 80):
        raise AssertionError("empty dialogue viewport")
    end = time.monotonic() + 0.4
    frame = first
    while True:
        if not frame.point(BODY) or any(frame.point(rgb) for rgb in ONLINE):
            raise AssertionError("leave,onlinemode did not keep the visible dialogue free of online frames")
        if time.monotonic() >= end:
            break
        time.sleep(0.03)
        frame = Frame(balloon)

    def scrolled(f):
        return f.point(UP) and f.point(DOWN) and f.text(10, 90) != page

    # Hit each painted arrow, then independently scroll over plain text.
    run("xdotool", "mousemove", "--window", balloon, *map(str, first.point(DOWN)), "click", "1")
    middle = observe(proc, balloon, "down arrow scrolled dialogue", scrolled)
    run("xdotool", "mousemove", "--window", balloon, *map(str, middle.point(UP)), "click", "1")
    observe(proc, balloon, "up arrow restored first line", lambda f: not f.point(UP)
            and f.point(DOWN) and f.text(10, 90) == page)
    run("xdotool", "mousemove", "--window", balloon, "100", "45", "click", "5")
    observe(proc, balloon, "wheel scrolled down", scrolled)


def button(proc, master, shell):
    focus(shell)
    keys("F6")
    balloon = window(proc, "YASSP .*Loop .*Balloon 0")
    up = observe(proc, balloon, "balloonc3 with OK", lambda f: f.point(INPUT) and f.point(OK))
    point = up.point(OK)
    run("xdotool", "mousemove", "--window", balloon, *map(str, point), "mousedown", "1")
    try:
        observe(proc, balloon, "held ok_down", lambda f: f.point(PRESSED) == point and not f.point(OK))
        if any(e["ID"] == "OnUserInput" for e in read_events(master)):
            raise AssertionError("OK submitted on press, not release")
    finally:
        run("xdotool", "mouseup", "1")
    event(proc, master, "OnUserInput")
    check(read_events(master), "OnUserInput", Reference0="short", Reference1="seed")
    observe(proc, balloon, "released ok_up", lambda f: f.point(INPUT) and f.point(OK) == point and not f.point(PRESSED))
    focus(shell)
    keys("Escape")
    event(proc, master, "OnUserInputCancel", Reference0="short")


def textarea(proc, master, shell, fallback):
    focus(shell)
    keys("F7")
    balloon = window(proc, "YASSP .*Loop .*Balloon 0")
    skin = SECOND if fallback else AREA
    observe(proc, balloon, "current body 2 hint" if fallback else "balloonc5 hint",
            lambda f: f.raw.startswith(skin * 12, f.start) and f.hint())
    focus(shell)
    if not fallback:
        keys("a", "b", "c", "Return", "x", "y", "z")
        observe(proc, balloon, "two draft lines replacing the hint", lambda f: f.point(AREA) and not f.hint()
                and min(f.text(8, 28)) < 100 and min(f.text(28, 48)) < 100)
        if any(e["ID"] == "OnTextAreaInput" for e in read_events(master)):
            raise AssertionError("plain Enter submitted the textarea")
    keys("ctrl+Return")
    event(proc, master, "OnTextAreaInput")
    # Submit the fallback untouched: the visible placeholder is never input.
    check(read_events(master), "OnTextAreaInput", Reference0="memo", Reference1="" if fallback else "abc\x01xyz",
          Reference2="", Reference3="extra")


def exercise(exe, home, fallback):
    master = fixture(home, fallback)
    with launch(exe, home) as proc:
        try:
            event(proc, master, "OnBoot")
            shell = window(proc, "YASSP .*Loop")
            if not fallback:
                focus(shell)
                keys("F4")
                online_and_scroll(proc, shell, window(proc, "YASSP .*Loop .*Balloon 0"))
                button(proc, master, shell)
            textarea(proc, master, shell, fallback)
            focus(shell)
            keys("ctrl+q")
            if proc.wait(timeout=10):
                raise RuntimeError(f"desktop exit={proc.returncode}")
        except Exception as exc:
            raise RuntimeError(f"fallback={fallback}, last requests: {read_events(master)[-8:]}") from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    args = parser.parse_args()
    auth = Path(os.environ.get("XAUTHORITY", ""))
    if (os.environ.get("YASSP_TEST_DISPLAY") != "1" or not os.environ.get("DISPLAY")
            or not auth.parent.name.startswith("xvfb-run.")):
        parser.error("require YASSP_TEST_DISPLAY=1 on a private xvfb-run -a display")
    for name in ("YASSP_HOME", "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        os.environ.pop(name, None)
    exe = args.exe.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="yassp-live-balloon-") as directory:
        root = Path(directory)
        os.environ.update(HOME=directory, XDG_RUNTIME_DIR=directory, XDG_CONFIG_HOME=str(root / "config"),
                          XDG_CACHE_HOME=str(root / "cache"), XDG_DATA_HOME=str(root / "data"),
                          XDG_STATE_HOME=str(root / "state"), DBUS_SESSION_BUS_ADDRESS="unix:path=/dev/null",
                          GTK_USE_PORTAL="0", GSETTINGS_BACKEND="memory", GDK_BACKEND="x11", GDK_SCALE="1",
                          GDK_DPI_SCALE="1", LC_ALL="C.UTF-8")
        if xwindows("--name", ".+"):
            parser.error("require an empty private Xvfb desktop")
        exercise(exe, root / "primary", False)
        exercise(exe, root / "fallback", True)
    print("x11: online loop/leave, wheel and arrows, OK press/release, textarea and current-body fallback passed")


if __name__ == "__main__":
    main()
