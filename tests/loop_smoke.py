#!/usr/bin/env python3
"""Linux resident session smoke: python3 tests/loop_smoke.py PATH_TO_EXE"""

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time


FORBIDDEN = r"\![raise,OnCheckForbidden]\e"
WAKE = r"\![raise,OnCheckWoken,external]\e"
FAREWELL = r"\![notify,OnCheckFarewell,bye]\-"
SSTP_REPLIES = {"OnCheckWake": WAKE, "OnCheckStop": FORBIDDEN}


def playback(exe, root):
    from host_smoke import expect

    # Only the translation, not the original Value, can start the chain.
    # The embed returns to its suffix. Both consecutive raises reach the
    # engine, but the speaking reply takes over at the next real wait.
    master = install(root, {
        **SSTP_REPLIES,
        "version": FORBIDDEN,
        "OnInitialize": FORBIDDEN,
        "OnBoot": FORBIDDEN,
        "OnTranslate": {"Reference2": {"OnBoot": (
            r"\0\![notify,OnCheckPing,first]\![embed,OnCheckInline,inside]"
            r"\![raise,OnCheckStep,雪,,42]\![raise,OnCheckSibling,same-turn]\_w[1000]" + FORBIDDEN)}},
        "OnCheckPing": {
            "Value": FORBIDDEN,
            "ValueNotify": r"\![embed,OnCheckForbidden]\![notify,OnCheckReceipt,received]",
        },
        "OnCheckInline": r"\![notify,OnCheckInner,inline]",
        "OnCheckStep": r"\0A\_w[180]\![raise,OnCheckNext,ok]\e",
        "OnCheckNext": r"\![timerraise,200,1,OnCheckReady,ready]\e" + FORBIDDEN,
        "OnClose": FAREWELL,
    })
    for first in (True, False):
        events = session(exe, root, master)
        expect("translated playback and lifecycle", sequence(events), [
            "load", "OnInitialize", *(["OnFirstBoot"] if first else []), "OnBoot", "translate:OnBoot",
            "OnCheckPing", "OnCheckReceipt", "OnCheckInline", "translate:OnCheckInline", "OnCheckInner",
            "OnCheckStep", "translate:OnCheckStep", "OnCheckSibling", "OnCheckNext", "translate:OnCheckNext", "OnCheckReady",
            "OnCheckWake", "translate:OnCheckWake", "OnCheckWoken", "OnCheckStop", "OnCloseAll", "OnClose",
            "translate:OnClose", "OnCheckFarewell", "OnDestroy", "unload",
        ])
        if first:
            check(events, "OnFirstBoot", Reference0="0", BaseID="OnBoot")
        check(events, "OnBoot", Reference0="master")
        check(events, "OnTranslate", source="OnBoot", Reference0=FORBIDDEN)
        check(events, "OnCheckPing", "NOTIFY", Reference0="first")
        check(events, "OnCheckReceipt", "NOTIFY", Reference0="received")
        check(events, "OnCheckInline", Reference0="inside")
        check(events, "OnCheckInner", "NOTIFY", Reference0="inline")
        step = check(events, "OnCheckStep", Reference0="雪", Reference1="", Reference2="42",
                     SenderType="internal,raise", SecurityLevel="local")
        check(events, "OnTranslate", source="OnCheckStep", Reference3="雪\x01\x0142",
              SenderType="internal,raise", SecurityLevel="local")
        check(events, "OnCheckSibling", Reference0="same-turn", SenderType="internal,raise", SecurityLevel="local")
        next_step = check(events, "OnCheckNext", Reference0="ok")
        ready = check(events, "OnCheckReady", Reference0="ready")
        # Allow for tick granularity, but neither wait may be executed eagerly.
        for start, end in ((step, next_step), (next_step, ready)):
            elapsed = end["observed"] - start["observed"]
            if elapsed < 0.12:
                raise AssertionError(f"{end['ID']} arrived after only {elapsed:.3f}s")
        check(events, "OnClose", Reference0="user")


def properties(exe, root):
    """Exercise text resources, a sparse actor and both property paths on one live engine."""
    username = r"雪\![notify,OnCheckForbidden]"
    master = install(root, {
        **SSTP_REPLIES,
        "username": ["Before boot", "First", "Second", username],
        "OnBoot": (r"\_q%username/%username/<%property[unknown.key]>\p[7]\s[0]\![set,property,currentghost.shelllist.current.menu,hidden]"
                   r"\![get,property,OnCheckRead,currentghost.scope(7).name,currentghost.scope(7).surface.num,"
                   r"currentghost.scope(6).surface.num,ghostlist.current.shelllist.current.menu,"
                   r"currentghost.username,currentghost.seriko.surfacelist.all,baseware.name]"),
        "OnCheckRead": (r"\_q%property[currentghost.scope(7).name]:%property[currentghost.shelllist.current.menu]"
                        r"\![set,property,currentghost.shelllist.current.menu,]"
                        r"\![get,property,OnCheckReset,currentghost.shelllist.current.menu,currentghost.name]"),
        "OnCheckReset": r"\![notify,OnCheckReady]",
        "OnCloseAll": FAREWELL,
    })
    with (master / "descript.txt").open("a", encoding="utf-8") as desc:
        desc.write("char7.name,雪鳥\nchar7.seriko.defaultsurface,0\n")
    events = session(exe, root, master)
    info = check(events, "OnNotifyShellInfo", "NOTIFY")
    numbers = info["Reference2"].split(",")
    if "0" not in numbers or numbers != sorted(set(numbers), key=int):
        raise AssertionError(f"invalid Shell inventory: {numbers!r}")
    boot = check(events, "OnTranslate", source="OnBoot")
    if not boot.get("Reference0", "").startswith(r"\_qFirst/Second/<>\p[7]"):
        raise AssertionError(f"stale username or unresolved property in initial talk: {boot!r}")
    result = check(events, "OnCheckRead", SenderType="internal,property", SecurityLevel="local",
                   Reference0="雪鳥", Reference1="0", Reference3="hidden", Reference4=username,
                   Reference5=info["Reference2"], Reference6="YASSP")
    if "Reference2" in result:
        raise AssertionError(f"unknown scope inherited another actor's surface: {result!r}")
    translated = check(events, "OnTranslate", source="OnCheckRead",
                       SenderType="internal,property", SecurityLevel="local")
    if not translated["Reference0"].startswith(r"\_q雪鳥:hidden\!"):
        raise AssertionError(f"property expansion disagreed with get,property: {translated!r}")
    # Reset is a known empty property, not a missing one.
    check(events, "OnCheckReset", SenderType="internal,property", Reference0="", Reference1="Loop")


def words(exe, root):
    """A 3.0 dictionary supplies independent words, not playable scripts."""
    master = install(root, {
        **SSTP_REPLIES,
        "OnBoot": r"\0%ms\n%ms %m?\![raise,OnCheckNext]\e",
        r"\ms": ["First", "Second"],
        r"\m?": {"Value": "Any", "ValueNotify": r"\![raise,OnCheckForbidden]"},
        "OnCheckNext": r"\![notify,OnCheckReady]\e",
        "OnCloseAll": FAREWELL,
    })
    events = session(exe, root, master)
    check(events, "OnTranslate", source="OnBoot", Reference0=r"\0First\nSecond Any\![raise,OnCheckNext]\e")
    check(events, r"\m?", SenderType="internal", SecurityLevel="local")
    if any(e["ID"] in (r"\m", "OnCheckForbidden") for e in events):
        raise AssertionError("successful word lookup dispatched a fallback or notification")


def runtime_log(exe, root):
    """Check cross-process correlation and the console's no-payload boundary."""
    master = install(root, {
        **SSTP_REPLIES,
        "OnBoot": r"\0\_q\![timerraise,100,1,OnCheckReady,not-for-console]\e",
        "OnCloseAll": FAREWELL,
    })
    with tempfile.TemporaryFile() as sink:
        session(exe, root, master, verbose=sink)
        sink.seek(0)
        output = sink.read()
    rows = [json.loads(line) for line in output.splitlines() if line.startswith(b"{")]
    if b"not-for-console" in output or "wake雪".encode() in output or any("wire" in row for row in rows):
        raise AssertionError("verbose stderr exposed a reference or raw packet")
    boot, = [row for row in rows if row["event"] == "OnBoot" and row["category"] == "shiori"]
    ready, = [row for row in rows if row["event"] == "OnCheckReady"]
    if not (boot["status"] == 200 and boot["request_bytes"] and boot["response_bytes"]
            and boot["flow"] and boot["flow"] == ready["flow"] and boot["source"] == ready["source"]
            and boot["exchange"] != ready["exchange"] and ready["status"] == 204):
        raise AssertionError((boot, ready))
    if not any(row["level"] == "verbose" and row["category"] == "player" and
               row["flow"] == boot["flow"] for row in rows):
        raise AssertionError("no internal player trace for the boot talk")


def update_after_replacement(exe, root):
    """Both manifest requests must use the running host, not its replaced file."""
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from threading import Thread
    from host_smoke import expect

    running = root.parent / "yassp"
    shutil.copy2(exe, running)
    replacement = root.parent / "replacement"
    replacement.write_bytes(b"not the running host")
    requests = []

    class Manifest(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            if self.path == "/updates2.dau":
                # Atomic replacement leaves the old Linux image executable
                # but the name returned by readlink now ends in " (deleted)".
                replacement.replace(running)
            available = self.path == "/updates.txt"
            body = b"file,new.txt\x0122af645d1859cb5ca6da0c484f1f37ea\x01size=3\x01\r\n" if available else b""
            self.send_response(200 if available else 404)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    with HTTPServer(("127.0.0.1", 0), Manifest) as server:
        master = install(root, {
            **SSTP_REPLIES,
            "OnBoot": r"\![updatebymyself,checkonly]\e",
            "OnUpdateCheckResult": r"\![notify,OnCheckReady]\e",
            "OnCloseAll": FAREWELL,
        })
        with (master / "descript.txt").open("a", encoding="utf-8") as desc:
            desc.write(f"homeurl,http://127.0.0.1:{server.server_port}/\n")
        thread = Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            events = session(running, root, master)
        finally:
            server.shutdown()
            thread.join()
    expect("manifest fallback only", requests, ["/updates2.dau", "/updates.txt"])
    check(events, "OnUpdateCheckComplete", Reference0="changed", Reference1="new.txt")
    check(events, "OnUpdateCheckResult", Reference0="ghost\x01OK\x011")
    expect("check did not install", (master.parents[1] / "new.txt").exists(), False)


def mailbox(exe, root):
    """Only a reviewed template for this installation may release PIM counts."""
    from host_smoke import TIMEOUT, expect

    master = install(root, {
        **SSTP_REPLIES,
        "OnBoot": r"\![biff,Work]\![notify,OnCheckReady]\e",
        "OnCloseAll": FAREWELL,
    })
    config = root / ".yassp-biff.json"
    command = [exe, "biff-config", master.parents[1], "pim", "work", "Work"]
    env = dict(os.environ, YASSP_HOME=str(root), HOME=str(root.parent))
    template = subprocess.check_output(command, env=env, timeout=TIMEOUT)
    if config.exists() or read_events(master):
        raise AssertionError("printing the grant must not authorize or boot the Ghost")
    expect("selected installation", json.loads(template)["accounts"][0]["ghost_name"], "Loop")
    config.write_bytes(template)
    (root / ".yassp-biff-pim.work.json").write_text('{"count":12,"bytes":43820,"new":2}', encoding="utf-8")
    events = session(exe, root, master)
    check(events, "configuredbiffname", "NOTIFY", Reference0="Work")
    check(events, "OnBIFFComplete", Reference0="12", Reference1="43820", Reference2="Work", Reference3="2")

    # A replacement can use the same public name and path, not the old grant.
    with (master / "descript.txt").open("a", encoding="utf-8") as desc:
        desc.write("craftmanw,Another publisher\n")
    replaced = session(exe, root, master)
    check(replaced, "OnBIFFFailure", Reference0="not configured")
    if "Reference0" in check(replaced, "configuredbiffname", "NOTIFY") or any(
            e["ID"] == "OnBIFFComplete" for e in replaced):
        raise AssertionError("an altered package inherited its predecessor's mailbox grant")


def guarded(exe, root):
    from host_smoke import expect

    # A notification timer cannot replace a runaway script. The host must
    # break the chain itself, retain the timer and accept a new external event.
    loop = r"\![raise,OnCheckLoop]\e"
    master = install(root, {
        **SSTP_REPLIES,
        "OnFirstBoot": r"\![timernotify,400,1,OnCheckReady,recovered]" + loop,
        "OnCheckLoop": [loop] * 256 + [FORBIDDEN],
        "OnCloseAll": FAREWELL,
    })
    events = session(exe, root, master)
    trace = sequence(events)
    count = trace.count("OnCheckLoop")
    if not 1 <= count <= 256:
        raise AssertionError(f"unbounded or absent self-raise: {count}")
    expect("guard, first boot and handled close", trace, [
        "load", "OnInitialize", "OnFirstBoot", "translate:OnFirstBoot",
        *(["OnCheckLoop", "translate:OnCheckLoop"] * count), "OnCheckReady",
        "OnCheckWake", "translate:OnCheckWake", "OnCheckWoken", "OnCheckStop", "OnCloseAll",
        "translate:OnCloseAll", "OnCheckFarewell", "OnDestroy", "unload",
    ])
    check(events, "OnCheckReady", "NOTIFY", Reference0="recovered")


def install_second(root, replies):
    second = install(root.parent / "second", replies)
    second_path = root / "ghost/second"
    second.parents[1].rename(second_path)
    second = second_path / "ghost/master"
    desc = second / "descript.txt"
    desc.write_text(desc.read_text().replace("name,Loop", "name,Second").replace("sakura.name,Kitsune", "sakura.name,Bob"))
    return second


def run_pair(exe, root):
    from host_smoke import TIMEOUT, expect, stop_session

    env = dict(os.environ, YASSP_HOME=str(root), HOME=str(root.parent))
    with subprocess.Popen([exe, "--headless", "--sstp-listen", "none", "--ghost", "loop"],
                          cwd=root.parent, env=env, start_new_session=True) as proc:
        try:
            expect("cross-Ghost exit", proc.wait(timeout=TIMEOUT), 0)
        except BaseException:
            stop_session(proc)
            raise


def peers(exe, root):
    """A call and a following directed event may share one supervisor batch."""
    for level in ("local", "external"):
        peer_exchange(exe, root / level / "profile", level)


def peer_exchange(exe, root, level):
    from host_smoke import expect

    # A downgraded reply cannot close either recipient. Local communication
    # retains its level even though SenderType identifies a peer.
    close = r"\-" if level == "external" else ""
    first = install(root, {
        **SSTP_REPLIES,
        "OnBoot": r"\![call,ghost,Second]\![raiseother,Bob,OnRouted,雪,,42]\e",
        "OnCommunicate": close + r"\![notify,OnCheckReply]\![raiseother,Bob,OnDone]\e",
        "OnClose": FAREWELL,
    })
    second = install_second(root, {
        "OnBoot": r"\e",
        "OnRouted": {"Value": r"\0Reply\e", "Reference0": "Kitsune", "Reference1": "extra", "SecurityLevel": level},
        "OnDone": close + r"\![raiseother,Kitsune,OnCheckReady]\e",
    })
    alice, bob = session(exe, root, first), read_events(second)
    check(bob, "OnRouted", Reference0="雪", Reference1="", Reference2="42", SecurityLevel="local")
    check(alice, "OnCommunicate", Reference0="Bob", Reference1=r"\0Reply\e", Reference2="extra",
          SecurityLevel=level, SenderType="external,communicate")
    check(alice, "OnCheckReply", "NOTIFY", SecurityLevel=level)
    check(bob, "OnDone", SecurityLevel=level)
    check(alice, "OnCheckReady", Sender="Bob", SecurityLevel=level)
    for events in (alice, bob):
        expect("single load and unload", [e["ID"] for e in events if e["ID"] in ("load", "unload")], ["load", "unload"])


def cached_switch(exe, root):
    """Return to an opt-in cached Ghost; its original SHIORI must still be alive."""
    from host_smoke import expect

    first = install(root, {
        "OnBoot": r"\![change,ghost,Second]" + FORBIDDEN,
        "OnGhostChanged": r"\![notify,OnCheckRestored]\-",
    })
    with (first / "descript.txt").open("a", encoding="utf-8") as desc:
        desc.write("shiori.cache,1\n")
    returning = r"\![change,ghost,Loop]" + FORBIDDEN
    second = install_second(root, {"OnBoot": returning})
    run_pair(exe, root)
    alice, bob = read_events(first), read_events(second)
    lifecycle = {"load", "OnInitialize", "OnBoot", "OnCacheSuspend", "OnCacheRestore", "OnGhostChanged",
                 "OnCheckRestored", "OnCheckForbidden", "OnDestroy", "unload"}
    expect("cached transitions", [e["ID"] for e in alice if e["ID"] in lifecycle], [
        "load", "OnInitialize", "OnBoot", "OnCacheSuspend", "OnCacheRestore", "OnGhostChanged",
        "OnCheckRestored", "OnDestroy", "unload",
    ])
    expect("ordinary transitions", [e["ID"] for e in bob if e["ID"] in lifecycle], [
        "load", "OnInitialize", "OnBoot", "OnDestroy", "unload",
    ])
    check(alice, "OnGhostChanged", Reference0="Bob", Reference1=returning, Reference2="Second",
          Reference3=str(second.parents[1]), Reference7="master")


def sequence(events):
    # Do not constrain unrelated resource queries or periodic clock events.
    lifecycle = {"load", "OnInitialize", "OnFirstBoot", "OnBoot", "OnCloseAll", "OnClose", "OnDestroy", "unload"}
    return ["translate:" + e.get("Reference2", "") if e["ID"] == "OnTranslate" else e["ID"]
            for e in events if e["ID"] in lifecycle or e["ID"].startswith("OnCheck") or e["ID"] == "OnTranslate"]


def check(events, event, method="GET", *, source=None, **headers):
    matches = [e for e in events if e["ID"] == event and (source is None or e.get("Reference2") == source)]
    expected = {"Method": method, **headers}
    if len(matches) != 1 or any(matches[0].get(k) != v for k, v in expected.items()):
        raise AssertionError(f"{event}: expected {expected!r}, got {matches!r}")
    return matches[0]


def session(exe, root, master, *, verbose=None):
    from host_smoke import TIMEOUT, expect, listener_port, response, stop_session

    (master / "events.jsonl").unlink(missing_ok=True)
    env = dict(os.environ, YASSP_HOME=str(root), HOME=str(root.parent), XDG_DATA_HOME=str(root.parent / "xdg"))
    for name in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        env.pop(name, None)
    cmd = [exe, "--headless", "--sstp-listen", "0", "--limit", "2", "--ghost", "loop"]
    if verbose is not None:
        cmd.append("--verbose")
    with subprocess.Popen(cmd, cwd=root.parent, env=env, start_new_session=True, stderr=verbose) as proc:
        try:
            port = listener_port(proc)

            def until(event):
                deadline = time.monotonic() + TIMEOUT
                while True:
                    trace = sequence(read_events(master))
                    if "OnCheckForbidden" in trace or proc.poll() is not None or time.monotonic() >= deadline:
                        raise AssertionError(f"waiting for {event}, exit={proc.poll()}, events={trace[-30:]}")
                    if event in trace:
                        return
                    time.sleep(0.01)

            def send(event, option=""):
                frame = ("SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: loop-test\r\nReceiverGhostName: Kitsune\r\n"
                         f"Event: {event}\r\nReference0: wake雪\r\n{option}Connection: close\r\n\r\n")
                with socket.create_connection(("127.0.0.1", port), TIMEOUT) as sock, sock.makefile("rb") as stream:
                    sock.sendall(frame.encode())
                    status, headers, _ = response(stream.read())
                    return status, headers.get(b"script")

            until("OnCheckReady")
            expect("SSTP original script", send("OnCheckWake"), (b"SSTP/1.4 200 OK", WAKE.encode()))
            until("OnCheckWoken")
            expect("SSTP notification", send("OnCheckStop", "Option: notify\r\n"), (b"SSTP/1.4 204 No Content", None))
            expect("graceful exit", proc.wait(timeout=TIMEOUT), 0)
        except BaseException:
            stop_session(proc)
            raise
    events = read_events(master)
    check(events, "OnInitialize", "NOTIFY")
    check(events, "OnCheckWake", Sender="loop-test", Reference0="wake雪", SecurityLevel="external")
    check(events, "OnTranslate", source="OnCheckWake", Reference0=WAKE, Reference3="wake雪",
          SenderType="external,sstp", SecurityLevel="external")
    check(events, "OnCheckWoken", Reference0="external", SecurityLevel="external")
    check(events, "OnCheckStop", "NOTIFY", Reference0="wake雪")
    check(events, "OnCloseAll", Reference0="user")
    check(events, "OnCheckFarewell", "NOTIFY", Reference0="bye")
    check(events, "OnDestroy", "NOTIFY")
    return events


def install(root, replies):
    """Install one local Ghost in a fresh YASSP_HOME. Return its log directory."""
    from fetch_examples import example

    package = root / "ghost/loop"
    master = package / "ghost/master"
    master.mkdir(parents=True)
    peer = master / "loop-engine"
    shutil.copyfile(__file__, peer)
    peer.chmod(0o700)
    (master / "replies.json").write_text(json.dumps(replies), encoding="utf-8")
    (master / "descript.txt").write_text(
        "charset,UTF-8\ntype,ghost\nname,Loop\nsakura.name,Kitsune\nsakura.seriko.defaultsurface,0\n"
        "kero.seriko.defaultsurface,-1\nshiori,loop-engine\nshiori.transport,shiori-exe\n", encoding="utf-8")
    shutil.copytree(example("kitsune") / "shell", package / "shell")
    shutil.copytree(example("watersurface"), root / "balloon/watersurface")
    return master


def read_events(master):
    """Read committed requests while the peer may still be appending a line."""
    try:
        with (master / "events.jsonl").open("rb") as log:
            return [json.loads(line) for line in log if line.endswith(b"\n")]
    except FileNotFoundError:
        return []


def answer(replies, event):
    # A script, a response header map, or a branch on a numbered reference.
    # A list supplies successive answers for the matching branch only.
    value = replies.get(event["ID"])
    if isinstance(value, dict) and len(value) == 1:
        key = next(iter(value))
        if key.startswith("Reference"):
            value = value[key].get(event.get(key))
    if isinstance(value, list):
        value = value.pop(0) if value else None
    if not value:
        return b"SHIORI/3.0 204 No Content\r\n\r\n"
    headers = {"Value": value} if isinstance(value, str) else value
    fields = "".join(f"{k}: {v}\r\n" for k, v in headers.items())
    return f"SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\n{fields}\r\n".encode()


def engine():
    # Only the copied executable and its data are needed in the child.
    replies = json.loads(Path("replies.json").read_text(encoding="utf-8"))
    source, out = sys.stdin.buffer, sys.stdout.buffer
    with Path("events.jsonl").open("a", encoding="utf-8") as log:
        while True:
            verb, size = source.readline().rstrip(b"\r\n").split(b":")
            body = source.read(int(size))
            if verb == b"request":
                if not body.endswith(b"\r\n\r\n"):
                    raise ValueError(body)
                line, *headers = body[:-4].decode().split("\r\n")
                method, protocol = line.split()
                if protocol != "SHIORI/3.0":
                    raise ValueError(line)
                event = {"Method": method}
                for header in headers:
                    key, value = header.split(":", 1)
                    event[key] = value.removeprefix(" ")
                reply = answer(replies, event)
            elif verb in (b"load", b"unload"):
                event = {"ID": verb.decode()}
                reply = b"1\r\n\r\n"
            else:
                raise ValueError(verb)
            print(json.dumps(event | {"observed": time.monotonic()}), file=log, flush=True)
            out.write(verb + b":" + str(len(reply)).encode() + b"\r\n" + reply)
            out.flush()
            if verb == b"unload":
                return


if __name__ == "__main__":
    if Path(__file__).name == "loop-engine":
        engine()
    else:
        binary = Path(sys.argv[1]).resolve(strict=True)
        for case in (playback, properties, words, runtime_log, update_after_replacement, mailbox, guarded, peers, cached_switch):
            with tempfile.TemporaryDirectory(prefix="YASSP loop 雪 ") as directory:
                case(binary, Path(directory) / "data")
            print(f"Headless {case.__name__} passed")
