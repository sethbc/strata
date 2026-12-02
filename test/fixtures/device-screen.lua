-- test/fixtures/device-screen.lua
-- What a norns draws, measured on a device (a norns shield, Raspberry Pi 4,
-- norns 260819, main at 5d55a6f1, 2026-12-01) and kept as numbers for
-- test/unit/stubs_test.lua (#1377, #1380): the screen stub's text_extents
-- and its model of cairo's strokes are checked against them.
--
-- How it was measured: `screen.text_extents` called on the device for each
-- printable ASCII glyph (font face 1, size 8, as norns starts a script),
-- and screenshots of every page (`screen.export_screenshot`) read pixel by
-- pixel. A screenshot's levels are 0-15; only the columns and rows a
-- stroke lit are kept here.
return {
  -- For each printable ASCII glyph, codes 32-126 in order: {the glyph
  -- alone, the glyph twice less the glyph alone, "|" .. glyph .. "|"},
  -- from text_extents. A glyph alone is its advance less 1 (the trailing
  -- column the font leaves blank), the second figure is its advance, and
  -- between bars it adds its whole advance: so a text measures the sum of
  -- its advances less the last glyph's trailing pixel. A space (32) alone
  -- or twice measures 0: a trailing space counts nothing.
  glyphs = {
    {0, 0, 7}, {1, 2, 5}, {3, 4, 7}, {5, 6, 9}, {4, 5, 8}, {5, 6, 9}, {5, 6, 9}, {1, 2, 5},  -- 32-39
    {2, 3, 6}, {2, 3, 6}, {3, 4, 7}, {3, 4, 7}, {2, 3, 6}, {3, 4, 7}, {1, 2, 5}, {5, 6, 9},  -- 40-47
    {4, 5, 8}, {2, 3, 6}, {4, 5, 8}, {4, 5, 8}, {4, 5, 8}, {4, 5, 8}, {4, 5, 8}, {4, 5, 8},  -- 48-55
    {4, 5, 8}, {4, 5, 8}, {1, 2, 5}, {1, 2, 5}, {3, 4, 7}, {3, 4, 7}, {3, 4, 7}, {4, 5, 8},  -- 56-63
    {5, 6, 9}, {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {4, 5, 8}, {3, 4, 7}, {3, 4, 7}, {4, 5, 8},  -- 64-71
    {4, 5, 8}, {3, 4, 7}, {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {5, 6, 9}, {4, 5, 8}, {4, 5, 8},  -- 72-79
    {4, 5, 8}, {4, 5, 8}, {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {4, 5, 8}, {4, 5, 8}, {5, 6, 9},  -- 80-87
    {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {2, 3, 6}, {5, 6, 9}, {2, 3, 6}, {3, 4, 7}, {4, 5, 8},  -- 88-95
    {2, 3, 6}, {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {4, 5, 8},  -- 96-103
    {4, 5, 8}, {1, 2, 5}, {2, 3, 6}, {4, 5, 8}, {1, 2, 5}, {5, 6, 9}, {4, 5, 8}, {4, 5, 8},  -- 104-111
    {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {4, 5, 8}, {3, 4, 7}, {4, 5, 8}, {4, 5, 8}, {5, 6, 9},  -- 112-119
    {3, 4, 7}, {4, 5, 8}, {4, 5, 8}, {3, 4, 7}, {1, 2, 5}, {3, 4, 7}, {4, 5, 8},             -- 120-126
  },
  -- Whole texts, as text_extents returned them (#1377's table)
  texts = {
    {"RESONATOR", 42}, {"RESONATO", 37}, {"RESONAT", 32}, {"synth", 23}, {"MAIN", 19},
    {"W", 5}, {"i", 1}, {" ", 0}, {"100 Hz", 26},
  },
}
