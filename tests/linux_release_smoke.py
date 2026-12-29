"""Open and dismiss the startup Explorer from an extracted Linux release."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile


def exercise(root, home):
    # No inherited loader paths, profile, session bus or Wayland connection.
    env = dict(PATH=os.defpath, HOME=home, XDG_RUNTIME_DIR=home, LC_ALL='C.UTF-8',
               DISPLAY=os.environ['DISPLAY'], XAUTHORITY=os.environ['XAUTHORITY'],
               GDK_BACKEND='x11', GSETTINGS_BACKEND='memory', GTK_USE_PORTAL='0')
    cmd = [root / 'yassp', '--profile', home / 'profile', '--sstp-listen', 'none', '--no-media', '--explorer']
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

            subprocess.run(['xdotool', 'windowfocus', '--sync', window], check=True, timeout=5)
            subprocess.run(['xdotool', 'key', 'Escape'], check=True, timeout=5)
            if proc.wait(timeout=5) != 0:
                raise AssertionError(f'Cancelling Explorer exited with {proc.returncode}')
        finally:
            if proc.poll() is None:
                proc.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path, help='extracted directory containing yassp')
    args = parser.parse_args()
    if not os.environ.get('DISPLAY') or not Path(os.environ.get('XAUTHORITY', '')).parent.name.startswith('xvfb-run.'):
        parser.error('use a private xvfb-run -a display')
    with tempfile.TemporaryDirectory(prefix='yassp-release-') as directory:
        exercise(args.root.resolve(strict=True), Path(directory).resolve())
    print('Linux release: Explorer opened and closed with the extracted static wxWidgets bridge')


if __name__ == '__main__':
    main()
