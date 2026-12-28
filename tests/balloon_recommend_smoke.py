"""Check scripted Balloon mismatch consent on a private Xvfb desktop."""

import argparse
import json
import os
from pathlib import Path
import shutil
import tempfile

import loop_smoke
from balloon_smoke import _png
from desktop_smoke import xwindows
from explorer_smoke import event, focus, keys, launch, wait, window
from loop_smoke import read_events


def fixture(home):
    # Use the executable SHIORI peer without loop_smoke.install's example downloads.
    ghost = home / "ghost/cedar"
    master = ghost / "ghost/master"
    shell = ghost / "shell/master"
    master.mkdir(parents=True)
    shell.mkdir(parents=True)
    peer = master / "loop-engine"
    shutil.copyfile(loop_smoke.__file__, peer)
    peer.chmod(0o700)
    (master / "descript.txt").write_text(
        "charset,UTF-8\ntype,ghost\nname,CedarFinch\nsakura.name,CedarFinch\nballoon,AquaLinen\n"
        "sakura.seriko.defaultsurface,0\nkero.seriko.defaultsurface,-1\n"
        "shiori,loop-engine\nshiori.transport,shiori-exe\n")
    (master / "replies.json").write_text(json.dumps({"OnKeyPress": {"Reference0": {
        "f4": r"\![change,balloon,ZinniaLeaf]\e",
        "f5": r"\![get,property,OnAfterDecline,currentghost.balloon.name]\e",
        "f6": r"\![get,property,OnAfterConsent,currentghost.balloon.name]\e",
    }}}))
    (shell / "descript.txt").write_text("charset,UTF-8\ntype,shell\nname,master\nuse_self_alpha,full\n")
    _png(shell / "surface0.png", 128, 240, bytes.fromhex("596e8cff"))
    for directory, name, recommended, color in (
        ("aqua", "AquaLinen", "CedarFinch", "bee5faff"),
        ("zinnia", "ZinniaLeaf", "MapleWren", "efc78cff"),
    ):
        pack = home / "balloon" / directory
        pack.mkdir(parents=True)
        (pack / "descript.txt").write_text(
            f"charset,UTF-8\ntype,balloon\nname,{name}\nrecommended.ghost,{recommended}\nuse_self_alpha,full\n")
        _png(pack / "balloons0.png", 300, 128, bytes.fromhex(color))
    return master


def exercise(exe, home):
    master = fixture(home)
    # launch uses a private --profile and --sstp-listen none.
    with launch(exe, home) as proc:
        event(proc, master, "OnBoot")
        event(proc, master, "OnNotifyBalloonInfo", Reference0="AquaLinen", Reference1=str(home / "balloon/aqua"))
        shell = window(proc, "YASSP .*CedarFinch")

        def changes():
            return [e for e in read_events(master) if e["ID"] == "OnBalloonChange"]

        def request(*gesture):
            focus(shell)
            # No dialogue text is emitted. Only the native confirmation should
            # appear; identify it without relying on a translated caption.
            before = set(xwindows("--name", ".+"))
            keys("F4")
            dialog, = wait(proc, "Balloon mismatch prompt", lambda: set(xwindows("--name", ".+")) - before)
            focus(dialog)
            if changes():
                raise AssertionError(f"Balloon changed before permission: {changes()}")
            keys(*gesture)
            wait(proc, "prompt dismissed", lambda: dialog not in xwindows("--name", ".+"))

        # Default Enter must deny. Query the live selection on a fresh turn,
        # not just the absence of an event during a timing-dependent delay.
        request("Return")
        focus(shell)
        keys("F5")
        event(proc, master, "OnAfterDecline", Reference0="AquaLinen")
        if changes():
            raise AssertionError(f"declined change notified SHIORI: {changes()}")

        request("Tab", "Return")
        event(proc, master, "OnBalloonChange", Reference0="ZinniaLeaf", Reference1=str(home / "balloon/zinnia"))
        focus(shell)
        keys("F6")
        event(proc, master, "OnAfterConsent", Reference0="ZinniaLeaf")
        if len(changes()) != 1:
            raise AssertionError(f"expected a single consented change: {changes()}")
        focus(shell)
        keys("ctrl+q")
        if proc.wait(timeout=10):
            raise RuntimeError(f"desktop exit={proc.returncode}")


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
    with tempfile.TemporaryDirectory(prefix="yassp-balloon-recommend-") as directory:
        root = Path(directory)
        os.environ.update(HOME=directory, XDG_RUNTIME_DIR=directory, XDG_CONFIG_HOME=str(root / "config"),
                          XDG_CACHE_HOME=str(root / "cache"), XDG_DATA_HOME=str(root / "data"),
                          XDG_STATE_HOME=str(root / "state"), DBUS_SESSION_BUS_ADDRESS="unix:path=/dev/null",
                          GTK_USE_PORTAL="0", GSETTINGS_BACKEND="memory", GDK_BACKEND="x11", GDK_SCALE="1",
                          GDK_DPI_SCALE="1", LC_ALL="C.UTF-8")
        if xwindows("--name", ".+"):
            parser.error("require an empty private Xvfb desktop")
        exercise(exe, root / "profile")
    print("x11: scripted Balloon mismatch declined by default, then explicitly accepted once")


if __name__ == "__main__":
    main()
