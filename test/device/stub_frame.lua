-- Redraw a captured UI state on a fresh Strata under the norns stubs.
-- The input file contains model values only, never a screen call or pixel.
local device_dir = arg[0]:match("^(.*)[/\\]") or "test/device"
local test_dir = device_dir .. "/.."
package.path = test_dir .. "/?.lua;" .. package.path
arg[0] = test_dir .. "/stub_frame.lua"

local h = require("helpers")
local input_path, out_path, state = arg[1], arg[2], arg[3]
local inputs = assert(dofile(input_path))
local ok, problem = xpcall(function()
  local fields = inputs.state
  h.write_performance_active(inputs.performance)
  local context = h.load_strata()
  h.finish_startup(context)
  local rig = assert(dofile(device_dir .. "/driver.lua"))
  local S = rig.state()
  assert(rig.goto_page(inputs.page), "cannot show " .. inputs.page)
  for voice, record in ipairs(fields.voices or {}) do S.lib.types.set(voice, record.name) end
  for id, value in pairs(inputs.params) do
    if params.lookup[id] then params:set(id, value, true) end
  end
  for field, value in pairs(fields) do S[field] = value end
  update_voice_list()
  local meter = S.lib.pages_buffer.meter
  if inputs.meter then
    meter.peak, meter.peak_at = inputs.meter.peak, util.time() - inputs.meter.age
  end
  local drawing = rig.pixel_drawing(inputs.page, state, inputs)
  for _, entry in ipairs(drawing.texts) do
    if entry.y == 62 and entry.text == "draw error" then
      error(context.printed[#context.printed] or "independent redraw failed", 0)
    end
  end
  local file = assert(io.open(out_path, "w"))
  file:write(rig.encode_json(drawing), "\n")
  file:close()
end, debug.traceback)
h.remove_tree(h.data_root)
if not ok then
  h.real_print(problem)
  os.exit(1)
end
