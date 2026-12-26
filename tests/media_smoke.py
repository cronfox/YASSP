"""Linux MPRIS smoke: python3 tests/media_smoke.py PATH_TO_EXE"""

from contextlib import closing
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

from host_smoke import TIMEOUT, expect, process
from loop_smoke import check, install, read_events


MUSIC = "org.mpris.MediaPlayer2.YasspFixture"
BROWSER = "org.mpris.MediaPlayer2.firefox.instance1234"
PLAYER = "org.mpris.MediaPlayer2.Player"
MEDIA_EVENTS = {"OnMusicPlayEx", "OnMusicPlay", "OnVideoPlayEx", "OnVideoPlay"}


class Player(dbus.service.Object):
    """Each GetAll returns a complete sample; hold the final state until exit."""

    def __init__(self, bus, name, samples):
        super().__init__(bus, "/org/mpris/MediaPlayer2")
        self.samples = samples
        self.reads = 0
        bus.request_name(name)

    @dbus.service.method(dbus.PROPERTIES_IFACE, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        if interface != PLAYER:
            return {}
        status, metadata = self.samples[min(self.reads, len(self.samples) - 1)]
        self.reads += 1
        return {"PlaybackStatus": status, "Metadata": dbus.Dictionary(metadata, signature="sv")}


def session(exe, root, option, duration_ms, *, saved=None):
    # A local timer closes the Ghost normally even if there is no player.
    # External scripts must not be able to close it. No SSTP socket is needed.
    master = install(root, {
        "OnBoot": rf"\![timerraise,{duration_ms},1,OnMediaFinish]\e",
        "OnMediaFinish": r"\-",
        "OnMusicPlayEx": {"Reference0": {"試験 A": r"\![notify,OnMediaHandled,A]\e"}},
        "OnMusicPlay": r"\![notify,OnMediaFallback,B]\e",
    })
    context = GLib.MainContext.default()
    env = dict(os.environ, YASSP_HOME=str(root))
    settings = root / ".yassp-settings.json"
    if saved is not None:
        settings.write_text(json.dumps(saved), encoding="utf-8")
    args = [option] if option else []
    with process(exe, "--headless", "--sstp-listen", "none", *args, "--ghost", "loop", env=env) as proc:
        deadline = time.monotonic() + TIMEOUT + duration_ms / 1000
        while proc.poll() is None:
            if time.monotonic() >= deadline:
                raise TimeoutError(f"{option}: {[e['ID'] for e in read_events(master)]}")
            if not context.iteration(False):
                time.sleep(0.005)
        expect(option + " exit", proc.returncode, 0)
    expect("launch flags do not change saved preferences",
           json.loads(settings.read_text(encoding="utf-8")) if settings.exists() else None, saved)
    events = read_events(master)
    check(events, "OnMediaFinish")
    check(events, "OnDestroy", "NOTIFY")
    return events


def references(event):
    refs = {k: v for k, v in event.items() if k.startswith("Reference")}
    return [refs[f"Reference{i}"] for i in range(len(refs))]


def extended(event, title, artist, **fields):
    refs = references(event)
    expect(event["ID"] + " title and artist", refs[:2], [title, artist])
    expect(event["ID"] + " fields", sorted(refs[2:]), sorted(f"{k}\x01{v}" for k, v in fields.items()))


def check_playback(events):
    media = [event for event in events if event["ID"] in MEDIA_EVENTS]
    expect("playing, repeated, paused, resumed, stopped and restarted", [e["ID"] for e in media], [
        "OnMusicPlayEx", "OnVideoPlayEx", "OnVideoPlayEx", "OnMusicPlayEx", "OnMusicPlay",
    ])
    for event in media:
        expect(event["ID"] + " request", (event["Method"], event["SecurityLevel"]), ("GET", "external"))
        expect("no injected header", "X-Forged" in event, False)
        if event["ID"] == "OnMusicPlayEx":
            expect("music fallback ID", event.get("BaseID"), "OnMusicPlay")
    first, video, replay, changed, fallback = media
    extended(first, "試験 A", "Uno, Deux", album="Album A", albumartist="Trio", duration="125",
             genre="Test, Example", source=MUSIC)
    check(events, "OnMediaHandled", "NOTIFY", Reference0="A", SecurityLevel="external")
    for event in (video, replay):
        extended(event, "Browser sample", "", source=BROWSER)

    # The second track has no artist and gets a 204 from OnMusicPlayEx. Its
    # untrusted title cannot create a header or a structured field delimiter.
    title = changed["Reference0"]
    expect("title control characters replaced by spaces", " ".join(part for part in title.split(" ") if part),
           "Track B X-Forged: yes bad")
    extended(changed, title, "", source=MUSIC)
    expect("legacy fallback references", references(fallback), [title, ""])
    check(events, "OnMediaFallback", "NOTIFY", Reference0="B", SecurityLevel="external")


def offline(event, args):
    if event == "urllib.Request":
        raise FileNotFoundError("Install the kitsune and watersurface test assets before running media_smoke")


def run():
    sys.addaudithook(offline)  # loop_smoke.install must use the local asset cache only.
    DBusGMainLoop(set_as_default=True)
    address = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    home = Path(os.environ["HOME"])
    exe = sys.argv[1]
    a = {
        "mpris:trackid": dbus.ObjectPath("/test/one"),
        "mpris:length": dbus.Int64(125_000_000),
        "xesam:title": "試験 A",
        "xesam:artist": ["Uno", "Deux"],
        "xesam:album": "Album A",
        "xesam:albumArtist": ["Trio"],
        "xesam:genre": ["Test", "Example"],
    }
    b = {"mpris:trackid": dbus.ObjectPath("/test/two"), "xesam:title": "Track B\r\nX-Forged: yes\x01bad"}
    video = {"xesam:title": "Browser sample"}
    with closing(dbus.bus.BusConnection(address)) as audio, closing(dbus.bus.BusConnection(address)) as web:
        music = Player(audio, MUSIC, [
            ("Playing", a), ("Playing", a), ("Paused", a), ("Playing", a), ("Playing", b),
        ])
        browser = Player(web, BROWSER, [
            ("Paused", {"xesam:title": "Not playing"}), ("Playing", video), ("Stopped", video), ("Playing", video),
        ])
        disabled = session(exe, home / "off", "--no-media", 1200, saved={"music": True, "video": True})
        expect("opt-out requests", (music.reads, browser.reads), (0, 0))
        expect("opt-out events", [e for e in disabled if e["ID"] in MEDIA_EVENTS], [])
        # Five 800 ms polls plus headroom for startup and another duplicate.
        check_playback(session(exe, home / "on", "--media", 5800))
        music_only = session(exe, home / "music", "", 1400, saved={"music": True, "video": False})
        expect("saved music-only preference", [e["ID"] for e in music_only if e["ID"] in MEDIA_EVENTS],
               ["OnMusicPlayEx", "OnMusicPlay"])
    print("Headless MPRIS smoke passed")


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="yassp-media-") as tmp:
        env = dict(os.environ, HOME=tmp, XDG_DATA_HOME=tmp, XDG_CONFIG_HOME=tmp, XDG_RUNTIME_DIR=tmp)
        for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DBUS_SESSION_BUS_ADDRESS"):
            env.pop(key, None)
        # Only the child of dbus-run-session ever creates a bus connection.
        subprocess.run(["dbus-run-session", "--", sys.executable, "-B", "-c",
                        "from media_smoke import run; run()", binary],
                       cwd=Path(__file__).resolve().parent, env=env, check=True)
