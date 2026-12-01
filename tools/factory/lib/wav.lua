-- tools/factory/lib/wav.lua
-- A small RIFF reader for the factory tool's samples: what a 16-bit PCM
-- WAV holds and its peak. Loaded with dofile (the tool and the tests):
--   local wav = dofile("tools/factory/lib/wav.lua")
--   wav.info(path) -> {channels, rate, bits, frames, peak} | nil, reason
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

function wav.info(path)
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
  local samples = math.floor(#data / 2)
  return {
    channels = channels,
    rate = rate,
    bits = bits,
    frames = math.floor(samples / channels),
    peak = largest_sample(data, samples) / FULL_SCALE,
  }
end

return wav
