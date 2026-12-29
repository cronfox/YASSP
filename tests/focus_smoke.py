"""Verify uninterrupted typing outside a resident on a private managed desktop."""

import argparse
from contextlib import nullcontext
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

from balloon_live_smoke import INPUT, SECOND, fixture
from balloon_smoke import _png
from desktop_smoke import xclick
from explorer_smoke import launch
from gui_smoke import capture, ppm, run
from loop_smoke import check, read_events


def exercise(exe, driver, root, click, listed):
    from gi.repository import GLib, Gtk
    context = GLib.MainContext.default()

    def until(label, probe):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            while context.pending():
                context.iteration(False)
            if result := probe():
                return result
            time.sleep(0.02)
        raise AssertionError(f"{driver}: waiting for {label}, taskbar={listed}")

    def press(key):
        if driver == "wayland":
            run("wtype", "-P", key, "-s", "60", "-p", key, "-s", "60", "-p", "Shift_L")
        else:
            run("xdotool", "key", key)

    home = root / "data"
    master = fixture(home, False)
    shell = bytes.fromhex("5395bf")
    _png(home / "ghost/loop/shell/master/surface0.png", 128, 240, bytes.fromhex("14293aff"),
         (1, 1, 126, 238, shell + b"\xff"))
    (home / ".yassp-settings.json").write_text(json.dumps({"show_taskbar": listed, "topmost": not listed}))
    # The second skin proves the resident has hidden and remapped its windows.
    (master / "replies.json").write_text(json.dumps({
        "OnBoot": (r"\0\s[0]\_q\![set,balloontimeout,0]\_w[250]First\_w[250]"
                   r"\b[-1]\s[-1]\_w[250]\s[0]\b[2]Second\e"),
        "OnKeyPress": {"Reference0": {"f7": r"\![open,inputbox,typed,-1]\e"}},
    }))

    def remapped():
        screen = capture(driver)
        width, height, start = ppm(screen)
        offset = screen.find(shell * 64, start)
        if offset >= start and SECOND * 64 in screen:
            y, x = divmod((offset - start) // 3, width)
            return x + 32, y, width, height

    editor = Gtk.Window(title="External editor")
    field = Gtk.Entry()
    editor.add(field)
    editor.show_all()
    field.grab_focus()
    editor.present()
    until("initial editor focus", field.has_focus)
    press("a")
    until("initial editor text", lambda: field.get_text() == "a")
    # Even briefly losing and restoring focus can cancel an IME composition.
    losses = []
    field.connect("focus-out-event", lambda *_: losses.append(True))
    with launch(exe, home) as proc:
        point = until("remapped Shell and Balloon", remapped)
        if losses or not field.has_focus():
            raise AssertionError(f"{driver}: resident stole editor focus, taskbar={listed}")
        press("b")
        until("continued typing", lambda: field.get_text() == "ab")
        if losses or any(e["ID"] == "OnKeyPress" for e in read_events(master)):
            raise AssertionError("passive presentation interrupted typing")
        click(*point)
        until("intentional focus transfer", lambda: not field.has_focus())
        press("F7")
        until("Ghost input box", lambda: INPUT * 40 in capture(driver))
        press("x")
        press("Return")
        until("Ghost input", lambda: any(e["ID"] == "OnUserInput" for e in read_events(master)))
        check(read_events(master), "OnUserInput", Reference0="typed", Reference1="x")
        if driver == "x11":
            run("xdotool", "key", "ctrl+q")
        else:
            run("wtype", "-M", "ctrl", "q", "-m", "ctrl")
        if proc.wait(timeout=8):
            raise AssertionError("resident shutdown failed")
    editor.destroy()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("driver", choices=("x11", "wayland"))
    args = parser.parse_args()
    wayland = args.driver == "wayland"
    private = (os.environ.get("WLR_BACKENDS") == "headless" and os.environ.get("WAYLAND_DISPLAY") if wayland
               else Path(os.environ.get("XAUTHORITY", "")).parent.name.startswith("xvfb-run.") and os.environ.get("DISPLAY"))
    if os.environ.get("YASSP_TEST_DISPLAY") != "1" or not private:
        parser.error("requires private headless labwc or managed xvfb-run")
    os.environ.pop("DISPLAY" if wayland else "WAYLAND_DISPLAY", None)
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ.update(GDK_BACKEND=args.driver, GTK_USE_PORTAL="0", GSETTINGS_BACKEND="memory")
    import gi
    gi.require_version("Gtk", "3.0")
    if wayland:
        from wayland_pointer import pointer
        device = pointer()
        # Removing the last keyboard can itself generate a focus-out. Keep
        # a virtual keyboard attached until the input witness is finished.
        keyboard = subprocess.Popen(["wtype", "-k", "Shift_L", "-"], stdin=subprocess.PIPE)
    else:
        device = nullcontext(xclick)
        keyboard = nullcontext()
        deadline = time.monotonic() + 5
        while b"0x" not in run("xprop", "-root", "_NET_SUPPORTING_WM_CHECK"):
            if time.monotonic() >= deadline:
                raise RuntimeError("X11 focus test requires a window manager")
            time.sleep(0.04)
    with keyboard, device as click:
        for listed in (True, False):
            with tempfile.TemporaryDirectory(prefix="yassp-focus-") as tmp:
                exercise(args.exe.resolve(strict=True), args.driver, Path(tmp), click, listed)
    print(f"{args.driver}: kept external typing through maps, then accepted a click and Ghost input")


if __name__ == "__main__":
    main()
