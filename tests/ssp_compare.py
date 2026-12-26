"""Compare both free Shells against an independently installed SSP (2.9.05+)."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from fetch_examples import example


def native_path(path):
    if os.name == "nt":
        return str(path)
    return subprocess.check_output(["winepath", "-w", str(path)], text=True, timeout=30).strip()


def compare(exe, ssp, ghost, ids, options, cases):
    print(ghost, flush=True)
    failures = 0
    # On failure SSP can return 0 without writing a PNG. Never reuse an old dump.
    with tempfile.TemporaryDirectory(prefix="yassp-reference-") as folder:
        destination = Path(folder)
        cmd = [] if os.name == "nt" else ["wine"]
        cmd += [ssp, "--offline-dump", native_path(ghost), "--dump-shell", "master",
                "--dump-surface-list", ids, "--dump-output-dir", native_path(destination),
                "--dump-error-log", native_path(destination / "errors.csv"), *options]
        result = subprocess.run(cmd, cwd=ssp.parent, timeout=90)
        log = destination / "errors.csv"
        if result.returncode and log.is_file():
            print(log.read_text(encoding="utf-8-sig"), flush=True)
        # SSP exits 1 for warnings even if every requested frame was produced.
        if result.returncode not in (0, 1):
            result.check_returncode()
        for number, suffix, flags in cases:
            reference = destination / f"surface{number}{suffix}.png"
            if not reference.is_file():
                raise RuntimeError(f"SSP did not produce {reference.name} for {ghost}")
            actual = subprocess.run([exe, "render", ghost / "shell/master", str(number), *flags,
                                     "--compare", reference], timeout=30)
            failures += actual.returncode != 0
    return failures


def cases(root):
    if root is not None:
        for case in json.loads(Path(__file__).with_name("shell_matrix.json").read_text("utf-8")):
            ids = case["surfaces"]
            yield root / case["folder"], ",".join(map(str, ids)), [], [(i, "", []) for i in ids]
        return
    kitsune = example("kitsune")
    yield kitsune, "0,1,10,23", [], [(i, "", []) for i in (0, 1, 10, 23)]
    yield kitsune, "0", ["--dump-animation", "0"], [(0, f"_{i:04}", ["--frame", f"0:{i}"]) for i in range(2)]
    yield kitsune, "0,1", ["--dump-bind", "頭,狐耳,0"], [(i, "", ["--unbind", "100"]) for i in (0, 1)]
    yield example("bluebird"), "0,1,100", [], [(i, "", []) for i in (0, 1, 100)]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("yassp", type=Path)
    parser.add_argument("ssp", type=Path)
    parser.add_argument("--matrix", type=Path, help="local test packages listed in shell_matrix.json (not downloaded)")
    args = parser.parse_args()
    main = args.yassp.resolve(strict=True)
    oracle = args.ssp.resolve(strict=True)
    count = failed = 0
    for folder, selector, extra, requests in cases(args.matrix):
        failed += compare(main, oracle, folder.resolve(strict=True), selector, extra, requests)
        count += len(requests)
    print(f"{count - failed}/{count} frames matched")
    raise SystemExit(2 if failed else 0)
