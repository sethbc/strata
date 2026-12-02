-- lib/ui/text.lua
-- Text and drawing helpers for the screen pages: fit_text, printable,
-- glyph_gap, advance and the line helpers (vline, hline, box, box_path,
-- polyline) are fields of this module's table (S.lib.ui_text).

return function(S)
  local M = {}

  -- The letters of Latin-1 and Latin Extended-A (U+00C0 to U+017F, one word
  -- each, in code order) as plain ASCII: norns' screen font (norns.ttf) has
  -- glyphs for printable ASCII and next to nothing else, so "é" would be a
  -- gap (#551). "?" for the two signs among them (U+00D7, U+00F7)
  local PLAIN_LETTERS = {}
  for word in ("A A A A A A AE C E E E E I I I I D N O O O O O ? O U U U U Y TH ss "
    .. "a a a a a a ae c e e e e i i i i d n o o o o o ? o u u u u y th y "
    .. "A a A a A a C c C c C c C c D d D d E e E e E e E e E e G g G g G g G g H h H h "
    .. "I i I i I i I i I i IJ ij J j K k k L l L l L l L l L l N n N n N n n N n O o O o O o OE oe "
    .. "R r R r R r S s S s S s S s T t T t T t U u U u U u U u U u U u W w Y y Y Z z Z z Z z s"):gmatch("%S+") do
    PLAIN_LETTERS[#PLAIN_LETTERS + 1] = word
  end
  local FIRST_PLAIN_CODE = 0xC0  -- PLAIN_LETTERS[1]

  -- One UTF-8 character (a lead byte and its continuation bytes) as ASCII:
  -- a letter in PLAIN_LETTERS plainly, anything else "?"
  local function plain_character(char)
    if #char ~= 2 then return "?" end
    local code = (char:byte(1) - 0xC0) * 64 + char:byte(2) - 0x80
    return PLAIN_LETTERS[code - FIRST_PLAIN_CODE + 1] or "?"
  end

  -- A text as norns' font can draw it: printable ASCII as it is, accented
  -- Latin letters plainly ("café" is "cafe", "ß" is "ss"), every other
  -- character, control character or byte that is not UTF-8 as one "?".
  -- Only for drawing: a file name is drawn through it (BUFFER's slot rows,
  -- the hint row) and loaded and saved by its real name (#551)
  local function printable(text)
    text = tostring(text)
    if not text:find("[^ -~]") then return text end
    text = text:gsub("[\192-\255][\128-\191]*", plain_character)
    return (text:gsub("[^ -~]", "?"))
  end
  M.printable = printable

  -- Cut text, a whole UTF-8 character at a time, until it fits max_width px.
  -- norns' text_extents is the text's ink (its glyphs' advances less the
  -- last one's blank column; a trailing space counts nothing), so a text
  -- fits while its ink is narrower than max_width: it ends at least a pixel
  -- before max_width, the gap the layout means (#1377). It stops when a pass
  -- cuts nothing (only continuation bytes are left), so a text it cannot
  -- shorten comes back as it is instead of looping inside a draw (#514)
  local function fit_text(text, max_width)
    while text ~= "" and screen.text_extents(text) >= max_width do
      local shorter = text:gsub("[^\128-\191][\128-\191]*$", "")
      if shorter == text then break end
      text = shorter
    end
    return text
  end
  M.fit_text = fit_text

  -- The blank pixel norns' font leaves between two glyphs, which
  -- text_extents (the ink) leaves out: texts placed one after another by
  -- their extents add it to read as one string (#1377)
  M.glyph_gap = 1

  -- How far a text moves the pen: where a text drawn after it starts to
  -- read as one string with it. text_extents leaves out the last glyph's
  -- blank column and any leading or trailing space, so a text is measured
  -- between two bars, less the two bars measured alone (#1377)
  function M.advance(text)
    if text == "" then return 0 end
    return screen.text_extents("|" .. text .. "|") - screen.text_extents("||")
  end

  -- Lines and outlines (#1380). norns strokes with cairo on half pixels: a
  -- 1 px line along x lands in column x - 1 and one pixel short of its end,
  -- an outlined rect one pixel up and left and a pixel larger. Filled rects
  -- land exactly where they are drawn, so every horizontal or vertical line
  -- and every outline is drawn as filled one-pixel rects, at the level in
  -- force, covering the pixels its arguments name. Pages draw lines only
  -- through these (a structure test refuses a bare screen.stroke() or
  -- screen.line() in lib/ outside them)

  -- Column x, rows y1 to y2 (either order), both ends included
  function M.vline(x, y1, y2)
    screen.rect(x, math.min(y1, y2), 1, math.abs(y2 - y1) + 1)
    screen.fill()
  end

  -- Row y, columns x1 to x2 (either order), both ends included
  function M.hline(x1, x2, y)
    screen.rect(math.min(x1, x2), y, math.abs(x2 - x1) + 1, 1)
    screen.fill()
  end

  -- Add the outline of the w by h box at x, y to the path, unfilled: the
  -- edges of the pixels a filled screen.rect(x, y, w, h) covers, x to
  -- x + w - 1 by y to y + h - 1. Two rects: the box, and its inside drawn
  -- the other way round (a negative width), which cairo's fill leaves
  -- dark by the nonzero rule (matron sets no other); a box too thin for an
  -- inside is the one rect. A page draws a level's boxes with box_path
  -- each and one screen.fill(), so many boxes cost few screen calls. No
  -- two shapes of one fill have vertical edges at one x over a shared
  -- stretch of y: there cairo's rectilinear fill sometimes loses part of a
  -- box's bottom edge (every loss measured had such edges; corners,
  -- stacked and nested boxes never lose), though the nonzero rule alone
  -- would light their union (#1398; the screen stub's fill refuses it)
  function M.box_path(x, y, w, h)
    screen.rect(x, y, w, h)
    if w > 2 and h > 2 then screen.rect(x + w - 1, y + 1, -(w - 2), h - 2) end
  end

  -- The outline of one box, filled at the level in force (box_path)
  function M.box(x, y, w, h)
    M.box_path(x, y, w, h)
    screen.fill()
  end

  -- A line through points ({x, y} pixel coordinates, rounded to whole
  -- pixels): the one stroke left, for slopes no rect can draw (LFO's
  -- waves). It strokes through the pixels' centers (half pixels) with
  -- square caps, so it starts and ends on the pixels it names, then puts
  -- norns' butt cap back
  function M.polyline(points)
    if #points == 0 then return end
    screen.line_cap("square")
    for index, point in ipairs(points) do
      local x, y = math.floor(point[1] + 0.5) + 0.5, math.floor(point[2] + 0.5) + 0.5
      if index == 1 then screen.move(x, y) else screen.line(x, y) end
    end
    screen.stroke()
    screen.line_cap("butt")
  end

  return M
end
