"""Exercise StatusNotifierItem on a private session bus under labwc or bare Xvfb."""

from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from xml.etree import ElementTree

import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
import gi

gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf, GLib

from balloon_live_smoke import fixture
from host_smoke import TIMEOUT, expect, stop_session
from loop_smoke import check, read_events


WATCHER = "org.kde.StatusNotifierWatcher"
ITEM = "org.kde.StatusNotifierItem"
COLORS = {"YASSP/Loop": bytes.fromhex("36b481"), "YASSP/Second": bytes.fromhex("cb427e"),
          "YASSP/Normal": bytes.fromhex("457bc8"), "YASSP/Stock": None, "YASSP/MinOnly": None}
MINIMIZED = bytes.fromhex("ec920d")
SCRIPT_FINAL = bytes.fromhex("973ace")


class Watcher(dbus.service.Object):
    def __init__(self, bus):
        super().__init__(bus, "/StatusNotifierWatcher")
        self.items = set()
        self.host = False
        self.queried = False
        bus.request_name(WATCHER)

    @dbus.service.signal(dbus.PROPERTIES_IFACE, signature="sa{sv}as")
    def PropertiesChanged(self, interface, properties, invalidated):
        pass

    def set_host(self, active):
        self.host = active
        self.PropertiesChanged(WATCHER, {"IsStatusNotifierHostRegistered": active}, [])

    @dbus.service.method(dbus.PROPERTIES_IFACE, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        self.queried = True
        return {"IsStatusNotifierHostRegistered": self.host, "ProtocolVersion": 0,
                "RegisteredStatusNotifierItems": dbus.Array([s + p for s, p in self.items], signature="s")}

    @dbus.service.method(dbus.PROPERTIES_IFACE, in_signature="ss", out_signature="v")
    def Get(self, interface, name):
        return self.GetAll(interface)[name]

    @dbus.service.method(WATCHER, in_signature="s", out_signature="", sender_keyword="sender")
    def RegisterStatusNotifierItem(self, path, sender=None):
        # Ayatana shares a single connection between independent item paths.
        self.items.add((sender, path))


def write_icon(path, rgb):
    # One opaque 16x16 BGRA DIB, followed by a DWORD-aligned AND mask.
    dib = struct.pack("<IiiHH6I", 40, 16, 32, 1, 32, 0, 1024, 0, 0, 0, 0)
    dib += (rgb[::-1] + b"\xff") * 256 + bytes(64)
    header = struct.pack("<3H4B2H2I", 0, 1, 1, 16, 16, 0, 0, 1, 32, len(dib), 22)
    path.write_bytes(header + dib)


def install(home):
    first = fixture(home, False)  # generated Shell, Balloon and executable SHIORI peer
    masters = {"Loop": first}
    for title in COLORS:
        name = title.split("/")[1]
        if name == "Loop":
            continue
        master = home / f"ghost/{name.lower()}/ghost/master"
        shutil.copytree(first.parents[1], master.parents[1])
        masters[name] = master

    # Closing Second minimizes the others only after the panel has registered.
    minimize = r"\![set,windowstate,minimize]\e"
    for name, master in masters.items():
        desc = master / "descript.txt"
        text = desc.read_text().replace("Loop", name)
        rgb = COLORS[f"YASSP/{name}"]
        if rgb is not None:
            text += "icon,./face.ico\n"
            write_icon(master / "face.ico", rgb)
        if name != "Second":
            text += "icon.minimize,./away.ico\n"
            # A descriptor must never pick up the package-root copy.
            write_icon(master.parents[1] / "away.ico", COLORS["YASSP/Second"])
        if name in ("Loop", "MinOnly"):
            write_icon(master / "away.ICO", MINIMIZED)
        elif name == "Normal":
            (master / "away.ico").write_bytes(b"broken")
        desc.write_text(text)
        replies = {"OnOtherGhostClosed": minimize}
        if name == "Loop":
            write_icon(master / "cycle00.ico", rgb)
            write_icon(master / "cycle01.ico", SCRIPT_FINAL)
            animation = r"\![set,tasktrayicon,cycle.ico,--duration=40,--runcount=1]"
            replies["OnWindowStateRestore"] = [animation + minimize, minimize]
        (master / "replies.json").write_text(json.dumps(replies))
    return masters


def wait(proc, what, probe):
    context = GLib.MainContext.default()
    deadline = time.monotonic() + TIMEOUT
    while proc.poll() is None and time.monotonic() < deadline:
        if probe():
            return
        if not context.iteration(False):
            time.sleep(0.01)
    raise RuntimeError(f"waiting for {what}, exit={proc.poll()}")


def icon_path(props):
    name = props["IconName"]
    if not name or "/" in name or name.endswith(".png"):
        raise AssertionError(f"not an icon theme name: {name!r}")
    return Path(props["IconThemePath"]) / (name + ".png")


def pixels(icon):
    image = GdkPixbuf.Pixbuf.new_from_file(str(icon))
    channels = image.get_n_channels()
    center = image.get_height() // 2 * image.get_rowstride() + image.get_width() // 2 * channels
    return image.get_pixels()[center:center + channels]


def current_icon(item):
    return icon_path(item.GetAll(ITEM, dbus_interface=dbus.PROPERTIES_IFACE, timeout=TIMEOUT))


def panel(proc, bus):
    watcher = Watcher(bus)
    wait(proc, "watcher discovery without a panel", lambda: watcher.queried)
    watcher.set_host(True)
    wait(proc, "all tray registrations", lambda: len(watcher.items) == len(COLORS))
    items = {}
    for sender, path in watcher.items:
        item = bus.get_object(sender, path, introspect=False)
        props = item.GetAll(ITEM, dbus_interface=dbus.PROPERTIES_IFACE, timeout=TIMEOUT)
        title = props["Title"]
        expect(title, props["Status"], "Active")
        icon = icon_path(props)
        color = pixels(icon)
        if COLORS[title] is not None:
            expect(f"{title} icon", color, (COLORS[title] + b"\xff")[:len(color)])
        menu = dbus.Interface(bus.get_object(sender, props["Menu"], introspect=False), "com.canonical.dbusmenu")
        items[title] = (item, menu, icon)
    expect("tray owners", set(items), set(COLORS))
    return watcher, items


def click(menu, label):
    _, (_, _, children) = menu.GetLayout(0, -1, dbus.Array([], signature="s"), timeout=TIMEOUT)
    actions = {props["label"].replace("_", ""): ident for ident, props, _ in children
               if "label" in props and props.get("visible", True) and props.get("enabled", True)}
    if label not in actions:
        raise AssertionError(f"missing {label!r} in {actions}")
    menu.Event(actions[label], "clicked", dbus.Int32(0, variant_level=1), dbus.UInt32(0), timeout=TIMEOUT)


def exercise(proc, masters):
    def seen(master, name):
        return sum(e["ID"] == name for e in read_events(master))

    first, second = masters["Loop"], masters["Second"]
    wait(proc, "boot without a host", lambda: all(seen(m, "OnBoot") for m in masters.values()))
    address = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    with closing(dbus.bus.BusConnection(address)) as bus:
        panel(proc, bus)
        # The release builder also has Ayatana installed. A successful menu
        # alone cannot distinguish the AppImage's provider from the host's.
        launcher = Path(proc.args[0])
        if launcher.name == "AppRun":
            lib = launcher.parent / "usr/lib"
            maps = Path(f"/proc/{proc.pid}/maps").read_text()
            for name in ("libayatana-appindicator3.so.1", "libdbusmenu-gtk3.so.4", "libdbusmenu-glib.so.4"):
                if f" {lib / name}\n" not in maps:
                    raise AssertionError(f"Tray did not load bundled {name}")
    # A fresh watcher has a different unique name and no registration history.
    with closing(dbus.bus.BusConnection(address)) as bus:
        watcher, items = panel(proc, bus)
        item, menu, icon = items["YASSP/Loop"]
        old, other, other_icon = items["YASSP/Second"]
        original = {title: path.read_bytes() for title, (_, _, path) in items.items()}
        expect("stock fallback before minimize", original["YASSP/MinOnly"], original["YASSP/Stock"])
        click(other, "Close")
        wait(proc, "Second cleanup", lambda: seen(second, "unload") and not other_icon.exists())
        check(read_events(second), "OnClose", Reference0="user")
        # A panel may fetch Status after the PNG and resident are gone.
        expect("retired tray item", old.Get(ITEM, "Status", dbus_interface=dbus.PROPERTIES_IFACE,
                                             timeout=TIMEOUT), "Passive")
        wait(proc, "remaining Ghosts minimized", lambda: all(
            seen(m, "OnWindowStateMinimize") for name, m in masters.items() if name != "Second"))
        for title in ("YASSP/Loop", "YASSP/MinOnly"):
            target = items[title][0]
            wait(proc, f"{title} minimized icon", lambda: pixels(current_icon(target))[:3] == MINIMIZED)
        for title in ("YASSP/Normal", "YASSP/Stock"):
            expect(f"{title} minimize fallback", current_icon(items[title][0]).read_bytes(), original[title])
        expect("premature restore", seen(first, "OnWindowStateRestore"), 0)
        # Restoring the Ghost without a normal ICO must remove its away icon.
        mini, mini_menu, _ = items["YASSP/MinOnly"]
        click(mini_menu, "YASSP/MinOnly")
        wait(proc, "stock on restore", lambda: current_icon(mini).read_bytes() == original["YASSP/MinOnly"])
        # Older Ayatana versions expose activation only as the first menu entry.
        xml = item.Introspect(dbus_interface=dbus.INTROSPECTABLE_IFACE, timeout=TIMEOUT)
        if ElementTree.fromstring(xml).find(f"./interface[@name='{ITEM}']/method[@name='Activate']") is not None:
            item.Activate(0, 0, dbus_interface=ITEM, timeout=TIMEOUT)
        else:
            click(menu, "YASSP/Loop")
        wait(proc, "tray activation", lambda: seen(first, "OnWindowStateMinimize") == 2)
        item.SecondaryActivate(0, 0, dbus_interface=ITEM, timeout=TIMEOUT)
        wait(proc, "middle-click activation", lambda: seen(first, "OnWindowStateMinimize") == 3)
        wait(proc, "minimized icon over animation", lambda: pixels(current_icon(item))[:3] == MINIMIZED)
        # The watcher can outlive the actual panel. Losing the last restore
        # route must bring the Ghost back without a click.
        watcher.set_host(False)
        wait(proc, "restore on panel loss", lambda: all(
            seen(m, "OnWindowStateRestore") == (3 if name == "Loop" else 1)
            for name, m in masters.items() if name != "Second"))
        watcher.items.clear()
        watcher.set_host(True)
        wait(proc, "new panel", lambda: len(watcher.items) == len(COLORS) - 1)
        restored = {}
        for sender, path in watcher.items:
            live = bus.get_object(sender, path, introspect=False)
            props = live.GetAll(ITEM, dbus_interface=dbus.PROPERTIES_IFACE, timeout=TIMEOUT)
            title = props["Title"]
            if title == "YASSP/Loop":
                wait(proc, "restored script animation", lambda: pixels(current_icon(live))[:3] == SCRIPT_FINAL)
                icon = current_icon(live)
            else:
                wait(proc, f"{title} restored icon", lambda: current_icon(live).read_bytes() == original[title])
            restored[title] = dbus.Interface(bus.get_object(sender, props["Menu"], introspect=False),
                                             "com.canonical.dbusmenu")
        expect("restored tray owners", set(restored), set(COLORS) - {"YASSP/Second"})
        click(restored["YASSP/Loop"], "Quit all")
        expect("desktop exit", proc.wait(timeout=TIMEOUT), 0)
        check(read_events(first), "OnCloseAll", Reference0="user")
        expect("icon cleanup", icon.exists(), False)


def run():
    DBusGMainLoop(set_as_default=True)
    home = Path(os.environ["HOME"]) / "data"
    masters = install(home)
    cmd = [sys.argv[1], "--profile", home, "--sstp-listen", "none", "--ghost", *map(str.lower, masters)]
    with tempfile.TemporaryFile() as log, subprocess.Popen(
            cmd, cwd=home.parent, start_new_session=True, stderr=log) as proc:
        try:
            exercise(proc, masters)
        except BaseException:
            stop_session(proc)
            raise
        finally:
            log.seek(0)
            errors = log.read()
            sys.stderr.buffer.write(errors)
        if b"IconUnavailable" in errors or b"InvalidIcon" in errors:
            raise AssertionError("valid Ghost icon rejected")
        if b"Gtk-CRITICAL" in errors:
            raise AssertionError("GTK error during tray lifecycle")


def run_on_bus(exe, env):
    subprocess.run(["dbus-run-session", "--", sys.executable, "-B", "-c",
                    "from tray_smoke import run; run()", exe],
                   cwd=Path(__file__).resolve().parent, env=env, check=True)


if __name__ == "__main__":
    display = os.environ.get("WAYLAND_DISPLAY")
    if os.environ.get("YASSP_TEST_DISPLAY") != "1" or os.environ.get("WLR_BACKENDS") != "headless" or not display:
        sys.exit("require YASSP_TEST_DISPLAY=1 on a private headless Wayland seat")
    exe = Path(sys.argv[1]).resolve(strict=True)
    socket = Path(os.environ["XDG_RUNTIME_DIR"]) / display
    with tempfile.TemporaryDirectory(prefix="yassp-tray-") as tmp:
        env = dict(os.environ, HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, XDG_CONFIG_HOME=tmp,
                   XDG_DATA_HOME=tmp, XDG_CACHE_HOME=tmp, XDG_STATE_HOME=tmp, WAYLAND_DISPLAY=str(socket),
                   GDK_BACKEND="wayland", GSETTINGS_BACKEND="memory", GTK_USE_PORTAL="0", LC_ALL="C.UTF-8")
        # labwc may start Xwayland even if the parent had no DISPLAY.
        for key in ("DISPLAY", "WAYLAND_SOCKET", "YASSP_HOME", "DBUS_SESSION_BUS_ADDRESS"):
            env.pop(key, None)
        run_on_bus(exe, env)
    print("wayland: tray restart, minimized icons and fallbacks, activation, panel loss, restore and Quit all passed")
