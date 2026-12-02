-- tools/factory/lib/session.lua
-- The factory tool's session (4.0, design section 4): the real script,
-- strata.lua, loaded on the test stubs (test/helpers.lua's load_strata), on
-- the high or the standard tier, its clocks stepped by the tool and its data
-- and script folders inside one temporary folder of its own, which close
-- removes. The stub's engine never answers, so settle answers a bufferState
-- report for every load the session sent. One session at a time: the
-- script and the stubs are globals. Loaded with dofile:
--   local session = dofile("tools/factory/lib/session.lua")
--   local s = session.open({tier = "high", script_dir = nil, audio = {[name] = path}})
--   s.S, s.context, s:run_for(seconds), s:settle(), s:printed(), s:mark(),
--   s:engine_log(mark), s:close()
-- After a load print is the stubs' (it records every line): this file
-- writes nothing, and the tool writes with io.write (#1321).

local here = debug.getinfo(1, "S").source:match("^@(.-)[^/]*$")
local REPO = here .. "../../.."
local REGISTRY_KEY = "factory_tool.session"
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end

local session = {}

-- The tiers as the engine writes performance_active.data at alloc
-- (lib/performance.lua's PERFORMANCE.tiers: the standard tier holds 16 s
-- slots and 16 s of history, the high tier 60 s of each by default)
session.TIERS = {
  high = {tier = "high", buffer_seconds = 60, max_grains = 128, history_seconds = 60, reason = "factory tool"},
  standard = {tier = "standard", buffer_seconds = 16, max_grains = 128, history_seconds = 16, reason = "factory tool"},
}

-- The longest settle: clock ticks (1 ms each) before it gives up, and the
-- time the writes that wait on a clock take (samples.data and buffers.data
-- 0.1 s, the sequences 0.5 s), run after the last load settles
local SETTLE = {max_ticks = 200000, writes_seconds = 0.6}

-- test/helpers.lua, required as test/run.lua requires it (the run's own
-- when the tool runs inside it): helpers derives the test folder from
-- arg[0], so arg[0] names a file inside test/ while it loads
local helpers
function session.helpers()
  if helpers then return helpers end
  helpers = package.loaded.helpers
  if not helpers then
    local test_dir = REPO .. "/test"
    if not package.path:find(test_dir .. "/?.lua", 1, true) then
      package.path = test_dir .. "/?.lua;" .. package.path
    end
    arg = arg or {}
    local saved = arg[0]
    arg[0] = test_dir .. "/factory_tool"
    local ok, loaded = pcall(require, "helpers")
    arg[0] = saved
    if not ok then error(loaded, 0) end
    helpers = loaded
  end
  return helpers
end

local open_session = nil
local sessions = 0

local function copy_file(source, destination)
  local input, problem = io.open(source, "rb")
  if not input then error("session: cannot read " .. source .. ": " .. tostring(problem), 0) end
  local bytes = input:read("*a")
  input:close()
  local output, write_problem = io.open(destination, "wb")
  if not output then error("session: cannot write " .. destination .. ": " .. tostring(write_problem), 0) end
  output:write(bytes)
  output:close()
end

local Session = {}
Session.__index = Session

-- The errors the stubs kept since the last call (a clock that raised, a
-- line the script printed for an error it caught), claimed into s.errors
function Session:take_errors()
  local stubs = require("norns_stubs")
  for _, kind in ipairs({{list = stubs.take_clock_errors(), what = "clock error"},
      {list = stubs.take_script_errors(), what = "script error"}}) do
    for _, line in ipairs(kind.list) do self.errors[#self.errors + 1] = kind.what .. ": " .. tostring(line) end
  end
  return self.errors
end

function Session:check_open(what)
  if self.closed then error("session: " .. what .. " after close", 3) end
end

-- A holding session's hold, before every clock step (#1354): the scene
-- sequencer stopped through the script's own stop (scene_sequencer_stop),
-- which leaves its param, and so the PSET, as the recipe set it. Its first
-- pass waits a tick after its start, so a stop before each step means it
-- never recalls a scene: no fade moves a value a later r.scene captures.
-- Nothing else that moves a param runs on a clock during a build:
-- mutation, drift and a gesture's free playback run on metros, which never
-- fire on the stubs; a gesture's quantized playback needs recorded events,
-- which no helper records, and its play param is never saved
function Session:hold()
  if self.holds and self.S.scene_sequencer_clock ~= nil then scene_sequencer_stop() end
end

function Session:run_for(seconds)
  self:check_open("run_for")
  self:hold()
  self.context.clock.run_for(seconds)
  self:take_errors()
end

-- Every line the script printed in this session, start-up first (a copy)
function Session:printed()
  local copy = {}
  for index = 1, #self.lines do copy[index] = self.lines[index] end
  return copy
end

-- A mark in the engine log: the calls after it are engine_log(mark)'s
function Session:mark() return #self.context.engine_calls end

-- The engine calls since mark (default: all), each {name, args...}
function Session:engine_log(mark)
  local log, calls = {}, self.context.engine_calls
  for index = (mark or 0) + 1, #calls do
    local call = calls[index]
    local entry = {call.name}
    for position = 1, #call.args do entry[position + 1] = call.args[position] end
    log[#log + 1] = entry
  end
  return log
end

-- The seconds of audio the engine would report for a loadBuffer: the
-- file's length from start, at most the tier's slot (the engine reads no
-- more); nil when the stub cannot read the file
local function load_seconds(S, path, start)
  local channels, frames, rate = audio.file_info(path)
  if not channels or channels < 1 or not rate or rate <= 0 then return nil end
  local seconds = frames / rate - (start or 0)
  return math.max(0, math.min(seconds, S.performance.buffer_seconds))
end

-- Answer the engine's bufferState for the slot's newest load: a 0 s report
-- first when the load went over audio (awaiting_zero), then its length
function Session:answer_load(slot, path, start)
  local S, polls = self.S, self.context.polls
  local buffer = S.buffers[slot]
  local seconds = load_seconds(S, path, start)
  if seconds == nil then error("session: the engine cannot read " .. tostring(path), 0) end
  if buffer.awaiting_zero then polls.fire("bufferState", polls.buffer_state_value(slot, buffer.loads_sent, 0)) end
  polls.fire("bufferState", polls.buffer_state_value(slot, buffer.loads_sent, seconds))
end

-- The loads sent since the last answer, the newest a slot ({slot, path,
-- start} each, by slot), and the log read up to here
function Session:unanswered_loads()
  local newest, calls = {}, self.context.engine_calls
  for index = self.answered + 1, #calls do
    local call = calls[index]
    if call.name == "loadBuffer" then newest[call.args[1] + 1] = {path = call.args[2], start = call.args[3]} end
  end
  self.answered = #calls
  local list = {}
  for slot, load in pairs(newest) do list[#list + 1] = {slot = slot, path = load.path, start = load.start} end
  table.sort(list, function(a, b) return a.slot < b.slot end)
  return list
end

-- Whether a load was sent since the last answer
function Session:has_unanswered()
  local calls = self.context.engine_calls
  for index = self.answered + 1, #calls do
    if calls[index].name == "loadBuffer" then return true end
  end
  return false
end

-- Answer every load the session has sent and step the clocks until none
-- is pending (a factory load's clock included); then run the writes that
-- wait on a clock, and go on while they sent another load. before_writes
-- (optional) is called once, with the session, the first time nothing is
-- loading, before the writes' wait: a load's end, before anything that
-- runs in that wait can move a value (verify.set's read-back)
function Session:settle(before_writes)
  self:check_open("settle")
  local S, clock_api = self.S, self.context.clock
  for _ = 1, SETTLE.max_ticks do
    local loads = self:unanswered_loads()
    for _, load in ipairs(loads) do self:answer_load(load.slot, load.path, load.start) end
    if S.lib.factory.loading() then
      self:hold()
      clock_api.advance()
    elseif #loads == 0 then
      if before_writes then
        before_writes(self)
        before_writes = nil
      end
      self:hold()
      clock_api.run_for(SETTLE.writes_seconds)
      if not self:has_unanswered() then
        self:take_errors()
        return
      end
    end
  end
  self:take_errors()
  error("session: settle gave up after " .. SETTLE.max_ticks .. " ticks", 2)
end

-- A file of the session's audio: its path in the session's audio folder
function Session:audio_path(name)
  return self.audio[name]
end

function Session:close()
  if self.closed then return end
  self.closed = true
  open_session = nil
  self:take_errors()
  print = self.print_before  -- what print was before the session opened
  session.helpers().remove_tree(self.root)
end

-- Open a session: opts.tier ("high" or "standard", required), opts.script_dir
-- (the script's folder, norns.state.path; else an empty one of its own),
-- opts.audio ({[name] = path}: each copied into the session's audio folder,
-- where r.file loads it), opts.hold (true: the session holds the scene
-- sequencer before every clock step, Session:hold; build's and amend's).
-- The start-up has run (its voices 1 and 2 started)
function session.open(opts)
  opts = opts or {}
  local tier = session.TIERS[opts.tier]
  if not tier then error("session.open: tier is \"high\" or \"standard\", not " .. tostring(opts.tier), 2) end
  if open_session then error("session.open: another session is open (one at a time)", 2) end
  local h = session.helpers()
  sessions = sessions + 1
  local folder = "factory-session-" .. sessions
  local root = h.data_root .. folder .. "/"
  for name, path in pairs(opts.audio or {}) do
    if type(name) ~= "string" or name:find("/", 1, true) or type(path) ~= "string" then
      error("session.open: audio is {[bare name] = path}, not " .. tostring(name) .. " = " .. tostring(path), 2)
    end
  end
  local self = setmetatable({root = root, errors = {}, lines = {}, answered = 0, audio = {}, closed = false,
    print_before = print, holds = opts.hold == true}, Session)
  open_session = self
  local ok, problem = pcall(function()
    h.write_performance_active(tier)
    local context = h.load_strata({data_subdir = folder .. "/data", script_dir = opts.script_dir or (root .. "script/"),
      before_load = function(context)
        for name, path in pairs(opts.audio or {}) do
          self.audio[name] = context.audio_dir .. name
          copy_file(path, self.audio[name])
        end
      end})
    self.context = context
    self.S = h.local_value("S")
    -- every line from here is kept in the session's own list as well (the
    -- stubs' print may keep only some, #1321); the lines printed so far
    -- are copied first
    for index = 1, #context.printed do self.lines[index] = context.printed[index] end
    local stub_print, lines = print, self.lines
    print = function(...)
      local parts = {}
      for index = 1, select("#", ...) do parts[index] = tostring((select(index, ...))) end
      lines[#lines + 1] = table.concat(parts, "\t")
      return stub_print(...)
    end
    h.finish_startup(context)
    self.answered = 0
    self:take_errors()
  end)
  if not ok then
    self:close()
    error(problem, 0)
  end
  return self
end

package.loaded[REGISTRY_KEY] = session
return session
