-- tools/factory/lib/wav.lua
-- A small RIFF reader for the factory tool's samples: what a 16-bit PCM
-- WAV holds and its peak. Loaded with dofile (the tool and the tests):
--   local wav = dofile("tools/factory/lib/wav.lua")
--   wav.info(path) -> {channels, rate, bits, frames, peak} | nil, reason
--   wav.samples(path, first_frame, count) -> {{left, right}, ...} | nil, reason
-- peak is linear, the largest absolute sample over full scale (32768).
-- string.unpack on Lua 5.3 (the tool's); byte arithmetic where there is
-- none (LuaJIT, which the test suites also run on)

local wav = {}

local PCM = 1
local EXTENSIBLE = 0xFFFE
local BITS = 16
local FULL_SCALE = 32768
local CHUNK_HEADER = 8
local FMT_MIN_BYTES = 16
local EXTENSIBLE_FMT_BYTES = 40
local SUBFORMAT_AT = 24  -- an extensible fmt's sub-format GUID, its first two bytes the format

local unpack_string = string.unpack or false

-- The little-endian unsigned integer of `width` bytes at 1-based `at`
local function unsigned(bytes, at, width)
  local value = 0
  for offset = width - 1, 0, -1 do value = value * 256 + bytes:byte(at + offset) end
  return value
end

-- The largest absolute 16-bit sample in `data` (count samples)
local function largest_sample(data, count)
  local largest = 0
  if unpack_string then
    local chunk = 512
    for first = 0, count - 1, chunk do
      local n = math.min(chunk, count - first)
      local values = { unpack_string("<" .. string.rep("i2", n), data, first * 2 + 1) }
      for index = 1, n do
        local value = values[index]
        if value < 0 then value = -value end
        if value > largest then largest = value end
      end
    end
  else
    for index = 0, count - 1 do
      local low, high = data:byte(index * 2 + 1, index * 2 + 2)
      local value = high * 256 + low
      if value >= FULL_SCALE then value = 2 * FULL_SCALE - value end
      if value > largest then largest = value end
    end
  end
  return largest
end

-- The chunks after "RIFF<size>WAVE": the fmt chunk's bytes and the data chunk's
local function chunks(bytes)
  local fmt, data
  local position = 13
  while position + CHUNK_HEADER - 1 <= #bytes do
    local id, size = bytes:sub(position, position + 3), unsigned(bytes, position + 4, 4)
    local body = position + CHUNK_HEADER
    if body + size - 1 > #bytes then
      return nil, nil, "the " .. id .. " chunk runs past the end of the file"
    end
    if id == "fmt " then fmt = bytes:sub(body, body + size - 1)
    elseif id == "data" then data = bytes:sub(body, body + size - 1) end
    position = body + size + (size % 2)
  end
  return fmt, data
end

-- A 16-bit PCM WAV's channels, rate, bits and data chunk, or nil and why
local function open_pcm(path)
  local file, problem = io.open(path, "rb")
  if not file then return nil, "cannot open: " .. tostring(problem) end
  local bytes = file:read("*a") or ""
  file:close()
  if bytes:sub(1, 4) ~= "RIFF" or bytes:sub(9, 12) ~= "WAVE" then return nil, "not a RIFF WAVE file" end
  local fmt, data, broken = chunks(bytes)
  if broken then return nil, broken end
  if not fmt or #fmt < FMT_MIN_BYTES then return nil, "no fmt chunk" end
  if not data then return nil, "no data chunk" end
  local format = unsigned(fmt, 1, 2)
  if format == EXTENSIBLE and #fmt >= EXTENSIBLE_FMT_BYTES then format = unsigned(fmt, SUBFORMAT_AT + 1, 2) end
  local channels, rate, bits = unsigned(fmt, 3, 2), unsigned(fmt, 5, 4), unsigned(fmt, 15, 2)
  if format ~= PCM then return nil, "not PCM (format " .. format .. ")" end
  if bits ~= BITS then return nil, "not 16-bit (" .. bits .. " bits)" end
  if channels < 1 then return nil, "no channels" end
  return { channels = channels, rate = rate, bits = bits, data = data }
end

function wav.info(path)
  local pcm, reason = open_pcm(path)
  if not pcm then return nil, reason end
  local samples = math.floor(#pcm.data / 2)
  return {
    channels = pcm.channels,
    rate = pcm.rate,
    bits = pcm.bits,
    frames = math.floor(samples / pcm.channels),
    peak = largest_sample(pcm.data, samples) / FULL_SCALE,
  }
end

-- `count` frames from frame `first_frame` on (0-based), each a list of its
-- channels' samples over full scale (-1 to under 1); fewer where the file
-- ends first. nil and why for a file wav.info refuses or a negative first frame
function wav.samples(path, first_frame, count)
  if type(first_frame) ~= "number" or first_frame < 0 or type(count) ~= "number" or count < 0 then
    return nil, "not a frame range: " .. tostring(first_frame) .. ", " .. tostring(count)
  end
  local pcm, reason = open_pcm(path)
  if not pcm then return nil, reason end
  local channels = pcm.channels
  local total = math.floor(#pcm.data / 2 / channels)
  local frames = {}
  for frame = first_frame, math.min(first_frame + count, total) - 1 do
    local values = {}
    for channel = 1, channels do
      local at = (frame * channels + channel - 1) * 2 + 1
      local value = unsigned(pcm.data, at, 2)
      if value >= FULL_SCALE then value = value - 2 * FULL_SCALE end
      values[channel] = value / FULL_SCALE
    end
    frames[#frames + 1] = values
  end
  return frames
end

-- The little-endian bytes of an unsigned integer `width` bytes wide (no
-- string.pack: LuaJIT has none)
local function little_endian(value, width)
  local bytes = {}
  for index = 1, width do
    bytes[index] = string.char(value % 256)
    value = math.floor(value / 256)
  end
  return table.concat(bytes)
end

-- A silent 16-bit PCM WAV of `frames` frames of `channels` channels at
-- `rate` written to path (#1362: the recipes test's stand-ins for rendered
-- samples where sclang is missing): true, or nil and why
function wav.write_silence(path, frames, channels, rate)
  local width = BITS / 8
  local bytes = frames * channels * width
  local header = "RIFF" .. little_endian(36 + bytes, 4) .. "WAVE" .. "fmt " .. little_endian(FMT_MIN_BYTES, 4)
    .. little_endian(PCM, 2) .. little_endian(channels, 2) .. little_endian(rate, 4)
    .. little_endian(rate * channels * width, 4) .. little_endian(channels * width, 2) .. little_endian(BITS, 2)
    .. "data" .. little_endian(bytes, 4)
  local file, problem = io.open(path, "wb")
  if not file then return nil, problem end
  local written, write_problem = file:write(header, string.rep("\0", bytes))
  local closed = file:close()
  if not written or not closed then return nil, write_problem or "the close failed" end
  return true
end

return wav
