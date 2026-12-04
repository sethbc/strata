-- The rig drives the same VOICE picker, name editor and undo keys as a player.
local probe = {}
rig.preset_probe = probe
local S = rig.state()
local library = S.lib.voice_presets

function probe.library()
  local entries = {}
  for i=1,library.VOICE_PRESETS.slots do
    local preset = library.preset(i)
    entries[i] = preset or false
  end
  return entries
end

-- Only pages whose visible selection we can put back after matron reloads.
function probe.check_restart()
  assert(rig.page()=="MAIN" or rig.page()=="VOICE", "return to MAIN or VOICE before the restart")
  assert(params:get("seq_fill")==0, "release the performance fill before the restart")
  for i=1,S.constants.NUM_GESTURES do
    local state = S.lib.gestures.state(i)
    assert(state=="empty" or state=="stopped", "gesture "..i.." needs its live transport")
  end
  for i,b in ipairs(S.buffers) do
    local status = S.lib.buffers.status(i)
    local stable = status=="empty" or status=="missing" or
      (status=="loaded" and not b.take_unsaved and b.path and util.file_exists(b.path))
    assert(stable and not b.restoring and not b.awaiting_zero and not b.checking_from
        and not S.lib.buffers.start_reload_clocks[i] and not S.lib.buffers.saving(i),
      "buffer "..i.." needs its live audio or an outstanding operation")
  end
end

function probe.ui()
  local _, cursor = S.lib.pages_voice.sync_cursor()
  local slots = {}
  for i,b in ipairs(S.buffers) do
    slots[i] = {status=S.lib.buffers.status(i), path=b.path or b.missing_path or "", seconds=b.seconds}
  end
  return {page=rig.page(), voice=S.selected_voice, cursor=cursor, main=S.main_field,
      scene=S.cursors.scene, step=S.cursors.seq_step, slots=slots}
end

function probe.prepare(hz, start)
  rig.stop_all()
  S.selected_voice = 1
  assert(rig.goto_page("VOICE"))
  params:set("v1_type", assert(S.lib.types.record("wave")).index)
  -- Reset the whole voice through ordinary parameter actions. Its previous
  -- filter, crossmod or sequence gate must not mute the reference sound.
  for _,p in ipairs(params.params) do
    if p.id and p.id:match("^v1_") and p.set_default and p.t~=params.tTRIGGER
        and p.id~="v1_type" and p.id~="v1_source" then p:set_default() end
  end
  params:set("v1_source", 1)
  for id,value in pairs({v1_freq=hz, v1_amp=0.4, v1_pan=0, v1_morph=0, v1_morphDepth=0,
      v1_detune=0, v1_attack=0.05, v1_release=0.1, v1_pan_wander=0, v1_mute=0, v1_dry=1, v1_filter_mix=0, drift_amount=0, filter_mix=0, delay_mix=0, reverb_mix=0}) do
    params:set(id, value)
  end
  if start then toggle_voice(1) end
end

local function open_slot(slot)
  assert(rig.goto_page("VOICE") and S.selected_voice == 1)
  local rows = S.lib.pages_voice.sync_cursor()
  enc(2, -#rows)
  for _=1,#rows do
    local current, cursor = S.lib.pages_voice.sync_cursor()
    if current[cursor].kind == S.lib.ui_voice_rows.PRESET_KIND then break end
    enc(2, 1)
  end
  rig.press(3)
  assert(S.lib.ui_voice_picker.is_open(), "K3 did not open the picker")
  local length = #S.voices - 1 + library.VOICE_PRESETS.slots
  enc(2, -length)
  for _=2,#S.voices - 1 + slot do enc(2, 1) end
  local layout = S.lib.ui_voice_picker.VOICE_PICKER
  for _,text in ipairs(rig.drawing("VOICE", "preset-list").texts) do
    if text.x == 0 and text.y >= layout.first_y and text.level == layout.levels.selected
        and text.y < layout.first_y + layout.spacing * layout.visible then return text.text end
  end
  error("selected picker row was not drawn")
end

function probe.save(slot, name)
  assert(library.preset(slot) == nil, "chosen slot became occupied")
  local empty = open_slot(slot)
  assert(empty == string.format("%02d --", slot), "wrong or occupied picker row")
  rig.alt_press(3)
  local te = require "textentry"
  assert(key == te.key and te.txt == "", "name entry did not take the keys")
  local entry = te.heading
  assert(entry == string.format("preset %02d name",slot), "wrong name entry")
  -- Move to the character row, turn to each glyph and enter it with K3.
  enc(3,-1)
  for i=1,#name do
    enc(2,(name:byte(i)-37-te.pos)%95)
    rig.press(3)
  end
  local typed = te.txt
  assert(typed == name, "name entry text differs")
  enc(3,1); enc(2,1); rig.press(3)
  local preset = library.preset(slot)
  return {empty=empty, entry=entry, typed=typed, saved=preset and preset.name or "",
      stored_sound=library.capture(1)}
end

function probe.list(slot)
  return open_slot(slot)
end

function probe.snapshot()
  return {voice=S.selected_voice, active=S.voices[1].active, source=params:get("v1_source"),
      name=library.loaded_name(1) or "", sound=library.capture(1)}
end

function probe.apply(undo)
  local at, pre_load
  if undo then
    rig.press(2) -- the picker stays open after a load; back to VOICE
    assert(rig.page() == "VOICE" and not S.lib.ui_voice_picker.is_open())
    rig.alt_press(2)
    at = util.time() -- include the release that commits undo
  else
    pre_load = probe.snapshot() -- the active voice can drift throughout the earlier WAV
    at = util.time() -- bracket the press that commits the load
    rig.press(3)
  end
  return {at=at, pre_load=pre_load, state=probe.snapshot()}
end
