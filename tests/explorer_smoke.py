"""Exercise the real controller, Ghost and native Explorer on private Xvfb."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time

from desktop_smoke import xwindows
from gui_smoke import run
from loop_smoke import install, read_events


def wait(proc, what, probe):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and proc.poll() is None:
        value = probe()
        if value:
            return value
        time.sleep(0.03)
    visible = [run('xdotool', 'getwindowname', wid) for wid in xwindows('--name', '.*')]
    raise RuntimeError(f'{what}: exit={proc.poll()}, windows={visible}')


def window(proc, name):
    result, = wait(proc, name, lambda: xwindows('--name', '^' + name + '$'))
    return result


def focus(wid):
    run('xdotool', 'windowfocus', '--sync', wid)


def keys(*args):
    run('xdotool', 'key', '--delay', '55', *args)


def search(word):
    keys('ctrl+f', 'ctrl+a')
    run('xdotool', 'type', '--clearmodifiers', '--delay', '20', word)
    keys('Return')


def event(proc, master, name, **refs):
    return wait(proc, (name, refs), lambda: next((entry for entry in read_events(master)
                if entry['ID'] == name and refs.items() <= entry.items()), None))


@contextmanager
def launch(exe, home, *argv):
    with subprocess.Popen([exe, '--profile', home, '--sstp-listen', 'none', *argv],
                          cwd=home.parent, start_new_session=True) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)


def resources(home):
    master = install(home, {'OnKeyPress': {'Reference0': {
        'f2': r'\![open,shellexplorer]\e', 'f3': r'\![open,balloonexplorer]\e',
        'f4': r'\![open,dressupexplorer]\e', 'f5': r'\![open,ghostexplorer]\e',
        'f6': r'\![open,pluginexplorer]\e', 'f7': r'\![open,headlinesensorexplorer]\e',
        'f8': r'\![open,calendarpluginexplorer]\e', 'f9': r'\![open,calendarskinexplorer]\e',
    }}})
    night = master.parents[1] / 'shell/night'
    shutil.copytree(night.parent / 'master', night)
    (night / 'descript.txt').write_text('charset,UTF-8\nname,Night\nsakura.bindgroup123.name,Cap,Green\n')
    # Keep Watersurface first so selecting Alternate is an actual change.
    other = home / 'balloon/z-alternate'
    shutil.copytree(other.parent / 'watersurface', other)
    (other / 'descript.txt').write_text('charset,UTF-8\nname,Alternate\n')
    another = home / 'groups/Other/ghost/second'
    shutil.copytree(master.parents[1], another)
    second = another / 'ghost/master'
    desc = second / 'descript.txt'
    desc.write_text(desc.read_text().replace('name,Loop', 'name,Second').replace('name,Kitsune', 'name,Bob'))
    return master, second


def exercise(exe, root):
    home = root / 'data with spaces'
    master, second = resources(home)
    preferences = home / '.yassp-explorer.json'
    with launch(exe, home, '--explorer') as proc:
        start = window(proc, 'Choose Ghosts to start')
        focus(start)
        if read_events(master) or read_events(second):
            raise AssertionError('Opening the picker started a Ghost before selection')
        keys('Escape')
        if proc.wait(timeout=5) or read_events(master) or read_events(second):
            raise AssertionError('Cancel must not execute a package')

    (home / '.yassp-settings.json').write_text('{"choose_ghost":true}')
    with launch(exe, home) as proc:
        focus(window(proc, 'Choose Ghosts to start'))
        search('LOOP Kitsune')
        keys('ctrl+h')
        event(proc, master, 'OnBoot')
        event(proc, master, 'OnNotifyBalloonInfo', Reference1=str(home / 'balloon/watersurface'))
        if read_events(second):
            raise AssertionError('Filtering launched an unselected package')
        shell = window(proc, 'YASSP .*Loop')
        focus(shell)
        keys('ctrl+e')
        manager = window(proc, 'Explorer - Loop')
        if int(run('xdotool', 'getwindowpid', manager)) != proc.pid:
            raise AssertionError('Explorer is not in the profile owner process')
        # Repeat activation through the profile lock targets the existing view.
        subprocess.run([exe, '--profile', home, '--explorer'], check=True, timeout=5)
        focus(manager)
        keys('ctrl+a', 'ctrl+d')
        wait(proc, 'two separate favorites', lambda: preferences.exists() and
             set(json.loads(preferences.read_text()).get('favorites', [])) == {str(master.parents[1]), str(second.parents[1])})
        run('xdotool', 'windowsize', '--sync', manager, '877', '490')
        wait(proc, 'window resized', lambda: b'WIDTH=877' in run('xdotool', 'getwindowgeometry', '--shell', manager))
        # Wait for the controller to consume the configure event, not just for
        # the X server to commit it. Clipboard and other widgets remain live.
        keys('ctrl+f', 'Return', 'Escape')
        wait(proc, 'Explorer closed without closing its Ghost', lambda: not xwindows('--name', '^Explorer - '))

        def page(key):
            focus(shell)
            keys(key)
            event(proc, master, 'OnKeyPress', Reference0=key.lower())
            opened = window(proc, 'Explorer - Loop')
            focus(opened)
            return opened

        manager = page('F2')
        size = run('xdotool', 'getwindowgeometry', '--shell', manager)
        if b'WIDTH=877' not in size:
            layout = json.loads(preferences.read_text())['layout']
            raise AssertionError(f'lost saved size: {size}, layout={layout[:40]}')
        search('night')
        keys('ctrl+h')
        event(proc, master, 'OnShellChanged', Reference0='Night')
        if page('F3') != manager:
            raise AssertionError('SakuraScript replaced the Explorer instead of switching type')
        search('alternate')
        keys('ctrl+h')
        event(proc, master, 'OnBalloonChange', Reference0='Alternate')
        page('F4')
        search('Green')
        keys('ctrl+h')
        saved = home / '.yassp-ghosts.json'
        wait(proc, 'manual dress choice', lambda: saved.exists() and any(
            item['name'] == 'Green' and item['selected'] for record in json.loads(saved.read_text())
            for item in record['choices']['dress']))
        page('F5')
        search('Bob')
        keys('ctrl+g')
        event(proc, second, 'OnBoot')
        focus(shell)
        keys('ctrl+w')
        window(proc, 'Explorer - Second')
        focus(window(proc, 'YASSP .*Second'))
        keys('ctrl+q')
        if proc.wait(timeout=6) != 0:
            raise RuntimeError('owner did not stop after its final Ghost')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('exe', type=Path)
    args = parser.parse_args()
    if not os.environ.get('DISPLAY') or not Path(os.environ.get('XAUTHORITY', '')).parent.name.startswith('xvfb-run.'):
        parser.error('use a private xvfb-run -a display')
    with tempfile.TemporaryDirectory(prefix='yassp-explorer-') as directory:
        root = Path(directory)
        os.environ.pop('WAYLAND_DISPLAY', None)
        os.environ.pop('WAYLAND_SOCKET', None)
        os.environ.update(HOME=directory, YASSP_HOME=str(root / 'unused'), XDG_RUNTIME_DIR=directory,
                          XDG_CONFIG_HOME=str(root / 'config'), XDG_DATA_HOME=str(root / 'xdg'),
                          XDG_CACHE_HOME=str(root / 'cache'), GDK_BACKEND='x11', LC_ALL='C.UTF-8',
                          GTK_USE_PORTAL='0', GSETTINGS_BACKEND='memory', GDK_SCALE='1', GDK_DPI_SCALE='1')
        exercise(args.exe.resolve(strict=True), root)
    print('x11: startup cancel, search, single controller, favorites, layout, live Shell/Balloon/dress, call and reattach passed')


if __name__ == '__main__':
    main()
