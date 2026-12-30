"""Build a Type 2 AppImage from the verified Linux archive staging tree on Ubuntu 22.04."""

import hashlib
import os
from pathlib import Path
import shutil
import subprocess


ASSETS = Path(__file__).with_name('appimage')
# https://github.com/AppImage/type2-runtime/releases/tag/20251108
RUNTIME_SHA256 = {
    'x86_64': '2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d',
    'aarch64': '00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444',
}


def module_cache(output, query, modules):
    # dlopen resolves bare filenames through the executable's RPATH. Absolute
    # build paths in these caches would load plugins from the user's machine.
    cache = subprocess.check_output([query, *modules], text=True)
    for module in modules:
        cache = cache.replace(f'"{module}"', f'"{module.name}"')
    output.write_text(cache)


def bundle_libraries(usr, arch):
    lib = usr / 'lib'
    lib.mkdir()
    system = Path('/usr/lib') / f'{arch}-linux-gnu'
    pixbuf = system / 'gdk-pixbuf-2.0'
    loaders = [pixbuf / '2.10.0/loaders' / f'libpixbufloader-{fmt}.so'
               for fmt in ('bmp', 'gif', 'ico', 'svg', 'xpm')]
    inputs = [system / 'gtk-3.0/3.0.0/immodules' / f'im-{name}.so'
              for name in ('wayland', 'waylandgtk', 'xim')]
    module_cache(lib / 'loaders.cache', pixbuf / 'gdk-pixbuf-query-loaders', loaders)
    module_cache(lib / 'immodules.cache', system / 'libgtk-3-0/gtk-query-immodules-3.0', inputs)

    # The bridge opens Ayatana at runtime. Host dbusmenu libraries may
    # require newer GLib symbols than the AppImage provides.
    bridge = usr / 'bin/libyassp-wx.so'
    roots = [bridge, system / 'libgtk-3.so.0', system / 'libpangocairo-1.0.so.0',
             system / 'libayatana-appindicator3.so.1', *loaders, *inputs]
    paths = subprocess.check_output(['lddtree', '-l', *roots], text=True).splitlines()
    libs = {p.name: p for p in map(Path, paths) if p != bridge}
    # Jammy registers some SONAMEs below /lib and others below /usr/lib.
    owners = subprocess.check_output(['dpkg-query', '-S', *(f'*/{name}' for name in libs)], text=True)
    packages = {}
    for line in owners.splitlines():
        owner, path = line.split(': ', 1)
        packages[Path(path).name] = owner.split(':')[0]
    bundled = set()
    for name, source in libs.items():
        package = packages[name]
        # Keep the system loader and the compiler runtimes used by GPU drivers.
        if package in ('libc6', 'libgcc-s1', 'libstdc++6'):
            continue
        shutil.copy2(source, lib / name)
        bundled.add(package)

    # DT_RPATH covers indirect dependencies and dlopen, including in __live.
    # Unlike LD_LIBRARY_PATH it does not redirect external Wine or xdg-open.
    subprocess.run(['patchelf', '--force-rpath', '--set-rpath', '$ORIGIN/../lib', usr / 'bin/yassp'], check=True)
    return bundled


def bundle_data(share, packages):
    system = Path('/usr/share')
    shutil.copytree(system / 'icons/Adwaita', share / 'icons/Adwaita', symlinks=True)
    shutil.copy2(system / 'icons/hicolor/index.theme', share / 'icons/hicolor')
    (share / 'mime').mkdir()
    shutil.copy2(system / 'mime/mime.cache', share / 'mime')
    # Only the distribution defaults, not local fonts or builder-specific rules.
    fonts = share / 'fontconfig'
    (fonts / 'conf.d').mkdir(parents=True)
    shutil.copy2('/etc/fonts/fonts.conf', fonts)
    for path in subprocess.check_output(['dpkg-query', '-L', 'fontconfig-config'], text=True).splitlines():
        if path.startswith('/etc/fonts/conf.d/') and path.endswith('.conf'):
            shutil.copy2(path, fonts / 'conf.d')
    schemas = share / 'glib-2.0/schemas'
    schemas.mkdir(parents=True)
    for pattern in ('org.gtk.Settings.*.xml', 'org.gnome.desktop.*.xml'):
        for source in (system / 'glib-2.0/schemas').glob(pattern):
            shutil.copy2(source, schemas)
    subprocess.run(['glib-compile-schemas', '--strict', schemas], check=True)

    notices = share / 'licenses/yassp/appimage'
    notices.mkdir()
    shutil.copy2(ASSETS / 'type2-runtime.LICENSE', notices)
    shutil.copytree(system / 'common-licenses', notices / 'common-licenses', symlinks=True)
    packages.update(('adwaita-icon-theme', 'hicolor-icon-theme', 'shared-mime-info',
                     'fontconfig-config', 'libgtk-3-common', 'gsettings-desktop-schemas'))
    for package in packages:
        shutil.copy2(system / 'doc' / package / 'copyright', notices / f'{package}.copyright')
    with (notices / 'sources.tsv').open('w') as out:
        subprocess.run(['dpkg-query', '-W', '-f=${Package}\t${source:Package}\t${source:Version}\n',
                        *sorted(packages)], stdout=out, check=True)


def build_appimage(root, arch, runtime, output):
    if arch != os.uname().machine:
        raise RuntimeError('AppImage packaging requires a native Ubuntu build')
    header = runtime.read_bytes()
    if hashlib.sha256(header).hexdigest() != RUNTIME_SHA256[arch]:
        raise RuntimeError(f'Expected the AppImage 20251108 runtime for {arch}')

    app = root.parent / 'AppDir'
    usr = app / 'usr'
    usr.mkdir(parents=True)
    root.rename(usr / 'bin')
    share = (usr / 'bin/share').rename(usr / 'share')
    bundle_data(share, bundle_libraries(usr, arch))
    _pack_appdir(app, header, output)


def _pack_appdir(app, header, output):
    shutil.copy2(ASSETS / 'AppRun', app)
    (app / 'AppRun').chmod(0o755)
    share = app / 'usr/share'
    os.link(share / 'applications/yassp.desktop', app / 'yassp.desktop')
    subprocess.run(['desktop-file-validate', app / 'yassp.desktop'], check=True)
    # Thumbnailers may not support SVG. The launcher has both scalable variants.
    icon = app / 'yassp.png'
    subprocess.run(['rsvg-convert', '-w', '512', '-h', '512', '-o', icon,
                    share / 'icons/hicolor/scalable/apps/yassp.svg'], check=True)
    os.link(icon, app / '.DirIcon')

    # Reserve the exact ELF prefix, then fill it only after SquashFS succeeds.
    subprocess.run(['mksquashfs', app, output, '-offset', str(len(header)), '-noappend',
                    '-comp', 'zstd', '-all-root', '-no-xattrs', '-no-progress', '-quiet'], check=True)
    with output.open('r+b') as image:
        image.write(header)
    output.chmod(0o755)
    print(output)
