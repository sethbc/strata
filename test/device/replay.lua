-- test/device/replay.lua: a frame's screen calls, as the device's script
-- made them (the driver's call log, written as a Lua table by
-- screens.calls_lua), replayed on this tree's screen stub, and the drawing
-- written as test/render_pages.lua writes a page state: its texts (with
-- the ink's left column, #1377), rects (with the fill each was painted
-- in) and strokes (the pixels the stub's model of cairo lights, #1380), so
-- test/render_pages.py draws the frame as the tree's own renders do.
--
--   lua test/device/replay.lua <calls.lua> <out.json> <page> <state>
local device_dir = (arg and arg[0] or ""):match("^(.*)[/\\]") or "test/device"
local test_dir = device_dir .. "/.."
package.path = test_dir .. "/?.lua;" .. package.path
-- the helpers find the repo from arg[0]'s folder, as for a script in test/
arg[0] = test_dir .. "/replay.lua"

local h = require("helpers")
local render = require("render_pages")

local calls_path, out_path, page, state = arg[1], arg[2], arg[3] or "page", arg[4] or "state"
local calls = assert(dofile(calls_path), "no calls in " .. tostring(calls_path))
local ok, problem = xpcall(function()
  local context = h.load_strata()
  local screen = context.screen
  screen.clear()
  for _, call in ipairs(calls) do
    local fn = assert(screen[call[1]], "the screen stub has no " .. tostring(call[1]))
    fn((table.unpack or unpack)(call, 2))
  end
  local texts, rects, lines, strokes = {}, {}, {}, {}
  for _, entry in ipairs(screen.texts) do
    table.insert(texts, {x = entry.x, y = entry.y, text = entry.text, align = entry.align, level = entry.level,
      left = h.stubs.text_left(entry)})
  end
  for _, rect in ipairs(screen.rects) do
    table.insert(rects, {x = rect.x, y = rect.y, w = rect.w, h = rect.h, level = rect.level, filled = rect.filled,
      painted = rect.painted})
  end
  for _, line in ipairs(screen.lines) do
    table.insert(lines, {x1 = line.x1, y1 = line.y1, x2 = line.x2, y2 = line.y2, level = line.level,
      filled = line.filled})
  end
  for _, stroke in ipairs(screen.strokes) do
    table.insert(strokes, {level = stroke.level, pixels = stroke.pixels, painted = stroke.painted})
  end
  local file = assert(io.open(out_path, "w"))
  file:write(render.encode_json({page = page, state = state, width = 128, height = 64, texts = texts, rects = rects,
    lines = lines, strokes = strokes}), "\n")
  file:close()
end, debug.traceback)
print = h.real_print
h.remove_tree(h.data_root)
if not ok then
  h.real_print(problem)
  os.exit(1)
end
