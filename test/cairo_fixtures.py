#!/usr/bin/env python3
"""Draw the screen stub's cairo fixtures with cairo itself, run on demand
(never part of the suites: it needs pycairo, `pip install pycairo`).

From the repo root:

    python3 test/cairo_fixtures.py polylines
    python3 test/cairo_fixtures.py fill
    lua test/cairo_fixtures.lua > /tmp/strata-waves.txt
    python3 test/cairo_fixtures.py lfo-waves /tmp/strata-waves.txt

Each prints Lua to paste over the old entries: `polylines` the entries of
test/fixtures/device-screen.lua's cairo_polylines, `lfo-waves` those of its
lfo_waves (the LFO page's waves as test/cairo_fixtures.lua dumps them), and
`fill` the pixel rows of stubs_test's fill tests (the nonzero fill, and the
boxes in one fill against the same boxes filled one by one, #1398). Cairo
is set up as
matron's screen.cc and norns' script setup leave it: an ARGB32 128x64
surface, antialiasing off, line width 1, miter joins (limit 10), the
nonzero fill rule; the caps as each case says. The first line printed is a
comment naming the pycairo and cairo versions (the fixtures were made with
pycairo 1.29.0 on cairo 1.18.4, #1380).
"""
import math
import sys

import cairo

WIDTH, HEIGHT = 128, 64


def surface_and_context():
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, WIDTH, HEIGHT)
    context = cairo.Context(surface)
    context.set_antialias(cairo.ANTIALIAS_NONE)
    context.set_line_width(1)
    context.set_source_rgb(1, 1, 1)
    return surface, context


def lit_pixels(surface):
    surface.flush()
    data, stride = surface.get_data(), surface.get_stride()
    return [(x, y) for y in range(HEIGHT) for x in range(WIDTH) if data[y * stride + x * 4 + 1] != 0]


def stroke(points, cap):
    surface, context = surface_and_context()
    context.set_line_cap({"butt": cairo.LINE_CAP_BUTT, "square": cairo.LINE_CAP_SQUARE}[cap])
    for index, (x, y) in enumerate(points):
        if index == 0:
            context.move_to(x, y)
        else:
            context.line_to(x, y)
    context.stroke()
    return lit_pixels(surface)


def wave(name, x0, top, height, width, value):
    points = []
    for px in range(width):
        y = top + height - value(px / (width - 1)) * height
        points.append((x0 + px + 0.5, math.floor(y + 0.5) + 0.5))
    return {"name": name, "cap": "square", "points": points}


# cairo_polylines: sloped polylines no screenshot measured
POLYLINES = [
    wave("a sine through pixel centers", 20, 10, 9, 40, lambda t: 0.5 + 0.5 * math.sin(2 * math.pi * t)),
    wave("a saw's drop", 20, 30, 9, 30, lambda t: (t * 2) % 1.0),
    wave("a square's edges", 60, 10, 9, 30, lambda t: 1.0 if (t * 2) % 1.0 < 0.5 else 0.0),
    wave("a triangle", 60, 30, 9, 30, lambda t: 1 - abs(2 * t - 1)),
    {"name": "a steep diagonal, butt caps", "cap": None, "points": [(10.5, 40.5), (12.5, 60.5)]},
    {"name": "a spike (a bevel past the miter limit)", "cap": None,
     "points": [(100.5, 50.5), (101.5, 40.5), (102.5, 50.5)]},
    {"name": "a shallow diagonal, square caps", "cap": "square", "points": [(90.5, 55.5), (120.5, 60.5)]},
]


def lua_points(points):
    return ", ".join("{%g, %g}" % point for point in points)


def lua_pixels(pixels):
    return ", ".join("{%d, %d}" % pixel for pixel in pixels)


def print_polylines():
    for case in POLYLINES:
        cap = (', cap = "%s"' % case["cap"]) if case["cap"] else ""
        print('    {name = "%s"%s,' % (case["name"], cap))
        print("      points = {%s}," % lua_points(case["points"]))
        print("      lit = {%s}}," % lua_pixels(stroke(case["points"], case["cap"] or "butt")))


def print_lfo_waves(path):
    with open(path) as waves:
        for line in waves:
            line = line.rstrip("\n")
            if not line:
                continue
            shape, text = line.split("|")
            points = [tuple(float(value) for value in point.split(",")) for point in text.split(" ")]
            print('    {shape = "%s",' % shape)
            print("      points = {%s}," % lua_points(points))
            print("      lit = {%s}}," % lua_pixels(stroke(points, "square")))


# stubs_test's fill: two outlines, each a rect and its inside drawn the
# other way round (S.lib.ui_text.box_path), in one fill
def print_fill():
    surface, context = surface_and_context()
    context.rectangle(1, 1, 4, 4)
    context.rectangle(4, 2, -2, 2)
    context.rectangle(8, 1, 6, 6)
    context.rectangle(13, 2, -4, 4)
    context.fill()
    lit = set(lit_pixels(surface))
    rows = ['"%s"' % "".join("#" if (x, y) in lit else "." for x in range(14)) for y in range(1, 7)]
    print("  local cairo_lit = { %s }" % ", ".join(rows))
    print_box_fills()


# S.lib.ui_text.box_path's rects: the box, and its inside the other way round
def box_rects(x, y, w, h):
    return [(x, y, w, h)] + ([(x + w - 1, y + 1, -(w - 2), h - 2)] if w > 2 and h > 2 else [])


# Boxes (box_rects, or a plain rect as a one-rect list) drawn in one fill
# and filled one by one (#1398). Apart by a clear pixel the two always agree
# (none of 4000 random layouts differed); boxes that touch or overlap
# mostly agree too, but not always: cairo 1.18.4's fill of the two lost
# the second box's bottom edge in "touching, one bottom edge lost" and the
# small box's in "overlapping, one bottom edge lost" (13 of 4000 random
# touching layouts and 147 of 4000 overlapping ones differed; never with
# outlines of four edge rects, all drawn the right way round)
# Each case: its name, its shapes, and whether the stub refuses it in one
# fill (two of its rects of different shapes, insides included, have
# vertical edges at one x over a shared stretch of y; #1398)
BOX_FILLS = [
    ("apart by a clear pixel", [box_rects(0, 0, 4, 4), box_rects(5, 0, 4, 4), box_rects(0, 5, 9, 3)], False),
    ("touching at a corner", [box_rects(0, 0, 4, 4), box_rects(4, 4, 4, 4)], False),
    ("stacked one below another", [box_rects(0, 0, 5, 4), box_rects(2, 4, 6, 3)], False),
    ("stacked, left edges at one x", [box_rects(0, 0, 4, 3), box_rects(0, 3, 4, 3)], False),
    ("nested with a clear pixel", [box_rects(0, 0, 8, 8), box_rects(2, 2, 4, 4)], False),
    ("a box and a filled rect over it", [box_rects(0, 0, 4, 4), [(2, 2, 3, 3)]], False),
    ("a 4x4 box inside a 6x6", [box_rects(0, 0, 6, 6), box_rects(1, 1, 4, 4)], True),
    ("two boxes sharing an edge column", [box_rects(0, 0, 4, 4), box_rects(3, 0, 4, 4)], True),
    ("touching, one bottom edge lost", [box_rects(5, 0, 3, 7), box_rects(8, 1, 6, 4)], True),
    ("overlapping, one bottom edge lost", [box_rects(14, 6, 3, 4), box_rects(7, 4, 8, 9)], True),
]
BOX_FILL_WIDTH, BOX_FILL_HEIGHT = 20, 14


def box_fill_rows(shapes, separate):
    surface, context = surface_and_context()
    for shape in shapes:
        for rect in shape:
            context.rectangle(*rect)
        if separate:
            context.fill()
    context.fill()
    lit = set(lit_pixels(surface))
    return ", ".join('"%s"' % "".join("#" if (x, y) in lit else "." for x in range(BOX_FILL_WIDTH))
                     for y in range(BOX_FILL_HEIGHT))


def print_box_fills():
    print("  local cairo_box_fills = {")
    for name, shapes, refused in BOX_FILLS:
        lua_shapes = ", ".join("{%s}" % ", ".join("{%g, %g, %g, %g}" % rect for rect in shape) for shape in shapes)
        print('    {name = "%s", refused = %s, shapes = {%s},' % (name, "true" if refused else "false", lua_shapes))
        print("      one_fill = {%s}," % box_fill_rows(shapes, False))
        print("      one_by_one = {%s}}," % box_fill_rows(shapes, True))
    print("  }")


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("polylines", "fill", "lfo-waves"):
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    print("-- drawn with pycairo %s on cairo %s" % (cairo.version, cairo.cairo_version_string()))
    if sys.argv[1] == "polylines":
        print_polylines()
    elif sys.argv[1] == "fill":
        print_fill()
    else:
        if len(sys.argv) < 3:
            print("lfo-waves needs the file `lua test/cairo_fixtures.lua` wrote", file=sys.stderr)
            sys.exit(2)
        print_lfo_waves(sys.argv[2])


if __name__ == "__main__":
    main()
