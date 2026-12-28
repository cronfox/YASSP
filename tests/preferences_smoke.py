"""Restart the real desktop on a private, scale-1 Xvfb after editing preferences."""

import argparse
import json
import os
from pathlib import Path
import tempfile
import time

from desktop_smoke import launch, xpopup, xwindows
from gui_smoke import run
from loop_smoke import install, read_events


def geometry(window):
    fields = dict(line.split(b"=", 1) for line in
                  run("xdotool", "getwindowgeometry", "--shell", window).splitlines())
    return tuple(int(fields[key]) for key in (b"X", b"Y", b"WIDTH", b"HEIGHT"))


def keys(*names):
    run("xdotool", "key", "--delay", "40", *names)


def exercise(exe, tmp):
    home = tmp / "data"
    master = install(home, {"OnKeyPress": {"Reference0": {
        "f4": r"\0\![move,--X=250,--Y=100]\e",
        "f5": r"\0\_qHello\e",
    }}})
    gtk = tmp / "profile/.config/gtk-3.0"
    gtk.mkdir(parents=True)
    (gtk / "settings.ini").write_text("[Settings]\ngtk-enable-animations=false\n", encoding="ascii")
    languages = home / "i18n"
    languages.mkdir()
    for code in ("en", "zh-CN"):
        (languages / f"{code}.lang").write_text(
            f"name=Fixture {code}\nsettings_title=Preferences {code}\nmenu_shell_size=Shell siz&e\n",
            encoding="utf-8")

    def until(stage, probe):
        deadline = time.monotonic() + 5
        while proc.poll() is None and time.monotonic() < deadline:
            result = probe()
            if result:
                return result
            time.sleep(0.03)
        raise RuntimeError(f"{stage}: exit={proc.poll()}, last requests: {read_events(master)[-8:]}")

    def event(name, **refs):
        until(f"{name} {refs}", lambda: any(e["ID"] == name and refs.items() <= e.items()
              for e in read_events(master)[start:]))

    def window(title):
        found, = until(title, lambda: xwindows("--name", f"^{title}$"))
        return found

    def focus(window_id):
        run("xdotool", "windowfocus", "--sync", window_id)

    def balloon_width():
        focus(shell)
        keys("F5")
        return geometry(window("YASSP .*Loop .*Balloon 0"))[2]

    def quit_desktop():
        focus(shell)
        keys("ctrl+q")
        if proc.wait(timeout=10) != 0:
            raise RuntimeError(f"desktop exited with {proc.returncode}")

    start = 0
    with launch(exe, tmp / "first", home) as (proc, _):
        event("OnBoot")
        event("OnLanguageChange", Method="NOTIFY", Reference1="en")
        shell = window("YASSP .*Loop")
        focus(shell)
        keys("ctrl+comma")
        focus(window("Preferences en"))
        keys("Tab", "alt+Down")
        combo = until("language dropdown", lambda: xpopup(proc.pid, b"COMBO"))
        keys("Down", "Down", "Return")
        until("language chosen", lambda: combo not in xwindows("--pid", str(proc.pid)))
        # Tab past Import to the independent Balloon and README choices.
        # Accepting a native popup must not accept the settings dialog.
        keys("Tab", "Tab", "alt+Down")
        combo = until("Balloon encoding dropdown", lambda: xpopup(proc.pid, b"COMBO"))
        keys("Down", "Down", "Return")
        until("Balloon encoding chosen", lambda: combo not in xwindows("--pid", str(proc.pid)))
        keys("Tab", "Right", "Right", "Left")
        settings = home / ".yassp-settings.json"
        if settings.exists() and json.loads(settings.read_text(encoding="utf-8")).get("balloon_encoding"):
            raise RuntimeError("choosing a Balloon encoding applied the draft")
        keys("ctrl+Return")
        event("OnLanguageChange", Method="GET", Reference1="zh-CN")
        focus(window("Preferences zh-CN"))
        encodings = dict(balloon_encoding="UTF-8", readme_encoding="Shift_JIS")

        def saved_encodings():
            return settings.exists() and encodings.items() <= json.loads(settings.read_text(encoding="utf-8")).items()

        until("language and both encodings applied", saved_encodings)
        keys("Right", "space")
        combo = until("README encoding dropdown", lambda: xpopup(proc.pid, b"COMBO"))
        keys("Escape")
        until("README encoding dropdown closed", lambda: combo not in xwindows("--pid", str(proc.pid)))
        window("Preferences zh-CN")
        keys("Escape")
        until("language dialog closed", lambda: not xwindows("--name", "^Preferences "))
        if not saved_encodings():
            raise RuntimeError("Cancel changed the applied encodings")

        # Display > Balloon scale: one point up. Leave the global Shell scale alone.
        focus(shell)
        keys("ctrl+comma")
        focus(window("Preferences zh-CN"))
        keys("Down", "Down", "Tab", "Tab", "Tab", "Right", "Return")
        until("display dialog closed", lambda: not xwindows("--name", "^Preferences "))
        globals_before = json.loads(settings.read_text(encoding="utf-8"))
        if not dict(language="zh-CN", shell_scale=100, balloon_scale=101, **encodings).items() <= globals_before.items():
            raise RuntimeError(f"unexpected display settings: {globals_before}")

        # Only the native context menu should change this Ghost's Shell scale.
        x, y, _, height = geometry(shell)
        pid = int(run("xdotool", "getwindowpid", shell))
        run("xdotool", "mousemove", str(x + 95), str(y + 50), "click", "3")
        until("Shell context menu", lambda: xpopup(pid, b"POPUP_MENU"))
        keys("e", "Home", "Down", "Down", "Down", "Down", "Down", "Return")  # 125%
        until("125% Shell", lambda: geometry(shell)[3] == height * 5 // 4)
        x, y, w, h = geometry(shell)
        # Keep the first motion on opaque skirt pixels until the drag is latched.
        dragged = x - 32, y - 38, w, h
        run("xdotool", "mousemove", str(x + 119), str(y + 425), "mousedown", "1")
        try:
            event("OnMouseDown", Reference4="skirt", Reference5="0")
            run("xdotool", "mousemove", str(dragged[0] + 119), str(dragged[1] + 425))
            until(f"manual drag to {dragged}", lambda: geometry(shell) == dragged)
        finally:
            run("xdotool", "mouseup", "1")
        event("OnMouseDragEnd", Reference3="0")

        # A later move by SakuraScript must not replace the user's last drag.
        focus(shell)
        keys("F4")
        until("temporary scripted move", lambda: geometry(shell)[:2] == (250, 100))
        width = balloon_width()
        if width != 338:  # Watersurface is 335 pixels wide at 100%.
            raise RuntimeError(f"live Balloon width at 101%: {width}")
        quit_desktop()

    start = len(read_events(master))  # Never accept a notification from the first process.
    with launch(exe, tmp / "restart", home) as (proc, _):
        event("OnBoot")
        event("OnLanguageChange", Method="NOTIFY", Reference1="zh-CN")
        shell = window("YASSP .*Loop")
        restored_width = balloon_width()
        if restored_width != width:
            raise RuntimeError(f"Balloon scale lost on restart: width {restored_width}, expected {width}")
        restored = geometry(shell)
        if restored != dragged:
            raise RuntimeError(f"Shell after restart: {restored}, expected manual position and scale {dragged}")
        # Apply the reopened controls without touching either encoding.
        focus(shell)
        keys("ctrl+comma")
        focus(window("Preferences zh-CN"))
        keys("Return")
        until("reopened settings closed", lambda: not xwindows("--name", "^Preferences "))
        quit_desktop()
    if json.loads(settings.read_text(encoding="utf-8")) != globals_before:
        raise RuntimeError("Ghost-specific choices or scripted changes overwrote global settings")

    # A stale selection with a readable descriptor but damaged first image
    # must not lock the user out or start the engine a second time.
    damaged = master.parents[1] / "shell/night"
    damaged.mkdir()
    (damaged / "descript.txt").write_text("charset,UTF-8\nname,Night\n", encoding="utf-8")
    (damaged / "surface0.png").write_bytes(b"bad image")
    personal = home / ".yassp-ghosts.json"
    records = json.loads(personal.read_text(encoding="utf-8"))
    records[0]["choices"]["shell"] = str(damaged)
    personal.write_text(json.dumps(records), encoding="utf-8")
    start = len(read_events(master))
    with launch(exe, tmp / "damaged", home) as (proc, _):
        event("OnBoot", Reference0="Night")
        shell = window("YASSP .*Loop")
        if geometry(shell) != dragged:
            raise RuntimeError("restoring a broken Shell did not fall back to the original")
        quit_desktop()
    if sum(event["ID"] == "OnBoot" for event in read_events(master)[start:]) != 1:
        raise RuntimeError("recovering a broken picture booted the Ghost twice")

    # The implicit original Shell is usable without a catalog name. An
    # oversized replacement must take the same safe path as a malformed PNG.
    (damaged.parent / "master/descript.txt").write_text("charset,UTF-8\n", encoding="utf-8")
    (damaged / "surface0.png").write_bytes(bytes(12) + b"IHDR" + bytes([255]) * 8)
    start = len(read_events(master))
    with launch(exe, tmp / "oversized", home) as (proc, _):
        event("OnBoot", Reference0="Night")
        shell = window("YASSP .*Loop")
        if geometry(shell)[2:] != dragged[2:]:
            raise RuntimeError("could not restore a default Shell without a catalog name")
        quit_desktop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    args = parser.parse_args()
    auth = Path(os.environ.get("XAUTHORITY", ""))
    if not os.environ.get("DISPLAY") or not auth.parent.name.startswith("xvfb-run."):
        parser.error("run on a private X11 display with xvfb-run -a")
    os.environ.pop("WAYLAND_DISPLAY", None)
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ.update(GDK_BACKEND="x11", GDK_SCALE="1", GDK_DPI_SCALE="1", LC_ALL="C.UTF-8")
    with tempfile.TemporaryDirectory(prefix="yassp-preferences-") as directory:
        os.environ["XDG_RUNTIME_DIR"] = directory
        exercise(args.exe.resolve(strict=True), Path(directory))
    print("x11: language, encodings, Balloon scale, manual Shell scale and drag survived restart; script move did not")


if __name__ == "__main__":
    main()
