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
COLORS = {"YASSP/Loop": bytes.fromhex("36b481"), "YASSP/Second": bytes.fromhex("cb427e")}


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


def install(home):
    first = fixture(home, False)  # generated Shell, Balloon and executable SHIORI peer
    second = home / "ghost/second/ghost/master"
    shutil.copytree(first.parents[1], second.parents[1])
    for master, (title, rgb) in zip((first, second), COLORS.items()):
        desc = master / "descript.txt"
        desc.write_text(desc.read_text().replace("Loop", title.split("/")[1]) + "icon,./face.ico\n")
        # One opaque 16x16 BGRA DIB, followed by a DWORD-aligned AND mask.
        dib = struct.pack("<IiiHH6I", 40, 16, 32, 1, 32, 0, 1024, 0, 0, 0, 0)
        dib += (rgb[::-1] + b"\xff") * 256 + bytes(64)
        header = struct.pack("<3H4B2H2I", 0, 1, 1, 16, 16, 0, 0, 1, 32, len(dib), 22)
        (master / "face.ico").write_bytes(header + dib)
    # The other item's Close action gives us a deterministic point to minimize.
    minimize = r"\![set,windowstate,minimize]\e"
    (first / "replies.json").write_text(json.dumps({
        "OnOtherGhostClosed": minimize,
        "OnWindowStateRestore": [minimize, minimize],
    }))
    return first, second


def wait(proc, what, probe):
    context = GLib.MainContext.default()
    deadline = time.monotonic() + TIMEOUT
    while proc.poll() is None and time.monotonic() < deadline:
        if probe():
            return
        if not context.iteration(False):
            time.sleep(0.01)
    raise RuntimeError(f"waiting for {what}, exit={proc.poll()}")


def panel(proc, bus):
    watcher = Watcher(bus)
    wait(proc, "watcher discovery without a panel", lambda: watcher.queried)
    watcher.set_host(True)
    wait(proc, "both tray registrations", lambda: len(watcher.items) == 2)
    items = {}
    for sender, path in watcher.items:
        item = bus.get_object(sender, path, introspect=False)
        props = item.GetAll(ITEM, dbus_interface=dbus.PROPERTIES_IFACE, timeout=TIMEOUT)
        title = props["Title"]
        expect(title, props["Status"], "Active")
        name = props["IconName"]
        if not name or "/" in name or name.endswith(".png"):
            raise AssertionError(f"not an icon theme name: {name!r}")
        icon = Path(props["IconThemePath"]) / (name + ".png")
        image = GdkPixbuf.Pixbuf.new_from_file(str(icon))
        channels = image.get_n_channels()
        center = image.get_height() // 2 * image.get_rowstride() + image.get_width() // 2 * channels
        expect(f"{title} icon", image.get_pixels()[center:center + channels], (COLORS[title] + b"\xff")[:channels])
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


def exercise(proc, first, second):
    def seen(master, name):
        return sum(e["ID"] == name for e in read_events(master))

    wait(proc, "boot without a host", lambda: seen(first, "OnBoot") and seen(second, "OnBoot"))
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
        click(other, "Close")
        wait(proc, "Second cleanup", lambda: seen(second, "unload") and not other_icon.exists())
        check(read_events(second), "OnClose", Reference0="user")
        # A panel may fetch Status after the PNG and resident are gone.
        expect("retired tray item", old.Get(ITEM, "Status", dbus_interface=dbus.PROPERTIES_IFACE,
                                             timeout=TIMEOUT), "Passive")
        wait(proc, "Loop minimized", lambda: seen(first, "OnWindowStateMinimize"))
        expect("premature restore", seen(first, "OnWindowStateRestore"), 0)
        # Older Ayatana versions expose activation only as the first menu entry.
        xml = item.Introspect(dbus_interface=dbus.INTROSPECTABLE_IFACE, timeout=TIMEOUT)
        if ElementTree.fromstring(xml).find(f"./interface[@name='{ITEM}']/method[@name='Activate']") is not None:
            item.Activate(0, 0, dbus_interface=ITEM, timeout=TIMEOUT)
        else:
            click(menu, "YASSP/Loop")
        wait(proc, "tray activation", lambda: seen(first, "OnWindowStateMinimize") == 2)
        item.SecondaryActivate(0, 0, dbus_interface=ITEM, timeout=TIMEOUT)
        wait(proc, "middle-click activation", lambda: seen(first, "OnWindowStateMinimize") == 3)
        # The watcher can outlive the actual panel. Losing the last restore
        # route must bring the Ghost back without a click.
        watcher.set_host(False)
        wait(proc, "restore on panel loss", lambda: seen(first, "OnWindowStateRestore") == 3)
        watcher.items.clear()
        watcher.set_host(True)
        wait(proc, "new panel", lambda: len(watcher.items) == 1)
        sender, path = next(iter(watcher.items))
        item = bus.get_object(sender, path, introspect=False)
        path = item.Get(ITEM, "Menu", dbus_interface=dbus.PROPERTIES_IFACE, timeout=TIMEOUT)
        click(dbus.Interface(bus.get_object(sender, path, introspect=False), "com.canonical.dbusmenu"), "Quit all")
        expect("desktop exit", proc.wait(timeout=TIMEOUT), 0)
        check(read_events(first), "OnCloseAll", Reference0="user")
        expect("icon cleanup", icon.exists(), False)


def run():
    DBusGMainLoop(set_as_default=True)
    home = Path(os.environ["HOME"]) / "data"
    first, second = install(home)
    cmd = [sys.argv[1], "--profile", home, "--sstp-listen", "none", "--ghost", "loop", "second"]
    with tempfile.TemporaryFile() as log, subprocess.Popen(
            cmd, cwd=home.parent, start_new_session=True, stderr=log) as proc:
        try:
            exercise(proc, first, second)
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
    print("wayland: late tray host, restart, Ghost pixels, Close, primary/secondary activation, panel loss and Quit all passed")
