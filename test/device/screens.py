#!/usr/bin/env python3
"""The device rig's eyes: a norns screenshot compared with the repository's
render of the same page state (Python's standard library only).

    python3 test/device/screens.py <device.png> <render.png> [<render.json>]

A device screenshot (`screen.export_screenshot`) is the 128x64 screen
scaled by 4 inside a 64 px border; a render (`test/render_pages.py`) is the
screen scaled by an integer with no border. Each is read back to 128x64
levels (0-15) by sampling every pixel block's center, as #1380's finding
did, and the two are compared pixel by pixel. A differing pixel is
explained when each image's value there appears in the other within one
pixel: the two known device faults, #1380 (stroked lines and outlined
rects one pixel up and left) and #1377 (text one pixel narrower, so
right-aligned text lands one pixel right), move ink by one pixel and no
more. The rest is grouped into regions; a region at the end of a text on
the text's baseline is labeled #1377 (the device keeps a glyph the stubs
cut), any other is flagged. See docs/notes/test-harness/device-rig.md.
"""
import argparse
import os
from itertools import zip_longest
import json
import struct
import sys
import zlib

WIDTH, HEIGHT = 128, 64
DEVICE_SCALE, DEVICE_BORDER = 4, 64
LEVEL_STEP = 17  # gray = level * 17 on both
SCENES_CURSOR = (0, 9, 17, 17)  # inclusive slot 1 cursor box on SCENES


def read_png(path):
    """A PNG (8-bit gray, gray+alpha, RGB or RGBA, not interlaced) as rows
    of gray values 0-255 (the first channel)."""
    with open(path, "rb") as handle:
        data = handle.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG: " + path)
    position, idat, header = 8, b"", None
    while position < len(data):
        length = struct.unpack(">I", data[position:position + 4])[0]
        kind = data[position + 4:position + 8]
        body = data[position + 8:position + 8 + length]
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
        position += 12 + length
    width, height, depth, color, _, _, interlace = header
    channels = {0: 1, 2: 3, 4: 2, 6: 4}.get(color)
    if depth != 8 or channels is None or interlace:
        raise ValueError("unsupported PNG (depth %d, color %d, interlace %d): %s" % (depth, color, interlace, path))
    raw = zlib.decompress(idat)
    stride = width * channels
    rows, previous, position = [], bytearray(stride), 0
    for _ in range(height):
        kind = raw[position]
        line = bytearray(raw[position + 1:position + 1 + stride])
        position += 1 + stride
        for i in range(stride):
            left = line[i - channels] if i >= channels else 0
            up = previous[i]
            corner = previous[i - channels] if i >= channels else 0
            if kind == 1:
                line[i] = (line[i] + left) & 255
            elif kind == 2:
                line[i] = (line[i] + up) & 255
            elif kind == 3:
                line[i] = (line[i] + (left + up) // 2) & 255
            elif kind == 4:
                p = left + up - corner
                pa, pb, pc = abs(p - left), abs(p - up), abs(p - corner)
                line[i] = (line[i] + (left if pa <= pb and pa <= pc else up if pb <= pc else corner)) & 255
        rows.append(list(line[0::channels]))
        previous = line
    return rows


def write_png(path, rows):
    """Rows of levels 0-15 as an 8-bit gray PNG (level * 17)."""
    height, width = len(rows), len(rows[0])
    raw = b"".join(b"\x00" + bytes(min(255, v * LEVEL_STEP) for v in row) for row in rows)

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    with open(path, "wb") as handle:
        handle.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def scale(rows, factor):
    return [[v for v in row for _ in range(factor)] for row in rows for _ in range(factor)]


def sample(rows, factor, border):
    return [[(rows[border + y * factor + factor // 2][border + x * factor + factor // 2] + LEVEL_STEP // 2) // LEVEL_STEP
             for x in range(WIDTH)] for y in range(HEIGHT)]


def from_device(rows):
    """A device screenshot's 128x64 levels."""
    return sample(rows, DEVICE_SCALE, DEVICE_BORDER)


def from_render(rows):
    """A render's 128x64 levels (its scale read from its width)."""
    return sample(rows, len(rows[0]) // WIDTH, 0)


GLYPH = 6  # the widest glyph of norns' font with its spacing: a text's extent and #1377's cap
# Each primitive's known offset on the device against the render (dx, dy):
# strokes (outlined rects, lines) a pixel up and left (#1380), right-aligned
# text a pixel right (#1377); left-aligned and centered text and filled
# rects none (a glyph the stubs cut is width_fault's, after the text)
STROKE_SHIFTS = ((-1, -1), (-1, 0), (0, -1))
RIGHT_TEXT_SHIFTS = ((1, 0),)


def primitives(calls):
    """Each drawing call's box (x0, y0, x1, y1, a pixel of margin) and the
    shifts allowed inside it."""
    boxes = []
    for text in (calls or {}).get("texts", []):
        x, baseline, width = text.get("x", 0), text.get("y", 0), GLYPH * len(str(text.get("text", "")))
        align = text.get("align") or "left"
        if align == "right":
            boxes.append((x - width - 1, baseline - 7, x + 2, baseline + 2, RIGHT_TEXT_SHIFTS))
    for rect in (calls or {}).get("rects", []):
        if not rect.get("filled"):
            x, y, w, h = rect.get("x", 0), rect.get("y", 0), rect.get("w", 0), rect.get("h", 0)
            boxes.append((x - 1, y - 1, x + w, y + h, STROKE_SHIFTS))
    for line in (calls or {}).get("lines", []):
        xs, ys = (line.get("x1", 0), line.get("x2", 0)), (line.get("y1", 0), line.get("y2", 0))
        boxes.append((min(xs) - 1, min(ys) - 1, max(xs) + 1, max(ys) + 1, STROKE_SHIFTS))
    return boxes


MARK_BOX = (100, 52, 105, 55)  # driver.lua, rig.capture


def mark_levels(before, after, render):
    """Row-major levels at the injected box on the same redraw, before and after paint."""
    x0, y0, x1, y1 = MARK_BOX
    return {key: [frame[y][x] for y in range(y0, y1 + 1) for x in range(x0, x1 + 1)]
            for key, frame in (("before", before), ("after", after), ("render", render))}


def level_at(image, x, y):
    return image[y][x] if 0 <= x < WIDTH and 0 <= y < HEIGHT else 0


def shift_explains(device, render, x, y, boxes):
    """Whether a differing pixel is a covering primitive's known shift: the
    device's pixel is the render's from before the shift, and the render's
    is the device's after it."""
    for x0, y0, x1, y1, shifts in boxes:
        if not (x0 <= x <= x1 and y0 <= y <= y1):
            continue
        for dx, dy in shifts:
            if level_at(render, x - dx, y - dy) == device[y][x] and level_at(device, x + dx, y + dy) == render[y][x]:
                return True
    return False


def regions_of(points):
    """Groups of points (8-connected, gaps of one pixel joined), each as a
    box [x0, y0, x1, y1], its point count and its members in the paint box."""
    left, groups = set(points), []
    while left:
        start = left.pop()
        stack, members = [start], [start]
        while stack:
            x, y = stack.pop()
            for dy in range(-2, 3):
                for dx in range(-2, 3):
                    other = (x + dx, y + dy)
                    if other in left:
                        left.discard(other)
                        stack.append(other)
                        members.append(other)
        xs, ys = [p[0] for p in members], [p[1] for p in members]
        x0, y0, x1, y1 = MARK_BOX
        mark_points = sorted([x, y] for x, y in members if x0 <= x <= x1 and y0 <= y <= y1)
        groups.append({"box": [min(xs), min(ys), max(xs), max(ys)], "pixels": len(members),
                       "mark_points": mark_points})
    return sorted(groups, key=lambda g: (g["box"][1], g["box"][0]))


def width_fault(region, render, calls):
    """Whether a region sits just after a left-aligned text's ink on its
    baseline: the device kept a glyph the stubs cut (#1377)."""
    x0, y0, x1, y1 = region["box"]
    for text in (calls or {}).get("texts", []):
        baseline, start = text.get("y", 0), text.get("x", 0)
        if (text.get("align") or "left") != "left" or not (baseline - 6 <= y0 and y1 <= baseline + 1) or x0 <= start:
            continue
        ink = [x for x in range(start, x0) for y in range(baseline - 6, baseline + 2)
               if 0 <= y < HEIGHT and render[y][x] > 0]
        if ink and x0 - max(ink) <= 3 and x1 - x0 < GLYPH:
            return True
    return False


def edge_fault(region, calls):
    """Whether a region is the side of an outlined rect or a line drawn on
    the screen's left or top edge, which the device strokes a pixel up and
    left, off the screen (#1380)."""
    x0, y0, x1, y1 = region["box"]
    for rect in (calls or {}).get("rects", []):
        if rect.get("filled"):
            continue
        x, y, w, h = rect.get("x", 0), rect.get("y", 0), rect.get("w", 0), rect.get("h", 0)
        if x == 0 and x0 == x1 == 0 and y <= y0 and y1 <= y + h:
            return True
        if y == 0 and y0 == y1 == 0 and x <= x0 and x1 <= x + w:
            return True
    for line in (calls or {}).get("lines", []):
        if (x0 == x1 == 0 and line.get("x1") == line.get("x2") == 0) or \
           (y0 == y1 == 0 and line.get("y1") == line.get("y2") == 0):
            return True
    return False


def compare(device, render, calls=None):
    """The differences of two 128x64 level images: the count of differing
    pixels a primitive's known shift explains (primitives: only the shift
    each kind of call is known to take), and the regions it does not, each
    labeled with the known fault it matches ("#1377", "#1380") or None."""
    explained, unexplained = 0, []
    boxes = primitives(calls)
    for y in range(HEIGHT):
        for x in range(WIDTH):
            a, b = device[y][x], render[y][x]
            if a == b:
                continue
            if shift_explains(device, render, x, y, boxes):
                explained += 1
            else:
                unexplained.append((x, y))
    regions = regions_of(unexplained)
    for region in regions:
        region["known"] = ("#1377" if width_fault(region, render, calls)
                           else "#1380" if edge_fault(region, calls) else None)
    return {"explained_pixels": explained, "unexplained": regions,
            "flagged": [r for r in regions if r["known"] is None]}



def main_gap(device, frame):
    """Read the right edge of RESONATOR's ink and the left edge of synth."""
    inputs = frame.get("inputs") or {}
    state = inputs.get("state") or {}
    voices = state.get("voices") or []
    if (frame.get("page") != "MAIN" or frame.get("state") != "MAIN synth" or state.get("selected_voice") != 1
            or not voices or voices[0].get("name") != "resonator" or (inputs.get("params") or {}).get("v1_source") != 1):
        return None
    texts = frame.get("texts") or []
    sources = [text for text in texts if text.get("align") == "right" and text.get("text") == "synth"]
    if len(sources) != 1:
        return None
    source = sources[0]
    names = [text for text in texts if text.get("align") == "left" and text.get("y") == source["y"]
             and text.get("text") and "RESONATOR".startswith(text["text"])]
    if len(names) != 1 or names[0]["level"] == source["level"]:
        return None
    name = names[0]
    # Include descenders, while staying on the type and source text row.
    rows = device[name["y"] - GLYPH:name["y"] + 2]

    def columns(level):
        return [x for x in range(name["x"], min(source["x"] + 1, WIDTH)) if any(row[x] == level for row in rows)]

    name_ink, source_ink = columns(name["level"]), columns(source["level"])
    if not name_ink or not source_ink:
        return None
    last, first = max(name_ink), min(source_ink)
    between = [max(row[x] for row in rows) for x in range(last + 1, first)]
    return {"state": frame["state"], "name_right": last, "source_left": first, "intervening_levels": between}


def scenes_box(device, frame):
    """Read every slot 1 cursor edge on the device, at the cursor's level."""
    if frame.get("page") != "SCENES" or frame.get("state") != "SCENES bank 1":
        return None
    inputs = frame.get("inputs") or {}
    if inputs and (inputs.get("state") or {}).get("cursors", {}).get("scene") != 1:
        return None
    x0, y0, x1, y1 = SCENES_CURSOR
    rects = frame.get("rects") or []
    if not inputs and not any((r.get("x"), r.get("y"), r.get("w"), r.get("h"), r.get("level"))
                              == (x0, y0, x1 - x0 + 1, y1 - y0 + 1, 15) for r in rects):
        return None  # older captures have only their calls to identify the cursor
    edges = (device[y0][x0:x1 + 1], device[y1][x0:x1 + 1],
             [device[y][x0] for y in range(y0, y1 + 1)], [device[y][x1] for y in range(y0, y1 + 1)])
    return {"state": frame["state"], "bounds": list(SCENES_CURSOR), "lit": [edge.count(15) for edge in edges],
            "clear_inside": sum(device[y][x1 - 1] == 0 for y in range(y0 + 1, y1))}


def frame_has_state(frame):
    """A captured page actually shows the state its evidence names."""
    label, page = frame.get("state"), frame.get("page")
    inputs = frame.get("inputs")
    if (not isinstance(label, str) or label.partition(" ")[0] != page or not isinstance(inputs, dict)
            or inputs.get("version") != 1 or inputs.get("page") != page):
        return False
    values = inputs.get("state") or {}
    if label == "MAIN synth":
        return values.get("selected_voice") == 1 and (inputs.get("params") or {}).get("v1_source") == 1
    if label == "SCENES bank 1":
        return (values.get("cursors") or {}).get("scene") == 1
    if label == "SEQ cleared":
        patterns = values.get("patterns")
        return isinstance(patterns, list) and bool(patterns) and all(
            isinstance(row, list) and bool(row) and all(level == 0 for level in row) for row in patterns)
    return True


def compare_calls(device, stub):
    """Compare independently collected ordered calls for the same raw input."""
    if (not frame_has_state(device) or device.get("inputs") != stub.get("inputs")
            or (device.get("page"), device.get("state")) != (stub.get("page"), stub.get("state"))):
        return None
    left, right = device.get("calls"), stub.get("calls")
    draw_error = any(text.get("text") == "draw error" for frame in (device, stub) for text in frame.get("texts", []))
    if not left or not right or draw_error:
        return None
    first = next((i for i, (a, b) in enumerate(zip_longest(left, right), 1) if a != b), None)
    return {"state": device["state"], "device": len(left), "stub": len(right), "first_difference": first}


def lua_value(value):
    """A number or string as Lua source (a string's bytes outside printable
    ASCII as decimal escapes, so any text survives Lua 5.1 to 5.4)."""
    if isinstance(value, bool) or value is None:
        raise ValueError("a screen call takes numbers and strings, not %r" % (value,))
    if isinstance(value, (int, float)):
        return repr(value)
    out = []
    for byte in value.encode("utf-8"):
        char = chr(byte)
        if char in '"\\':
            out.append("\\" + char)
        elif 32 <= byte < 127:
            out.append(char)
        else:
            out.append("\\%03d" % byte)
    return '"%s"' % "".join(out)


def input_lua(value):
    """Plain captured inputs as Lua table data."""
    if isinstance(value, list):
        return "{" + ",".join(input_lua(item) for item in value) + "}"
    if isinstance(value, dict):
        return "{" + ",".join("[%s]=%s" % (lua_value(int(k) if k.isdecimal() else k), input_lua(item))
                              for k, item in value.items()) + "}"
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "nil"
    return lua_value(value)


def stub_frame(frame, lua="lua"):
    """Render raw model inputs on this tree's own Strata and screen stub."""
    if not frame_has_state(frame):
        return None
    return lua_screen_output(lua, "stub_frame.lua", "return " + input_lua(frame["inputs"]) + "\n", frame["state"])


def calls_lua(calls):
    """The driver's call log ([[name, args...], ...]) as a Lua chunk
    returning it, for test/device/replay.lua."""
    return "return {\n" + "".join("{%s},\n" % ", ".join(lua_value(v) for v in call) for call in calls) + "}\n"


def lua_environment():
    """Let each Lua screen child create and clean its own harness root."""
    environment = os.environ.copy()
    environment.pop("STRATA_TEST_DATA_ROOT", None)
    return environment


def lua_screen_output(lua, script, text, *arguments):
    """Draw with the Lua runner and read its JSON from temporary storage."""
    import subprocess
    import tempfile
    here = os.path.dirname(os.path.abspath(__file__))
    with tempfile.TemporaryDirectory() as folder:
        source, out = os.path.join(folder, "input.lua"), os.path.join(folder, "drawing.json")
        with open(source, "w", encoding="utf-8") as handle:
            handle.write(text)
        done = subprocess.run([lua, os.path.join(here, script), source, out, *arguments],
                              cwd=os.path.join(here, "..", ".."), env=lua_environment(),
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if done.returncode != 0:
            raise RuntimeError("%s failed: %s" % (script, done.stdout.decode("utf-8", "replace")[-600:]))
        with open(out, encoding="utf-8") as handle:
            return json.load(handle)


def replay(calls, page="page", state="state", lua="lua"):
    """Replay device calls on the screen stub for the pixel comparison."""
    return lua_screen_output(lua, "replay.lua", calls_lua(calls), page, state)


def side_by_side(path, device, render):
    """device | render | difference (15 where they differ), as one PNG scaled 4x."""
    gap = [0] * 4
    rows = [d + gap + r + gap + [15 if a != b else 0 for a, b in zip(d, r)] for d, r in zip(device, render)]
    write_png(path, scale(rows, 4))


def main():
    parser = argparse.ArgumentParser(description="Compare a norns screenshot with a page render.")
    parser.add_argument("device")
    parser.add_argument("render")
    parser.add_argument("calls", nargs="?")
    parser.add_argument("--picture", help="write device | render | difference here")
    args = parser.parse_args()
    device = from_device(read_png(args.device))
    render = from_render(read_png(args.render))
    calls = None
    if args.calls:
        with open(args.calls) as handle:
            calls = json.load(handle)
    result = compare(device, render, calls)
    if args.picture:
        side_by_side(args.picture, device, render)
    print(json.dumps(result))
    return 1 if result["flagged"] else 0


if __name__ == "__main__":
    sys.exit(main())
