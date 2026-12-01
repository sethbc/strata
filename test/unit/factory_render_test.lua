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

-- Run the runner with `args` (already quoted), after `env` (assignments
-- for its environment, quoted) when given: its exit status and output
local function run_runner(args, env)
  local pipe = io.popen((env and (env .. " ") or "") .. "sh " .. shell_quote(RUNNER) .. " " .. args
    .. " 2>&1; echo \"exit=$?\"")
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

-- The 'fmt ' chunk of WAVE_FORMAT_EXTENSIBLE (40 bytes): its sub-format
-- GUID's first two bytes are the format (1 PCM, 3 float)
local GUID_TAIL = "\0\0\0\0\16\0\128\0\0\170\0\56\155\113"
local function extensible_fmt(channels, bits, subformat)
  local block = channels * math.floor(bits / 8)
  return le(0xFFFE, 2) .. le(channels, 2) .. le(RATE, 4) .. le(RATE * block, 4) .. le(block, 2) .. le(bits, 2)
    .. le(22, 2) .. le(bits, 2) .. le(channels == 2 and 3 or 4, 4) .. le(subformat, 2) .. GUID_TAIL
end

-- A RIFF WAVE file of the chunks given ({id, body}, in order), each padded
-- to an even size as RIFF has it
local function riff(chunks)
  local parts = { "WAVE" }
  for _, chunk in ipairs(chunks) do
    parts[#parts + 1] = chunk[1] .. le(#chunk[2], 4) .. chunk[2] .. (#chunk[2] % 2 == 1 and "\0" or "")
  end
  local body = table.concat(parts)
  return "RIFF" .. le(#body, 4) .. body
end

test("wav.info reads past other chunks and an 18-byte fmt, and reads an extensible PCM file", function()
  local dir = fresh_folder("chunks")
  local data = le(0, 2) .. le(8192, 2) .. le(65536 - 16384, 2)  -- three mono frames, peak 0.5
  local fmt18 = le(1, 2) .. le(1, 2) .. le(RATE, 4) .. le(RATE * 2, 4) .. le(2, 2) .. le(16, 2) .. le(0, 2)
  write_text(dir .. "chunks.wav", riff({ { "LIST", "INFOISFT" .. le(5, 4) .. "Lavf\0" },  -- 17 bytes, odd
    { "fmt ", fmt18 }, { "fact", le(3, 4) }, { "data", data } }))
  local info, reason = wav().info(dir .. "chunks.wav")
  assert_true(info ~= nil, "a LIST chunk of odd size, an 18-byte fmt and a fact chunk: " .. tostring(reason))
  assert_equal(info.channels, 1, "channels")
  assert_equal(info.frames, 3, "frames")
  assert_true(math.abs(info.peak - 0.5) < 0.001, "peak: " .. tostring(info.peak))
  local stereo = le(100, 2) .. le(65536 - 100, 2) .. le(24576, 2) .. le(0, 2)
  write_text(dir .. "extensible.wav", riff({ { "fmt ", extensible_fmt(2, 16, 1) }, { "data", stereo } }))
  info, reason = wav().info(dir .. "extensible.wav")
  assert_true(info ~= nil, "an extensible file with a PCM sub-format: " .. tostring(reason))
  assert_equal(info.channels, 2, "extensible channels")
  assert_equal(info.bits, 16, "extensible bits")
  assert_equal(info.frames, 2, "extensible frames")
  assert_true(math.abs(info.peak - 0.75) < 0.001, "extensible peak: " .. tostring(info.peak))
  write_text(dir .. "float.wav", riff({ { "fmt ", extensible_fmt(1, 16, 3) }, { "data", le(0, 2) } }))
  info, reason = wav().info(dir .. "float.wav")
  assert_equal(info, nil, "an extensible file with a float sub-format is refused")
  assert_true(type(reason) == "string" and reason:find("PCM", 1, true) ~= nil, "with a reason: " .. tostring(reason))
end)

test("wav.samples reads frames as -1..1 from a frame on, cut at the end", function()
  local path = fresh_folder("samples") .. "four.wav"
  local data = le(0, 2) .. le(16384, 2) .. le(65536 - 32768, 2) .. le(8192, 2)
    .. le(32767, 2) .. le(1, 2) .. le(65536 - 16384, 2) .. le(0, 2)
  write_text(path, riff({ { "LIST", "abc" }, { "fmt ", le(1, 2) .. le(2, 2) .. le(RATE, 4) .. le(RATE * 4, 4)
    .. le(4, 2) .. le(16, 2) }, { "data", data } }))
  local frames, reason = wav().samples(path, 1, 2)
  assert_true(frames ~= nil, "read: " .. tostring(reason))
  assert_equal(#frames, 2, "two frames")
  assert_equal(frames[1][1], -1, "frame 1, left")
  assert_equal(frames[1][2], 0.25, "frame 1, right")
  assert_equal(frames[2][1], 32767 / 32768, "frame 2, left")
  frames = wav().samples(path, 3, 10)
  assert_equal(#frames, 1, "a count past the end is cut")
  assert_equal(frames[1][1], -0.5, "the last frame")
  assert_equal(#wav().samples(path, 4, 1), 0, "from the end on: no frames")
  local none, why = wav().samples(path, -1, 1)
  assert_true(none == nil and type(why) == "string", "a negative first frame is refused")
  none, why = wav().samples(path .. ".missing", 0, 1)
  assert_true(none == nil and type(why) == "string", "a missing file is refused")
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

-- A stand-in sclang that ignores TERM (as do its children, which inherit
-- that), writes its PID to <dir>sclang.pid, posts `line` when given and
-- waits for good: <dir>bin/sclang. Returns the folder for PATH and a
-- function telling whether the stand-in still runs
local function stubborn_sclang(dir, line)
  os.execute("mkdir -p " .. shell_quote(dir .. "bin"))
  write_text(dir .. "bin/sclang", "#!/bin/sh\ntrap '' TERM\necho $$ > " .. shell_quote(dir .. "sclang.pid") .. "\n"
    .. (line and ("echo " .. shell_quote(line) .. "\n") or "") .. "while :; do sleep 1; done\n")
  os.execute("chmod +x " .. shell_quote(dir .. "bin/sclang"))
  local function running()
    local pid = (file_text(dir .. "sclang.pid") or ""):match("%d+")
    if not pid then return false end
    local probe = io.popen("ps -p " .. pid .. " -o stat= 2>/dev/null")
    local state = probe:read("*a"); probe:close()
    return state:match("%S") ~= nil and not state:find("Z", 1, true)
  end
  return dir .. "bin", running
end

-- The names in folder `dir`, sorted, joined with spaces
local function listing(dir)
  local pipe = io.popen("ls -A " .. shell_quote(dir))
  local names = {}
  for name in pipe:read("*a"):gmatch("[^\n]+") do names[#names + 1] = name end
  pipe:close()
  table.sort(names)
  return table.concat(names, " ")
end

local function output_lines(output)
  local lines = {}
  for line in output:gmatch("[^\n]+") do lines[#lines + 1] = line end
  return lines
end

test("the runner stops an sclang that ignores TERM and leaves nothing behind", function()
  local dir = fresh_folder("stubborn")
  local bin, running = stubborn_sclang(dir, "ERROR: a stand-in error")
  local temp, out = dir .. "tmp/", dir .. "out.wav"
  os.execute("mkdir -p " .. shell_quote(temp))
  local started = os.time()
  local status, output = run_runner(shell_quote(FIXTURE) .. " " .. shell_quote(out),
    "TMPDIR=" .. shell_quote(temp) .. " PATH=" .. shell_quote(bin) .. ":\"$PATH\"")
  assert_true(status ~= nil and status ~= 0, "a non-zero exit: " .. tostring(status))
  assert_true(os.time() - started < 20, "the runner returned (" .. (os.time() - started) .. " s)")
  local lines = output_lines(output)
  assert_equal(#lines, 1, "one line: " .. output)
  assert_true(lines[1]:find("render failed", 1, true) and lines[1]:find("a stand-in error", 1, true),
    "it names the error: " .. output)
  assert_true(not running(), "the stand-in sclang was stopped")
  assert_equal(listing(temp), "", "the run's temporary files are gone")
  assert_equal(file_text(out), nil, "no output")
end)

test("the runner's time limit names the kept log, and a TERM stops the run and cleans up", function()
  local dir = fresh_folder("limit")
  local bin, running = stubborn_sclang(dir)
  local temp, out = dir .. "tmp/", dir .. "out.wav"
  os.execute("mkdir -p " .. shell_quote(temp))
  local env = "TMPDIR=" .. shell_quote(temp) .. " PATH=" .. shell_quote(bin) .. ":\"$PATH\""
  local status, output = run_runner(shell_quote(FIXTURE) .. " " .. shell_quote(out), env .. " FACTORY_RENDER_TIMEOUT=1")
  assert_true(status ~= nil and status ~= 0, "a non-zero exit: " .. tostring(status))
  local lines = output_lines(output)
  assert_equal(#lines, 1, "one line: " .. output)
  assert_true(lines[1]:find("no result within 1 s", 1, true) and lines[1]:find("script error", 1, true),
    "it says a script error may be the cause: " .. output)
  local log = lines[1]:match("(" .. temp:gsub("%p", "%%%0") .. "[^%s%)]+)")
  assert_true(log ~= nil and file_text(log) ~= nil, "it names the log it kept: " .. output)
  assert_equal(listing(temp), log:sub(#temp + 1), "the log is all it leaves")
  assert_true(not running(), "the stand-in sclang was stopped")
  os.remove(log)
  -- a TERM to the runner (a caller's limit; Ctrl-C's INT is trapped alike) stops sclang and removes the run's files
  local pipe = io.popen("sh -c " .. shell_quote(env .. " sh " .. shell_quote(RUNNER) .. " " .. shell_quote(FIXTURE)
    .. " " .. shell_quote(out) .. " 2>&1 & runner=$!; sleep 2; kill -TERM $runner; wait $runner; echo \"exit=$?\""))
  output = pipe:read("*a"); pipe:close()
  status = tonumber(output:match("exit=(%d+)%s*$"))
  assert_true(status ~= nil and status ~= 0, "the stopped run exits non-zero: " .. output)
  assert_true(output:find("render failed", 1, true) ~= nil, "it says the render failed: " .. output)
  assert_true(not running(), "the stand-in sclang was stopped with the runner")
  assert_equal(listing(temp), "", "the run's temporary files are gone")
  assert_equal(file_text(out), nil, "no output")
end)

-- The cuts set rendered once into a folder of its own (`--all`), shared by
-- the tests below: the folder, or an error naming the runner's output
local cuts_folder
local function rendered_cuts()
  if cuts_folder then return cuts_folder end
  local dir = fresh_folder("cuts")
  local status, output = run_runner("--all cuts " .. shell_quote(dir))
  assert_equal(status, 0, "the cuts set renders: " .. output)
  cuts_folder = dir
  return dir
end

test("each cuts sample meets the limits and its stated length", function()
  if not have_sclang("the cuts samples") then return end
  local dir = rendered_cuts()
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

test("the cuts samples render a second time to identical bytes", function()
  -- the fixture draws nothing in sclang, so only this catches an unseeded rrand in a script
  if not have_sclang("the cuts samples' second render") then return end
  local first, second = rendered_cuts(), fresh_folder("cuts-again")
  local status, output = run_runner("--all cuts " .. shell_quote(second))
  assert_equal(status, 0, "the second render: " .. output)
  for _, name in ipairs({ "beat.wav", "phrase.wav", "air.wav" }) do
    local a, b = file_text(first .. name), file_text(second .. name)
    assert_true(a ~= nil and #a > 44, name .. ": the first render wrote it")
    assert_true(a == b, name .. ": the two renders are identical bytes")
  end
end)

-- The beat's pattern strings (beat.scd's `<voice>: "x..g"` lines): whether
-- any voice hits on sixteenth `step` (0-based)
local function beat_hits(step)
  local script = assert(file_text(TOOL .. "render/cuts/beat.scd"))
  local voices = 0
  local hit = false
  for pattern in script:gmatch("%a+:%s*\"([x%.g]+)\"") do
    voices = voices + 1
    local mark = pattern:sub(step + 1, step + 1)
    if mark == "x" or mark == "g" then hit = true end
  end
  assert_true(voices >= 3, "beat.scd's pattern strings were found (" .. voices .. ")")
  return hit
end

-- The largest absolute sample of `frames`' channel `channel`
local function frames_peak(frames, channel, first, last)
  local peak = 0
  for index = first or 1, last or #frames do peak = math.max(peak, math.abs(frames[index][channel])) end
  return peak
end

test("the beat's sixteen eighth-note cuts each start a hit on their first frames, or are silent", function()
  if not have_sclang("the beat's grid") then return end
  local path = rendered_cuts() .. "beat.wav"
  local CUT, WINDOW, ONSET = 15000, 480, 48  -- an eighth at 96 BPM; 10 ms; 1 ms
  local MARGIN, SILENT = 0.02, 0.01
  local rests = 0
  for cut = 0, 15 do
    local start = cut * CUT
    local before = start >= WINDOW and assert(wav().samples(path, start - WINDOW, WINDOW)) or {}
    local after = assert(wav().samples(path, start, WINDOW))
    if beat_hits(cut * 2) then
      -- the hit rises over the tail still sounding from earlier hits within 1 ms of the cut
      local tail = #before > 0 and frames_peak(before, 1) or 0
      local onset
      for index = 1, ONSET do
        if math.abs(after[index][1]) > tail + MARGIN then onset = index - 1; break end
      end
      assert_true(onset ~= nil, "cut " .. cut .. ": a hit within 1 ms of frame " .. start
        .. " (tail " .. tail .. ", first 1 ms peak " .. frames_peak(after, 1, 1, ONSET) .. ")")
    else
      rests = rests + 1
      assert_true(frames_peak(after, 1) < SILENT, "cut " .. cut .. " is a rest, silent in its first 10 ms: "
        .. frames_peak(after, 1))
    end
  end
  assert_true(rests >= 1, "the beat has a rest on an eighth to check")
end)

test("air's last frame meets its first without a click", function()
  if not have_sclang("air's seam") then return end
  local path = rendered_cuts() .. "air.wav"
  local info = assert(wav().info(path))
  local WINDOW = 480  -- 10 ms
  local head = assert(wav().samples(path, 0, WINDOW))
  local tail = assert(wav().samples(path, info.frames - WINDOW, WINDOW))
  for channel = 1, info.channels do
    local largest = 0
    for _, frames in ipairs({ head, tail }) do
      for index = 2, #frames do
        largest = math.max(largest, math.abs(frames[index][channel] - frames[index - 1][channel]))
      end
    end
    local seam = math.abs(head[1][channel] - tail[#tail][channel])
    assert_true(seam <= largest, "channel " .. channel .. ": the seam's step " .. seam
      .. " is no larger than the largest step near the ends, " .. largest)
  end
end)

end
