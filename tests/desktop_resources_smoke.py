"""Check resident placement, taskbar hints and native menu/Explorer images on private Xvfb."""

import argparse
import ctypes as c
import os
from pathlib import Path
import tempfile

from desktop_smoke import changed, launch, locator, xclick, xpopup, xwindows
from explorer_smoke import event, focus, keys, search, wait, window
from gui_smoke import MAGICK, capture, ppm, run
from loop_smoke import install, read_events
from preferences_smoke import geometry


LAYERS = {
    "background": bytes.fromhex("38b7ad"),
    "foreground": bytes.fromhex("fa5571"),
    "sidebar": bytes.fromhex("5321ac"),
}
FALLBACK = bytes.fromhex("eb832a")
SELECTED = bytes.fromhex("1b7fc3")
PREVIEWS = {
    "Loop": bytes.fromhex("d337ec"),
    "Zinnia": bytes.fromhex("98fa0d"),
    "Shell": bytes.fromhex("fba414"),
    "Balloon": bytes.fromhex("ff00fe"),  # solid colour survives JPEG YCbCr rounding
    "Ears": bytes.fromhex("fa254d"),
}


def solid(path, rgb):
    run(MAGICK or "convert", "-size", "64x48", "xc:#" + rgb.hex(), "PNG32:" + str(path))


def fixture(home):
    master = install(home, {
        **{f"menu.{layer}.bitmap.filename": f"{layer}.png" for layer in LAYERS},
        "ghostrootbutton.caption": "Switch (&1)",
        "shellrootbutton.caption": "Shell (&2)",
        "balloonrootbutton.caption": "Balloon (&3)",
        "callghostrootbutton.caption": "Call (&4)",
        "dressuprootbutton.caption": "Dress (&5)",
        "OnKeyPress": {"Reference0": {
            "f3": r"\![open,balloonexplorer]\e",
            "f4": r"\_q\![set,balloontimeout,0]\1\s[10]Partner\0Primary\e",
        }},
    })
    ghost = master.parents[1]
    shell = ghost / "shell/master"
    balloon = home / "balloon/watersurface"
    for layer, rgb in LAYERS.items():
        solid(master / f"{layer}.png", rgb)
    # All descriptor paths resolve to a real, deliberately different bitmap.
    solid(shell / "fallback.png", FALLBACK)
    (shell / "descript.txt").write_text(
        "charset,UTF-8\ntype,shell\nname,master\nsakura.bindgroup100.name,Head,Ears,ears.png\n"
        "sakura.bindgroup100.default,1\nmenu.sidebar.width,20\n" +
        "".join(f"menu.{layer}.bitmap.filename,fallback.png\n" for layer in LAYERS), encoding="ascii")

    # Discovery is descriptor-only. Keep the actual running packages first by
    # folder name, and never activate the alternatives during preview checks.
    other = home / "ghost/zinnia/ghost/master"
    other.mkdir(parents=True)
    (other / "descript.txt").write_text("charset,UTF-8\ntype,ghost\nname,Zinnia\nsakura.name,Zinnia\n")
    for folder in (shell.parent / "z-missing", balloon.parent / "z-damaged"):
        folder.mkdir()
        (folder / "descript.txt").write_text(f"charset,UTF-8\nname,{folder.name}\n")
    # Valid 1x1 JPEG frame header, but no scan. A failed native decode
    # must dismiss the previous preview without interrupting the menu.
    (balloon.parent / "z-damaged/thumbnail.jpg").write_bytes(
        bytes.fromhex("ffd8 ffc0 000b 08 0001 0001 01 01 1100 ffd9"))
    solid(ghost / "thumbnail.png", PREVIEWS["Loop"])  # package-only fallback
    # Only Balloons accept JPEG. Ghost descriptor JPEGs must not obscure
    # the package-root PNG when previewing Loop.
    run(MAGICK or "convert", "-size", "64x48", "xc:red", "JPEG:" + str(master / "thumbnail.jpg"))
    solid(other.parents[1] / "thumbnail.png", PREVIEWS["Loop"])  # must not shadow Zinnia
    solid(other / "thumbnail.png", PREVIEWS["Zinnia"])
    solid(shell / "thumbnail.png", PREVIEWS["Shell"])
    # SSP accepts JPEG bytes in thumbnail.png. Later the same package is
    # previewed via the JPEG fallback in the Balloon Explorer.
    for file in balloon.iterdir():
        if file.name.lower() in {"thumbnail.png", "thumbnail.pnr", "thumbnail.jpg", "thumbnail.jpeg"}:
            file.unlink()
    run(MAGICK or "convert", "-size", "64x48", "xc:#" + PREVIEWS["Balloon"].hex(),
        "-quality", "100", "JPEG:" + str(balloon / "thumbnail.png"))
    solid(shell / "ears.png", PREVIEWS["Ears"])
    return master


def taskbar(proc, shell, show_primary):
    focus(shell)
    keys("F4")
    residents = [shell] + [window(proc, "YASSP .*Loop .*" + part)
                           for part in ("Balloon 0", "Shell 1", "Balloon 1")]
    # No WM and no xprop dependency. Inspect the initial EWMH state on each
    # mapped top level; Xlib expands 32-bit ATOM values to native longs.
    x = c.CDLL("libX11.so.6")
    x.XOpenDisplay.restype = c.c_void_p
    x.XInternAtom.restype = c.c_ulong
    display = c.c_void_p(x.XOpenDisplay(None))
    if not display:
        raise RuntimeError("cannot open private X11 display")
    try:
        state = c.c_ulong(x.XInternAtom(display, b"_NET_WM_STATE", False))
        skip = x.XInternAtom(display, b"_NET_WM_STATE_SKIP_TASKBAR", False)
        for wid in residents:
            actual, fmt, count, left = c.c_ulong(), c.c_int(), c.c_ulong(), c.c_ulong()
            data = c.POINTER(c.c_ulong)()
            status = x.XGetWindowProperty(display, c.c_ulong(int(wid)), state, c.c_long(0), c.c_long(64),
                                          False, c.c_ulong(4), c.byref(actual), c.byref(fmt),
                                          c.byref(count), c.byref(left), c.byref(data))
            try:
                if status or left.value or (actual.value and fmt.value != 32):
                    raise RuntimeError(f"cannot read _NET_WM_STATE of {wid}")
                hidden = any(data[i] == skip for i in range(count.value))
                if hidden != (wid != shell or not show_primary):
                    name = run("xdotool", "getwindowname", wid).strip()
                    raise AssertionError(f"{name}: SKIP_TASKBAR={hidden}, show_taskbar={show_primary}")
            finally:
                if data:
                    x.XFree(data)
    finally:
        x.XCloseDisplay(display)


def placement(proc, master, shell, bottom):
    x, y, w, h = geometry(shell)
    if y + h != bottom:
        raise AssertionError(f"default Shell bottom {y + h}, bare Xvfb work area ends at {bottom}")
    # Pull free, then drag back to a point 9px short of the edge. Both moves
    # must change X too: an ignored drag must not be mistaken for a snap.
    for dx, dy, gap in ((-18, -32, 32), (18, 23, 0)):
        start = len(read_events(master))
        run("xdotool", "mousemove", str(x + 95), str(y + 340), "mousedown", "1")
        try:
            run("xdotool", "mousemove", str(x + 95 + dx), str(y + 340 + dy))
            target = x + dx, bottom - h - gap, w, h
            wait(proc, f"drag Shell to {target}", lambda: geometry(shell) == target)
        finally:
            run("xdotool", "mouseup", "1")
        wait(proc, "drag release", lambda: any(e["ID"] == "OnMouseDragEnd" for e in read_events(master)[start:]))
        x, y = target[:2]


def strip(frame, rgb):
    width, _, start = ppm(frame)
    pos = frame.find(rgb * 32, start)
    if pos != -1:
        y, x = divmod((pos - start) // 3, width)
        return x, y


def preview(proc, name):
    def visible():
        frame = capture("x11")
        width, height, _ = ppm(frame)
        for label, rgb in PREVIEWS.items():
            point = strip(frame, rgb)
            if label == name:
                if not point or point[0] < width - 112 or point[1] < height - 96 or frame.count(rgb) < 2000:
                    return False
            elif point:
                return False  # a stale image anywhere, not just in the corner
        return True

    wait(proc, f"bottom-right preview: {name or 'hidden'}", visible)


def explorer(proc, shell, shortcut, query, expected):
    focus(shell)
    keys(shortcut)
    manager = window(proc, "Explorer - Loop")
    focus(manager)
    search(query)
    keys("ctrl+a")
    # Use the actual selected row, not an assumed title/menu/header height.
    x, y = wait(proc, "filtered Explorer row", lambda: strip(capture("x11"), SELECTED))
    run("xdotool", "mousemove", str(x + 16), str(y + 6))
    preview(proc, expected)
    run("xdotool", "mousemove", "0", "0")
    preview(proc, None)
    keys("Escape")
    wait(proc, "Explorer closed", lambda: manager not in xwindows("--name", "^Explorer - "))


def exercise(exe, tmp):
    home = tmp / "data"
    master = fixture(home)
    gtk = tmp / "profile/.config/gtk-3.0"
    gtk.mkdir(parents=True)
    (gtk / "settings.ini").write_text("[Settings]\ngtk-enable-animations=false\n")
    (gtk / "gtk.css").write_text(f"treeview.view:selected {{ background: #{SELECTED.hex()}; }}\n")
    body = locator(master.parents[1] / "shell/master/surface0.png", 59, 336)
    width, height, _ = ppm(capture("x11"))

    def popup(offset):
        focus(shell)
        x, y, _, _ = geometry(shell)
        xclick(x + 95, y + offset, width, height, "right")
        wait(proc, "native popup", lambda: xpopup(pid, b"POPUP_MENU"))

    def skinned():
        frame = capture("x11")
        return (frame.count(LAYERS["background"]) > 5000 and frame.count(LAYERS["sidebar"]) > 1000
                and frame.count(LAYERS["foreground"]) > 1000 and FALLBACK * 16 not in frame)

    with launch(exe, tmp / "styled", home) as (proc, _):
        event(proc, master, "OnBoot")
        shell = window(proc, "YASSP .*Loop")
        pid = int(run("xdotool", "getwindowpid", shell))
        wait(proc, "painted Shell", lambda: body(capture("x11")))
        placement(proc, master, shell, height)
        for key, first, *alternative in (("1", "Loop", "Zinnia"), ("2", "Shell", None), ("3", "Balloon", None),
                                        ("4", "Zinnia"), ("5", "Ears")):
            popup(50 if int(key) % 2 else 340)  # avoid consecutive right double-clicks
            if key == "1":
                for layer in LAYERS:
                    event(proc, master, f"menu.{layer}.bitmap.filename", Method="GET")
                keys("Home")
                wait(proc, "SHIORI background, sidebar and keyboard highlight instead of descriptor", skinned)
            keys(key, "Home")
            preview(proc, first)
            if alternative:
                keys("Down")
                preview(proc, alternative[0])
                keys("Home")
                preview(proc, first)
            keys("Escape")
            preview(proc, None)
            if xpopup(pid, b"POPUP_MENU"):
                xclick(0, 0, width, height)  # GTK may have closed only the child menu
            wait(proc, "popup dismissed", lambda: not xpopup(pid, b"POPUP_MENU"))
        explorer(proc, shell, "ctrl+e", "Zinnia", "Zinnia")  # filtered first row, second package
        balloon = home / "balloon/watersurface"
        (balloon / "thumbnail.png").rename(balloon / "Thumbnail.JpEg")
        explorer(proc, shell, "F3", "watersurface", "Balloon")
        (balloon / "Thumbnail.JpEg").rename(balloon / "thumbnail.jpg")
        explorer(proc, shell, "F3", "watersurface", "Balloon")
        taskbar(proc, shell, False)
        keys("ctrl+q")
        if proc.wait(timeout=10):
            raise RuntimeError("styled desktop failed to quit")
    leaked = [e["Reference0"] for e in read_events(master) if e["ID"] == "OnKeyPress"
              and e.get("Reference0") in ("1", "2", "3", "4", "5", "home", "down", "escape")]
    if leaked:
        raise AssertionError(f"menu keys leaked to SHIORI: {leaked}")

    (home / ".yassp-settings.json").write_text('{"show_taskbar":true,"ghost_menu":false}')
    with launch(exe, tmp / "stock", home) as (proc, _):
        shell = window(proc, "YASSP .*Loop")
        pid = int(run("xdotool", "getwindowpid", shell))
        wait(proc, "restarted Shell", lambda: body(capture("x11")))
        taskbar(proc, shell, True)
        before = capture("x11")[::17]
        popup(340)
        keys("End")

        def stock_frame():
            frame = capture("x11")
            if changed(before, frame[::17]) > 10000:
                return frame

        frame = wait(proc, "painted stock menu", stock_frame)
        if any(rgb * 16 in frame for rgb in (*LAYERS.values(), FALLBACK)):
            raise AssertionError("stock menu still uses Ghost or Shell artwork")
        keys("Return")
        if proc.wait(timeout=10):
            raise RuntimeError("stock menu Quit failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    args = parser.parse_args()
    auth = Path(os.environ.get("XAUTHORITY", ""))
    if (os.environ.get("YASSP_TEST_DISPLAY") != "1" or not os.environ.get("DISPLAY")
            or not auth.parent.name.startswith("xvfb-run.")):
        parser.error("require YASSP_TEST_DISPLAY=1 on a private xvfb-run -a display")
    os.environ.pop("WAYLAND_DISPLAY", None)
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ.update(GDK_BACKEND="x11", GDK_SCALE="1", GDK_DPI_SCALE="1", LC_ALL="C.UTF-8")
    with tempfile.TemporaryDirectory(prefix="yassp-resources-") as directory:
        os.environ["XDG_RUNTIME_DIR"] = directory
        exercise(args.exe.resolve(strict=True), Path(directory))
    print("x11: docking, taskbar preferences, SHIORI menu images, keyboard previews, Explorer hover and stock Quit passed")


if __name__ == "__main__":
    main()
