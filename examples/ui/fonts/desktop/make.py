#!/usr/bin/env python3
"""Make the fonts and the settings schema of this directory.

    pip install fonttools==4.69.1
    python3 examples/ui/fonts/desktop/make.py

glib-compile-schemas comes with GLib.
"""
import os
import struct
import subprocess
import zlib

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.t2CharStringPen import T2CharStringPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import newTable
from fontTools.ttLib.tables import otTables as ot
from fontTools.ttLib.tables.BitmapGlyphMetrics import SmallGlyphMetrics
from fontTools.ttLib.tables.C_B_D_T_ import cbdt_bitmap_format_17
from fontTools.ttLib.tables.E_B_L_C_ import BitmapSizeTable, Strike, eblc_index_sub_table_1
from fontTools.ttLib.tables.TupleVariation import TupleVariation

HERE = os.path.dirname(os.path.abspath(__file__))
EM = 1000


def draw(pen, width):
    if width:
        pen.moveTo((100, 0))
        pen.lineTo((100, 700))
        pen.lineTo((100 + width, 700))
        pen.lineTo((100 + width, 0))
        pen.closePath()


def box(width):
    pen = TTGlyphPen(None)
    draw(pen, width)
    return pen.glyph()


def charstring(width):
    pen = T2CharStringPen(None, None, CFF2=True)
    draw(pen, width)
    return pen.getCharString()


def builder(family, style, weight, codepoints, width, advance, mono=False):
    names = [".notdef"] + ["u%04X" % cp for cp in codepoints]
    b = FontBuilder(EM, isTTF=True)
    b.setupHead(unitsPerEm=EM, created=0, modified=0, macStyle=int(weight >= 700))
    b.setupGlyphOrder(names)
    b.setupCharacterMap(dict(zip(codepoints, names[1:])))
    b.setupGlyf({n: box(0 if n == "u0020" else width) for n in names})
    b.setupHorizontalMetrics({n: (advance, 0 if n == "u0020" else 100) for n in names})
    b.setupHorizontalHeader(ascent=800, descent=-200)
    b.setupNameTable({"familyName": family, "styleName": style, "psName": (family + "-" + style).replace(" ", "")})
    b.setupOS2(usWeightClass=weight, sTypoAscender=800, sTypoDescender=-200, fsSelection=0x20 if weight >= 700 else 0x40)
    b.setupPost(isFixedPitch=int(mono))
    return b


def save(b, file):
    b.font.recalcTimestamp = False
    b.save(os.path.join(HERE, file))


def png(side, rgba):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + bytes(rgba) * side for _ in range(side))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


LATIN = [ord(c) for c in " Aacdkost"]

# A font of the paints of a version 1 COLR: the glyph cache draws none of its
# glyphs. It holds each code point of SX Ranged Mono, SX Fallback and SX Emoji.
layers = builder("SX Layers", "Regular", 400, LATIN + [0x2764, 0x4E2D, 0x1F600], 400, 600)
layers.setupCOLR({"u0041": {
    "Format": ot.PaintFormat.PaintGlyph,
    "Glyph": "u0061",
    "Paint": {"Format": ot.PaintFormat.PaintSolid, "PaletteIndex": 0, "Alpha": 1.0},
}})
layers.setupCPAL([[(1.0, 0.0, 0.0, 1.0)]])
save(layers, "layers.ttf")

# A font of the layers of a version 0 COLR. U+1F600 is a red box, a half clear
# blue box over it and on to its right, and a thin box in the colour of the text
# at its left. "a" has no layer.
flat = builder("SX Flat Layers", "Regular", 400, [0x61, 0x1F600, 0xE000, 0xE001], 400, 600)
flat.font["glyf"]["uE000"] = box(200)
flat.font["glyf"]["uE001"] = box(100)
flat.setupCOLR({"u1F600": [("uE000", 1), ("u0061", 0), ("uE001", 0xFFFF)]})
flat.setupCPAL([[(0.0, 0.0, 1.0, 0x80 / 255), (1.0, 0.0, 0.0, 1.0)]])
save(flat, os.path.join("..", "colour-layers.ttf"))

# A font of the paints of a version 1 COLR whose glyphs have no outline.
paints = builder("SX Paints", "Regular", 400, [0x1F600, 0xE000], 0, 600)
paints.font["glyf"]["uE000"] = box(400)
paints.setupCOLR({"u1F600": {
    "Format": ot.PaintFormat.PaintGlyph,
    "Glyph": "uE000",
    "Paint": {"Format": ot.PaintFormat.PaintSolid, "PaletteIndex": 0, "Alpha": 1.0},
}})
paints.setupCPAL([[(1.0, 0.0, 0.0, 1.0)]])
save(paints, os.path.join("..", "colour-paints.ttf"))


def ranged(family, codepoints, low, high, mono=False):
    """A font of the weights `low` to `high` with no named instance: at `high` its boxes are 200 units wider."""
    b = builder(family, "Regular", 400, codepoints, 200, 600, mono=mono)
    b.setupFvar([("wght", low, 400, high, "Weight")], [])
    wider = [(0, 0), (0, 0), (200, 0), (200, 0), (0, 0), (0, 0), (0, 0), (0, 0)]
    b.setupGvar({"u%04X" % cp: [TupleVariation({"wght": (0.0, 1.0, 1.0)}, wider)] for cp in codepoints if cp != 0x20})
    return b


# A variable font of the layers of a version 0 COLR: "a" is the outline of "b" in red.
ranged_layers = ranged("SX Ranged Layers", [0x61, 0x62], 400, 900)
ranged_layers.setupCOLR({"u0061": [("u0062", 0)]})
ranged_layers.setupCPAL([[(1.0, 0.0, 0.0, 1.0)]])
save(ranged_layers, os.path.join("..", "colour-layers-variable.ttf"))

save(ranged("SX Ranged Mono", LATIN, 400, 700, mono=True), "ranged-mono.ttf")

# A fallback that has no bold weight, which holds U+6587.
save(ranged("SX Ranged Fallback", [0x6587], 300, 500), "ranged-fallback.ttf")

# A fallback of two weights, which holds U+4E2D, and U+1F600 as an outline.
for style, weight, advance in (("Regular", 400, 1000), ("Bold", 700, 1100)):
    save(builder("SX Fallback", style, weight, [0x4E2D, 0x1F600], 800, advance), "fallback-%d.ttf" % weight)

# A family of a regular font and of a variable font of CFF2 outlines: the glyph
# cache draws the first one only.
save(builder("SX Mixed", "Regular", 400, LATIN, 400, 600), "mixed-400.ttf")
mixed = builder("SX Mixed", "Regular", 400, LATIN, 400, 600)
del mixed.font["glyf"], mixed.font["loca"]
mixed.font.sfntVersion, mixed.isTTF = "OTTO", False
mixed.setupFvar([("wght", 100, 400, 900, "Weight")], [])
mixed.setupCFF2({n: charstring(0 if n == "u0020" else 400) for n in mixed.font.getGlyphOrder()})
mixed.setupMaxp()
save(mixed, "mixed-cff2.otf")

# An emoji font of colour bitmaps.
emoji = builder("SX Emoji", "Regular", 400, [0x2764, 0x1F600], 0, 1000)
font = emoji.font
names = font.getGlyphOrder()[1:]
del font["glyf"], font["loca"]
strike = Strike()
size = strike.bitmapSizeTable = BitmapSizeTable()
size.colorRef = 0
for line in ("hori", "vert"):
    metrics = type("SbitLineMetrics", (), {})()
    for field in ("ascender", "descender", "widthMax", "caretSlopeNumerator", "caretSlopeDenominator", "caretOffset",
                  "minOriginSB", "minAdvanceSB", "maxBeforeBL", "minAfterBL", "pad1", "pad2"):
        setattr(metrics, field, 0)
    metrics.ascender, metrics.descender, metrics.widthMax = 13, -3, 16
    setattr(size, line, metrics)
size.startGlyphIndex, size.endGlyphIndex = 1, len(names)
size.ppemX = size.ppemY = 16
size.bitDepth, size.flags = 32, 1
table = eblc_index_sub_table_1(None, None)
table.indexFormat, table.imageFormat, table.imageDataOffset = 1, 17, 4
table.firstGlyphIndex, table.lastGlyphIndex = 1, len(names)
table.names = names
strike.indexSubTables = [table]
bitmaps = {}
for name, colour in zip(names, ((220, 20, 60, 255), (255, 200, 0, 255))):
    glyph = cbdt_bitmap_format_17(None, None)
    glyph.metrics = SmallGlyphMetrics()
    glyph.metrics.height = glyph.metrics.width = glyph.metrics.Advance = 16
    glyph.metrics.BearingX, glyph.metrics.BearingY = 0, 13
    glyph.imageData = png(16, colour)
    bitmaps[name] = glyph
font["CBLC"], font["CBDT"] = newTable("CBLC"), newTable("CBDT")
font["CBLC"].version = font["CBDT"].version = 3.0
font["CBLC"].strikes, font["CBDT"].strikeData = [strike], [bitmaps]
save(emoji, "emoji.ttf")

subprocess.run(["glib-compile-schemas", "--strict", HERE], check=True)
