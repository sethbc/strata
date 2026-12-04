-- #1379. Observe the real bufferState callback, after its normal handler.
-- Python supplies the trial token, kind, source path and sample offsets.
local token, kind, path, offsets = ...
local S = rig.state()
local slot, voice = 8, 1
assert(rig.late_reader_slot(path, false))
local poll = assert(S.buffer_polls.state)
local before = assert(poll.callback)
local result = {token = token, samples = {}}
local wrapper
local sampler
local expiration
local function detach()
  if poll.callback == wrapper then poll.callback = before end
end

rig.late_reader = {
  result = result,
  stop = function()
    detach()
    if sampler then clock.cancel(sampler) end
    if expiration then clock.cancel(expiration) end
  end,
}

local function start()
  if S.voices[voice].active then return end
  local at = util.time()
  toggle_voice(voice)
  local buffer = S.buffers[slot]
  result.start = {at, buffer.seconds, S.lib.playheads.phase(voice),
    S.lib.scan.waiting(voice, 1), buffer.loads_sent,
    params:get("v1_source"), params:get("v1_scan_mode")}
end

local function sample_from(at)
  sampler = clock.run(function()
    for i, offset in ipairs(offsets) do
      clock.sleep(math.max(0, at + offset - util.time()))
      local now = util.time()
      result.samples[i] = {i, now, S.lib.playheads.phase(voice),
        S.lib.playheads.finished(voice), S.buffers[slot].seconds}
      -- send_crone's Lua wrapper passes the table in the wrong argument position.
      osc.send({"127.0.0.1", 57120}, "/strataRigLateSample", {token, i})
    end
    sampler = nil
  end)
end

if kind == "empty" then
  start()
  if result.start then sample_from(result.start[1]) end
  return
end

local expected
wrapper = function(raw)
  before(raw)
  local cell = math.floor(math.abs(raw) / 1000)
  local seconds = math.abs(raw) - cell * 1000
  local buffer = S.buffers[slot]
  if expected == nil or buffer.loads_sent ~= expected or cell ~= (expected % 7) * 9 + 7 then return end
  if seconds == 0 and buffer.seconds == 0 and kind == "gap" and not result.zero then
    result.zero = {util.time(), raw}
    start()
  elseif seconds > 0 and buffer.seconds > 0 then
    result.length = {util.time(), raw, S.lib.playheads.phase(voice) or 0}
    if kind ~= "gap" then start() end
    if result.start then sample_from(kind == "gap" and result.length[1] or result.start[1]) end
    detach()
  end
end
expiration = clock.run(function()
  clock.sleep(20)
  detach()
  expiration = nil
end)
poll.callback = wrapper
load_buffer(slot, path)
expected = S.buffers[slot].loads_sent
