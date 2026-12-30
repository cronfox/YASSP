"""Exercise the Linux desktop archive or a Type 2 AppImage without FUSE."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from balloon_smoke import _png


def unpack_image(image, home, env):
    # Use the real runtime, not an AppDir left over from packaging. Check that
    # arguments and relative paths survive AppRun and that text changes pixels.
    pack = home / 'test balloon'
    pack.mkdir()
    (pack / 'descript.txt').write_text('charset,UTF-8\ntype,balloon\nname,Test\nuse_self_alpha,full\n')
    paper = pack / 'balloons0.png'
    _png(paper, 192, 80, b'\xff\xff\xff\xff')
    result = subprocess.run([image, '--appimage-extract-and-run', 'balloon', pack.name, '0',
                             '--text', 'Hello YASSP', '--compare', paper],
                            cwd=home, env=env, capture_output=True, text=True, timeout=30)
    if result.returncode != 2 or not re.search(r'\bdifferent=[1-9]\d*\b', result.stdout):
        raise AssertionError(f'AppImage did not render text: {result}')
    if 'Fontconfig error:' in result.stderr:
        raise AssertionError(result.stderr)

    subprocess.run([image, '--appimage-extract'], cwd=home, env=env, check=True,
                   stdout=subprocess.DEVNULL, timeout=30)
    root = home / 'squashfs-root'
    for path in root.rglob('*'):
        if path.name.lower().startswith(('wine', 'libwine')):
            raise AssertionError(f'Bundled Wine runtime: {path}')
    return root


def exercise(release, home):
    # No inherited loader paths, profile, session bus or Wayland connection.
    env = dict(PATH=os.defpath, HOME=home, XDG_RUNTIME_DIR=home, LC_ALL='C.UTF-8',
               DISPLAY=os.environ['DISPLAY'], XAUTHORITY=os.environ['XAUTHORITY'],
               GDK_BACKEND='x11', GSETTINGS_BACKEND='memory', GTK_USE_PORTAL='0')
    app = None
    if release.is_file():
        env.update(TMPDIR=home, XDG_DATA_DIRS=home / 'no-system-data')
        app = unpack_image(release, home, env)
        root, launcher = app / 'usr/bin', app / 'AppRun'
    else:
        root, launcher = release, release / 'yassp'
    cmd = [launcher, '--profile', home / 'profile', '--sstp-listen', 'none', '--no-media', '--explorer']
    with subprocess.Popen(cmd, env=env, cwd=home) as proc:
        try:
            window = subprocess.check_output([
                'xdotool', 'search', '--sync', '--onlyvisible', '--name', '^Choose Ghosts to start$',
            ], text=True, timeout=10).strip()
            if int(subprocess.check_output(['xdotool', 'getwindowpid', window])) != proc.pid:
                raise AssertionError('Explorer is not owned by the packaged yassp')

            # A working picker must use this archive's bridge, not a host or bundled wxGTK DSO.
            maps = Path(f'/proc/{proc.pid}/maps').read_text()
            if f' {root / "libyassp-wx.so"}\n' not in maps:
                raise AssertionError('The extracted wxWidgets bridge was not loaded')
            if match := re.search(r'/libwx[^/\n]*\.so[^\n]*', maps):
                raise AssertionError(f'Loaded shared wxWidgets: {match[0]}')
            if app is not None:
                for name in ('libgtk-3.so.0', 'libgdk-3.so.0', 'libpangocairo-1.0.so.0',
                             'libpango-1.0.so.0', 'libcairo.so.2', 'libglib-2.0.so.0'):
                    if f' {app / "usr/lib" / name}\n' not in maps:
                        raise AssertionError(f'Explorer did not load bundled {name}')

            subprocess.run(['xdotool', 'windowfocus', '--sync', window], check=True, timeout=5)
            subprocess.run(['xdotool', 'key', 'Escape'], check=True, timeout=5)
            if proc.wait(timeout=5) != 0:
                raise AssertionError(f'Cancelling Explorer exited with {proc.returncode}')
        finally:
            if proc.poll() is None:
                proc.kill()

    if app is not None:
        # Bare Xvfb has no XEmbed manager, so the same D-Bus tray fallback
        # used on Wayland must register and serve the generated Ghosts.
        from tray_smoke import run_on_bus
        # The panel is a host process and needs its own MIME data and PNG loaders.
        del env['XDG_DATA_DIRS']
        run_on_bus(launcher, dict(env, NO_AT_BRIDGE='1'))
        print('AppImage: bundled tray libraries, minimized icon fallback, menu actions and panel restart passed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('release', type=Path, help='extracted archive directory or AppImage file')
    args = parser.parse_args()
    if not os.environ.get('DISPLAY') or not Path(os.environ.get('XAUTHORITY', '')).parent.name.startswith('xvfb-run.'):
        parser.error('use a private xvfb-run -a display')
    with tempfile.TemporaryDirectory(prefix='yassp release ') as directory:
        exercise(args.release.resolve(strict=True), Path(directory).resolve())
    print(f'{args.release}: Explorer opened and closed with the packaged desktop libraries')


if __name__ == '__main__':
    main()
