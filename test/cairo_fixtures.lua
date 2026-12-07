-- test/cairo_fixtures.lua
-- The LFO page's waves as it strokes them, for test/cairo_fixtures.py, run
-- on demand (never part of `lua test/run.lua`). From the repo root:
--
--   lua test/cairo_fixtures.lua > /tmp/strata-waves.txt
--   python3 test/cairo_fixtures.py lfo-waves /tmp/strata-waves.txt
--
-- One line a shape, in S.lib.lfos.LFO.shapes' order: "<shape>|x,y x,y ..."
-- with LFO 1's wave as S.lib.ui_text.polyline strokes it (pixel centers),
-- which pages_lfo_test reads back against the fixture's lfo_waves (#1380).
-- The folder helpers.lua makes as it loads (h.data_root) is removed when
-- the dump ends, and when it raises (#1852).

local test_dir = (arg and arg[0] or ""):match("^(.*)[/\\]") or "test"
package.path = test_dir .. "/?.lua;" .. package.path

local h = require("helpers")

local function dump_waves()
  local context = h.load_strata(); h.finish_startup(context)
  local S = h.local_value("S")
  h.show_page("LFO")
  local top = S.lib.pages_lfo.row_top(1)
  for index, shape in ipairs(S.lib.lfos.LFO.shapes) do
    params:set("strata_lfo1_shape", index)
    redraw()
    local points = {}
    for _, line in ipairs(context.screen.lines) do
      if line.y1 >= top - 1 and line.y1 < top + 12 then
        if #points == 0 then points[1] = string.format("%g,%g", line.x1, line.y1) end
        points[#points + 1] = string.format("%g,%g", line.x2, line.y2)
      end
    end
    -- io.write, never print: the stubs' print is the script's console
    io.write(shape, "|", table.concat(points, " "), "\n")
  end
end

local ok, problem = xpcall(dump_waves, debug.traceback)
h.remove_tree(h.data_root)
if not ok then
  io.stderr:write(tostring(problem), "\n")
  os.exit(1)
end
