"""Assemble a desktop release archive and optionally a native Linux AppImage."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import zipfile


def check_linux_binary(path):
    # Inspect the artifact itself, independent of the build machine's loader and SDK.
    report = subprocess.check_output(
        ['readelf', '--wide', '--dynamic', '--version-info', path],
        env={**os.environ, 'LC_ALL': 'C'}, text=True)
    needed = re.findall(r'\(NEEDED\)\s+Shared library: \[(.*)\]', report)
    if not needed or re.search(r'\((?:RPATH|RUNPATH)\)', report):
        raise RuntimeError(f'{path.name}: expected dynamic dependencies without RPATH or RUNPATH')
    bridge = path.name == 'libyassp-wx.so'
    for lib in needed:
        if lib.startswith('libwx'):
            raise RuntimeError(f'{path.name}: found {lib}; build Linux releases with -Dwx-static=true')
        if '/' in lib or lib.startswith(('libyassp-wx', 'libstdc++', 'libc++')) or (bridge and lib.startswith('libgcc_s')):
            raise RuntimeError(f'{path.name}: unexpected runtime dependency {lib}')
    if ('libgtk-3.so.0' in needed) != bridge:
        raise RuntimeError('Only the wxWidgets bridge must link against system GTK 3')
    for version in re.findall(r'\bName: (\S+)', report):
        if version.startswith(('GLIBCXX_', 'CXXABI_')):
            raise RuntimeError(f'{path.name}: unexpected C++ runtime requirement {version}')
        if version.startswith('GLIBC_'):
            # Reject non-numeric requirements too, e.g. GLIBC_ABI_DT_RELR (2.36).
            match = re.fullmatch(r'GLIBC_(\d+(?:\.\d+)+)', version)
            if not match or tuple(map(int, match[1].split('.'))) > (2, 35):
                raise RuntimeError(f'{path.name}: {version} is outside the glibc 2.35 baseline')


def package(target, prefix, output, appimage_runtime):
    arch, system, _ = target.split('-')
    version = re.search(r'\.version\s*=\s*"([0-9.]+)"', Path('build.zig.zon').read_text()).group(1)
    tag = f'v{version}'
    name = f'YASSP-{tag}-{system}-{arch}'
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve() / name
        root.mkdir()
        shutil.copy2('readme.bundle.txt', root / 'readme.txt')
        for path in ('CHANGELOGS.MD', 'LICENSE'):
            shutil.copy2(path, root)
        (root / 'docs').mkdir()
        for guide in ('usage', 'compatibility', 'balloon', 'shiori3', 'shiori-events', 'ssp-2025', 'taromati2', 'karikeiyaku'):
            shutil.copy2(Path('docs') / f'{guide}.md', root / 'docs')
        shutil.copytree(prefix / 'share/licenses', root / 'share/licenses')
        binary = prefix / 'bin'
        shutil.copytree(binary / 'i18n', root / 'i18n')
        shutil.copy2(binary / 'yassp-wrapper-i386.exe', root)
        if system == 'linux':
            for path in ('applications/yassp.desktop', 'icons/hicolor/scalable/apps/yassp.svg',
                         'icons/hicolor/scalable/apps/yassp-ja.svg'):
                dest = root / 'share' / path
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(prefix / 'share' / path, dest)
            shutil.copytree(binary / 'data', root / 'data')
            for filename in ('yassp', 'libyassp-wx.so'):
                shutil.copy2(binary / filename, root)
                check_linux_binary(root / filename)
            path = output / f'{name}.tar.gz'
            with tarfile.open(path, 'w:gz') as archive:
                archive.add(root, arcname=name)
            if appimage_runtime:
                from appimage import build_appimage
                build_appimage(root, arch, appimage_runtime, output / f'{name}.AppImage')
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
    if github_output := os.environ.get('GITHUB_OUTPUT'):
        with open(github_output, 'a', encoding='utf-8') as outputs:
            print(f'tag={tag}', file=outputs)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=[f'{arch}-{system}-gnu' for arch in ('x86_64', 'aarch64')
                                           for system in ('linux', 'windows')])
    parser.add_argument('--prefix', default=Path('zig-out'), type=Path)
    parser.add_argument('--output', default=Path('dist'), type=Path)
    parser.add_argument('--appimage-runtime', type=Path, help='also build a Linux AppImage using this Type 2 runtime')
    args = parser.parse_args()
    if args.appimage_runtime and '-linux-' not in args.target:
        parser.error('--appimage-runtime is only supported on Linux')
    package(args.target, args.prefix, args.output, args.appimage_runtime)
