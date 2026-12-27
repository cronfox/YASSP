"""Assemble one release archive from a clean CI desktop installation."""

import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import zipfile


def linux_libraries(bridge):
    report = subprocess.check_output(['ldd', str(bridge)], text=True)
    if 'not found' in report:
        raise RuntimeError(report)
    return {name: Path(path) for name, path in re.findall(r'^\s*(libwx_\S+) => (\S+) ', report, re.M)}


def bundle_wxgtk(root):
    # Keep the bridge and the exact wxGTK ABI together. GTK, Pango and the
    # compositor libraries must still come from the user's desktop system.
    bridge = root / 'libyassp-wx.so'
    libs = linux_libraries(bridge)
    for component in ('libwx_baseu-', 'libwx_gtk3u_core-'):
        if not any(name.startswith(component) for name in libs):
            raise RuntimeError(f'Missing required wxWidgets component: {component}')
    dest = root / 'lib'
    dest.mkdir()
    for name, path in libs.items():
        shutil.copy2(path, dest / name)
    subprocess.run(['patchelf', '--force-rpath', '--set-rpath', '$ORIGIN/lib', bridge], check=True)
    if linux_libraries(bridge) != {name: dest / name for name in libs}:
        raise RuntimeError('The staged desktop still depends on an external wxWidgets installation')


def package(target, prefix, output):
    arch, system, _ = target.split('-')
    version = re.search(r'\.version\s*=\s*"([0-9.]+)"', Path('build.zig.zon').read_text()).group(1)
    name = f'YASSP-v{version}-{system}-{arch}'
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve() / name
        root.mkdir()
        for path in ('README.md', 'CHANGELOGS.MD', 'LICENSE'):
            shutil.copy2(path, root)
        (root / 'docs').mkdir()
        for guide in ('usage', 'compatibility', 'balloon', 'shiori3', 'shiori-events', 'taromati2'):
            shutil.copy2(Path('docs') / f'{guide}.md', root / 'docs')
        shutil.copytree(prefix / 'share/licenses', root / 'share/licenses')
        binary = prefix / 'bin'
        shutil.copytree(binary / 'i18n', root / 'i18n')
        shutil.copy2(binary / 'yassp-wrapper-i386.exe', root)
        if system == 'linux':
            shutil.copy2(binary / 'yassp', root)
            shutil.copy2(binary / 'libyassp-wx.so', root)
            bundle_wxgtk(root)
            path = output / f'{name}.tar.gz'
            with tarfile.open(path, 'w:gz') as archive:
                archive.add(root, arcname=name)
        else:
            shutil.copy2(binary / 'yassp.exe', root)
            for pattern in ('yassp-wx.dll', 'wxmsw*u_core_*.dll', 'wxbase*u_*.dll'):
                dll, = binary.glob(pattern)
                shutil.copy2(dll, root)
            for pattern in ('libgcc_s_*-1.dll', 'libstdc++-6.dll', 'libwinpthread-1.dll'):
                for dll in binary.glob(pattern):
                    shutil.copy2(dll, root)
            path = output / f'{name}.zip'
            with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
                for f in sorted(root.rglob('*')):
                    if f.is_file():
                        archive.write(f, f.relative_to(root.parent))
    print(path)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=[f'{arch}-{system}-gnu' for arch in ('x86_64', 'aarch64')
                                           for system in ('linux', 'windows')])
    parser.add_argument('--prefix', default=Path('zig-out'), type=Path)
    parser.add_argument('--output', default=Path('dist'), type=Path)
    args = parser.parse_args()
    package(args.target, args.prefix, args.output)
