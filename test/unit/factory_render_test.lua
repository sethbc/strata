-- test/unit/factory_render_test.lua
-- The factory tool's samples (4.0, design section 5): tools/factory/lib/wav.lua's
-- reader, tools/factory/render.sh (sclang headless, Score.recordNRT) and the
-- cuts set's three scripts. The two reader tests run everywhere; the three
-- that render need sclang on the path and are skipped with one printed line
-- without it (the Lua CI jobs have none)
-- Run alone: lua test/run.lua factory_render

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local shell_quote, write_text, file_text = h.shell_quote, h.write_text, h.file_text

local TOOL = h.repo_root .. "/tools/factory/"
local RUNNER = TOOL .. "render.sh"
local FIXTURE = TOOL .. "render/fixture/tick.scd"
local PEAK_LIMIT = 0.891  -- -1 dBFS, linear (the plan's Global Constraints)
local RATE = 48000

local function wav() return dofile(TOOL .. "lib/wav.lua") end

-- Little-endian bytes of an unsigned integer `width` bytes wide (the suites
-- run on LuaJIT too, which has no string.pack)
local function le(value, width)
  local bytes = {}
  for index = 1, width do
    bytes[index] = string.char(value % 256)
    value = math.floor(value / 256)
  end
  return table.concat(bytes)
end

-- A canonical PCM WAV: a 'fmt ' chunk of `format` (1 = PCM), then 'data'
local function wav_bytes(channels, rate, bits, format, data)
  local block = channels * math.floor(bits / 8)
  local fmt = le(format, 2) .. le(channels, 2) .. le(rate, 4) .. le(rate * block, 4) .. le(block, 2) .. le(bits, 2)
  local body = "WAVE" .. "fmt " .. le(#fmt, 4) .. fmt .. "data" .. le(#data, 4) .. data
  return "RIFF" .. le(#body, 4) .. body
end

local folders = 0
local function fresh_folder(name)
  folders = folders + 1
  local dir = h.data_root .. "factory-render-" .. name .. "-" .. folders .. "/"
  os.execute("mkdir -p " .. shell_quote(dir))
  return dir
end

-- sclang on the path, or one printed line saying the test is skipped
local function have_sclang(what)
  local probe = io.popen("command -v sclang 2>/dev/null")
  local found = probe:read("*a"); probe:close()
  if found:match("%S") then return true end
  h.real_print("     skipped (no sclang on the path): " .. what)
  return false
end

-- Run the runner with `args` (already quoted): its exit status and output
local function run_runner(args)
  local pipe = io.popen("sh " .. shell_quote(RUNNER) .. " " .. args .. " 2>&1; echo \"exit=$?\"")
  local output = pipe:read("*a"); pipe:close()
  local status = tonumber(output:match("exit=(%d+)%s*$"))
  return status, output:gsub("exit=%d+%s*$", "")
end

test("wav.info reads a 16-bit WAV the test writes: channels, rate, frames and peak", function()
  local frames, samples = 12000, {}
  for index = 1, frames do samples[index] = le(index == 6000 and 16384 or 0, 2) end
  local path = fresh_folder("info") .. "half.wav"
  write_text(path, wav_bytes(1, RATE, 16, 1, table.concat(samples)))
  local info, reason = wav().info(path)
  assert_true(info ~= nil, "read: " .. tostring(reason))
  assert_equal(info.channels, 1, "channels")
  assert_equal(info.rate, RATE, "rate")
  assert_equal(info.bits, 16, "bits")
  assert_equal(info.frames, frames, "frames")
  assert_true(math.abs(info.peak - 0.5) < 0.001, "peak is 0.5: " .. tostring(info.peak))
  -- a negative sample counts by its size, and a stereo file's frames are its pairs
  local stereo = le(0, 2) .. le(65536 - 24576, 2) .. le(100, 2) .. le(0, 2)
  write_text(path, wav_bytes(2, RATE, 16, 1, stereo))
  info = wav().info(path)
  assert_equal(info.channels, 2, "stereo channels")
  assert_equal(info.frames, 2, "stereo frames")
  assert_true(math.abs(info.peak - 0.75) < 0.001, "a negative peak: " .. tostring(info.peak))
end)

test("wav.info refuses a file that is not a 16-bit PCM WAV, with a reason", function()
  local dir = fresh_folder("refuse")
  local function refused(name, bytes, why)
    local path = dir .. name
    if bytes then write_text(path, bytes) end
    local info, reason = wav().info(path)
    assert_equal(info, nil, why .. ": no info")
    assert_true(type(reason) == "string" and reason ~= "", why .. ": a reason")
    return reason
  end
  refused("missing.wav", nil, "a missing file")
  refused("text.wav", "not a wave file at all, just text", "not RIFF")
  refused("aiff.wav", "FORM" .. le(4, 4) .. "AIFF", "an AIFF")
  refused("24.wav", wav_bytes(1, RATE, 24, 1, string.rep("\0", 30)), "24 bits")
  refused("float.wav", wav_bytes(1, RATE, 32, 3, string.rep("\0", 40)), "a float WAV")
  local truncated = wav_bytes(1, RATE, 16, 1, string.rep("\0", 20))
  refused("short.wav", truncated:sub(1, #truncated - 10), "data shorter than its chunk says")
  refused("nodata.wav", "RIFF" .. le(4, 4) .. "WAVE", "no fmt or data chunk")
end)

test("the runner renders the fixture twice to identical bytes", function()
  if not have_sclang("the runner renders the fixture twice") then return end
  local dir = fresh_folder("twice")
  local first, second = dir .. "a.wav", dir .. "b.wav"
  local status, output = run_runner(shell_quote(FIXTURE) .. " " .. shell_quote(first))
  assert_equal(status, 0, "first render: " .. output)
  status, output = run_runner(shell_quote(FIXTURE) .. " " .. shell_quote(second))
  assert_equal(status, 0, "second render: " .. output)
  local a, b = file_text(first), file_text(second)
  assert_true(a ~= nil and #a > 44, "the first render wrote a WAV")
  assert_true(a == b, "the two renders are identical bytes")
  local info = assert(wav().info(first))
  assert_equal(info.frames, 4800, "4,800 frames")
  assert_equal(info.channels, 1, "mono")
  assert_equal(info.rate, RATE, "48 kHz")
  assert_equal(info.bits, 16, "16 bits")
  assert_true(info.peak > 0 and info.peak <= PEAK_LIMIT, "a tick under the limit: " .. info.peak)
end)

test("the runner fails with a line when the script has an error", function()
  if not have_sclang("the runner fails on a script error") then return end
  local dir = fresh_folder("error")
  local script, out = dir .. "broken.scd", dir .. "broken.wav"
  -- a statement before a var: sclang's parse error (the facts' gotcha)
  write_text(script, "(\n1.postln;\nvar x = 2;\n0.exit;\n)\n")
  write_text(out, "a stale output file from an earlier render")
  local status, output = run_runner(shell_quote(script) .. " " .. shell_quote(out))
  assert_true(status ~= 0, "a non-zero exit: " .. tostring(status))
  local lines = {}
  for line in output:gmatch("[^\n]+") do lines[#lines + 1] = line end
  assert_equal(#lines, 1, "one line: " .. output)
  assert_true(lines[1]:find("render failed", 1, true) ~= nil, "it says the render failed: " .. output)
  assert_equal(file_text(out), nil, "the stale output is gone")
  -- the wrong arguments are refused the same way
  status, output = run_runner(shell_quote(dir .. "none.scd") .. " " .. shell_quote(out))
  assert_true(status ~= 0 and output:find("render failed", 1, true) ~= nil, "a missing script: " .. output)
  status, output = run_runner("")
  assert_true(status ~= 0 and output:find("usage", 1, true) ~= nil, "no arguments: " .. output)
end)

test("each cuts sample meets the limits and its stated length", function()
  if not have_sclang("the cuts samples") then return end
  local dir = fresh_folder("cuts")
  local status, output = run_runner("--all cuts " .. shell_quote(dir))
  assert_equal(status, 0, "the cuts set renders: " .. output)
  local expected = { { "beat.wav", 240000, 1 }, { "phrase.wav", 480000, 1 }, { "air.wav", 576000, 2 } }
  for _, sample in ipairs(expected) do
    local name, frames, channels = sample[1], sample[2], sample[3]
    local info, reason = wav().info(dir .. name)
    assert_true(info ~= nil, name .. ": " .. tostring(reason))
    assert_equal(info.frames, frames, name .. " frames")
    assert_equal(info.channels, channels, name .. " channels")
    assert_equal(info.rate, RATE, name .. " rate")
    assert_equal(info.bits, 16, name .. " bits")
    assert_true(info.peak > 0.1 and info.peak <= PEAK_LIMIT, name .. " peak at or under -1 dBFS and not silent: " .. info.peak)
  end
end)

end
