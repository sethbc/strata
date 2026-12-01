-- test/fixtures/factory_tool/recipe.lua
-- The factory tool's fixture recipe (4.0, Task 2): the set "probe", built
-- by test/unit/factory_tool_test.lua and walked by
-- test/unit/factory_recipes_test.lua. It touches every helper once, so a
-- helper that stops working fails the build. Not a shipped set.
--
-- Scenes:
-- 1 `first`: voice 1 on a pattern, the tone in slot 1 sliced in four.
-- 2 `second`: voice 2 joins, reading the tone.
-- 3 `third`: voice 1 alone, on letters A and B (B its own pattern, a chord on its step 3).
-- 4 `fourth`: voices 1 and 3, one step a chord of three notes.

return {
  key = "probe",
  name = "probe",
  version = 1,
  audio = {"tone.wav"},
  build = function(r)
    r.set("tempo", 96)  -- rig: the packer drops its line, the scenes keep it
    r.file(1, "tone.wav", {tempo = 96, mode = 2, count = 4})
    r.tuning("ji normal")
    r.set("v1_amp", 0.4)
    r.macro(1, 1, "filter_freq", 0.2, 0.8)
    r.route(1, "lfo2", "v1_amp", 0.25)
    r.lfo_home(1, "v1_grain_size")
    r.voice(1, true)
    r.voice(2, false)
    r.pattern(1, {15, 0, 0, 0, 8, 0, 0, 0, 15, 0, 0, 0, 8, 0, 0, 0})
    r.step(1, 5, 8, {prob = 50})
    r.scene(1, "first")

    r.set("v2_source", 2)  -- buffer slot 1
    r.voice(2, true)
    r.scene(2, "second")

    r.voice(2, false)
    -- letter B: switch to it, write its own steps, switch back to A
    r.letter(1, "B")
    r.pattern(1, {0, 0, 15, 0, 0, 0, 15, 0, 0, 0, 15, 0, 0, 0, 15, 0})
    r.step(1, 3, 15, {notes = {0, 4}})
    r.lane_length(1, "chance", 8)
    r.letter(1, "A")
    r.letters(1, {"A", "B"})
    r.scene(3, "third")

    r.voice(3, true)
    r.step(1, 9, 15, {notes = {0, 2, 4}})
    r.scene(4, "fourth")
  end,
}
