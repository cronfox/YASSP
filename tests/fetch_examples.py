"""Fetch only pinned, checksummed Shell and Balloon resources."""

import argparse
from hashlib import sha256
import json
from pathlib import Path
import shutil
import tempfile
from urllib.request import urlopen
from zipfile import ZipFile


HERE = Path(__file__).resolve().parent
EXAMPLES = HERE.parent / "zig-out/examples"
SHELLS = json.loads((HERE / "examples.json").read_text(encoding="utf-8"))
BALLOONS = json.loads((HERE / "balloons.json").read_text(encoding="utf-8"))
SOURCES = SHELLS | BALLOONS


def fetch(spec, missing):
    # One GitHub request per cold cache. Do not extract the repository or trust
    # archive paths: every destination and digest comes from our manifest.
    url = f"https://codeload.github.com/{spec['source']}/zip/{spec['commit']}"
    directory = f"{spec['source'].split('/')[-1]}-{spec['commit']}"
    if "shell" in spec:
        directory += "/" + spec["shell"]
    with tempfile.TemporaryFile() as archive:
        with urlopen(url, timeout=60) as response:
            shutil.copyfileobj(response, archive)
        with ZipFile(archive) as z:
            for key, dest, digest in missing:
                with z.open(f"{directory}/{key}") as stream:
                    data = stream.read(8 * 1024 * 1024)
                if sha256(data).hexdigest() != digest:
                    raise ValueError(f"SHA-256 mismatch: {spec['source']}/{key}")
                dest.parent.mkdir(parents=True, exist_ok=True)
                with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as tmp:
                    tmp.write(data)
                Path(tmp.name).replace(dest)


def example(name):
    spec = SOURCES[name]
    root = EXAMPLES / name
    directory = root / "shell/master" if name in SHELLS else root
    missing = []
    for key, digest in spec["files"].items():
        dest = directory / key
        if ((key != "LICENSE" and dest.suffix not in (".png", ".pna", ".txt")) or ".." in Path(key).parts
                or not dest.resolve().is_relative_to(directory.resolve())):
            raise ValueError(f"Not a display resource: {key}")
        if not dest.is_file() or sha256(dest.read_bytes()).hexdigest() != digest:
            missing.append((key, dest, digest))
    if missing:
        fetch(spec, missing)
    if name in BALLOONS:
        return root
    # SSP --offline-dump expects a Ghost package, not just a Shell directory.
    master = root / "ghost/master"
    master.mkdir(parents=True, exist_ok=True)
    (master / "descript.txt").write_text(
        f"charset,UTF-8\ntype,ghost\nname,YASSP {name}\nsakura.name,{name}\nkero.name,Partner\n",
        encoding="utf-8")
    return root


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("name", nargs="?", choices=SOURCES, help="default: all Shells and Balloons")
    selected = parser.parse_args().name
    for slug in ([selected] if selected else SOURCES):
        print(example(slug), SOURCES[slug]["notice"])
