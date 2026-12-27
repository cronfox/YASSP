#!/usr/bin/env python3
"""Linux: python3 tests/nar_smoke.py PATH_TO_EXE (cache kitsune and watersurface first)."""

from hashlib import sha256
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED, ZIP_STORED, ZIP_LZMA

import fetch_examples
from host_smoke import TIMEOUT, expect, stop_session
import loop_smoke


GHOST = "charset,UTF-8\nname,Loop\ntype,ghost\ndirectory,loop\n"
SUPPLEMENT = "charset,UTF-8\nname,雪\ntype,supplement\naccept,Kitsune\n"
SHELL = "charset,UTF-8\nname,Extra\ntype,shell\ndirectory,extra\naccept,Kitsune\n"


def archive(path, entries, trees=(), compression=ZIP_DEFLATED):
    with ZipFile(path, "w", compression=compression) as z:
        for name, data in entries.items():
            z.writestr(name, data)
        for prefix, directory in trees:
            for file in directory.rglob("*"):
                if file.is_file():
                    z.write(file, prefix + file.relative_to(directory).as_posix())
    return path


def build_archives(tmp):
    # loop_smoke.install normally populates the shared examples cache. Give it
    # only local, pinned resources in private storage, with no cold-cache fetch.
    with tempfile.TemporaryDirectory(dir=tmp) as directory:
        source = Path(directory)
        cache = source / "examples"
        for name, folder in (("kitsune", "shell/master"), ("watersurface", "")):
            for key, digest in fetch_examples.SOURCES[name]["files"].items():
                relative = Path(name) / folder / key
                original = fetch_examples.EXAMPLES / relative
                if not original.is_file() or sha256(data := original.read_bytes()).hexdigest() != digest:
                    raise RuntimeError(f"Run python3 tests/fetch_examples.py {name} before this smoke")
                dest = cache / relative
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(data)
        shared = fetch_examples.EXAMPLES
        fetch_examples.EXAMPLES = cache
        try:
            loop_smoke.install(source, {"OnBoot": r"\-"})
        finally:
            fetch_examples.EXAMPLES = shared

        ghost = source / "ghost/loop"
        balloon = source / "balloon/watersurface"
        companion = "balloon.directory,watersurface\nballoon.source.directory,art\n"
        archive(tmp / "Loop 雪.nar", {"install.txt": GHOST + companion, "revision": "one"},
                [("", ghost), ("art/", balloon)])
        archive(tmp / "update.nar", {"install.txt": GHOST, "revision": "two"}, [("", ghost)], ZIP_STORED)
        refresh = GHOST + "refresh,1\nrefreshundeletemask,settings.ini:user.dat\n"
        archive(tmp / "refresh.nar", {"install.txt": refresh, "revision": "three"}, [("", ghost)])
        archive(tmp / "bundle.nar", {
            "install.txt": "name,Extras\ntype,package\n",
            "coat/install.txt": SHELL,
            "water/install.txt": "name,Water\ntype,balloon\ndirectory,second\n",
        }, [("coat/", ghost / "shell/master"), ("water/", balloon)])
    # No unpacked source package is present when the host starts.
    archive(tmp / "supplement.nar", {
        ".nar_icon/common.ico": b"metadata",
        "extras/install.txt": SUPPLEMENT + "directory,ghost/master\n",
        "extras/data/greeting.txt": "hello",
        "extras/profile/record.db": b"packaged default",
    })


def invoke(exe, tmp, *args, installed=(), reject=False):
    env = dict(os.environ, YASSP_HOME=str(tmp / "data"), HOME=str(tmp), XDG_DATA_HOME=str(tmp / "xdg"))
    for name in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        env.pop(name, None)
    with subprocess.Popen([exe, *args], cwd=tmp, env=env, start_new_session=True,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            out, err = proc.communicate(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            stop_session(proc)
            raise
    if (proc.returncode <= 0 if reject else proc.returncode != 0):
        raise AssertionError(f"{args}: exit {proc.returncode}, stdout={out!r}, stderr={err!r}")
    for path in installed:
        if os.fsencode(path) not in out:
            raise AssertionError(f"{args}: missing installed path {path} in {out!r}")
    if reject or installed:
        expect(f"{args}: installation launched the Ghost", list(tmp.rglob("events.jsonl")), [])
    return err


def reinstall(exe, tmp, ghost, balloon):
    err = invoke(exe, tmp, "--install", "supplement.nar", reject=True)
    expect("supplement needs an installed owner", b"GhostNotFound" in err, True)
    expect("unknown owner created a Ghost", list(ghost.parent.glob("*")), [])
    invoke(exe, tmp, "Loop 雪.nar", installed=[ghost, balloon])
    expect("first install", (ghost / "revision").read_bytes(), b"one")
    expect("companion not duplicated inside Ghost", (ghost / "art").exists(), False)
    image = (balloon / "balloons0.png").read_bytes()
    expect("companion PNG", image[:8], b"\x89PNG\r\n\x1a\n")

    keep = [ghost / "settings.ini", ghost / "ghost/master/user.dat", ghost / "profile/state",
            ghost / "ghost/master/profile/record.db"]
    stale = ghost / "ghost/master/stale.txt"
    for path in [*keep, stale]:
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b"user data")
    invoke(exe, tmp, "--install", "update.nar", installed=[ghost])
    expect("merged revision", (ghost / "revision").read_bytes(), b"two")
    for path in [*keep, stale]:
        expect(f"merge retained {path}", path.read_bytes(), b"user data")
    invoke(exe, tmp, "--install", "refresh.nar", installed=[ghost])
    expect("refreshed revision", (ghost / "revision").read_bytes(), b"three")
    expect("refresh pruned obsolete file", stale.exists(), False)
    for path in keep:
        expect(f"refresh retained {path}", path.read_bytes(), b"user data")
    expect("refresh left separate Balloon intact", (balloon / "balloons0.png").read_bytes(), image)

    extra = ghost / "shell/extra"
    second = tmp / "data/balloon/second"
    invoke(exe, tmp, "--install", "bundle.nar", "--ghost", "loop", installed=[extra, second])
    expect("paired Shell", (extra / "surface0.png").read_bytes(), (ghost / "shell/master/surface0.png").read_bytes())
    expect("packaged Balloon", (second / "balloons0.png").read_bytes(), image)


def rejections(exe, tmp, ghost):
    outside = tmp / "outside"
    outside.write_bytes(b"untouched")
    link = ZipInfo("shortcut")
    link.create_system = 3
    link.external_attr = (stat.S_IFLNK | 0o777) << 16
    # In each bad archive, an otherwise installable update precedes the error.
    update = {"install.txt": SUPPLEMENT, "revision": b"uncommitted change"}
    original = (ghost / "install.txt").read_bytes()

    def reject(path):
        invoke(exe, tmp, "--install", path, "--ghost", "loop", reject=True)
        expect(path.name, (ghost / "revision").read_bytes(), b"three")
        expect(path.name, (ghost / "install.txt").read_bytes(), original)
        expect(path.name, (ghost / "ghost/master/user.dat").read_bytes(), b"user data")
        expect(path.name, outside.read_bytes(), b"untouched")

    for case, member in [("absolute", str(outside)), ("parent", "../outside"),
                         ("windows", r"..\outside"), ("symlink", link)]:
        reject(archive(tmp / f"{case}.nar", {**update, member: str(outside)}))
    bad = archive(tmp / "bad-crc.nar", update, compression=ZIP_STORED)
    raw = bad.read_bytes()
    bad.write_bytes(raw.replace(b"uncommitted change", b"Xncommitted change", 1))
    reject(bad)
    truncated = tmp / "truncated.nar"
    truncated.write_bytes(raw[:-10])
    reject(truncated)
    reject(archive(tmp / "missing-manifest.nar", {"revision": "invalid"}))
    reject(archive(tmp / "wrong-owner.nar", {**update, "install.txt": SUPPLEMENT.replace("Kitsune", "Other")}))
    reject(archive(tmp / "partial.nar", {
        "install.txt": "name,Incomplete\ntype,package\n",
        "a/install.txt": "name,Third\ntype,balloon\ndirectory,third\n",
        "a/descript.txt": "name,Third\ntype,balloon\n",
        "b/install.txt": SHELL.replace("Kitsune", "Other"),
        "b/descript.txt": "name,Wrong\ntype,shell\n",
    }))
    expect("failed batch published a Balloon", (tmp / "data/balloon/third").exists(), False)


def consent(exe, tmp, name, *, change=False):
    """Exercise explicit agreement on a locally authored ZIP-LZMA package only."""
    target = tmp / "data/balloon" / name
    package = tmp / f"{name}.nar"
    targets = (target, target.with_name(name + "-second")) if change else (target,)
    env = dict(os.environ, YASSP_HOME=str(tmp / "data"))
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        env.pop(key, None)

    def write_terms(text):
        entries = {".nar_icon/common.ico": b"metadata"}
        if change:
            entries["top/install.txt"] = "name,Pair\ntype,package\n"
            entries["top/terms.txt"] = "Pair conditions"
        image = (tmp / "data/balloon/second/balloons0.png").read_bytes()
        for item in targets:
            root = f"top/{item.name}" if change else "top"
            body = "First conditions" if change and item == target else text
            entries[f"{root}/install.txt"] = f"name,{item.name}\ntype,balloon\ndirectory,{item.name}\n"
            entries[f"{root}/descript.txt"] = f"name,{item.name}\ntype,balloon\n"
            entries[f"{root}/terms.md"] = f"charset,UTF-8\r\n{body}\r\n"
            entries[f"{root}/balloons0.png"] = image
        archive(package, entries, compression=ZIP_LZMA)

    def install(*args):
        return subprocess.run([exe, "--install", *args, package], cwd=tmp, env=env,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)

    def review(text):
        result = install()
        token = re.search(rb"--accept-terms ([0-9a-f]{64})", result.stderr)
        if result.returncode != 1 or text.encode() not in result.stderr or not token or any(p.exists() for p in targets):
            raise AssertionError(result)
        if change and (b"Pair conditions" not in result.stderr or b"First conditions" not in result.stderr):
            raise AssertionError(result)
        positional = subprocess.run([exe, package, "--ghost", "loop"], cwd=tmp, env=env,
                                    stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
        if (positional.returncode != 1 or token[1] not in positional.stderr or
                b"--ghost" not in positional.stderr or text.encode() not in positional.stderr or
                any(p.exists() for p in targets)):
            raise AssertionError(positional)
        return token[1].decode()

    text = "YASSP test terms 雪"
    write_terms(text)
    token = review(text)
    if change:
        text += " revised"
        write_terms(text)
        result = install("--accept-terms", token)
        if result.returncode != 1 or b"TermsChanged" not in result.stderr or any(p.exists() for p in targets):
            raise AssertionError(result)
        token = review(text)
    result = install("--accept-terms", token)
    for item in targets:
        if (result.returncode or os.fsencode(item) not in result.stdout or
                not (item / "balloons0.png").is_file() or (item / ".nar_icon").exists()):
            raise AssertionError(result)
    return target


def resident(exe, tmp, ghost):
    """A second invocation must hand off to the running owner, not start another Ghost."""
    from host_smoke import listener_port
    import socket

    master = ghost / "ghost/master"
    expect("Ghost save before first boot", (master / "profile/record.db").read_bytes(), b"user data")
    (master / "replies.json").write_text("{}", encoding="utf-8")
    env = dict(os.environ, YASSP_HOME=str(tmp / "data"))
    command = [exe, "--headless", "--sstp-listen", "0", "--limit", "1"]
    with subprocess.Popen(command, cwd=tmp, env=env, start_new_session=True) as proc:
        try:
            port = listener_port(proc)
            target = consent(exe, tmp, "hot")
            # The engine can keep its database open across both refused installs.
            save = master / "profile/record.db"
            with save.open("ab") as writer:
                for package in ("update.nar", "supplement.nar"):
                    rejected = subprocess.run([exe, "--install", package], cwd=tmp, env=env,
                                              capture_output=True, timeout=TIMEOUT)
                    if rejected.returncode != 1 or b"GhostRunning" not in rejected.stderr:
                        raise AssertionError(rejected)
                writer.write(b" saved")
            expect("open save still belongs to live Ghost", save.read_bytes(), b"user data saved")
            for backup in (tmp / "data/.yassp-backups").rglob("record.db"):
                expect("live writes did not reach backup", backup.read_bytes(), b"user data")
            expect("active supplement not merged", (master / "data/greeting.txt").exists(), False)
            expect("active Ghost not overwritten", (ghost / "revision").read_bytes(), b"three")
            with socket.create_connection(("127.0.0.1", port), TIMEOUT) as connection:
                connection.sendall(b"EXECUTE SSTP/1.4\r\nSender: installer\r\nCommand: GetGhostName\r\n\r\n")
                if b"200 OK" not in connection.recv(1024):
                    raise AssertionError("resident lost its listener")
            expect("resident exit", proc.wait(timeout=TIMEOUT), 0)
        except BaseException:
            stop_session(proc)
            raise
    events = loop_smoke.read_events(master)
    expect("only one resident load", sum(e["ID"] == "load" for e in events), 1)
    expect("reviewing terms never starts an install", [e["ID"] for e in events if e["ID"].startswith("OnInstall")],
           ["OnInstallBegin", "OnInstallCompleteEx", "OnInstallComplete",
            "OnInstallBegin", "OnInstallFailure", "OnInstallBegin", "OnInstallFailure"])
    loop_smoke.check(events, "OnInstallCompleteEx", Reference0="balloon", Reference1="hot",
                     Reference2=str(target))
    loop_smoke.check(events, "OnInstallComplete", Reference0="balloon", Reference1="hot")
    failures = [(e["Method"], e.get("Reference0")) for e in events if e["ID"] == "OnInstallFailure"]
    expect("one failure for each blocked replacement", failures, [("GET", "unsupported")] * 2)
    if not any(e["ID"] == "installedballoonname" and "hot" in e.values() for e in events):
        raise AssertionError("resident catalog did not refresh")
    (master / "events.jsonl").unlink()


def supplement(exe, tmp, ghost):
    master = ghost / "ghost/master"
    original = (ghost / "install.txt").read_bytes()
    save = master / "profile/record.db"
    saved = save.read_bytes()
    with tempfile.TemporaryDirectory(dir=ghost.parent) as directory:
        other = Path(directory) / "ghost/master"
        other.mkdir(parents=True)
        descriptor = other / "descript.txt"
        descriptor.write_text("name,Neighbor\nsakura.name,Other\ninstall.accept,Old,Kitsune\n")
        err = invoke(exe, tmp, "--install", "supplement.nar", reject=True)
        expect("alias and character both match", b"AmbiguousTarget" in err, True)
        descriptor.write_text("name,Loop\nsakura.name,Kitsune\n")
        for selector in ("Kitsune", "Loop"):
            err = invoke(exe, tmp, "--install", "supplement.nar", "--ghost", selector, reject=True)
            expect(f"duplicate selector {selector}", b"AmbiguousTarget" in err, True)
        expect("ambiguous supplement wrote a payload", list(ghost.parent.rglob("greeting.txt")), [])
        invoke(exe, tmp, "--install", "supplement.nar", "--ghost", "loop", installed=[ghost])
        expect("only selected master received data", list(ghost.parent.rglob("greeting.txt")),
               [master / "data/greeting.txt"])
        expect("supplement contents", (master / "data/greeting.txt").read_bytes(), b"hello")
        expect("supplement manifest not mounted", (master / "install.txt").exists(), False)
        expect("preserved Ghost manifest", (ghost / "install.txt").read_bytes(), original)
        expect("packaged default did not replace save", save.read_bytes(), saved)


def launch(exe, tmp, ghost):
    master = ghost / "ghost/master"
    original = (ghost / "install.txt").read_bytes()
    # Only the supplement gives the installed engine this notification script.
    archive(tmp / "dialogue.nar", {
        "install.txt": SUPPLEMENT,
        "ghost/master/replies.json": json.dumps({"OnBoot": r"\![notify,OnCheckInstalled,雪]\-"}),
    })
    invoke(exe, tmp, "--install", "dialogue.nar", installed=[ghost])
    expect("supplement preserved Ghost manifest", (ghost / "install.txt").read_bytes(), original)
    expect("executable permission", os.access(master / "loop-engine", os.X_OK), True)
    invoke(exe, tmp, "--headless", "--sstp-listen", "none")
    events = loop_smoke.read_events(master)
    loop_smoke.check(events, "OnBoot")
    loop_smoke.check(events, "OnCheckInstalled", "NOTIFY", Reference0="雪")
    expect("clean session exit", events[-1]["ID"], "unload")


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="YASSP nar 雪 ") as directory:
        tmp = Path(directory).resolve()
        ghost = tmp / "data/ghost/loop"
        build_archives(tmp)
        reinstall(binary, tmp, ghost, tmp / "data/balloon/watersurface")
        rejections(binary, tmp, ghost)
        consent(binary, tmp, "agreement", change=True)
        resident(binary, tmp, ghost)
        supplement(binary, tmp, ghost)
        launch(binary, tmp, ghost)
    print("NAR smoke passed: ZIP install, merge, refresh, companions, refusal and installed Ghost boot")
