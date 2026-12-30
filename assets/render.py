"""Regenerate application ICOs and palette-aware SVGs with rsvg-convert and Pillow."""

from io import BytesIO
from pathlib import Path
import struct
import subprocess
from xml.etree import ElementTree as ET

from PIL import Image


# Keep every size PNG-compressed: GTK also reads these frames without an ICO
# or SVG loader. The separately drawn 16 px PNGs are for the tray only.
SIZES = (16, 20, 24, 32, 40, 48, 64, 96, 128, 256)


def write_icon(path, frames):
    offset = 6 + 16 * len(frames)
    with path.open('wb') as out:
        out.write(struct.pack('<HHH', 0, 1, len(frames)))
        for edge, data in zip(SIZES, frames):
            out.write(struct.pack('<BBBBHHII', edge % 256, edge % 256, 0, 0, 1, 32, len(data), offset))
            offset += len(data)
        out.writelines(frames)


def white(png):
    with Image.open(BytesIO(png)) as source:
        image = Image.new('RGBA', source.size, 'white')
        image.putalpha(source.getchannel('A'))
    out = BytesIO()
    image.save(out, 'PNG')
    return out.getvalue()


def symbolic(source):
    # Plasma substitutes the current-color-scheme stylesheet. GTK uses the
    # stroke class for outlines, and otherwise treats all paths as filled.
    if source.suffix == '.png':
        with Image.open(source) as image:
            size = image.width
            alpha = image.getchannel('A').tobytes()
        # Copy the pixel mask exactly, including the few translucent pixels.
        paths = {}
        for i, value in enumerate(alpha):
            if value:
                paths.setdefault(value, []).append(f'M{i % size} {i // size}h1v1h-1z')
        shapes = [ET.Element('path', d=''.join(path), opacity=f'{value / 255:.6f}') for value, path in paths.items()]
    else:
        drawing = ET.parse(source)
        size = int(drawing.getroot().get('width'))
        shapes = []
        for path in drawing.iter('{http://www.w3.org/2000/svg}path'):
            shape = ET.Element('path', d=path.attrib['d'])
            if 'stroke:#000000' in path.attrib.get('style', ''):
                shape.attrib.update({'class': 'stroke', 'fill': 'none', 'stroke': 'currentColor', 'stroke-linecap': 'round'})
            shapes.append(shape)
    root = ET.Element('svg', xmlns='http://www.w3.org/2000/svg', width=str(size), height=str(size), viewBox=f'0 0 {size} {size}')
    ET.SubElement(root, 'style', id='current-color-scheme', type='text/css').text = '.ColorScheme-Text { color: #000000; }'
    ET.SubElement(root, 'g', {'class': 'ColorScheme-Text', 'fill': 'currentColor'}).extend(shapes)
    ET.indent(root)
    ET.ElementTree(root).write(source.with_name(source.stem + '-symbolic.svg'), encoding='utf-8')


if __name__ == '__main__':
    for stem in ('app', 'app_ja_JP'):
        svg = Path(__file__).with_name(stem + '.svg')
        frames = [subprocess.check_output(['rsvg-convert', '-w', str(n), '-h', str(n), svg]) for n in SIZES]
        write_icon(svg.with_suffix('.ico'), frames)
        write_icon(svg.with_name(stem + '_white.ico'), [white(png) for png in frames])
        symbolic(svg)
        symbolic(svg.with_name(stem.replace('app', 'app_16') + '.png'))
