-- test/unit/factory_recipes_test.lua
-- A recipe file (4.0, Task 2): the tool's fixture recipe, the one recipe
-- left since the sets' draft recipes were retired (the set folders under
-- factory/ are the source, checked by factory_sets_test.lua). It builds a
-- set that verifies, and its opening comment names each of its scenes.
-- Lines are written with io.write, never print (#1321).
-- Run alone: lua test/run.lua factory_recipes

return function(h)
local test, assert_true = h.test, h.assert_true
local data_root, shell_quote, file_text = h.data_root, h.shell_quote, h.file_text

local TOOL = h.repo_root .. "/tools/factory/lib/"
local FIXTURE = h.repo_root .. "/test/fixtures/factory_tool/"
local RECIPE = FIXTURE .. "recipe.lua"

local loaded = {}
local function tool(name)
  loaded[name] = loaded[name] or dofile(TOOL .. name .. ".lua")
  return loaded[name]
end

local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end

test("the fixture recipe builds a set that loads clean on both tiers and keeps the rules", function()
  local out = data_root .. "factory-recipes-out/"
  assert_true(succeeded(os.execute("mkdir -p " .. shell_quote(out))), "made " .. out)
  local ok, problems = tool("factory").build(RECIPE, {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, RECIPE .. " builds:\n" .. table.concat(problems or {}, "\n"))
  local key, verify = dofile(RECIPE).key, tool("verify")
  ok, problems = verify.set(out, key)
  assert_true(ok, "verify.set:\n" .. table.concat(problems, "\n"))
  ok, problems = verify.rules(out, key, verify.index(out))
  assert_true(ok, "verify.rules:\n" .. table.concat(problems, "\n"))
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

test("the fixture recipe's header comment names each of its scenes", function()
  local text, scenes = header(RECIPE), scene_names(dofile(RECIPE))
  assert_true(#scenes > 0, RECIPE .. " saves scenes")
  for _, scene in ipairs(scenes) do
    assert_true(text:find(tostring(scene.name), 1, true) ~= nil,
      RECIPE .. ": the header names scene " .. scene.n .. ", " .. tostring(scene.name))
  end
end)

end
