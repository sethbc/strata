-- test/unit/factory_recipes_test.lua
-- Every factory recipe (4.0, Tasks 2 and 7a-7d): each file of
-- tools/factory/lib/sets/ (empty until the sets' recipes land) and the
-- tool's fixture recipe, which always runs so the walk itself is tested.
-- A recipe with audio needs its samples rendered (tools/factory/render.sh,
-- which needs sclang): where sclang is not on the path the recipe is
-- skipped with one line. Lines are written with io.write, never print (#1321).
-- Run alone: lua test/run.lua factory_recipes

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local data_root, shell_quote, file_text = h.data_root, h.shell_quote, h.file_text

local TOOL = h.repo_root .. "/tools/factory/lib/"
local SETS = TOOL .. "sets/"
local RENDER = h.repo_root .. "/tools/factory/render.sh"
local FIXTURE = h.repo_root .. "/test/fixtures/factory_tool/"
local FIRST_RUN = "tide"  -- the design's first-run set (section 3)

local loaded = {}
local function tool(name)
  loaded[name] = loaded[name] or dofile(TOOL .. name .. ".lua")
  return loaded[name]
end

local folders = 0
local function fresh_folder(name)
  folders = folders + 1
  local dir = data_root .. "factory-recipes-" .. name .. "-" .. folders .. "/"
  os.execute("mkdir -p " .. shell_quote(dir))
  return dir
end

local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end

-- Every recipe: {path, recipe, audio_dir}, the sets' in name order, then
-- the fixture's (its audio tracked beside it)
local function recipes()
  local list = {}
  local listing = io.popen("ls -1 " .. shell_quote(SETS) .. " 2>/dev/null")
  local names = {}
  for name in listing:lines() do
    if name:match("%.lua$") then names[#names + 1] = name end
  end
  listing:close()
  table.sort(names)
  for _, name in ipairs(names) do list[#list + 1] = {path = SETS .. name, recipe = dofile(SETS .. name)} end
  list[#list + 1] = {path = FIXTURE .. "recipe.lua", recipe = dofile(FIXTURE .. "recipe.lua"),
    audio_dir = FIXTURE .. "audio/"}
  return list
end

local function can_render() return succeeded(os.execute("command -v sclang >/dev/null 2>&1")) end

-- The recipe's audio folder: the fixture's own, none for a recipe with no
-- audio, else its samples rendered into a fresh folder; nil and why when
-- it cannot be had (no sclang)
local function audio_for(entry)
  if entry.audio_dir then return entry.audio_dir end
  if #(entry.recipe.audio or {}) == 0 then return nil end
  if not can_render() then return nil, "sclang is not on the path" end
  local dir = fresh_folder("audio-" .. entry.recipe.key)
  local status, kind, code = os.execute(shell_quote(RENDER) .. " --all " .. shell_quote(entry.recipe.key) .. " "
    .. shell_quote(dir) .. " >/dev/null 2>&1")
  assert_true(succeeded(status, kind, code), entry.path .. ": its samples render")
  return dir
end

-- Each recipe built once (first_run for the first-run set's), its factory
-- folder, or nil and why it was skipped
local builds = {}
local function build(entry)
  local key = entry.recipe.key
  if builds[key] then return builds[key].out, builds[key].skipped end
  local audio, skipped = audio_for(entry)
  if skipped then
    io.write("     skipped recipe " .. entry.path .. ": " .. skipped .. "\n")
    builds[key] = {skipped = skipped}
    return nil, skipped
  end
  local out = fresh_folder("out-" .. key)
  local ok, problems = tool("factory").build(entry.path, {out = out, audio = audio, first_run = key == FIRST_RUN})
  assert_true(ok, entry.path .. " builds:\n" .. table.concat(problems or {}, "\n"))
  builds[key] = {out = out}
  return out
end

test("every recipe builds a set that loads clean on both tiers and keeps the rules", function()
  local verify, walked = tool("verify"), 0
  for _, entry in ipairs(recipes()) do
    local out = build(entry)
    if out then
      walked = walked + 1
      local key = entry.recipe.key
      local ok, problems = verify.set(out, key)
      assert_true(ok, entry.path .. ": verify.set:\n" .. table.concat(problems, "\n"))
      ok, problems = verify.rules(out, key, verify.index(out))
      assert_true(ok, entry.path .. ": verify.rules:\n" .. table.concat(problems, "\n"))
    end
  end
  assert_true(walked >= 1, "the fixture recipe is always walked")
end)

test("the first-run recipe, when there is one, has no audio and turns the scene sequencer on", function()
  for _, entry in ipairs(recipes()) do
    if entry.recipe.key == FIRST_RUN then
      assert_equal(#(entry.recipe.audio or {}), 0, entry.path .. ": the first-run set has no audio")
      local out = build(entry)
      local text = assert(file_text(out .. FIRST_RUN .. "/set.params"))
      assert_true(text:find('\n"scene_sequencer_enabled": 1\n', 1, true) ~= nil, "the scene sequencer is on")
      assert_equal(tool("verify").index(out).first_run, FIRST_RUN, "the index names it the first run")
    end
  end
end)

-- The names a recipe's build gives r.scene, run with helpers that do
-- nothing else (no session)
local function scene_names(recipe)
  local found = {}
  local r = setmetatable({scene = function(n, name) found[#found + 1] = {n = n, name = name} end},
    {__index = function() return function() end end})
  recipe.build(r)
  return found
end

-- The recipe file's opening comment (its leading "--" lines)
local function header(path)
  local lines = {}
  for line in (file_text(path) .. "\n"):gmatch("([^\n]*)\n") do
    if not line:match("^%-%-") then break end
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

test("every recipe's header comment names each of its scenes", function()
  for _, entry in ipairs(recipes()) do
    local text, scenes = header(entry.path), scene_names(entry.recipe)
    assert_true(#scenes > 0, entry.path .. " saves scenes")
    for _, scene in ipairs(scenes) do
      assert_true(text:find(tostring(scene.name), 1, true) ~= nil,
        entry.path .. ": the header names scene " .. scene.n .. ", " .. tostring(scene.name))
    end
  end
end)

end
