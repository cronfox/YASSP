"""Offline Linux smoke: python3 tests/ghost_patch_smoke.py EXE FIXTURE_I386 FIXTURE_NATIVE DIC

Supply the known private Taromati2 file.dic and a disposable Wine prefix.
"""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from fetch_examples import EXAMPLES
from host_smoke import SHIORI, expect
from windows_smoke import TIMEOUT, check_machine


META = "https://raw.githubusercontent.com/Taromati2/Taromati2/master/.ukagaka/"
PATCH = b"Wine Ghost patch: GHOST.INgit"
BOOT = SHIORI + b"Value: \\0Fixture boot\\e\r\n\r\n"


def exercise(args, root):
    package = root / "Taromati2"
    master = Path("ghost/master")
    dic = master / "dic/file.dic"
    (package / dic).parent.mkdir(parents=True)
    # example() can download missing resources. Only use the local Shell cache.
    shutil.copytree(EXAMPLES / "kitsune/shell", package / "shell")
    shutil.copyfile(args.fixture_i386, package / master / "fixture.dll")
    original = args.dic.read_bytes()

    def boot(label, patched, *, name="Taromati2", sakura="Alice", meta=META, uuid_base=None,
             data=original, extra=None, disabled=False, module="fixture.dll",
             index=None, marker=PATCH):
        desc = (f"charset,UTF-8\ntype,ghost\nname,{name}\nsakura.name,{sakura}\n"
                f"kero.name,Partner\nshiori,{module}\n")
        if meta:
            desc += f"metainfo,{meta}\n"
        if uuid_base:
            desc += f"uuid_base,{uuid_base}\n"
        (package / master / "descript.txt").write_text(desc, encoding="utf-8")
        files = {package / dic: data}
        if extra is not None:
            files[package / dic.with_name("other.dic")] = extra
        for path, content in files.items():
            path.write_bytes(content)
        child_env = dict(os.environ, YASSP_HOME=str(root / "profile"))
        child_env.pop("WAYLAND_DISPLAY", None)
        child_env.pop("YASSP_DISABLE_GHOST_PATCHES", None)
        child_env.pop("YASSP_GHOST_PATCH_FILE", None)
        if index is not None:
            child_env["YASSP_GHOST_PATCH_FILE"] = str(index)
        if disabled:
            child_env["YASSP_DISABLE_GHOST_PATCHES"] = "1"
        # Keep child diagnostics and private dictionary bytes out of failure reports.
        with tempfile.TemporaryFile(dir=root) as log:
            result = subprocess.run([args.exe, "boot", package], env=child_env, timeout=TIMEOUT,
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=log)
            log.seek(0)
            marked = marker in log.read()
        expect(f"{label}: exit", result.returncode, 0)
        expect(f"{label}: fixture boot", result.stdout == BOOT, True)
        expect(f"{label}: patch", marked, patched)
        expect(f"{label}: leaked view", any(root.glob(".yassp-wine-*")), False)
        for path, content in files.items():
            expect(f"{label}: {path.name} unchanged", path.read_bytes() == content, True)
        if extra is not None:
            (package / dic.with_name("other.dic")).unlink()

    boot("matching Ghost", True)
    package = package.rename(root / "Renamed Ghost")
    boot("renamed and edited outside block", True, data=original + b"\n// unrelated edit\n")
    boot("legacy", True, meta=None)
    boot("wrong display name", False, name="taromati2", sakura="Taromati2")
    boot("wrong metadata", False, meta="https://example.invalid/.ukagaka/")
    boot("conflicting UUID base", False, uuid_base="unrelated-ghost")
    inside = original.index(b"\n", original.index(b"GHOST.INgit{")) + 1
    changed = original[:inside] + b" " + original[inside:]
    boot("edited block", False, data=changed)
    boot("matching and edited definitions in separate files", False, extra=changed)
    boot("opt out", False, disabled=True)
    boot("duplicate files", False, extra=original)
    twice = original + b"\n" + original.removeprefix(b"\xef\xbb\xbf")
    boot("duplicate within one file", False, data=twice)
    boot("duplicate within one file plus single", False, data=twice, extra=original)

    paragraph = b"Demo.Walk{\n\treturn 0\n}"
    dictionary = b"\xef\xbb\xbf// unrelated\n" + paragraph + b"\n// end\n"
    demo = dict(name="Demo", meta=None, data=dictionary.replace(b"\n", b"\r\n"),
                marker=b"Wine Ghost patch: Demo.Walk")
    boot("unlisted Ghost", False, **demo)

    before, after = root / "before.dic", root / "after.dic"
    before.write_bytes(paragraph + b"\n")
    after.write_bytes(b"Demo.Walk{\n\treturn 1\n}\n")
    diff = subprocess.run(["diff", "-u", before, after], env=dict(os.environ, LC_ALL="C"),
                          stdout=subprocess.PIPE, timeout=TIMEOUT)
    expect("GNU diff found changes", diff.returncode, 1)
    patch = root / "demo.diff"
    patch.write_bytes(diff.stdout)
    index = root / "ghost_patch.txt"
    digest = hashlib.sha256(paragraph).hexdigest()
    index.write_text("// External patches\r\n"
                     f"Demo\t\tDemo.Walk\t{digest}\t{patch.name}\tChange return value\r\n",
                     encoding="utf-8-sig")
    boot("external rule", True, index=index, **demo)
    boot("external opt out", False, index=index, disabled=True, **demo)
    boot("unrelated index replaces default", False, index=index)

    # Change only the closing brace's context indentation, not the dictionary or hash.
    patch.write_bytes(diff.stdout.replace(b"\n }\n", b"\n \t}\n"))
    boot("stale diff context", False, index=index, **demo)
    index.write_text("Taromati2\tmissing columns\n", encoding="utf-8")
    boot("malformed index does not restore default", False, index=index)

    (package / master / "fixture.dll").unlink()
    shutil.copyfile(args.fixture_native, package / master / "fixture.so")
    boot("native SHIORI", False, module="fixture.so")
    expect("private input unchanged", args.dic.read_bytes() == original, True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("exe", "fixture_i386", "fixture_native", "dic"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    prefix = Path(os.environ.get("WINEPREFIX", ""))
    if (sys.platform != "linux" or os.environ.get("YASSP_TEST_DISPLAY") != "1" or
            not os.environ.get("DISPLAY") or not prefix.is_absolute() or
            prefix.resolve() == (Path.home() / ".wine").resolve()):
        parser.error("require isolated Xvfb, YASSP_TEST_DISPLAY=1 and a disposable WINEPREFIX")
    args.exe = args.exe.resolve(strict=True)
    check_machine(args.fixture_i386, 0x14C)
    with args.fixture_native.open("rb") as image:
        expect("native fixture", image.read(4), b"\x7fELF")
    with tempfile.TemporaryDirectory(prefix="yassp-patch-", dir="/tmp") as tmp:
        exercise(args, Path(tmp))
    print("Wine Ghost patch smoke passed: identity, unified diffs, block matching, isolation and cleanup")


if __name__ == "__main__":
    main()
