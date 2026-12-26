"""Windows DirectSSTP smoke: python tests/windows_smoke.py yassp.exe fixture-i386.dll"""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from fetch_examples import example


TIMEOUT = 45
OK = b"SSTP/1.4 200 OK\r\nCharset: UTF-8\r\n"
EVENT = OK + b"Script: \\0Fixture event\\e\r\nX-SSTP-PassThru-Fixture: ok\r\n\r\n"
UNAVAILABLE = b"SSTP/1.4 503 Service Unavailable\r\nCharset: UTF-8\r\n\r\n"


def check_machine(path, machine):
    # A native-width fixture would silently skip the cross-bitness wrapper.
    with path.open("rb") as image:
        image.seek(60)
        image.seek(int.from_bytes(image.read(4), "little"))
        if image.read(6) != b"PE\0\0" + machine.to_bytes(2, "little"):
            raise ValueError(f"{path}: expected PE machine {machine:#x}")


def windows_path(path):
    return str(path) if os.name == "nt" else "Z:" + str(path).replace("/", "\\")


def ghost(package, sakura, fixture):
    master = package / "ghost/master"
    master.mkdir(parents=True)
    (master / "descript.txt").write_text(
        "charset,UTF-8\ntype,ghost\nname,Direct House\nname.allowoverride,0\n"
        f"sakura.name,{sakura}\nkero.name,Pip\nshiori,fixture.dll\n", encoding="utf-8")
    shutil.copyfile(fixture, master / "fixture.dll")
    shutil.copytree(example("kitsune") / "shell", package / "shell")
    return windows_path(package)


def direct(command, target, packet, timeout):
    result = subprocess.run([*command, "direct", target, windows_path(packet)],
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    if result.returncode == 1 and not result.stdout and b"GhostNotFound" in result.stderr:
        return None
    if result.returncode:
        raise RuntimeError(f"direct {target}: exit {result.returncode}, {result.stderr!r}")
    return result.stdout


def exercise(command, fixture, root):
    # Unique names avoid addressing unrelated registrations. The common full name
    # makes GetName (not GetGhostName) the check for swapped or aliased windows.
    first, second = root.name + "-A", root.name + "-雪"
    packages = [ghost(root / "A", first, fixture), ghost(root / "B", second, fixture)]
    packet = root / "request.sstp"
    cases = (
        (first, "GetGhostName", OK + b"\r\nDirect House\r\n\r\n"),
        (first, "GetName", OK + f"\r\n{first},Pip\r\n\r\n".encode()),
        (second, "GetName", OK + f"\r\n{second},Pip\r\n\r\n".encode()),
        (first, "OnFixtureNoise", OK + b"Script: \\0Fixture noise\\e\r\n\r\n"),
        (first, "OnFixture", EVENT),
        (first, "OnFixtureExit", UNAVAILABLE),
        (first, "OnFixture", UNAVAILABLE),
        (second, "OnFixture", EVENT),
    )
    args = [*command, "--headless", "--direct", "--limit", str(len(cases)), "--ghost", *packages]
    env = dict(os.environ, YASSP_HOME=windows_path(root / "profile"))
    with subprocess.Popen(args, stdin=subprocess.DEVNULL, env=env) as server:
        try:
            deadline = time.monotonic() + TIMEOUT
            for i, (target, action, expected) in enumerate(cases):
                method, field = ("EXECUTE", "Command") if action.startswith("Get") else ("NOTIFY", "Event")
                packet.write_bytes((f"{method} SSTP/1.4\r\nCharset: UTF-8\r\nSender: smoke\r\n"
                                    f"{field}: {action}\r\n\r\n").encode("ascii"))
                # Only failed FMO lookups are safe to retry: the first successful
                # exchange consumes one of the controller's --limit slots.
                while True:
                    if server.poll() is not None:
                        raise RuntimeError(f"controller exited early: {server.returncode}")
                    remaining = TIMEOUT if i else deadline - time.monotonic()
                    if remaining <= 0:
                        raise TimeoutError(f"no FMO registration for {target}")
                    reply = direct(command, target, packet, remaining)
                    if reply is not None or i:
                        break
                    time.sleep(0.05)
                if reply != expected:
                    raise AssertionError(f"{target} {action}: expected {expected!r}, got {reply!r}")
            if server.wait(timeout=TIMEOUT):
                raise RuntimeError(f"controller exited with {server.returncode}")
        finally:
            if server.poll() is None:
                server.kill()
                server.wait(timeout=TIMEOUT)

    for target in (first, second):
        if direct(command, target, packet, TIMEOUT) is not None:
            raise AssertionError(f"FMO still resolves {target} after shutdown")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("fixture", type=Path)
    args = parser.parse_args()
    exe, fixture = args.exe.resolve(strict=True), args.fixture.resolve(strict=True)
    command = [windows_path(exe)]
    if os.name != "nt":
        prefix = Path(os.environ.get("WINEPREFIX", ""))
        if (sys.platform != "linux" or os.environ.get("YASSP_TEST_DISPLAY") != "1" or
                not os.environ.get("DISPLAY") or not prefix.is_absolute() or
                prefix.resolve() == (Path.home() / ".wine").resolve()):
            parser.error("Wine requires isolated Xvfb, YASSP_TEST_DISPLAY=1 and a private WINEPREFIX")
        os.environ.pop("WAYLAND_DISPLAY", None)
        command.insert(0, "wine")
    check_machine(exe, 0x8664)
    check_machine(fixture, 0x14C)
    with tempfile.TemporaryDirectory(prefix="yassp-direct-") as tmp:
        exercise(command, fixture, Path(tmp).resolve())
    print("Windows smoke passed: DirectSSTP, FMO routing and cleanup, isolated i386 engines")


if __name__ == "__main__":
    main()
