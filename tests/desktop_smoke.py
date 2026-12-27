"""Exercise the resident desktop on a private scale-1 Xvfb or headless labwc seat."""

import argparse
from contextlib import contextmanager, nullcontext
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

from gui_smoke import MAGICK, capture, kitsune_pixels, ppm, run
from loop_smoke import install, read_events


@contextmanager
def launch(exe, cwd, home):
    # Neither launch directory contains packages. Keep the controller and its
    # workers in a separate process group so a failed assertion cannot strand UI.
    cwd.mkdir()
    profile = home.parent / "profile"
    env = dict(os.environ, YASSP_HOME=str(home), HOME=str(profile),
               XDG_CONFIG_HOME=str(profile / ".config"), XDG_CACHE_HOME=str(profile / ".cache"),
               XDG_DATA_HOME=str(profile / ".local/share"), XDG_STATE_HOME=str(profile / ".local/state"),
               GSETTINGS_BACKEND="memory", GTK_USE_PORTAL="0", DBUS_SESSION_BUS_ADDRESS="unix:path=/dev/null")
    with tempfile.TemporaryFile() as log, subprocess.Popen(
        [exe], cwd=cwd, env=env, stderr=log, start_new_session=True,
    ) as proc:
        try:
            yield proc, log
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)
            log.seek(0)
            sys.stderr.buffer.write(log.read())


def locator(asset, x, y):
    # Match a strip of opaque, unscaled artwork (not glyphs or decorations).
    # Never assume where the compositor mapped a Shell or its Balloon.
    strip = run(MAGICK or "convert", asset, "-crop", f"64x1+{x}+{y}", "-depth", "8", "rgb:-")

    def locate(frame):
        width, _, start = ppm(frame)
        index = frame.find(strip, start)
        if index != -1:
            row, col = divmod((index - start) // 3, width)
            return col - x, row - y

    return locate


def xwindows(*filters):
    # Bare Xvfb: mapped top-levels are direct children of the root. No match
    # while GTK is opening or dismissing a window is a normal search result.
    result = subprocess.run(["xdotool", "search", "--onlyvisible", "--maxdepth", "1", *filters],
                            stdout=subprocess.PIPE, timeout=5)
    if result.returncode != 1:
        result.check_returncode()
    return result.stdout.split()


def xpopup(pid, kind):
    # Query the actual EWMH hint, not just a second window or a changed image.
    # libX11 is already required by xdotool; xprop isn't installed on every seat.
    import ctypes as c

    windows = xwindows("--pid", str(pid))
    x = c.CDLL("libX11.so.6")
    x.XOpenDisplay.restype = c.c_void_p
    x.XInternAtom.restype = c.c_ulong
    display = c.c_void_p(x.XOpenDisplay(None))
    if not display:
        raise RuntimeError("cannot open private X11 display")
    try:
        prop = x.XInternAtom(display, b"_NET_WM_WINDOW_TYPE", False)
        expected = x.XInternAtom(display, b"_NET_WM_WINDOW_TYPE_" + kind, False)
        for window in windows:
            actual, fmt, n, left = c.c_ulong(), c.c_int(), c.c_ulong(), c.c_ulong()
            data = c.POINTER(c.c_ulong)()
            # XGetWindowProperty expands 32-bit XA_ATOM values to native longs.
            status = x.XGetWindowProperty(display, c.c_ulong(int(window)), c.c_ulong(prop),
                                          c.c_long(0), c.c_long(1), False, c.c_ulong(4),
                                          c.byref(actual), c.byref(fmt), c.byref(n), c.byref(left), c.byref(data))
            if data:
                try:
                    if not status and fmt.value == 32 and n.value and data[0] == expected:
                        return window
                finally:
                    x.XFree(data)
    finally:
        x.XCloseDisplay(display)


def changed(before, after):
    # Estimate changed pixel area from every 17th byte (cycles through RGB).
    # grim excludes the cursor. Compare on this seat, not against a theme.
    return sum(a != b for a, b in zip(before, after)) * 17 // 3


def exercise(exe, driver, click, tmp, handled):
    home = tmp / "data"
    home.mkdir()
    gtk = tmp / "profile/.config/gtk-3.0"
    gtk.mkdir(parents=True)
    (gtk / "settings.ini").write_text("[Settings]\ngtk-enable-animations=false\n", encoding="ascii")
    replies = {
        "OnMouseClick": r"\0\_q\q[Handled,OnHandled,right]\e",
        "OnHandled": r"\0\c\e",
    } if handled else {
        "OnMouseDoubleClick": r"\0\_q\q[Pick me,accept,via-click]\e",
        "OnChoiceSelect": (r"\0\_q\_a[OnFollow,from-choice]Follow this link for more news\_a"
                           r"\![open,inputbox,inline,-1]\e"),
        "OnFollow": r"\![close,inputbox,inline]\0\c\e",
        "OnKeyPress": {"Reference0": {
            "f7": r"\![open,dialog,open,--title=Fixture system file,--id=draft]\e",
        }},
    }
    width, height, _ = ppm(capture(driver))
    if handled and driver == "x11":
        # Add a second scope to the running Ghost. The two pairs face inwards
        # with room for both the drag and the scripted return trip.
        primary = width * 4 // 5, height // 5
        partner = width // 24, height // 4
        replies.update({
            "OnKeyPress": {"Reference0": {
                "f4": (r"\_q\![set,balloontimeout,0]\1\s[10]\0"
                       rf"\![move,--X={primary[0]},--Y={primary[1]}]"
                       rf"\1\![move,--X={partner[0]},--Y={partner[1]}]"
                       r"\![set,balloonalign,right]Partner"
                       r"\0\![set,balloonalign,left]\_a[OnSlide,after-drag]Move Shell\_a\e"),
                "f5": r"\C\0\b[-1]\e",
                "f6": r"\C\0\b[0]\e",
            }},
            "OnSlide": (r"\C\0\![move,--base=me,--X=55,--Y=31,--time=900,--event=slide]"
                        r"\![set,balloonoffset,@14,@15]\![notify,OnSlideResumed]\e"),
        })
    master = install(home, replies)
    languages = home / "i18n"
    languages.mkdir()
    for code, label in (("en", "First"), ("zh-CN", "Second")):
        (languages / f"{code}.lang").write_text(
            f"name=Fixture {label}\nsettings_title=YASSP - Fixture {label}\n"
            "import_title=Fixture language file\n"
            f"menu_settings=Fixture {label} Setti&ngs\n", encoding="utf-8")
    shell = locator(master.parents[1] / "shell/master/surface0.png", 59, 336)
    balloon = locator(next((home / "balloon").glob("*/balloons0.png")), 24, 7)

    def press(key):
        if driver == "x11":
            run("xdotool", "key", key)
        else:
            # wtype replaces the seat keymap for each invocation. GTK 3
            # misses mnemonics on single-symbol maps. Include an unpressed
            # Shift key and keep the map alive until GTK processes release.
            mod, _, symbol = key.rpartition("+")
            down = ["-M", mod] if mod else []
            up = ["-m", mod] if mod else []
            run("wtype", *down, "-P", symbol, "-s", "80", "-p", symbol, *up,
                "-s", "60", "-p", "Shift_L")

    def until(stage, probe, timeout=5):
        deadline = time.monotonic() + timeout
        while True:
            if proc.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError(f"{driver}: waiting for {stage}, exit={proc.poll()}, "
                                   f"last requests: {read_events(master)[-10:]}")
            result = probe()
            if result:
                return result
            time.sleep(0.03)

    def event(name, **refs):
        return until(f"{name} {refs}", lambda: next((e for e in read_events(master)
                     if e["ID"] == name and all(e.get(k) == v for k, v in refs.items())), None))

    def sample(frame=None):
        if driver == "wayland":
            if frame is None:
                frame = capture(driver)
            return frame[ppm(frame)[2]::17]

    def body_click(x, y, button="left", count=1):
        def bare_shell():
            frame = capture(driver)
            origin = shell(frame)
            if origin and not balloon(frame):
                return origin, frame

        (left, top), frame = until("Kitsune without balloon", bare_shell)
        for _ in range(count):
            click(left + x, top + y, width, height, button)
        if button == "right":
            return sample(frame)

    def focus_ghost():
        if driver == "x11":
            ghost, = until("Ghost window", lambda: xwindows("--name", "YASSP .*Loop$"))
            run("xdotool", "windowfocus", "--sync", ghost)
            return int(run("xdotool", "getwindowpid", ghost))

    def popup(stage, before, combo=False):
        if driver == "x11":
            pid, kind = (proc.pid, b"COMBO") if combo else (ghost_pid, b"POPUP_MENU")
            return until(stage, lambda: xpopup(pid, kind))

        def appeared():
            now = sample()
            if changed(before, now) > (2000 if combo else 10000):
                return now

        return until(stage, appeared)

    def settings_window(title, bare, menu=None):
        if driver == "wayland":
            # A vanished menu alone is not a settings window. Require a large
            # new surface relative to both the bare Ghost and its open menu.
            def appeared():
                now = sample()
                return changed(bare, now) > 80000 and (menu is None or changed(menu, now) > 40000)

            until("separate settings window", appeared)
            return

        ids = until("settings title " + title, lambda: xwindows("--name", "^YASSP - Fixture " + title + "$"))
        if (len(ids) != 1 or int(run("xdotool", "getwindowpid", ids[0])) != proc.pid
                or len(xwindows("--name", "^YASSP - Fixture ")) != 1):
            raise RuntimeError("settings must be a single top-level window owned by the controller")
        run("xdotool", "windowfocus", "--sync", ids[0])
        return ids[0]

    def dismissed(bare):
        def closed():
            if driver == "x11":
                return not xwindows("--name", "^YASSP - Fixture ")
            return changed(bare, sample()) < 10000

        until("settings closed without quitting the Ghost", closed)
        if driver == "wayland":
            # Closing an xdg toplevel does not return the keyboard to an
            # on-demand layer surface. Give it focus with an actual click.
            body_click(95, 340)
        else:
            focus_ghost()

    def choose_language(commit):
        before = sample()
        press("alt+Down")
        dropdown = popup("native language dropdown", before, combo=True)
        press("Down")  # system default -> Fixture First
        if commit:
            press("Down")  # Fixture Second; Escape must have discarded the first edit
        press("Return" if commit else "Escape")

        def closed():
            if driver == "x11":
                return dropdown not in xwindows("--pid", str(proc.pid))
            return changed(before, sample()) < changed(before, dropdown) // 2

        until("language dropdown dismissed", closed)

    def cancel_picker(dialog, title):
        # Return focus as a WM would. Repeats of the Escape that dismissed
        # the chooser must not discard the pending language selection.
        pattern = "^" + title + "$"
        chooser, = until(title, lambda: xwindows("--name", pattern))
        if int(run("xdotool", "getwindowpid", chooser)) != proc.pid:
            raise RuntimeError("picker must belong to the supervisor")
        run("xdotool", "windowfocus", "--sync", chooser, "keydown", "Escape")
        try:
            until("chooser closed", lambda: not xwindows("--name", pattern))
            run("xdotool", "windowfocus", "--sync", dialog, "keydown", "Escape")
        finally:
            run("xdotool", "keyup", "Escape")

    def saved(**fields):
        path = home / ".yassp-settings.json"
        return path.is_file() and fields.items() <= json.loads(path.read_text(encoding="utf-8")).items()

    def settings(expected):
        bare = body_click(95, 50, "right")
        event("OnMouseClick", Reference3="0", Reference4="head", Reference5="1")
        menu = popup("default menu after unhandled right click", bare)
        press("n")
        press("p")
        dialog = settings_window("First" if expected else "Second", bare, menu)
        if expected:
            if driver == "x11":
                focus_ghost()
                press("ctrl+comma")
                # Wait for a round-trip through the supervisor, not just the
                # second key press, before checking for a duplicate window.
                count = len(read_events(master))
                until("active Ghost during settings", lambda: any(
                    e["ID"] == "OnSecondChange" for e in read_events(master)[count:]))
                if dialog != settings_window("First", bare):
                    raise RuntimeError("opening settings again replaced the original window")
            press("Tab")
            choose_language(False)
            choose_language(True)
            settings_window("First", bare)
            if driver == "x11":
                press("ctrl+o")
                cancel_picker(dialog, "Fixture language file")
                focus_ghost()
                press("F7")
                cancel_picker(dialog, "Fixture system file")
                event("OnSystemDialogCancel", Reference0="open", Reference1="draft")
            if saved(language="zh-CN"):
                raise RuntimeError("confirming the dropdown applied the draft")
            press("ctrl+Return")
            until("applied language", lambda: saved(language="zh-CN", music=False))
            event("OnLanguageChange", Method="GET", Reference0="Fixture Second", Reference1="zh-CN")
            settings_window("Second", bare)
            press("Escape")
            dismissed(bare)
            bare = sample()
            press("ctrl+comma")
            settings_window("Second", bare)
        press("Down")
        press("Tab")
        press("space")
        press("ctrl+Return" if expected else "Return")
        until("music preference saved", lambda: saved(music=expected, video=False, language="zh-CN"))
        if expected:
            # Cancel only the edit after Apply.
            press("Tab")
            press("space")
            press("Escape")
        dismissed(bare)
        if not saved(music=expected, video=False):
            raise RuntimeError("Cancel changed already applied settings")

    def panel(index, *, draft_music=False, resume=False):
        bare = sample()
        press("ctrl+comma")
        settings_window("Second", bare)
        if not resume:
            press("Home")
        for step in range(index):
            press("Down")
            if draft_music and step == 0:
                press("Tab")
                press("space")
                press("shift+Tab")
        press("Tab")
        return bare

    def presentation():
        # Check live Apply and draft cancellation without leaving the shell
        # scaled for the artwork-dependent interaction checks that follow.
        if driver == "wayland":
            original = until("unscaled Shell before zoom", lambda: shell(capture(driver)))
        # No page ID: reopening must resume Playback, one step above Display.
        bare = panel(1, resume=True)
        press("space")
        press("Tab")
        press("Right")
        press("ctrl+Return")
        until("display preferences", lambda: saved(topmost=True, shell_scale=101))
        press("Tab")
        press("Left")
        press("Escape")
        if driver == "x11":
            dismissed(bare)

        def live_scale():
            frame = capture(driver)
            if driver == "wayland" and changed(bare, sample(frame)) >= 80000:
                return False  # the settings window is still mapped
            # The unscaled strip must disappear, but not the underlying Ghost.
            if shell(frame):
                return False
            gold, white, _ = kitsune_pixels(frame, 101)
            return gold > 4000 and white > 11000

        until("resampled Shell on the running Ghost", live_scale)
        if driver == "wayland":
            # The unscaled locator no longer matches, but the same interior
            # point of the skirt remains opaque at 101%.
            click(original[0] + 95, original[1] + 340, width, height)
        if not saved(balloon_scale=100):
            raise RuntimeError("Cancel kept the uncommitted Balloon scale")
        panel(2)
        press("space")
        press("Tab")
        press("Left")
        press("ctrl+Return")
        until("restored scale and topmost", lambda: saved(shell_scale=100, topmost=False))
        press("Escape")
        dismissed(bare)
        until("restored artwork", lambda: shell(capture(driver)))

        bare = panel(3)
        press("Home")
        press("Tab")
        press("End")
        press("Tab")
        press("Home")
        press("ctrl+Return")
        until("instant text and timeout limits", lambda: saved(text_speed=0, balloon_timeout=120, choice_timeout=0))
        press("Escape")
        dismissed(bare)

    def developer_options():
        # The first six activations are private to this About page.
        bare = panel(4)
        for _ in range(6):
            press("space")
        press("Escape")
        dismissed(bare)
        if saved(developer=True):
            raise RuntimeError("developer mode opened before the seventh press")
        # Leave the opt-out as a draft; revealing a page is not Apply.
        bare = panel(4, draft_music=True)
        for _ in range(7):
            press("space")
        until("developer mode without applying other edits", lambda: saved(developer=True, music=True, video=False))
        press("Escape")
        dismissed(bare)
        if b"SHIORI " in os.pread(log.fileno(), 65536, 0):
            raise RuntimeError("unlocking developer options also enabled tracing")

        # The newly inserted page is immediately before About. It must
        # control an already running Ghost, not just the next launch.
        bare = panel(4)
        press("space")
        press("ctrl+Return")
        until("live SHIORI trace", lambda: b" OnSecondChange\n" in os.pread(log.fileno(), 65536, 0))
        press("Escape")
        dismissed(bare)

    def link_click(offset):
        def visible_link():
            frame = capture(driver)
            origin = balloon(frame)
            if not origin:
                return None
            # Watersurface's first row starts at (17,19). Wait for actual ink
            # around the target; the previous, shorter choice must not suffice.
            x, y = origin[0] + offset, origin[1] + 25
            _, _, start = ppm(frame)
            for row in range(y - 6, y + 9):
                i = start + (row * width + x - 6) * 3
                if any(r < 140 for r in frame[i:i + 36:3]):
                    return x, y

        point = until(f"balloon link at x={offset}", visible_link)
        if driver == "x11" and xpopup(ghost_pid, b"POPUP_MENU"):
            raise RuntimeError("a popup stole the Ghost's balloon interaction")
        click(*point, width, height)

    def independent_windows():
        # Xvfb has no window manager: each of these must be a distinct,
        # mapped child of the root, not just a drawing in another window.
        names = ("", " .*Balloon 0", " .*Shell 1", " .*Balloon 1")

        def visible(part):
            return xwindows("--name", "^YASSP .*Loop" + part + "$")

        def position(window):
            fields = dict(line.split(b"=", 1) for line in
                          run("xdotool", "getwindowgeometry", "--shell", window).splitlines())
            return int(fields[b"X"]), int(fields[b"Y"])

        def shifted(point, dx, dy):
            return point[0] + dx, point[1] + dy

        def drag(index, grab, dx, dy):
            x, y = shifted(expected[index], *grab)
            destination = shifted(expected[index], dx, dy)
            run("xdotool", "mousemove", str(x), str(y), "mousedown", "1")
            try:
                run("xdotool", "mousemove", str(x + dx), str(y + dy))
                until(f"live drag of {names[index] or 'primary Shell'} to {destination}",
                      lambda: position(windows[index]) == destination)
            finally:
                run("xdotool", "mouseup", "1")
            expected[index] = destination

        def expect(stage, hidden=False):
            def matches():
                for i, (name, window) in enumerate(zip(names, windows)):
                    if hidden and i == 1:
                        if visible(name):
                            return False
                    elif visible(name) != [window] or position(window) != expected[i]:
                        return False
                return True

            until(f"{stage}: {expected}", matches)

        until("dismissed handled choice", lambda: not balloon(capture(driver)))
        focus_ghost()
        press("F4")
        windows = []
        for name in names:
            window, = until("visible Loop" + name, lambda: visible(name))
            windows.append(window)
        if len(set(windows)) != 4 or any(int(run("xdotool", "getwindowpid", w)) != ghost_pid for w in windows):
            raise RuntimeError(f"expected four independent Ghost windows, got {windows}")
        # Directional Watersurface art uses even IDs on the left and odd
        # IDs on the right. Match the distinct MAIN SYS and MENU INPUT bars.
        partner_shell = locator(master.parents[1] / "shell/master/surface10.png", 44, 91)
        partner_balloon = locator(home / "balloon/watersurface/balloonk1.png", 24, 7)

        def painted():
            frame = capture(driver)
            origins = [shell(frame), balloon(frame), partner_shell(frame), partner_balloon(frame)]
            if origins == [position(window) for window in windows]:
                return origins

        expected = until("all four windows painted", painted)
        expected[0], expected[2] = primary, partner
        expect("initial scripted placement")

        # Start in blank Watersurface content, not the link. A release
        # mistaken for a click would dismiss this anchor-only dialogue.
        drag(1, (125, 75), 19, -21)
        expect("only primary Balloon moved")
        drag(0, (95, 340), -32, -38)
        event("OnMouseDragEnd", Reference3="0")
        expected[1] = shifted(expected[1], -32, -38)
        expect("primary Balloon followed with user offset intact")
        drag(3, (125, 60), -13, 17)
        expect("only partner Balloon moved")
        drag(2, (75, 90), 26, -20)
        event("OnMouseDragEnd", Reference3="1")
        expected[3] = shifted(expected[3], 26, -20)
        expect("only partner pair moved")

        link_click(28)
        event("OnSlide", Reference0="after-drag")
        if any(e["ID"] == "OnMouseClick" and e.get("Reference5") == "0" for e in read_events(master)):
            raise RuntimeError("drag leaked a Shell click")
        x = expected[0][0]
        until("intermediate relative move", lambda: x < position(windows[0])[0] < x + 55)
        expected[0] = shifted(expected[0], 55, 31)
        expected[1] = shifted(expected[1], 55 + 14, 31 + 15)
        completed = event("OnMoveComplete", Method="NOTIFY", Reference0="slide", Reference1="0",
                          Reference2="complete", Reference3=str(expected[0][0]), Reference4=str(expected[0][1]))
        if event("OnSlideResumed")["observed"] < completed["observed"]:
            raise RuntimeError("synchronous script continued before movement completed")
        expect("relative move plus scripted and user Balloon offsets")

        focus_ghost()
        press("F5")
        expect("hidden primary Balloon", hidden=True)
        press("F6")
        expect("restored primary Balloon retained its window and offsets")
        until("restored artwork in each window", lambda: painted() == expected)

    def wayland_drag():
        # No global window coordinates on Wayland. Compare both pieces of
        # artwork in the same compositor frame, including on subsurface seats.
        def pair():
            frame = capture(driver)
            body, bubble = shell(frame), balloon(frame)
            if body and bubble:
                return body, bubble

        body, bubble = until("Shell and Balloon", pair)
        bx, by = bubble
        dy = 26 if by + 176 + 26 <= height else -26
        moved = bx, by + dy

        def move_balloon(move):
            move(bx + 125, by + 75 + dy)
            until("Balloon moved without Shell", lambda: pair() == (body, moved))

        click(bx + 125, by + 75, width, height, drag=move_balloon)

        x, y = body
        direction = -1 if min(y, moved[1]) >= 60 else 1

        def move_shell(move):
            # GTK queues OnMouseDragStart before it requests a compositor
            # grab. Keep dragging across frames until labwc actually moves it.
            move(x + 95, y + 340 + 10 * direction)
            event("OnMouseDragStart", Reference3="0")

            def followed():
                current = pair()
                if current:
                    new_body, new_bubble = current
                    dx, dy = new_body[0] - x, new_body[1] - y
                    return dy * direction >= 20 and new_bubble == (moved[0] + dx, moved[1] + dy)

            for distance in range(14, 61, 4):
                move(x + 95, y + 340 + distance * direction)
                if followed():
                    return
            # The last motion can still be awaiting a surface commit.
            until("Shell carried the displaced Balloon", followed)

        click(x + 95, y + 340, width, height, drag=move_shell)

    with launch(exe, tmp / "start", home) as (proc, log):
        ready = f"desktop: {driver} ".encode()
        until("native window", lambda: ready in os.pread(log.fileno(), 65536, 0), timeout=15)
        event("OnBoot")
        event("OnLanguageChange", Method="NOTIFY", Reference0="Fixture First", Reference1="en",
              Reference2=str(languages.resolve()))
        until("visible Kitsune", lambda: shell(capture(driver)))
        ghost_pid = focus_ghost()

        if handled:
            body_click(95, 50, "right")
            event("OnMouseClick", Reference3="0", Reference4="head", Reference5="1")
            link_click(28)
            event("OnHandled", Reference0="right")
            if driver == "x11":
                independent_windows()
            press("ctrl+q")
        else:
            with launch(exe, tmp / "again", home) as (second, feedback):
                if second.wait(timeout=5) != 0 or b"already running" not in os.pread(feedback.fileno(), 65536, 0):
                    raise RuntimeError("second launch did not acknowledge the resident instance")

            body_click(95, 340)
            hit = event("OnMouseClick", Reference3="0", Reference4="skirt", Reference5="0")
            if abs(int(hit["Reference0"]) - 95) > 1 or abs(int(hit["Reference1"]) - 340) > 1:
                raise RuntimeError(f"wrong logical click coordinates: {hit}")
            body_click(95, 50, count=2)
            event("OnMouseDoubleClick", Reference3="0", Reference4="head", Reference5="0")
            if driver == "wayland":
                wayland_drag()
            link_click(28)
            event("OnChoiceSelectEx", Reference0="Pick me", Reference1="accept", Reference2="via-click")
            event("OnChoiceSelect", Reference0="accept")
            link_click(100)
            event("OnFollow", Reference0="from-choice")
            until("editor dismissed by the anchor script", lambda: not balloon(capture(driver)))
            press("F2")
            event("OnKeyPress", Reference0="f2")

            settings(True)
            presentation()
            developer_options()
            # A second right press on the head would be a native double-click.
            bare = body_click(95, 340, "right")
            popup("reopened menu", bare)
            press("End")
            press("Return")

        if proc.wait(timeout=10) != 0:
            raise RuntimeError(f"resident exited with {proc.returncode}")
        events = read_events(master)
        ids = [e["ID"] for e in events]
        lifecycle = ["load", "OnFirstBoot", "OnBoot", "OnCloseAll", "OnClose", "OnDestroy", "unload"]
        if [i for i in ids if i in lifecycle] != lifecycle:
            raise RuntimeError(f"unexpected load/boot or shutdown sequence: {ids}")
        buttons = [i for i in ids if i in ("OnMouseDown", "OnMouseUp", "OnMouseClick")]
        if buttons[:3] != ["OnMouseDown", "OnMouseUp", "OnMouseClick"]:
            raise RuntimeError(f"unexpected button sequence: {buttons}")
        if not handled and any(e["ID"] == "OnKeyPress" and e.get("Reference0") in ("n", "p", "down", "escape", "end", "return")
                               for e in events):
            raise RuntimeError("menu or settings navigation leaked to SHIORI")

    if not handled:
        # The action must be the inverse of the persisted setting, not a
        # hardcoded enable or a check mark cached by the previous process.
        with launch(exe, tmp / "restarted", home) as (proc, log):
            until("restarted desktop", lambda: ready in os.pread(log.fileno(), 65536, 0), timeout=15)
            ghost_pid = focus_ghost()
            event("OnLanguageChange", Method="NOTIFY", Reference0="Fixture Second", Reference1="zh-CN")
            settings(False)
            if not saved(text_speed=0, balloon_timeout=120, choice_timeout=0):
                raise RuntimeError("an unrelated edit after restart reset the dialogue controls")
            if b"SHIORI " in os.pread(log.fileno(), 65536, 0):
                raise RuntimeError("developer mode persisted a session-only trace")
            bare = panel(4)
            press("space")
            press("ctrl+Return")
            until("re-enabled trace", lambda: b" OnSecondChange\n" in os.pread(log.fileno(), 65536, 0))
            press("Tab")  # SHIORI inspector
            press("Tab")  # Disable developer mode
            if driver == "x11":
                # Hold Return through the native button's delayed activation.
                # Once the button disappears, repeats must not turn into OK.
                run("xdotool", "keydown", "Return")
                try:
                    until("turn developer mode off", lambda: saved(developer=False, music=False))
                    run("xdotool", "keydown", "Return")
                finally:
                    run("xdotool", "keyup", "Return")
                key_events = len(read_events(master))
                until("Ghost tick after key release", lambda: any(
                    e["ID"] == "OnSecondChange" for e in read_events(master)[key_events:]))
                if not xwindows("--name", "^YASSP - Fixture Second$"):
                    raise RuntimeError("held Return submitted the dialog after disabling developer mode")
            else:
                press("space")
                until("turn developer mode off", lambda: saved(developer=False, music=False))
            press("Escape")
            dismissed(bare)
            offset = os.fstat(log.fileno()).st_size
            press("F3")
            event("OnKeyPress", Reference0="f3")
            if b" OnKeyPress\n" in os.pread(log.fileno(), 65536, offset):
                raise RuntimeError("leaving developer mode kept tracing live input")
            if driver == "x11":
                # A wxFileDialog runs its own event loop. Closing the last
                # Ghost must still reach the supervisor and dismiss the picker.
                press("ctrl+comma")
                settings_window("Second", None)
                press("ctrl+o")
                until("chooser before shutdown", lambda: xwindows("--name", "^Fixture language file$"))
                focus_ghost()
            press("ctrl+q")
            if proc.wait(timeout=10) != 0:
                raise RuntimeError("restart did not exit cleanly")


def xclick(x, y, width, height, button="left"):
    run("xdotool", "mousemove", str(x), str(y), "click", {"left": "1", "right": "3"}[button])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("driver", choices=("x11", "wayland"))
    args = parser.parse_args()
    display = "DISPLAY" if args.driver == "x11" else "WAYLAND_DISPLAY"
    if os.environ.get("YASSP_TEST_DISPLAY") != "1" or not os.environ.get(display):
        parser.error(f"require YASSP_TEST_DISPLAY=1 and explicit {display} on a private test desktop")
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ.pop("DISPLAY" if args.driver == "wayland" else "WAYLAND_DISPLAY", None)
    os.environ.update(GDK_BACKEND=args.driver, GDK_SCALE="1", GDK_DPI_SCALE="1", LC_ALL="C.UTF-8")
    exe = args.exe.resolve(strict=True)
    if args.driver == "wayland":
        from wayland_pointer import pointer
        device = pointer()
    else:
        device = nullcontext(xclick)
    with device as click:
        if args.driver == "wayland":
            run("wtype", "-k", "Shift_L")  # advertise a keyboard before GTK connects
        for handled in (False, True):
            with tempfile.TemporaryDirectory(prefix="yassp-desktop-") as directory:
                exercise(exe, args.driver, click, Path(directory), handled)
    print(f"{args.driver}: launch, independent drags, gestures, choice, editor, submenus, language, live zoom, timing, Apply/Cancel, developer mode, trace and restart passed")


if __name__ == "__main__":
    main()
