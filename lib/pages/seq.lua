-- lib/pages/seq.lua
-- The SEQ page: all seven patterns, the transport and the tempo, in two
-- views. The pattern view: one row per voice (its number, sixteen cells at
-- the steps' levels, the steps past the voice's length as dots, a mark on
-- its step mode, + or - for running), each row's playing column its own
-- voice's sounding step, a step cursor on the selected voice's row, and
-- a status line under the rows (the chain's place, an armed division
-- reset, the step outputs that failed: S.lib.sequencer's readers). E2
-- moves the step, E3 sets its level, K2 plays/stops, K3 turns the step on
-- or off; ALT+E2 moves to another voice's row (the selected voice
-- follows), ALT+E3 the tempo, ALT+K2 randomizes (on release, again within
-- 5 s to undo: the shared handler, S.lib.ui_alt; held 0.5 s, it opens the
-- edit view) and ALT+K3 clears the voice's pattern. The edit view (design
-- 8.6): the selected voice's step at S.cursors.seq_step as a field list of
-- the sections voice, step <n> and chain; E2 the row, E3 the value, ALT+E2
-- the step, ALT+E3 fine (the rotation on euclid); K2 back, K3 the step
-- on/off (clears on the clear row); ALT+K2 randomizes, held it resets the
-- row; ALT+K3 clears. The step editor (design 8.7): the same edit view for
-- any voice and step, pushed as a modal owner (S.lib.ui_modal) by the
-- grids over any page (open_step_editor, close_step_editor). The header
-- shows the tempo (header_status). Pattern edits write S.patterns within
-- bounds or go through the sequencer (lib/sequencer.lua: toggle, clear,
-- randomize, euclid, set_step_attr), and call grid_redraw(). Registers its
-- S.registry.pages record (every field but the arc fields, which are
-- lib/arc/seq.lua's, as are the step editor's rings). See
-- docs/notes/lua/pages/seq.md.

return function(S)
  local M = {}
  local UI_PAGES = S.constants.UI_PAGES
  local NUM_VOICES = S.constants.NUM_VOICES
  local PATTERN_LENGTH = S.constants.PATTERN_LENGTH
  local MAX_STEP_LEVEL = S.constants.MAX_STEP_LEVEL
  local NUM_BOOKMARKS = S.constants.NUM_BOOKMARKS
  local ALT_HOLD_SECONDS = S.constants.ALT_HOLD_SECONDS
  local FINE_DIVISOR = S.constants.FINE_DIVISOR
  local field_list = S.lib.ui_field_list
  local fit_text = S.lib.ui_text.fit_text

  -- The pattern view (design §5): rows 5 px apart from y 13 (6 px before
  -- 3.9's status line, #921), each the
  -- voice's number at x 0 (baseline text_offset below the row's top), 16
  -- cells of 4x4 px, 6 px apart from x 10, and + or - right-aligned at 127.
  -- An empty step is an outline at empty_level, so a level-1 step never
  -- reads as empty. The playing column draws outlines at
  -- playing_outline_level and cells playing_boost brighter. The cursor is a
  -- 6x6 outline at 15. A step past the voice's length is a 1x1 dot at
  -- dot_level, dot_offset into its cell; a voice's row shows its step
  -- mode's mark right-aligned at gate_right, where 3.4's G stood (3.9:
  -- mode_marks, P pulse, G gate, M move; accent none)
  local SEQ_PAGE = {rows_y = 13, row_spacing = 5, label_x = 0, text_offset = 5, cells_x = 10,
    cell_spacing = 6, cell_size = 4, state_right = 127, empty_level = 1, playing_outline_level = 4,
    playing_boost = 4, cursor_level = 15, label_level = 4, selected_label_level = 15,
    dot_offset = 1, dot_level = 1, mode_marks = {pulse = "P", gate = "G", move = "M"}, gate_right = 121,
    -- 3.7 (ruling 9): f on the selected voice's row, between its cells and
    -- the mode's mark, while fill is on (S.lib.conditions.fill): lowercase
    -- as the fill row (a capital reads as MAIN's [F], frozen), 4 px from x
    -- 107 (3.9: 108 before the M, 6 px wide, came), two blank columns after
    -- step 16's cursor (to 104) and a space (4 px) before the M (from 115;
    -- the G and P from 116; #735: "fill" would touch them)
    fill_mark = "f", fill_x = 107, fill_level = 15,
    -- 3.9 (#921): the status line at status_x, baseline status_y (54: its
    -- capitals on y 49-53, a descender to 55), between the last row (its
    -- text on y 43-47) and the hint row (57-61), a blank row on each side
    -- (48 and 56), within
    -- status_right: the chain's place, an armed division reset and the step
    -- outputs that failed since the last start, each in brackets, a space
    -- apart, left to right; nothing while none holds. The long forms while
    -- they fit, else the short ones (bars as "b", the reset's "at bar"
    -- dropped), the outputs' names cut to the room left
    status_x = 0, status_y = 54, status_right = 128, status_level = 10,
    chain_none = "chain [none]", reset_long = "[reset at bar]", reset_short = "[reset]",
    -- the chain's short forms with no scene (#921 review): "[chain -]" with
    -- none to link, "[S- <n>b]" before its first link, so a reset and
    -- "[targets off]" beside them stay whole (127 and 118 px)
    chain_none_short = "[chain -]", no_slot_short = "S-"}

  -- The edit view (design 8.6): "v<voice> step <n>" at 0,line_y and a strip
  -- of the voice's steps (cells strip_cell px, strip_spacing apart from
  -- strip_x, their tops at strip_y; the step's outlined), then the rows as
  -- VOICE's (visible rows spacing apart from first_y, section labels at x
  -- 0, fields at field_x, values right-aligned at value_right). A view
  -- opens on its first_key row (the step editor on editor_first_key)
  local SEQ_EDIT = {line_y = 16, line_level = 10, strip_x = 60, strip_y = 13, strip_spacing = 4, strip_cell = 3,
    first_y = 24, spacing = 7, visible = 5, section_x = 0, field_x = 3, value_right = 124, value_gap = 4,
    section_level = 2, field_level = 4, selected_level = 15, first_key = "length", editor_first_key = "level"}

  -- The edit view's rows, in order (design 8.6, 8.12, 8.13): a section
  -- label, or a field with the row key its cursor remembers and what it
  -- edits: a voice param (voice_param, the id after "v<i>_"), a global
  -- param (param_id; binary for the chain's on/off and fill's latch, which
  -- K3 also toggles: fill), a step attribute (attr: the key of
  -- S.lib.sequencer.step_attr) or the step's level; format: how a param's
  -- value reads. bookmark shows only while the voice has a set bookmark
  -- (S.lib.bookmarks.is_set). 3.7: direction, misstep, fill, cond and the
  -- chain's three chances, and slice, shown while the voice reads a buffer.
  -- 3.9 (grid sequencer 6a, design section 5): mode turns through the
  -- hand's choice (S.lib.lanes.choose_mode), as move A and B (move: the
  -- lane, choose_target); floor; a length for each of the five lanes
  -- (lane: S.lib.lanes' name, "-" while it follows; hint: E3's word in the
  -- hint row, where the label is too long); the letter
  -- (S.lib.pattern_letters); a step's values A and B (attr va, vb)
  local LANE_HINT = "lane len"  -- "E3:len repeats" would pass the hint row's end
  local EDIT_ROWS = {
    {section = "voice"},
    {row = "length", label = "length", voice_param = "seq_length", format = "%d"},
    {row = "division", label = "division", voice_param = "seq_division"},
    {row = "swing", label = "swing", voice_param = "seq_swing", format = "%d%%"},
    {row = "mode", label = "mode", voice_param = "seq_gate", mode = true},  -- 3.9: the step mode
    {row = "floor", label = "floor", voice_param = "seq_gate_floor"},  -- in its formatter's percent
    {row = "move_a", label = "move A", voice_param = "seq_move_a", move = "a"},
    {row = "move_b", label = "move B", voice_param = "seq_move_b", move = "b"},
    {row = "len_a", label = "len A", lane = "a", hint = LANE_HINT},
    {row = "len_b", label = "len B", lane = "b", hint = LANE_HINT},
    {row = "len_chance", label = "len chance", lane = "chance", hint = LANE_HINT},
    {row = "len_repeats", label = "len repeats", lane = "repeats", hint = LANE_HINT},
    {row = "len_gate", label = "len gate", lane = "gate", hint = LANE_HINT},
    {row = "letter", label = "letter", letter = true},
    {row = "gate_length", label = "gate len", voice_param = "seq_gate_length", format = "%.2f st"},
    {row = "gate_release", label = "gate rel", voice_param = "seq_gate_release", format = "%.2f s"},
    {row = "direction", label = "direction", voice_param = "seq_direction"},
    {row = "misstep", label = "misstep", voice_param = "seq_misstep", format = "%d%%"},
    {row = "fill", label = "fill", param_id = "seq_fill", binary = true, fill = true},
    {row = "euclid", label = "euclid"},
    {row = "clear", label = "clear"},
    {section = "step"},
    {row = "level", label = "level", attr = "level"},
    {row = "val_a", label = "val A", attr = "va"},
    {row = "val_b", label = "val B", attr = "vb"},
    {row = "prob", label = "prob", attr = "prob"},
    {row = "ratchet", label = "ratchet", attr = "ratchet"},
    {row = "step_gate", label = "gate", attr = "gate"},
    {row = "cond", label = "cond", attr = "cond"},
    {row = "slice", label = "slice", attr = "slice"},
    {row = "note", label = "note", attr = "notes", chord = true},
    {row = "pos", label = "pos", attr = "pos"},
    {row = "pitch", label = "pitch", attr = "pitch"},
    {row = "size", label = "size", attr = "size"},
    {row = "bookmark", label = "bookmark", attr = "bookmark"},
    {section = "chain"},
    {row = "chain", label = "chain", param_id = "seq_chain", binary = true},
    {row = "chain_from", label = "from", param_id = "seq_chain_from", format = "%d"},
    {row = "chain_scenes", label = "scenes", param_id = "seq_chain_scenes", format = "%d"},
    {row = "chain_bars", label = "bars", param_id = "seq_chain_bars", format = "%d"},
    {row = "chain_next", label = "next", param_id = "seq_chain_next", format = "%d%%"},
    {row = "chain_previous", label = "prev", param_id = "seq_chain_previous", format = "%d%%"},
    {row = "chain_random", label = "random", param_id = "seq_chain_random", format = "%d%%"},
    {row = "quantize", label = "quantize", param_id = "quantize_actions"},
  }

  -- How a step attribute reads (pitch a ratio, as MAIN's pitch), and the
  -- param a step's gate moves on (the voice's gate length's range). The
  -- step locks' params are the sequencer's (SEQ.lock_params: lock_param_name)
  local ATTR_FORMATS = {pos = "%.2f", pitch = "%.2fx", size = "%.2f s", gate = "%.2f st"}
  -- 3.9 (6a): a step's values, 1 to MAX_STEP_LEVEL or none ("-")
  local VALUE_KEYS = {va = true, vb = true}
  local STEP_GATE_PARAM = "seq_gate_length"

  -- The chord's rows (design 9.4): note k of a step's list has row key
  -- "note" (the first) or "note<k>" and label "note" or "note <k>"; the add
  -- row follows them while the step has 1 to SEQ.max_step_notes - 1 notes.
  -- edit_rows expands EDIT_ROWS' "note" entry into them
  local NOTE_ADD_SPEC = {row = "note_add", label = "add note", attr = "notes", add = true}
  local note_specs = {}

  local function note_spec(index)
    local spec = note_specs[index]
    if spec == nil then
      spec = {row = index == 1 and "note" or ("note" .. index), label = index == 1 and "note" or ("note " .. index),
        attr = "notes", index = index}
      note_specs[index] = spec
    end
    return spec
  end

  -- The step under the cursor, on the selected voice's row
  local function cursor_step()
    return util.clamp(S.cursors.seq_step, 1, PATTERN_LENGTH)
  end

  local function valid_place(voice_idx, step)
    return type(voice_idx) == "number" and voice_idx % 1 == 0 and voice_idx >= 1 and voice_idx <= NUM_VOICES
      and type(step) == "number" and step % 1 == 0 and step >= 1 and step <= PATTERN_LENGTH
  end

  local function voice_param_id(voice_idx, name) return "v" .. voice_idx .. "_" .. name end

  local function voice_length(voice_idx) return params:get(voice_param_id(voice_idx, "seq_length")) end

  -- A pattern edit: the grid shows the patterns, so it follows at once. (The
  -- screen needs nothing here: enc and key in strata.lua request its redraw
  -- after every handler)
  local function pattern_changed()
    grid_redraw()
  end

  -- The cells a view draws, gathered by level (#1380 review): every
  -- screen call is an event for matron's screen thread, so each level's
  -- filled cells, outlines and dots are one path, one screen.level and
  -- one screen.fill. cells = {order = {level, ...}, [level] = {x, y, w,
  -- h, outline, x, y, ...}}
  local CELL_FIELDS = 5
  local function add_cell(cells, level, x, y, w, h, outline)
    local list = cells[level]
    if not list then
      list = {}
      cells[level] = list
      cells.order[#cells.order + 1] = level
    end
    local n = #list
    list[n + 1], list[n + 2], list[n + 3], list[n + 4], list[n + 5] = x, y, w, h, outline
  end
  local function draw_cells(cells)
    for _, level in ipairs(cells.order) do
      local list = cells[level]
      screen.level(level)
      for n = 1, #list, CELL_FIELDS do
        if list[n + 4] then
          S.lib.ui_text.box_path(list[n], list[n + 1], list[n + 2], list[n + 3])
        else
          screen.rect(list[n], list[n + 1], list[n + 2], list[n + 3])
        end
      end
      screen.fill()
    end
  end

  -- A cell size px square at x, y: filled at its level when set, an outline
  -- when empty; the playing column brighter
  local function draw_cell(cells, x, y, level, playing, size)
    if level > 0 then
      local shown = playing and math.min(MAX_STEP_LEVEL, level + SEQ_PAGE.playing_boost) or level
      add_cell(cells, shown, x, y, size, size, false)
    else
      add_cell(cells, playing and SEQ_PAGE.playing_outline_level or SEQ_PAGE.empty_level, x, y, size, size, true)
    end
  end

  -- A step past the voice's length: a 1x1 dot in its cell
  local function draw_dot(cells, x, y)
    add_cell(cells, SEQ_PAGE.dot_level, x + SEQ_PAGE.dot_offset, y + SEQ_PAGE.dot_offset, 1, 1, false)
  end

  -- The chain's mark (#921): "[S<slot> <n> bars]" ("1 bar"; short
  -- "[S<slot> <n>b]"), "[chain <n> bars]" before its first link (short
  -- "[S- <n>b]"), "chain [none]" with no playable scene in its range
  -- (SCENES' "seq on [none]" form; short "[chain -]"); nil while the chain
  -- has no place (off, or the patterns stop)
  local function chain_mark(short)
    local sequencer = S.lib.sequencer
    local slot, bars = sequencer.chain_place()
    if not bars then return nil end
    if #S.lib.scenes.playable_slots(params:get("seq_chain_from"), params:get("seq_chain_scenes")) == 0 then
      return short and SEQ_PAGE.chain_none_short or SEQ_PAGE.chain_none
    end
    if short then return "[" .. (slot and ("S" .. slot) or SEQ_PAGE.no_slot_short) .. " " .. bars .. "b]" end
    return "[" .. (slot and ("S" .. slot) or "chain") .. " " .. bars .. (bars == 1 and " bar]" or " bars]")
  end

  -- text cut to room px (fit_text), any space at the cut dropped and, when
  -- the cut leaves one letter of a word, that letter too (#921 review): a
  -- cut name ends at a word or a fragment of two letters or more, or is ""
  function M.cut_name(text, room)
    local cut = fit_text(text, room)
    if cut == text then return text end
    local trimmed = cut:gsub("%s+$", "")
    if trimmed ~= cut or text:sub(#cut + 1, #cut + 1) == " " then return trimmed end
    local fragment = cut:match("(%S+)$")
    if fragment and #fragment == 1 then return (cut:sub(1, -2):gsub("%s+$", "")) end
    return cut
  end

  -- The status line's text (#921), or nil while none of its three holds:
  -- the long forms when the line fits them, else the short ones, the failed
  -- outputs' names (sorted, space-separated) or, when they do not fit, the
  -- first cut to the room left and "+<n>" for the others
  function M.status_text()
    local sequencer = S.lib.sequencer
    local failed = sequencer.failed_outputs()
    local function line(short)
      local parts = {}
      parts[#parts + 1] = chain_mark(short)
      if sequencer.reset_armed() then
        parts[#parts + 1] = short and SEQ_PAGE.reset_short or SEQ_PAGE.reset_long
      end
      if #failed > 0 then
        local before = #parts > 0 and (table.concat(parts, " ") .. " ") or ""
        local room = SEQ_PAGE.status_right - SEQ_PAGE.status_x - screen.text_extents(before .. "[ off]")
        local names = table.concat(failed, " ")
        -- the names fit while their ink ends a pixel before room: "[" ..
        -- names .. " off]" adds their blank column (#1377)
        if short and screen.text_extents(names) >= room then
          -- the first name cut, and how many more there are (by its
          -- advance: its leading space has no ink)
          local more = #failed > 1 and (" +" .. (#failed - 1)) or ""
          names = M.cut_name(failed[1], room - S.lib.ui_text.advance(more)) .. more
        end
        parts[#parts + 1] = "[" .. names .. " off]"
      end
      return #parts > 0 and table.concat(parts, " ") or nil
    end
    local long = line(false)
    if long == nil or screen.text_extents(long) <= SEQ_PAGE.status_right - SEQ_PAGE.status_x then return long end
    return line(true)
  end

  local function redraw_pattern_view()
    local cells = {order = {}}
    for voice_idx = 1, NUM_VOICES do
      local y = SEQ_PAGE.rows_y + (voice_idx - 1) * SEQ_PAGE.row_spacing
      local selected = voice_idx == S.selected_voice
      -- the playing column: the voice's own sounding step (nil when
      -- stopped), the one every grid layout lights on its row
      local playing = S.lib.sequencer.sounding_step(voice_idx)
      local length = voice_length(voice_idx)
      screen.level(selected and SEQ_PAGE.selected_label_level or SEQ_PAGE.label_level)
      screen.move(SEQ_PAGE.label_x, y + SEQ_PAGE.text_offset)
      screen.text(tostring(voice_idx))
      for step = 1, PATTERN_LENGTH do
        local x = SEQ_PAGE.cells_x + (step - 1) * SEQ_PAGE.cell_spacing
        if step > length then
          draw_dot(cells, x, y)
        else
          draw_cell(cells, x, y, S.patterns[voice_idx][step], step == playing, SEQ_PAGE.cell_size)
        end
      end
      screen.level(SEQ_PAGE.label_level)
      local mark = SEQ_PAGE.mode_marks[S.lib.sequencer.step_mode(voice_idx)]
      if mark then
        screen.move(SEQ_PAGE.gate_right, y + SEQ_PAGE.text_offset)
        screen.text_right(mark)
      end
      screen.move(SEQ_PAGE.state_right, y + SEQ_PAGE.text_offset)
      screen.text_right(S.voices[voice_idx].active and "+" or "-")
      if selected and S.lib.conditions.fill() then
        screen.level(SEQ_PAGE.fill_level)
        screen.move(SEQ_PAGE.fill_x, y + SEQ_PAGE.text_offset)
        screen.text(SEQ_PAGE.fill_mark)
      end
    end
    draw_cells(cells)

    -- the cursor: a 6x6 outline around the selected voice's step
    local cursor_y = SEQ_PAGE.rows_y + (S.selected_voice - 1) * SEQ_PAGE.row_spacing
    screen.level(SEQ_PAGE.cursor_level)
    S.lib.ui_text.box(SEQ_PAGE.cells_x + (cursor_step() - 1) * SEQ_PAGE.cell_spacing - 1, cursor_y - 1,
      SEQ_PAGE.cell_size + 2, SEQ_PAGE.cell_size + 2)

    local status = M.status_text()
    if status then
      screen.level(SEQ_PAGE.status_level)
      screen.move(SEQ_PAGE.status_x, SEQ_PAGE.status_y)
      screen.text(status)
    end
  end

  -- Step attributes -------------------------------------------------------

  -- Whether a voice has a set bookmark (its bookmark row and ring show)
  function M.has_bookmarks(voice_idx)
    for n = 1, NUM_BOOKMARKS do
      if S.lib.bookmarks.is_set(voice_idx, n) then return true end
    end
    return false
  end

  -- A continuous lock's param name after "v<i>_": a step lock's from the
  -- sequencer's SEQ.lock_params, a step's gate STEP_GATE_PARAM; nil for any
  -- other key
  local function lock_param_name(key)
    if key == "gate" then return STEP_GATE_PARAM end
    return S.lib.sequencer.SEQ.lock_params[key]
  end

  -- The param a continuous lock (pos, pitch, size, a step's gate) moves on,
  -- or nil for any other key
  function M.lock_param_id(voice_idx, key)
    local name = lock_param_name(key)
    return name and voice_param_id(voice_idx, name)
  end

  -- What a step holds for key: its level, notes[1] for "notes", else the
  -- attribute (nil while off)
  local function step_value(voice_idx, step, key, index)
    if key == "level" then return S.patterns[voice_idx][step] end
    local value = S.lib.sequencer.step_attr(voice_idx, step, key)
    if key == "notes" then return value and value[index or 1] end
    return value
  end

  -- A step's notes list as text, to tell whether a turn changed any note
  local function notes_signature(voice_idx, step)
    local notes = S.lib.sequencer.step_attr(voice_idx, step, "notes")
    return notes and table.concat(notes, ",") or ""
  end

  -- Per "<voice>:<step>:<key>": the raw place (0-1 on its param's
  -- controlspec) a continuous lock was last turned to, so turns finer than
  -- the spec's step add up, as a control param's raw does. Used while the
  -- lock still holds the value it maps to; at most one per voice, step and
  -- lock
  local lock_raws = {}

  -- A continuous lock turned by raw_delta: from off it starts at the stored
  -- value; a turn below the range's start lands on the start, and one from
  -- the start goes off (nil); it never passes the range's end
  local function turned_lock(voice_idx, step, key, raw_delta)
    local param_id = M.lock_param_id(voice_idx, key)
    local spec = params:lookup_param(param_id).controlspec
    local current = S.lib.sequencer.step_attr(voice_idx, step, key)
    local carry = voice_idx .. ":" .. step .. ":" .. key
    local raw
    if current == nil then
      raw = spec:unmap(params:get(param_id))
    else
      raw = lock_raws[carry]
      if raw == nil or spec:map(raw) ~= current then raw = spec:unmap(current) end
    end
    local new_raw = raw + raw_delta
    if new_raw < 0 then
      if current == nil or raw <= 0 then
        lock_raws[carry] = nil
        return nil
      end
      new_raw = 0
    end
    new_raw = math.min(new_raw, 1)
    lock_raws[carry] = new_raw
    return spec:map(new_raw)
  end

  -- A whole value that can be off (a note, a bookmark) moved d steps: from
  -- off it starts at start; below low it lands on low, and from low it goes
  -- off; it stops at high
  local function turned_optional(current, start, low, high, d)
    local value = (current == nil and start or current) + d
    if value < low then
      if current ~= nil and current > low then return low end
      return nil
    end
    return math.min(value, high)
  end

  -- Note index of a step's chord turned by d (design 9.4): index 1..n moves
  -- that note (below -max_degree it is removed and the gap closes; the
  -- list left empty is nil); index n + 1 appends a note at the last note's
  -- degree turned d - 1 steps (d when d < 0), nothing when the chord is
  -- full or d is 0; from no notes, index 1 starts a note at 0
  local function turn_note(voice_idx, step, d, index)
    local SEQ = S.lib.sequencer.SEQ
    local notes = S.lib.sequencer.step_attr(voice_idx, step, "notes") or {}
    local count = #notes
    if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > count + 1
      or index > SEQ.max_step_notes then
      return
    end
    if count > 0 and index == count + 1 then
      if d == 0 then return end
      local degree = notes[count] + (d > 0 and d - 1 or d)
      if degree < -SEQ.max_degree then return end
      notes[index] = math.min(degree, SEQ.max_degree)
    else
      local turned = turned_optional(notes[index], 0, -SEQ.max_degree, SEQ.max_degree, d)
      if turned == nil then table.remove(notes, index) else notes[index] = turned end
    end
    S.lib.sequencer.set_step_attr(voice_idx, step, "notes", #notes > 0 and notes or nil)
  end

  -- The step editor, while it is open: {voice, step, port}. Its ALT+K2's
  -- press time is the modal's (S.lib.ui_modal.held_seconds, #866)
  local editor = nil

  -- True exactly while an action of the open step editor runs a pattern
  -- replacement (ruling 71): the grids read it (step_editor_replacing) in
  -- end_step_gestures, so the editor's own euclid, clear and randomize keep
  -- it open while a replacement from anywhere else closes it
  local replacing = false

  -- Turn voice's step's key by d whole steps ("level", "prob", "ratchet",
  -- "notes", "bookmark", "cond", "slice", 3.9's values "va" and "vb": from
  -- none 1 to MAX_STEP_LEVEL, below 1 none), or a continuous lock ("pos", "pitch", "size",
  -- "gate") by d detents of its param's quantum (opts.fine: a tenth of it)
  -- or, with opts.raw, by that much of its range (the arc). Locks and notes
  -- from off start at the stored value or 0 (turned_lock, turned_optional);
  -- prob nil is 100 % and ratchet nil one hit, so either at that value is
  -- nil. The edit view's E3 and the step editor's rings both edit here.
  -- Returns whether the step changed
  function M.turn_step(voice_idx, step, key, d, opts)
    if not valid_place(voice_idx, step) then return false end
    opts = opts or {}
    local seq = S.lib.sequencer
    local SEQ = seq.SEQ
    local before = step_value(voice_idx, step, key)
    local notes_before = key == "notes" and notes_signature(voice_idx, step)
    if key == "level" then
      seq.set_level(voice_idx, step, util.clamp(S.patterns[voice_idx][step] + d, 0, MAX_STEP_LEVEL))
    elseif key == "prob" then
      local prob = util.clamp((before or SEQ.max_prob) + d, 0, SEQ.max_prob)
      seq.set_step_attr(voice_idx, step, key, prob < SEQ.max_prob and prob or nil)
    elseif key == "ratchet" then
      local hits = util.clamp((before or 1) + d, 1, SEQ.max_ratchet)
      seq.set_step_attr(voice_idx, step, key, hits > 1 and hits or nil)
    elseif key == "notes" then
      turn_note(voice_idx, step, d, opts.index or 1)
      return notes_signature(voice_idx, step) ~= notes_before
    elseif VALUE_KEYS[key] then
      seq.set_step_attr(voice_idx, step, key, turned_optional(before, 0, 1, MAX_STEP_LEVEL, d))
    elseif key == "bookmark" then
      if not M.has_bookmarks(voice_idx) then return false end
      seq.set_step_attr(voice_idx, step, key, turned_optional(before, 0, 1, NUM_BOOKMARKS, d))
    elseif key == "cond" then
      -- 3.7 (design §5.3): off, then S.lib.conditions.values in order (79 stops)
      local values = S.lib.conditions.values
      local index = 0
      for position, value in ipairs(values) do
        if value == before then index = position end
      end
      index = util.clamp(index + d, 0, #values)
      seq.set_step_attr(voice_idx, step, key, values[index])
    elseif key == "slice" then
      -- 3.7 (design §5.3): a buffer voice's, off, then 1 to SLICES.max
      if not voice_uses_buffer(voice_idx) then return false end
      seq.set_step_attr(voice_idx, step, key, turned_optional(before, 0, 1, S.lib.slices.SLICES.max, d))
    elseif lock_param_name(key) then
      local raw_delta = opts.raw
      if raw_delta == nil then
        local spec = params:lookup_param(M.lock_param_id(voice_idx, key)).controlspec
        raw_delta = d * spec.quantum / (opts.fine and FINE_DIVISOR or 1)
      end
      seq.set_step_attr(voice_idx, step, key, turned_lock(voice_idx, step, key, raw_delta))
    else
      return false
    end
    return step_value(voice_idx, step, key) ~= before
  end

  -- The edit view ----------------------------------------------------------

  -- The rows for a voice and step: field_list rows ({label, selectable,
  -- section}, a field's param_id resolved), each field with its EDIT_ROWS
  -- entry as spec
  local function edit_rows(voice_idx, step)
    local rows, section = {}, nil
    local bookmarks = M.has_bookmarks(voice_idx)
    for _, spec in ipairs(EDIT_ROWS) do
      if spec.section then
        section = spec.section
        rows[#rows + 1] = {label = section == "step" and ("step " .. step) or section, selectable = false,
          section = section}
      elseif spec.chord then
        local notes = S.lib.sequencer.step_attr(voice_idx, step, "notes")
        local count = notes and #notes or 0
        for index = 1, math.max(count, 1) do
          rows[#rows + 1] = {label = note_spec(index).label, section = section, spec = note_spec(index)}
        end
        if count >= 1 and count < S.lib.sequencer.SEQ.max_step_notes then
          rows[#rows + 1] = {label = NOTE_ADD_SPEC.label, section = section, spec = NOTE_ADD_SPEC}
        end
      elseif (spec.row ~= "bookmark" or bookmarks) and (spec.row ~= "slice" or voice_uses_buffer(voice_idx)) then
        local param_id = spec.param_id or (spec.voice_param and voice_param_id(voice_idx, spec.voice_param))
        rows[#rows + 1] = {label = spec.label, section = section, param_id = param_id, spec = spec}
      end
    end
    return rows
  end

  -- The two places the edit view shows: SEQ's own (the selected voice at
  -- S.cursors.seq_step) and the step editor (its voice and step). Each
  -- keeps its cursor as an anchor, the row key it was put on and its index,
  -- so a row that comes or goes (bookmark) never moves it to another row
  local views = {
    page = {anchor = {row = SEQ_EDIT.first_key, index = 2}},
    editor = {anchor = {row = SEQ_EDIT.editor_first_key, index = 2}},
  }

  local function view_place(view)
    if view == views.editor then return editor.voice, editor.step end
    return S.selected_voice, cursor_step()
  end

  -- Run fn, a pattern replacement (a euclid fill, a clear, a randomize or
  -- its undo), as one of view's actions: for the step editor with replacing
  -- set around it, set back even when fn raises (the error is raised again)
  local function run_replacement(view, fn)
    if view ~= views.editor then return fn() end
    replacing = true
    local ran, problem = xpcall(fn, with_traceback)
    replacing = false
    if not ran then error(problem, 0) end
  end

  -- The view's rows and its cursor on them (the anchored row, or the
  -- nearest selectable one at or before the anchored index)
  local function sync_view(view)
    local rows = edit_rows(view_place(view))
    for index, row in ipairs(rows) do
      if row.spec and row.spec.row == view.anchor.row then return rows, index end
    end
    if view.anchor.row:match("^note%d?$") or view.anchor.row == "note_add" then
      -- a note row that is gone (its note removed, or a step with fewer
      -- notes): the last note row
      local last
      for index, row in ipairs(rows) do
        if row.spec and row.spec.attr == "notes" and not row.spec.add then last = index end
      end
      if last then return rows, last end
    end
    return rows, field_list.clamp(rows, view.anchor.index)
  end

  local function place_view(view, index)
    local rows = edit_rows(view_place(view))
    index = field_list.clamp(rows, index)
    view.anchor = {row = rows[index].spec.row, index = index}
  end

  local function move_view(view, d)
    local rows, cursor = sync_view(view)
    place_view(view, field_list.move(rows, cursor, d))
  end

  local function whole_text(value) return string.format("%d", math.floor(value + 0.5)) end

  -- 3.9 (6a): the letter row's text: the playing letter, "B>C" while C
  -- waits for the bar, and "B AABA" while an order is on (S.lib.pattern_
  -- letters: a letter never waits while an order is on)
  local function letter_text(voice_idx)
    local letters = S.lib.pattern_letters
    local current, waiting = letters.current(voice_idx), letters.waiting(voice_idx)
    if waiting then return current .. ">" .. waiting end
    local order, on = letters.order(voice_idx)
    if on then return current .. " " .. table.concat(order) end
    return current
  end

  -- A row's value as drawn ("" for the clear row)
  local function row_text(voice_idx, step, row)
    local spec = row.spec
    if spec.fill and params:get(row.param_id) ~= 1 then
      -- the latch off: held while a key holds fill (ruling 9)
      return S.lib.conditions.fill() and "held" or "off"
    end
    if spec.binary then return params:get(row.param_id) == 1 and "on" or "off" end
    if row.param_id then
      if spec.format == "%d" or spec.format == "%d%%" then
        return whole_text(params:get(row.param_id)) .. (spec.format == "%d%%" and "%" or "")
      end
      if spec.format then return string.format(spec.format, params:get(row.param_id)) end
      return (params:string(row.param_id):gsub("%s+$", ""))
    end
    if spec.row == "clear" then return "" end
    if spec.lane then
      local length = S.lib.lanes.length(voice_idx, spec.lane)
      return length and whole_text(length) or "-"
    end
    if spec.letter then return letter_text(voice_idx) end
    if spec.row == "euclid" then
      local fill = S.seq_euclid[voice_idx]
      if fill == nil then return "-" end
      return fill[1] .. "/" .. whole_text(voice_length(voice_idx)) .. " +" .. fill[2]
    end
    local SEQ = S.lib.sequencer.SEQ
    if spec.add then return "" end
    local value = step_value(voice_idx, step, spec.attr, spec.index)
    if spec.attr == "level" then return tostring(value) end
    if spec.attr == "prob" then return whole_text(value or SEQ.max_prob) .. "%" end
    if spec.attr == "ratchet" then return "x" .. whole_text(value or 1) end
    if VALUE_KEYS[spec.attr] then return value and whole_text(value) or "-" end
    if value == nil then return "off" end
    if spec.attr == "notes" then return (value > 0 and "+" or "") .. whole_text(value) end
    if spec.attr == "bookmark" or spec.attr == "slice" then return whole_text(value) end
    if spec.attr == "cond" then return value end
    return string.format(ATTR_FORMATS[spec.attr], value)
  end

  local function draw_edit_row(voice_idx, step, row, y, selected)
    if row.selectable == false then
      screen.level(SEQ_EDIT.section_level)
      screen.move(SEQ_EDIT.section_x, y)
      screen.text(row.label)
      return
    end
    screen.level(selected and SEQ_EDIT.selected_level or SEQ_EDIT.field_level)
    screen.move(SEQ_EDIT.field_x, y)
    screen.text(row.label)
    local text = row_text(voice_idx, step, row)
    if text == "" then return end
    local room = SEQ_EDIT.value_right - (SEQ_EDIT.field_x + screen.text_extents(row.label)) - SEQ_EDIT.value_gap
    screen.move(SEQ_EDIT.value_right, y)
    screen.text_right(fit_text(text, room))
  end

  -- The line under the header: the voice and step, and the voice's sixteen
  -- steps (past its length as dots, the playing one brighter, the step
  -- outlined)
  local function draw_edit_line(voice_idx, step)
    screen.level(SEQ_EDIT.line_level)
    screen.move(0, SEQ_EDIT.line_y)
    screen.text("v" .. voice_idx .. " step " .. step)
    local length = voice_length(voice_idx)
    local playing = S.lib.sequencer.sounding_step(voice_idx)
    local cells = {order = {}}
    for cell = 1, PATTERN_LENGTH do
      local x = SEQ_EDIT.strip_x + (cell - 1) * SEQ_EDIT.strip_spacing
      if cell > length then
        draw_dot(cells, x, SEQ_EDIT.strip_y)
      else
        draw_cell(cells, x, SEQ_EDIT.strip_y, S.patterns[voice_idx][cell], cell == playing, SEQ_EDIT.strip_cell)
      end
    end
    draw_cells(cells)
    screen.level(SEQ_PAGE.cursor_level)
    S.lib.ui_text.box(SEQ_EDIT.strip_x + (step - 1) * SEQ_EDIT.strip_spacing - 1, SEQ_EDIT.strip_y - 1,
      SEQ_EDIT.strip_cell + 2, SEQ_EDIT.strip_cell + 2)
  end

  local function draw_edit_view(view)
    local voice_idx, step = view_place(view)
    local rows, cursor = sync_view(view)
    draw_edit_line(voice_idx, step)
    field_list.draw(rows, cursor, {visible = SEQ_EDIT.visible, first_y = SEQ_EDIT.first_y,
      spacing = SEQ_EDIT.spacing, value_right = SEQ_EDIT.value_right},
      function(row, y, selected) draw_edit_row(voice_idx, step, row, y, selected) end)
  end

  -- The Euclidean fill (design 8.5) moved by hits and rotation steps from
  -- the voice's last (none: 0 hits, no rotation)
  local function turn_euclid(voice_idx, hits_d, rotation_d)
    local fill = S.seq_euclid[voice_idx] or {0, 0}
    local hits = util.clamp(fill[1] + hits_d, 0, voice_length(voice_idx))
    S.lib.sequencer.euclid(voice_idx, hits, fill[2] + rotation_d)
  end

  -- The entry of list d places from name's (clamped to the list), or nil
  -- where the turn moves nowhere
  local function turned_entry(list, name, d)
    for index, entry in ipairs(list) do
      if entry == name then
        local turned = util.clamp(index + d, 1, #list)
        return turned ~= index and list[turned] or nil
      end
    end
    return nil
  end

  -- E3 on view's row (ALT+E3: fine on a control row, the rotation on
  -- euclid; a whole-number row steps as E3 does). 3.9 (6a): mode and move
  -- A and B through the hand's choices (S.lib.lanes.choose_mode,
  -- choose_target), a lane's length from following ("-") up to 1 to
  -- PATTERN_LENGTH and below 1 back to following, the letter from the one
  -- waiting (else the one playing) through S.lib.pattern_letters.switch,
  -- which waits for the bar while the patterns play; a turn at a list's
  -- end chooses nothing
  local function turn_row(view, voice_idx, step, row, d)
    local spec = row.spec
    local lanes = S.lib.lanes
    if spec.mode then
      local modes = S.lib.sequencer.SEQ.modes
      local mode = turned_entry(modes, modes[params:get(row.param_id)], d)
      if mode then lanes.choose_mode(voice_idx, mode) end
    elseif spec.move then
      local options = lanes.options(spec.move)
      local target = turned_entry(options, options[params:get(row.param_id)], d)
      if target then lanes.choose_target(voice_idx, spec.move, target) end
    elseif spec.lane then
      lanes.set_length(voice_idx, spec.lane,
        turned_optional(lanes.length(voice_idx, spec.lane), 0, 1, PATTERN_LENGTH, d))
    elseif spec.letter then
      local letters = S.lib.pattern_letters
      local from = letters.waiting(voice_idx) or letters.current(voice_idx)
      local letter = turned_entry(letters.LETTERS, from, d)
      -- a switch made now is the view's own replacement (the step
      -- editor's stays open, design section 3); one waiting for the bar is
      -- the sequencer's, which closes it then
      if letter then run_replacement(view, function() letters.switch(voice_idx, letter) end) end
    elseif spec.row == "euclid" then
      run_replacement(view, function()
        if S.alt_held then turn_euclid(voice_idx, 0, d) else turn_euclid(voice_idx, d, 0) end
      end)
    elseif spec.binary then
      -- on with a turn up, off with a turn down, as VOICE's binary rows
      set_binary_param(row.param_id, d > 0 and 1 or 0)
    elseif row.param_id then
      enc_param_delta(3, row.param_id, d)
    elseif spec.attr == "notes" then
      local notes = S.lib.sequencer.step_attr(voice_idx, step, "notes")
      local count = notes and #notes or 0
      M.turn_step(voice_idx, step, "notes", d, {fine = S.alt_held, index = spec.add and count + 1 or spec.index})
      local after = S.lib.sequencer.step_attr(voice_idx, step, "notes")
      if spec.add and after and #after > count then
        -- the cursor moves to the note just added
        for index, row in ipairs(edit_rows(voice_idx, step)) do
          if row.spec == note_spec(#after) then place_view(view, index) end
        end
      else
        place_view(view, select(2, sync_view(view)))
      end
    elseif spec.attr then
      M.turn_step(voice_idx, step, spec.attr, d, {fine = S.alt_held})
    end
  end

  -- E2 the row, E3 its value; with ALT, E2 the step (SEQ's ALT+E2 goes
  -- through seq_alt_enc)
  local function edit_enc(view, n, d)
    if n == 2 then
      move_view(view, d)
    elseif n == 3 then
      local voice_idx, step = view_place(view)
      local rows, cursor = sync_view(view)
      turn_row(view, voice_idx, step, rows[cursor], d)
    end
  end

  -- K3: the step on or off; on the clear row, the pattern cleared; on the
  -- fill row, fill's latch toggled (3.7)
  local function edit_k3(view)
    local voice_idx, step = view_place(view)
    local rows, cursor = sync_view(view)
    local row = rows[cursor]
    if row.spec.fill then
      set_binary_param(row.param_id, params:get(row.param_id) == 1 and 0 or 1)
      return
    elseif row.spec.row == "clear" then
      run_replacement(view, function() clear_pattern(voice_idx) end)
    else
      toggle_pattern_step(voice_idx, step)
    end
    pattern_changed()
  end

  -- ALT+K2 held, the view's alt_hold: the row back to its default (a lock,
  -- a note, a step's gate or bookmark off, prob 100 %, one hit, the level
  -- 0, a param its default; 3.9: a value none, a lane following); euclid,
  -- clear and the letter keep everything
  local function reset_row(view)
    local voice_idx, step = view_place(view)
    local rows, cursor = sync_view(view)
    local row = rows[cursor]
    local spec = row.spec
    if spec.binary then
      set_binary_param(row.param_id, param_default(row.param_id))  -- echoes to a MIDI map (#519)
    elseif row.param_id then
      params:set(row.param_id, param_default(row.param_id))
    elseif spec.lane then
      S.lib.lanes.set_length(voice_idx, spec.lane, nil)
    elseif spec.attr == "level" then
      S.lib.sequencer.set_level(voice_idx, step, 0)
    elseif spec.attr == "notes" then
      -- a note row removes that note (the add row has nothing to reset)
      if spec.index then
        local notes = S.lib.sequencer.step_attr(voice_idx, step, "notes") or {}
        table.remove(notes, spec.index)
        S.lib.sequencer.set_step_attr(voice_idx, step, "notes", #notes > 0 and notes or nil)
        place_view(view, select(2, sync_view(view)))
      end
    elseif spec.attr then
      S.lib.sequencer.set_step_attr(voice_idx, step, spec.attr, nil)
    end
    pattern_changed()
  end

  -- Whether reset_row has a default to put the view's row back to: every
  -- row but euclid, clear, add note and the letter (#596: the held hint names the reset only
  -- where letting go resets; elsewhere it cancels the quick press)
  local function row_resets(view)
    local rows, cursor = sync_view(view)
    local row = rows[cursor]
    return row.param_id ~= nil or (row.spec.attr ~= nil and not row.spec.add) or row.spec.lane ~= nil
  end

  -- The note index the step editor's cursor is on (1 off the note rows and
  -- on the add row): what its arc ring turns (design 9.4)
  function M.editor_note_index()
    if editor == nil then return 1 end
    local rows, cursor = sync_view(views.editor)
    local spec = rows[cursor].spec
    return spec.attr == "notes" and spec.index or 1
  end

  -- The edit view's hints: k2_text is ALT+K2's (what letting go does) and
  -- k2_down whether it is held (K1 let go first: its hint alone)
  local function edit_hints(view, alt_held, k2_text, k2_down)
    if alt_held then return S.lib.ui_alt.join(k2_text, "K3:clr E2:step") end
    if k2_down then return S.lib.ui_alt.join(k2_text) end
    local rows, cursor = sync_view(view)
    local row = rows[cursor]
    if row.spec.row == "clear" then return "K2:back K3:clr" end
    if row.spec.fill then return "K2:back K3:fill" end
    return "K2:back K3:step E3:" .. (row.spec.hint or row.label)
  end

  -- The page --------------------------------------------------------------

  -- Whether SEQ shows its edit view (else the pattern view)
  local edit_open = false

  local function seq_record() return S.registry.pages[UI_PAGES.index.SEQ] end

  local function redraw_seq()
    if edit_open then draw_edit_view(views.page) else redraw_pattern_view() end
  end

  -- K2's word in the pattern view's hint, by the play state
  -- (S.lib.sequencer.play_state): a press while a start waits takes it
  -- back (#876)
  local SEQ_K2_HINTS = {stopped = "play", armed = "cancel", playing = "stop"}

  -- The hint row (redraw() draws it after the page). K1 let go while
  -- ALT+K2 is down: K2's hint alone, since its release still acts
  local function seq_hints(alt_held)
    local record = seq_record()
    if edit_open then
      return edit_hints(views.page, alt_held, S.lib.ui_alt.k2_hint(record), S.lib.ui_alt.k2_held())
    end
    if alt_held then return S.lib.ui_alt.join(S.lib.ui_alt.k2_hint(record), "K3:clr E3:bpm") end
    if S.lib.ui_alt.k2_held() then return S.lib.ui_alt.join(S.lib.ui_alt.k2_hint(record)) end
    return "K2:" .. SEQ_K2_HINTS[S.lib.sequencer.play_state()] .. " K3:step E3:level"
  end

  local function seq_enc(n, d)
    if edit_open then return edit_enc(views.page, n, d) end
    if n == 2 then
      S.lib.ui_cursors.move("seq_step", d)
    elseif n == 3 then
      local voice_idx, step = S.selected_voice, cursor_step()
      if not S.patterns[voice_idx] then return end
      S.lib.sequencer.set_level(voice_idx, step, util.clamp(S.patterns[voice_idx][step] + d, 0, MAX_STEP_LEVEL))
    end
  end

  -- ALT+E2: another voice's row (the selected voice, as on MAIN), in the
  -- edit view the step; ALT+E3: the tempo (a number param, so whole BPM:
  -- patterns are not params and have nothing to adjust finely), in the
  -- edit view not handled here (seq_enc's E3 reads ALT: fine, rotation)
  local function seq_alt_enc(n, d)
    if n == 2 then
      if edit_open then S.lib.ui_cursors.move("seq_step", d) else S.lib.ui_keys.select_voice_by(d) end
      return true
    elseif n == 3 and not edit_open then
      enc_param_delta(n, "tempo", d)
      return true
    end
    return false
  end

  local function seq_key(n)
    if edit_open then
      if n == 2 then edit_open = false elseif n == 3 then edit_k3(views.page) end
      return
    end
    if n == 2 then
      pattern_toggle()
    elseif n == 3 then
      toggle_pattern_step(S.selected_voice, cursor_step())
      pattern_changed()
    end
  end

  -- What ALT+K2 randomizes (S.lib.ui_alt.k2_up), in both views: the
  -- selected voice's pattern, levels only (lock covers params, not
  -- patterns, so never "locked")
  local function pattern_spec(voice_idx)
    return {page = UI_PAGES.index.SEQ, section = "pattern", voice = voice_idx, pattern = voice_idx}
  end

  local function seq_randomize_section()
    return pattern_spec(S.selected_voice)
  end

  -- ALT+K2 acts on release (seq_alt_key_release): its press time is the
  -- dispatcher's (S.key_press_at). ALT+K3 clears the selected voice's pattern
  local function seq_alt_key(n)
    if n == 3 then
      clear_pattern(S.selected_voice)
      pattern_changed()
    end
  end

  -- ALT+K2 released: a quick press undoes or randomizes the pattern (the
  -- grid follows); one held past the hold time runs seq_alt_hold
  local function seq_alt_key_release(n)
    if n == 2 then
      S.lib.ui_alt.k2_up(seq_record())
      pattern_changed()
    end
  end

  -- ALT+K2 held: the pattern view opens the edit view (Question 12); the
  -- edit view resets the cursor's row. The hint names it (alt_hold_hint):
  -- cancel on a row with nothing to reset
  local function seq_alt_hold()
    if edit_open then reset_row(views.page) else edit_open = true end
  end

  local function seq_alt_hold_hint()
    if not edit_open then return "edit" end
    return row_resets(views.page) and "reset" or "cancel"
  end

  -- The tempo replaces the header's indicators (the play mark stays)
  local function seq_header_status()
    return string.format("%d bpm", math.floor(params:get("tempo") + 0.5))
  end

  -- The arc button plays and stops the patterns (design §7)
  local function seq_arc_button()
    pattern_toggle()
  end

  -- The step editor -------------------------------------------------------

  -- What its ALT+K2 does, through S.lib.ui_alt's k2_up (a quick
  -- press randomizes the editor's voice's pattern or undoes it, a hold
  -- resets the row), as SEQ's record does
  local editor_alt = {
    randomize_section = function() return pattern_spec(editor.voice) end,
    alt_hold = function() reset_row(views.editor) end,
  }

  local editor_owner

  -- How long ALT+K2 has been down on the editor, or nil: up, forgotten (a
  -- second open, the norns menu, an owner pushed over it), or never its (a
  -- plain K2 closes the editor at the press, so a K2 it holds is an ALT+K2)
  local function editor_k2_held()
    return S.lib.ui_modal.held_seconds(editor_owner, 2)
  end

  -- ALT+E2 its step; E2 and E3 as the edit view's
  local function editor_enc(n, d)
    if editor == nil then return end
    if n == 2 and S.alt_held then
      editor.step = util.clamp(editor.step + d, 1, PATTERN_LENGTH)
      grid_redraw()  -- 3.9 (3c): the grid's step view shows the editor's step
    else
      edit_enc(views.editor, n, d)
    end
  end

  -- K2 closes the editor (the page shows again), K3 the step on or off (on
  -- the clear row, clears); ALT+K2 on release, ALT+K3 clears the editor's
  -- voice's pattern
  local function editor_key(n, z)
    if editor == nil then return end
    if n == 2 then
      if z == 1 and S.alt_held then
        -- ALT+K2 down: nothing (the modal keeps its time), so it does not
        -- close the editor; its release acts
      elseif z == 1 then
        M.close_step_editor(editor.port)
      else
        local held = editor_k2_held()
        if held then
          run_replacement(views.editor, function() S.lib.ui_alt.k2_up(editor_alt, held) end)
          pattern_changed()
        end
      end
    elseif n == 3 and z == 1 then
      if S.alt_held then
        local voice_idx = editor.voice
        run_replacement(views.editor, function() clear_pattern(voice_idx) end)
        pattern_changed()
      else
        edit_k3(views.editor)
      end
    end
  end

  -- The editor's ALT+K2 hint: reset once held ALT_HOLD_SECONDS (cancel on
  -- a row with nothing to reset), else the quick press's (rand or undo).
  -- The owner animates while ALT+K2 is held (#592), so the frame clock
  -- draws the change at the hold time
  local function editor_k2_text()
    local held = editor_k2_held()
    if held and held >= ALT_HOLD_SECONDS then
      return row_resets(views.editor) and "K2:reset" or "K2:cancel"
    end
    return S.lib.ui_alt.k2_hint(editor_alt)
  end

  -- The frame clock draws every frame while it is true (lib/ui/frame.lua):
  -- while ALT+K2 is held on the editor (its hint turns at the hold time) or
  -- the patterns play (its strip's playhead moves), over any page
  local function editor_animates()
    return editor ~= nil and (editor_k2_held() ~= nil or S.pattern_playing)
  end

  -- The norns menu takes every key while it is open, so an ALT+K2 release
  -- made there never reaches the editor: the menu's opening forgets the
  -- modal's presses (forget_held_keys), or the owner would animate and its
  -- hint stay K2:reset until it closed. SEQ's own view reads
  -- S.lib.ui_alt.k2_held(), whose press marks the opening forgets too

  editor_owner = {
    -- STEP in the header while it is on top (#901); close as K2, for the
    -- port that opened it (#899)
    name = "STEP",
    close = function() if editor then M.close_step_editor(editor.port) end end,
    draw = function() if editor then draw_edit_view(views.editor) end end,
    hints = function(alt_held)
      if editor == nil then return "" end
      return edit_hints(views.editor, alt_held, editor_k2_text(), editor_k2_held() ~= nil)
    end,
    enc = editor_enc,
    key = editor_key,
    animates = editor_animates,
  }
  -- lib/arc/seq.lua sets its ring fields (arc_delta, arc_redraw)
  M.step_editor_owner = editor_owner

  -- Open the step editor (design 8.7) for voice's step, from grid port:
  -- the edit view pushed as a modal owner, so it shows over any page and
  -- takes E2, E3, K2, K3 and the arc. A second open replaces the first
  -- (another port's included). Every ring's carried ticks are forgotten,
  -- as at a page change. Returns true, or false (opening nothing) for a
  -- voice or step out of range
  function M.open_step_editor(voice_idx, step, port)
    if not valid_place(voice_idx, step) then return false end
    if editor then S.lib.ui_modal.pop(editor_owner) end
    editor = {voice = voice_idx, step = step, port = port}
    forget_arc_ticks()
    S.lib.ui_modal.push(editor_owner)
    return true
  end

  -- Close the step editor port opened (an editor another port opened
  -- since stays): the page shows again
  function M.close_step_editor(port)
    if editor == nil or editor.port ~= port then return end
    S.lib.grid_core.end_step_view(port)  -- 3.9 (3c): the grid's step view ends with it
    editor = nil
    forget_arc_ticks()
    S.lib.ui_modal.pop(editor_owner)
    grid_redraw()  -- 3.9 (3c): and the grids no longer show it
  end

  -- {voice, step, port} of the open step editor (a copy), or nil
  function M.step_editor()
    if editor == nil then return nil end
    return {voice = editor.voice, step = editor.step, port = editor.port}
  end

  -- Whether an action of the open step editor is running a pattern
  -- replacement now (its euclid, clear, ALT+K3, ALT+K2's randomize or
  -- undo; ruling 71): the grids keep the editor open through those and
  -- close it at any other replacement. False with no editor open
  function M.step_editor_replacing()
    return editor ~= nil and replacing
  end

  -- The editor is open exactly while its owner is the modal one
  S.register_invariant("step editor", function()
    local pushed = S.lib.ui_modal.top() == editor_owner
    if (editor ~= nil) ~= pushed then
      return "the step editor is " .. (editor and "open" or "closed") .. " but its owner is "
        .. (pushed and "" or "not ") .. "pushed"
    end
  end)

  -- Layout states ---------------------------------------------------------

  -- Extra states for the layout tests and the page renders
  local function show_cursor(voice_idx, step)
    return function()
      S.lib.ui_keys.select_voice_by(voice_idx - S.selected_voice)
      S.cursors.seq_step = step
    end
  end

  -- Every row of a voice's step at its widest value, its slot holding audio
  -- (so its bookmarks are set) or not
  local function widest_values(voice_idx, step, bookmarks)
    local seq = S.lib.sequencer
    local SEQ = seq.SEQ
    local function set(name, value) params:set(voice_param_id(voice_idx, name), value) end
    if bookmarks then
      S.buffers[1].seconds = S.performance.buffer_seconds
      set("source", S.constants.SOURCE_SYNTH + 1)
    end
    set("seq_division", 2)               -- 1/16t
    set("seq_swing", SEQ.swing[2])
    set("seq_gate_length", SEQ.gate_steps[2])
    set("seq_gate_release", SEQ.gate_release[2])
    set("seq_direction", SEQ.ping_pong)  -- "ping-pong"
    set("seq_misstep", SEQ.max_misstep)
    seq.euclid(voice_idx, PATTERN_LENGTH, PATTERN_LENGTH - 1)
    seq.set_step_attr(voice_idx, step, "cond", "!first")
    if voice_uses_buffer(voice_idx) then seq.set_step_attr(voice_idx, step, "slice", S.lib.slices.SLICES.max) end
    S.lib.conditions.hold_fill("layout", true)  -- the fill row's "held"
    seq.set_step_attr(voice_idx, step, "prob", SEQ.max_prob)
    seq.set_step_attr(voice_idx, step, "ratchet", SEQ.max_ratchet)
    seq.set_step_attr(voice_idx, step, "gate", SEQ.gate_steps[2])
    seq.set_step_attr(voice_idx, step, "notes", {-SEQ.max_degree})
    seq.set_step_attr(voice_idx, step, "pos", 0.88)  -- "0.88": no narrow 1 in it
    seq.set_step_attr(voice_idx, step, "pitch", 4)
    seq.set_step_attr(voice_idx, step, "size", 0.5)
    -- 3.9 (6a): the floor's "100 %", both targets position (by name), every
    -- lane at 16, an order of eight of the widest letters, both values 15
    set("seq_gate_floor", SEQ.gate_floor[2])
    for _, lane in ipairs({"a", "b"}) do
      for index, name in ipairs(S.lib.lanes.options(lane)) do
        if name == "position" then set(S.lib.lanes.MOVE.param[lane], index) end
      end
    end
    for _, lane in ipairs(S.lib.lanes.LANES) do S.lib.lanes.set_length(voice_idx, lane, PATTERN_LENGTH) end
    S.lib.pattern_letters.set_order(voice_idx, {"A", "B", "D", "A", "B", "D", "A", "B"})
    seq.set_step_attr(voice_idx, step, "va", MAX_STEP_LEVEL)
    seq.set_step_attr(voice_idx, step, "vb", MAX_STEP_LEVEL)
    params:set("seq_chain_from", S.constants.NUM_SCENES)
    params:set("seq_chain_scenes", S.constants.NUM_SCENES)
    params:set("seq_chain_bars", SEQ.max_chain_bars)
    for _, move in ipairs({"next", "previous", "random"}) do params:set("seq_chain_" .. move, SEQ.max_chance) end
    params:set("quantize_actions", 2)    -- beat
  end

  -- The cursors of the windows that draw every one of rows: each window
  -- starts at the row after the last one drawn (the cursor its second row,
  -- field_list.first_visible), or a row early where that second row is a
  -- section's label, which takes no cursor (3.9, 6a: so no row is skipped)
  local function window_cursors(rows)
    local cursors, drawn = {}, 0
    while drawn < #rows do
      local cursor = field_list.clamp(rows, drawn + 2)
      cursors[#cursors + 1] = cursor
      drawn = math.min(field_list.first_visible(rows, cursor, SEQ_EDIT.visible) + SEQ_EDIT.visible - 1, #rows)
    end
    return cursors
  end

  -- The edit view on voice_idx's step, its cursor so that the view shows
  -- its window'th window of rows (window_cursors; the last rows past the last)
  local function edit_state(voice_idx, step, bookmarks, window)
    return {
      name = string.format("edit view v%d step %d%s rows %d", voice_idx, step, bookmarks and " bookmarks" or "", window),
      setup = function()
        show_cursor(voice_idx, step)()
        widest_values(voice_idx, step, bookmarks)
        edit_open = true
        local cursors = window_cursors(edit_rows(voice_idx, step))
        place_view(views.page, cursors[math.min(window, #cursors)])
      end,
    }
  end

  -- The sequencer's SEQ.max_step_notes (it is included after this module;
  -- a test compares the two): a full chord has no add row
  M.WIDEST_CHORD_ROWS = 8

  -- How many windows of SEQ_EDIT.visible rows the edit view's rows fill when
  -- the chord has note_rows rows (its notes and the add row): a layout state
  -- for each, so every row is drawn (window_cursors, on the rows' shape:
  -- where the section labels fall). bookmarks: a buffer voice with set
  -- bookmarks, whose bookmark and slice rows show (a synth voice has neither)
  local function edit_windows(note_rows, bookmarks)
    local rows = {}
    for _, spec in ipairs(EDIT_ROWS) do
      if spec.section then
        rows[#rows + 1] = {selectable = false}
      elseif spec.chord then
        for _ = 1, note_rows do rows[#rows + 1] = {} end
      elseif bookmarks or (spec.row ~= "bookmark" and spec.row ~= "slice") then
        rows[#rows + 1] = {}
      end
    end
    return #window_cursors(rows)
  end

  -- A step with the most notes, every one at its widest (-14)
  local function eight_notes(voice_idx, step)
    local SEQ = S.lib.sequencer.SEQ
    local notes = {}
    for index = 1, SEQ.max_step_notes do notes[index] = -SEQ.max_degree end
    S.lib.sequencer.set_step_attr(voice_idx, step, "notes", notes)
  end

  -- #921's status line: a step output that fails at its first hit (a
  -- registered one with a long name, or Strata's targets output made to
  -- fail), its maiden line kept off the test run's output
  local function failing_output(name)
    local record
    for _, output in ipairs(S.registry.step_outputs) do
      if output.name == name then record = output end
    end
    local function fail() error("layout state") end
    if not record then
      record = {name = name, play = fail}
      S.register_step_output(record)
    end
    record.available = nil
    record.play = fail
  end
  local function quietly(fn)
    local real_print = print
    print = function() end
    fn()
    print = real_print
  end
  -- the chain on S16 at 16 bars (its widest), just started
  local function chain_on_s16()
    S.lib.sequencer.set_level(1, 1, MAX_STEP_LEVEL)
    capture_scene(S.constants.NUM_SCENES)
    params:set("seq_chain_from", S.constants.NUM_SCENES)
    params:set("seq_chain_scenes", 1)
    params:set("seq_chain_bars", S.lib.sequencer.SEQ.max_chain_bars)
    params:set("seq_chain", 1)
  end

  local layout_states = {
    {name = "cursor-v1-s1", setup = show_cursor(1, 1)},
    {name = "cursor-v1-s16", setup = show_cursor(1, PATTERN_LENGTH)},
    {name = "cursor-v7-s1", setup = show_cursor(NUM_VOICES, 1)},
    {name = "cursor-v7-s16", setup = show_cursor(NUM_VOICES, PATTERN_LENGTH)},
    {name = "levels-playing", setup = function(context)
      for voice_idx = 1, NUM_VOICES do
        local steps = {}
        for step = 1, PATTERN_LENGTH do
          steps[step] = (voice_idx + step) % 3 == 0 and (voice_idx * step) % (MAX_STEP_LEVEL + 1) or 0
        end
        S.lib.sequencer.replace_pattern(voice_idx, steps)
      end
      pattern_toggle()
      context.clock.run_for(0.5)
    end},
    {name = "tempo-300", setup = function()
      params:set("tempo", 300)
      pattern_toggle()
    end},
    -- #876: a start waits for the bar, K2:cancel in the hint
    {name = "start waits for the bar", setup = function()
      params:set("quantize_actions", 3)  -- bar
      pattern_toggle()
    end},
    -- 3.4: short voices, gated voices one under another, and their own
    -- playheads at three divisions
    {name = "short-gated-playing", setup = function(context)
      for voice_idx = 1, NUM_VOICES do
        params:set(voice_param_id(voice_idx, "seq_length"), voice_idx * 2)
        params:set(voice_param_id(voice_idx, "seq_division"), 2 + voice_idx % 3)
        if voice_idx <= 3 then params:set(voice_param_id(voice_idx, "seq_gate"), S.lib.sequencer.SEQ.gate_on) end
        for step = 1, PATTERN_LENGTH do
          S.lib.sequencer.set_level(voice_idx, step, (voice_idx + step) % 4 == 0 and 12 or 0)
        end
      end
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      pattern_toggle()
      context.clock.run_for(1.3)
    end},
    -- 3.7: the fill mark on voice 7's row (the last), gated, its G beside it
    {name = "fill on, gated, playing", setup = function(context)
      for voice_idx = 1, NUM_VOICES do
        params:set(voice_param_id(voice_idx, "seq_gate"), S.lib.sequencer.SEQ.gate_on)
        for step = 1, PATTERN_LENGTH do
          S.lib.sequencer.set_level(voice_idx, step, (voice_idx + step) % 3 == 0 and 9 or 0)
        end
      end
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      params:set("seq_fill", 1)
      pattern_toggle()
      context.clock.run_for(0.4)
    end},
    -- #735: fill held by a key on voice 1's row (ungated), the cursor on
    -- step 16, the mark between the cursor and the +
    {name = "fill held, ungated", setup = function()
      show_cursor(1, PATTERN_LENGTH)()
      params:set(voice_param_id(1, "seq_gate"), 1)  -- 3.9: accent, no mark
      S.lib.conditions.hold_fill("layout", true)
    end},
    -- 3.9 (grid sequencer 1b): each step mode's mark, accent none, P, G and
    -- M, voice 3 (move) selected with fill held, so the f stands before the M
    {name = "the four step modes, fill before the M", setup = function()
      for voice_idx = 1, NUM_VOICES do
        params:set(voice_param_id(voice_idx, "seq_gate"), (voice_idx - 1) % #S.lib.sequencer.SEQ.modes + 1)
      end
      show_cursor(3, PATTERN_LENGTH)()
      S.lib.conditions.hold_fill("layout", true)
    end},
    -- #921: the status line, each mark at its widest, then all three
    {name = "chain on S16 at 16 bars", setup = function()
      chain_on_s16()
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      pattern_toggle()
    end},
    {name = "chain with no scene to link", setup = function()
      params:set("seq_chain", 1)
      pattern_toggle()
    end},
    {name = "division reset armed", setup = function(context)
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      pattern_toggle()
      context.clock.run_for(0.3)
      params:set("seq_division_reset", 1)
    end},
    {name = "a step output with a long name failed", setup = function()
      S.lib.sequencer.set_level(1, 1, MAX_STEP_LEVEL)
      failing_output("an output with a very long name")
      quietly(pattern_toggle)
    end},
    {name = "chain, reset and a failed output at once", setup = function(context)
      chain_on_s16()
      failing_output("targets")
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      quietly(pattern_toggle)
      params:set("seq_division_reset", 1)
    end},
    -- the widest real combinations of the chain's other marks (#921 review):
    -- no scene to link, and the chain switched on before its first link
    {name = "chain with no scene, reset and a failed output", setup = function()
      S.lib.sequencer.set_level(1, 1, MAX_STEP_LEVEL)
      failing_output("targets")
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      params:set("seq_chain", 1)
      quietly(pattern_toggle)
      params:set("seq_division_reset", 1)
    end},
    {name = "chain before its first link, reset and a failed output", setup = function(context)
      chain_on_s16()
      params:set("seq_chain", 0)
      failing_output("targets")
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      quietly(pattern_toggle)
      context.clock.run_for(0.3)
      params:set("seq_chain", 1)
      params:set("seq_division_reset", 1)
    end},
    -- the pattern view's widest ALT hint: K2:edit K3:clr E3:bpm
    {name = "pattern view, ALT+K2 held: K2:edit", setup = function(context)
      key(1, 1); key(2, 1)
      context.clock.run_for(ALT_HOLD_SECONDS)
    end},
    -- the edit view's: K2:reset K3:clr E2:step
    {name = "ALT+K2 held past the hold time", setup = function(context)
      edit_open = true
      key(1, 1); key(2, 1)
      context.clock.run_for(ALT_HOLD_SECONDS)
    end},
    -- the step editor over SEQ, on voice 7's last step
    {name = "step editor v7 step 16", setup = function()
      widest_values(NUM_VOICES, PATTERN_LENGTH, true)
      M.open_step_editor(NUM_VOICES, PATTERN_LENGTH, 1)
    end},
    -- 3.9 (6a): a letter waiting for the bar (A>B), the cursor on its row
    {name = "edit view, a letter waiting", setup = function()
      show_cursor(NUM_VOICES, PATTERN_LENGTH)()
      edit_open = true
      pattern_toggle()
      S.lib.pattern_letters.switch(NUM_VOICES, "B")
      for index, row in ipairs(edit_rows(NUM_VOICES, PATTERN_LENGTH)) do
        if row.spec and row.spec.row == "letter" then place_view(views.page, index) end
      end
    end},
    -- 3.5: a three-note step in the step editor, on its add row
    {name = "a step with three notes", setup = function()
      widest_values(NUM_VOICES, PATTERN_LENGTH, true)
      S.lib.sequencer.set_step_attr(NUM_VOICES, PATTERN_LENGTH, "notes", {-14, 4, 12})
      M.open_step_editor(NUM_VOICES, PATTERN_LENGTH, 1)
      for index, row in ipairs(edit_rows(NUM_VOICES, PATTERN_LENGTH)) do
        if row.spec and row.spec.row == "note_add" then place_view(views.editor, index) end
      end
    end},
    -- 3.5: a step with eight notes in the step editor, on its last note row
    {name = "a step with eight notes", setup = function()
      widest_values(NUM_VOICES, PATTERN_LENGTH, true)
      eight_notes(NUM_VOICES, PATTERN_LENGTH)
      M.open_step_editor(NUM_VOICES, PATTERN_LENGTH, 1)
      for index, row in ipairs(edit_rows(NUM_VOICES, PATTERN_LENGTH)) do
        if row.spec and row.spec.row == "note8" then place_view(views.editor, index) end
      end
    end},
  }
  -- the edit view with eight notes, every window of its rows
  for window = 1, edit_windows(M.WIDEST_CHORD_ROWS, true) do  -- widest_values: a buffer voice
    table.insert(layout_states, {
      name = "edit view eight notes rows " .. window,
      setup = function()
        show_cursor(NUM_VOICES, PATTERN_LENGTH)()
        widest_values(NUM_VOICES, PATTERN_LENGTH, true)
        eight_notes(NUM_VOICES, PATTERN_LENGTH)
        edit_open = true
        local cursors = window_cursors(edit_rows(NUM_VOICES, PATTERN_LENGTH))
        place_view(views.page, cursors[math.min(window, #cursors)])
      end,
    })
  end
  -- the edit view with every row at its widest value, on voices 1 and 7
  -- at step 16, with and without bookmarks, five windows each
  for _, voice_idx in ipairs({1, NUM_VOICES}) do
    for _, bookmarks in ipairs({false, true}) do
      for window = 1, edit_windows(2, bookmarks) do  -- widest_values: one note and the add row
        table.insert(layout_states, edit_state(voice_idx, PATTERN_LENGTH, bookmarks, window))
      end
    end
  end

  -- The page's record, at SEQ's place in UI_PAGES: enc, key and redraw in
  -- strata.lua dispatch through S.registry.pages[S.ui_page]. Its arc fields
  -- are lib/arc/seq.lua's
  S.registry.pages[UI_PAGES.index.SEQ] = {name = "SEQ", draw = redraw_seq, hints = seq_hints,
    enc = seq_enc, key = seq_key, alt_enc = seq_alt_enc, alt_key = seq_alt_key,
    alt_key_release = seq_alt_key_release, randomize_section = seq_randomize_section,
    alt_hold = seq_alt_hold, alt_hold_hint = seq_alt_hold_hint, header_status = seq_header_status,
    animates = function() return S.pattern_playing or S.lib.ui_alt.k2_held() end, arc_button = seq_arc_button,
    layout_states = layout_states}

  return M
end
