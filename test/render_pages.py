#!/usr/bin/env python3
"""Draw the page renders as PNGs, run on demand (never part of the suite).

From the repo root, after `lua test/render_pages.lua <dir>` wrote the JSON
dumps:

    python3 test/render_pages.py <dir> [--font <path to a .ttf>] [--scale 4]

Each <page>-<state>.json in <dir> becomes <page>-<state>.png beside it: the
128x64 screen, black, with each text at its level and each rect and line
at the level it was stroked or filled with (0-15 as grays; a path never
stroked or filled is not drawn, as on norns; a stroke as the pixels the
dump gives it, where a norns' cairo lights them), scaled 4x without smoothing. Texts are drawn at their baseline in
the font given with --font at 8 px, from the column a norns starts each one's
ink in (`left`: a right-aligned text ends its ink a pixel before x, #1377) (norns' screen font, 04B_03, is
~/src/norns/resources/norns.ttf in a norns checkout); without --font, that
file when it exists, else Pillow's built-in font. Needs Pillow
(`pip install pillow`).
"""
import argparse
import glob
import json
import math
import os
import sys

from PIL import Image, ImageDraw, ImageFont

WIDTH, HEIGHT = 128, 64
NORNS_FONT = os.path.expanduser("~/src/norns/resources/norns.ttf")
FONT_SIZE = 8


def gray(level):
    level = max(0, min(15, int(level or 0)))
    return level * 17


def load_font(path):
    if path:
        return ImageFont.truetype(path, FONT_SIZE)
    if os.path.exists(NORNS_FONT):
        return ImageFont.truetype(NORNS_FONT, FONT_SIZE)
    return ImageFont.load_default()


def draw_state(state, font):
    image = Image.new("L", (state.get("width", WIDTH), state.get("height", HEIGHT)), 0)
    draw = ImageDraw.Draw(image)
    draw.fontmode = "1"  # no antialiasing, like the OLED's pixels
    # norns' cairo: a filled rect covers x .. x + w - 1. A path is painted
    # only by screen.stroke() or screen.fill(), at the level in force then
    # (the stub records that level, #474), so a path never stroked or
    # filled ("filled" null) is not drawn. A stroke lights the pixels the
    # stub's model of cairo gives it ("strokes", #1380: a pixel up and left
    # of a whole-pixel line), painted in the draw's order with the fills.
    # A fill paints its path's rects (the ones sharing its "painted") by
    # cairo's nonzero rule, as the stub's lit_pixels does: a rect drawn the
    # other way round (a negative width or height) cuts a hole in one drawn
    # the right way (S.lib.ui_text.box_path's outline)
    if "strokes" in state:
        fills = {}
        for rect in state.get("rects", []):
            if rect.get("filled"):
                key = rect.get("painted") or 0
                fills.setdefault(key, {"painted": key, "level": rect["level"], "rects": []})["rects"].append(rect)
        shapes = list(fills.values()) + state["strokes"]
        shapes.sort(key=lambda shape: shape.get("painted") or 0)
        for shape in shapes:
            if "pixels" in shape:
                for x, y in shape["pixels"]:
                    draw.point((x, y), fill=gray(shape["level"]))
                continue
            winding = {}
            for rect in shape["rects"]:
                direction = -1 if (rect["w"] < 0) != (rect["h"] < 0) else 1
                left, right = sorted((rect["x"], rect["x"] + rect["w"]))
                top, bottom = sorted((rect["y"], rect["y"] + rect["h"]))
                for x in range(math.ceil(left - 0.5), math.ceil(right - 0.5)):
                    for y in range(math.ceil(top - 0.5), math.ceil(bottom - 0.5)):
                        winding[(x, y)] = winding.get((x, y), 0) + direction
            for point, total in winding.items():
                if total != 0:
                    draw.point(point, fill=gray(shape["level"]))
    else:
        for rect in state.get("rects", []):
            if rect.get("filled") is None:
                continue
            box = [rect["x"], rect["y"], rect["x"] + rect["w"] - 1, rect["y"] + rect["h"] - 1]
            if rect["filled"]:
                draw.rectangle(box, fill=gray(rect["level"]))
            else:
                draw.rectangle(box, outline=gray(rect["level"]))
        for line in state.get("lines", []):
            if line.get("filled") is None:
                continue
            draw.line([line["x1"], line["y1"], line["x2"], line["y2"]], fill=gray(line["level"]))
    anchors = {"left": "ls", "right": "rs", "center": "ms"}
    truetype = isinstance(font, ImageFont.FreeTypeFont)
    for text in state.get("texts", []):
        position = (text["x"], text["y"])
        if truetype and text.get("left") is not None:
            # where norns' cairo puts it: text_right and text_center move by
            # the ink's width, which ends a column before the advance (#1377)
            draw.text((text["left"], text["y"]), text["text"], fill=gray(text["level"]), font=font, anchor="ls")
        elif truetype:
            draw.text(position, text["text"], fill=gray(text["level"]), font=font,
                      anchor=anchors.get(text.get("align"), "ls"))
        else:
            # the built-in bitmap font has no anchors: place its top-left
            width = draw.textlength(text["text"], font=font)
            x = text["x"] - (width if text.get("align") == "right" else
                             width / 2 if text.get("align") == "center" else 0)
            draw.text((x, text["y"] - FONT_SIZE), text["text"], fill=gray(text["level"]), font=font)
    return image


def enlarge(image, scale):
    # Image.resize returns NULL under Pillow 12 (#665): an RGB copy through
    # an affine transform with nearest sampling is an exact enlargement
    image = image.convert("RGB")
    return image.transform(
        (image.width * scale, image.height * scale),
        Image.AFFINE,
        (1.0 / scale, 0, 0, 0, 1.0 / scale, 0),
        Image.NEAREST,
    )


def main():
    parser = argparse.ArgumentParser(description="Draw Strata's page renders as PNGs")
    parser.add_argument("directory", help="the folder test/render_pages.lua wrote")
    parser.add_argument("--font", help="a .ttf for the texts (default: norns.ttf if found, else Pillow's)")
    parser.add_argument("--scale", type=int, default=4, help="pixel scale (default 4)")
    args = parser.parse_args()
    font = load_font(args.font)
    paths = sorted(glob.glob(os.path.join(args.directory, "*.json")))
    if not paths:
        print("no .json files in " + args.directory, file=sys.stderr)
        return 1
    for path in paths:
        with open(path) as handle:
            state = json.load(handle)
        image = draw_state(state, font)
        image = enlarge(image, args.scale)
        image.save(os.path.splitext(path)[0] + ".png")
    print("%d renders written to %s" % (len(paths), args.directory))
    return 0


if __name__ == "__main__":
    sys.exit(main())
