-- lib/constants.lua
-- The script's constants and fixed tables, as a plain table (the one module
-- that is not a constructor). strata.lua runs
-- `S.constants = include("lib/constants")`, and each module aliases the
-- names it uses as locals. lib/ui/frame.lua adds the frame and draw state
-- to UI_PAGES at run time

local NUM_VOICES = 7
local NUM_SCENES = 16  -- Scene slots, in two banks of SCENE_BANK_SIZE (3.4)
local PATTERN_LENGTH = 16
local SCENE_DATA_VERSION = 10  -- Scene file format version (written into scenes.data; 10 since 3.8: a voice holds its type)
-- The oldest format each data file loads (3.7, design decision 21): a file
-- from its floor to the build's version loads, its missing fields filled
-- from the defaults; an older one is set aside as a backup, never converted
local SCENE_FORMAT_FLOOR = 10  -- scenes.data: files of 3.5-3.7 and the groundwork's 9 are set aside
local BUFFER_FORMAT_FLOOR = 2  -- buffers.data: 3.3's version
-- The Pulse voice's res rises with resonance (3.3, #314): the engine plays
-- the filter's rq as mirror - res (StrataVoiceDefs.sc), so 0.1-1 maps onto
-- 1-0.1, on the param's 0.01 grid
local PULSE_RES = {mirror = 1.1}
local NUM_MOD_SLOTS = 3       -- Cross-modulation slots per voice
local E1_TICKS_PER_PAGE = 4  -- E1 encoder sensitivity (norns.enc.sens)
local MAX_STEP_LEVEL = 15     -- Pattern step levels are 0 (off) to 15; level / 15 = retrigger velocity
local NUM_BUFFERS = 8         -- Sample buffer slots (engine numBuffers)
local STANDARD_BUFFER_SECONDS = 16  -- Length of each buffer slot on the standard tier (engine standardBufferSeconds)
local BUFFER_DATA_VERSION = 3 -- buffers.data's format version (3.7's 3: a take's settings)
local NUM_LFOS = 6            -- Global LFOs (lib/lfos.lua; engine numFastLfos)
local NUM_BOOKMARKS = 4       -- Bookmarks per voice (3.3)
local NORNS_SAMPLE_RATE = 48000  -- norns' server rate (JACK, scsynth), the one copy (#516): a slot's frames, a file's seconds in it

-- Record sources (3.3's record_source option order): the live input, the
-- master before and after its effects, then each voice
local RECORD_SOURCES = {"input", "pre-master", "post-master"}
for voice = 1, NUM_VOICES do
  RECORD_SOURCES[#RECORD_SOURCES + 1] = "voice " .. voice
end
-- Synced recording: bars of beats_per_bar beats, started lead_seconds early
local RECORD_SYNC = {beats_per_bar = 4, lead_seconds = 0.25}
local FILES = {restart_seconds = 0.3}       -- lib/files.lua
local WAVEFORMS = {refresh_seconds = 2}   -- lib/waveforms.lua (the engine's peakWriteSeconds, #523)
local PLAYHEADS = {update_hz = 15}          -- lib/playheads.lua
-- The arc scrub's friction glide (lib/positions.lua): ring 1 idle for
-- release_seconds starts a glide at the speed over the last window_seconds,
-- which decays with tau = max_glide_seconds x (1 - friction) and ends below
-- stop_rate (loop fractions a second)
local SCRUB = {release_seconds = 0.08, window_seconds = 0.1, max_glide_seconds = 4, stop_rate = 0.001}

-- The standard performance tier's values. S.performance starts as a copy
-- (lib/params_setup.lua); lib/performance.lua fills it at init, before
-- any param is added. Every tier-dependent spec reads S.performance
-- (record duration, history range), never these
local STANDARD_PERFORMANCE = {tier = "standard", buffer_seconds = STANDARD_BUFFER_SECONDS, max_grains = 128,
  history_seconds = 16}

-- Grain modes (v<i>_grain_mode option order), sent as grainMode n - 1:
-- 0 = continuous (grain density grains per second), 1 = triggered (one grain
-- per retrigger: pattern steps and MIDI notes)
local GRAIN_MODE_OPTIONS = {"continuous", "triggered"}

-- Grain sources (v<i>_source option order): the voice's own synth, buffer
-- slots 1..NUM_BUFFERS, the live input, then (3.8) voices 1..NUM_VOICES'
-- output rings. Option n is sent to the engine as setGrainSource n - 1 (0 =
-- synth, 1-8 = buffer slot, 9 = input, 10-16 = voice 1-7's output ring)
local SOURCE_SYNTH = 1
local SOURCE_INPUT = NUM_BUFFERS + 2
local SOURCE_VOICE_FIRST = SOURCE_INPUT + 1  -- option SOURCE_VOICE_FIRST + j - 1 reads voice j
local SOURCE_OPTIONS = {"synth"}
for slot = 1, NUM_BUFFERS do
  SOURCE_OPTIONS[slot + 1] = "buf " .. slot
end
SOURCE_OPTIONS[SOURCE_INPUT] = "input"
for voice = 1, NUM_VOICES do
  SOURCE_OPTIONS[SOURCE_VOICE_FIRST + voice - 1] = "voice " .. voice
end

-- The screen pages in E1 order. Each lib/pages/<page>.lua registers its
-- record at S.registry.pages[UI_PAGES.index.<PAGE>]
local UI_PAGES = {"MAIN", "VOICE", "SEQ", "FX", "LFO", "MOD", "BUFFER", "SCENES", "SETUP", "IO"}
local NUM_UI_PAGES = #UI_PAGES  -- Screen pages, selected with E1 (10; 3.6 appends IO, so no index moves)
UI_PAGES.index = {}  -- page name -> its index (UI_PAGES.index.FX == 4)
for index, name in ipairs(UI_PAGES) do UI_PAGES.index[name] = index end
-- Arc pages follow the screen pages. Every continuous arc ring sweeps its
-- param's whole range in this many ticks: a full turn of the arc's 1024
-- ticks per revolution (monome arc spec; matron passes the deltas through),
-- so the lit fill follows the hand (#552; 512 was too fast)
UI_PAGES.ARC_TICKS_PER_SWEEP = 1024
UI_PAGES.ARC_PORT = 1   -- preferred arc vport (arc.connect's default)
UI_PAGES.ARC_PORTS = 4  -- norns has four arc vports
-- norns' Arc:segment reduces angles modulo 2*pi, so a full turn lights nothing;
-- a ring's fill ends just below it (the margin is far below one LED's 2*pi/64)
UI_PAGES.ARC_FULL_TURN_MARGIN = 1e-6
-- An arc ring's LEDs (a position ring's first is its first position)
UI_PAGES.ARC_RING_LEDS = 64

-- The header every page shares (lib/ui/header.lua, y 8): one 2x2 px page
-- dot per page (ten) from dots_x, dot_spacing apart (the current page's at
-- current_dot_level, the rest at dot_level), [M] at mutation_x, the play
-- mark (a filled 3x5 triangle, top row play_y) at play_x, REC at rec_x and
-- the scene right-aligned at scene_right. A page's header_status text
-- replaces the three indicators: the text at status_x, the play mark at
-- status_play_x. A header flash (lib/ui/flash.lua) replaces the dots and
-- indicators for flash_seconds, its text at flash_x cut to flash_width px,
-- so it ends before a right-aligned S16. (The 3.1 design's x 80/94/100 put
-- REC over S8 under the layout test's width estimate; these keep the same
-- order and spacing and fit. 3.4 moves the dots 4 px left, so a ninth
-- clears status_play_x; 3.6 moves them 4 px further for a tenth, IO, at x
-- 68-69, clear of status_play_x 73.)
local HEADER = {dots_x = 32, dot_spacing = 4, dot_size = 2, dot_level = 3, current_dot_level = 15,
  dot_y = 4, mutation_x = 76, play_x = 90, play_y = 3, rec_x = 96, scene_right = 127, status_x = 79,
  status_play_x = 73, flash_x = 40, flash_width = 74, flash_seconds = 1.5,
  -- 3.8: while anything is frozen, FX's own dot stands as a bar (its x is the dot's)
  frozen_y = 2, frozen_w = 2, frozen_h = 5, frozen_level = 15}

-- The params the SCENES page lists after the sixteen slots: its cursor's
-- stops NUM_SCENES + 1 .. NUM_SCENES + #SCENES_FIELDS (17-23;
-- lib/ui/cursors.lua), drawn in rows of two (3.7 adds the sequencer's three
-- chances)
local SCENES_FIELDS = {"scene_transition_time", "scene_sequencer_enabled", "scene_sequence_length", "scene_duration",
  "scene_chance_next", "scene_chance_previous", "scene_chance_random"}

-- Per voice type, MAIN's E3 and arc ring 2 param and the voice list's
-- short name are the type's record's (3.8: main and list_name,
-- lib/types/<key>.lua). A buffer-sourced voice shows and adjusts its
-- buffer position instead; an input-sourced voice its grain size (its
-- synth and buffer params do nothing)
local BUFFER_MAIN_PARAM = {key = "buf_pos", label = "pos", format = "%.2f"}
local INPUT_MAIN_PARAM = {key = "grain_size", label = "size", format = "%.2f s"}

-- Grid holds (lib/grid/core.lua, lib/grid/pane.lua): a recorder's clear
-- and the voices page's CL and RN wait action_hold_seconds; a step key
-- held step_edit_seconds opens 3.4's step editor; the 64's NV key held
-- chooser_seconds shows its chooser; a held tempo key repeats after
-- tempo_repeat_delay, then every tempo_repeat_seconds
local GRID_HOLD = {action_hold_seconds = 0.5, step_edit_seconds = 0.3, chooser_seconds = 0.5,
  tempo_repeat_delay = 0.5, tempo_repeat_seconds = 0.1}

-- 3.8 (design §10.1): the grid pages, numbered alike on every layout, each
-- registered by its file under lib/grid/pages/ (S.register_grid_page,
-- whose name must be names[index]), and the cells of a voice's position
-- line
local GRID_PAGES = {patterns = 1, faders = 2, scenes = 3, sources = 4, positions = 5, voices = 6, fx = 7, count = 7,
  names = {"patterns", "faders", "scenes", "sources", "positions", "voices", "fx"}, position_cells = 16}

-- 3.6: the ports of the grids that are no norns device, above norns' four
-- (S.MAX_GRID_PORTS): a remote grid and the midigrid mod's
-- (S.lib.grid_core.attach_virtual)
local GRID_PORTS = {remote = 5, midigrid = 6}

-- The key levels every grid layout shares (#526; lib/grid/core.lua reads
-- them): a voice's on/off key (running, stopped), a page key (shown,
-- other), a pick key (the grid voice or the fader page shown, the others),
-- a lock key and the play keys; side_two a page key while its page shows
-- its second side (3.8); the waiting blink (#593, #876: the core's
-- waiting_level), a key whose quantized action waits alternating between
-- waiting_high and waiting_low, waiting_ticks playhead ticks a phase
local GRID_LEVELS = {voice_running = 12, voice_stopped = 2, page_shown = 15, page_other = 2,
  picked = 15, unpicked = 4, locked = 12, unlocked = 2, playing = 15, stopped = 4, side_two = 10,
  waiting_high = 15, waiting_low = 2, waiting_ticks = 4, waiting_phases = 2}

-- init()'s start steps in the order it runs them, after the params are
-- added and their actions wrapped: each module registers its own with
-- S.register_start(START_ORDER.<step>, fn) (lib/state.lua). The UI first,
-- then the metros and polls, the controllers and MIDI, the files (the
-- scenes before the buffers, which they may use), and the clocks last.
-- Spaced by 10, so a new step can go between two others
local START_ORDER = {
  engine_gate = 1,       -- lib/engine_gate.lua: every engine command wrapped, before anything sends one (#1391)
  started = 5,           -- lib/ui/frame.lua: S.started (redraw, key and enc act from here on)
  voice_list = 10,       -- lib/pages/main.lua: MAIN's voice list
  voice_layout_states = 15,  -- lib/pages/voice.lua: the registered voice params' layout states
  io_layout_states = 16,  -- lib/pages/io.lua: a layout state per registered IO section (3.6)
  e1_settings = 20,      -- strata.lua: E1 steps pages (no acceleration)
  menu_watch = 30,       -- lib/ui/menu_watch.lua: forget held keys as the menu opens
  drift_metro = 40,      -- lib/mutation.lua: created and started
  mutation_metro = 50,   -- lib/mutation.lua: created; its param starts it
  tuning = 55,           -- lib/tuning.lua: the tunings folder made; nothing sent (3.8)
  buffer_polls = 60,     -- lib/buffers.lua: bufferState, bufferLoadFailed and bufferSaveResult
  samples_load = 61,     -- lib/samples.lua: samples.data, a file's settings (3.7; before buffers_load)
  input_level = 62,      -- lib/input_level.lua: the input level polls (3.4)
  slices_poll = 64,      -- lib/slices.lua: the bufferOnsets poll, the transients pass's report (3.7)
  record_poll = 65,      -- lib/record.lua: the recordState poll
  freeze_poll = 66,      -- lib/freeze.lua: the freezeEnded poll, a hold the engine ended (3.8, #858)
  arc = 70,              -- lib/arc/core.lua
  grids = 80,            -- lib/grid/core.lua
  io_rig = 85,           -- lib/io/rig.lua: the rig settings, io.data (3.6)
  io_ports = 88,         -- lib/io/ports.lua: the MIDI hot-plug handlers (3.6)
  midi = 90,             -- lib/midi_in.lua
  io_crow = 92,          -- lib/io/crow.lua: crow's hot-plug handlers and, with a crow there, its setup (3.6)
  io_ii = 93,            -- lib/io/ii.lua: with a crow there, the ii bus's lead taken or Teletype's handlers sent (3.6)
  io_controllers = 94,   -- lib/io/controllers.lua: the E16's and the faders' ports, listeners and echo clock (3.6)
  io_remote = 95,        -- lib/io/remote.lua: the remote ports claimed and asked for their hello, midigrid (3.6)
  io_osc = 96,           -- lib/io/osc.lua: osc.event, the OSC addresses and feedback (3.6)
  scenes_load = 100,     -- lib/scenes.lua: the registered scene fields, then scenes.data (sets S.scenes_loaded)
  macros_load = 105,     -- lib/macros.lua: macros.data (3.4)
  gestures_load = 107,   -- lib/gestures.lua: gestures.data (3.4)
  matrix_load = 108,     -- lib/matrix.lua: matrix.data (3.4)
  notes_load = 109,      -- lib/notes.lua: notes.data, the note pool (3.5)
  buffers_load = 110,    -- lib/buffers.lua: buffers.data (sets S.buffers_loaded)
  sequences_load = 111,  -- lib/random_sequences.lua: sequences.data, the random sequences' values (3.7)
  arp = 112,             -- lib/arp.lua: the shuffle's LFO step hook (3.8)
  voice_presets_load = 113,  -- lib/voice_presets.lua: voices.data, the voice preset library (3.8)
  factory_first_run = 117,  -- lib/factory.lua: with an index, factory.data read and a first run's load started (3.8)
  startup_clock = 120,   -- strata.lua: voices 1 and 2
  lfo_clock = 125,       -- lib/lfos.lua: the LFO clock (3.4)
  frame_clock = 130,     -- lib/ui/frame.lua
  waveforms = 140,       -- lib/waveforms.lua: the peaks read loop
  playheads = 150,       -- lib/playheads.lua: the playhead clock
  pattern_transport = 160,  -- lib/sequencer.lua: the clock's transport start and stop handlers
  io_targets = 161,      -- lib/io/targets.lua: the targets step output, after voices (3.6)
}

-- How long a randomize can be undone (lib/mutation.lua, S.undo)
local UNDO_SECONDS = 5

-- A randomizing page's ALT+K2 acts on release (lib/ui/alt.lua, k2_up): a
-- press released within ALT_HOLD_SECONDS randomizes or undoes, a longer one
-- runs the page's hold action
local ALT_HOLD_SECONDS = 0.5

-- Center detents (lib/ui/detent.lua): a param whose range spans 0 holds at
-- 0 for the next encoder_detents encoder detents after reaching or crossing
-- it, or the next arc_ticks arc ticks, within hold_seconds of reaching it
local DETENT = {encoder_detents = 3, arc_ticks = 24, hold_seconds = 1}

-- ALT+E3 fine adjustment: a control param moves 1 / FINE_DIVISOR of its raw
-- step per detent (lib/ui/detent.lua)
local FINE_DIVISOR = 10

-- cleanup()'s steps in the order it runs them: each module registers its
-- own with S.register_cleanup(CLEANUP_ORDER.<step>, fn) (lib/state.lua).
-- The files are saved before anything stops, with the stored values (the
-- LFOs, stopped later, restore their destinations then), MIDI is detached
-- before the voiceOff step, and the controllers go dark last. norns frees
-- the engine before it calls cleanup() (#461), so no engine command a step
-- sends arrives: the voices have already stopped with the engine. Spaced by
-- 10, so a new step can go between two others. Every clock is canceled and
-- every metro disarmed first, before the writes (#1384: a resume or tick
-- matron posts meanwhile reaches the script after the clear); the modules'
-- own steps still end theirs
local CLEANUP_ORDER = {
  clocks_early = 5,         -- lib/clocks.lua: every clock canceled, every owned metro stopped and its event cleared (#1384)
  tempo_handler = 10,       -- lib/params_setup.lua: the clock's tempo handler back
  menu_watch = 20,          -- lib/ui/menu_watch.lua: the norns menu's set_mode back
  scenes_save = 30,         -- lib/scenes.lua: scenes.data
  macros_save = 32,         -- lib/macros.lua: macros.data (3.4)
  sequences_save = 33,      -- lib/random_sequences.lua: sequences.data (3.7)
  gestures_save = 34,       -- lib/gestures.lua: gestures.data (3.4)
  matrix_save = 36,         -- lib/matrix.lua: matrix.data (3.4)
  samples_save = 37,        -- lib/samples.lua: samples.data (3.7)
  io_rig_save = 38,         -- lib/io/rig.lua: io.data, the rig settings (3.6)
  buffer_paths_save = 40,   -- lib/buffers.lua: buffers.data
  startup_clock = 50,       -- strata.lua: init's start-up clock
  frame_clock = 60,         -- lib/ui/frame.lua
  drift_metro = 70,         -- lib/mutation.lua
  mutation_metro = 80,      -- lib/mutation.lua (and its param)
  undo_clock = 85,          -- lib/mutation.lua: the randomize undo's expiry clock
  type_settle = 86,         -- lib/types.lua: the type rows' settle clocks canceled, nothing applied (3.8)
  pattern_clock = 90,       -- lib/sequencer.lua
  gestures = 95,            -- lib/gestures.lua: the recorders' clocks (3.4)
  quantize = 97,            -- lib/quantize.lua: the waiting actions (3.4)
  scene_sequencer = 100,    -- lib/scenes.lua (and its param)
  scene_transition = 110,   -- lib/scenes.lua
  morph_clock = 112,        -- lib/morph.lua (3.4)
  macros = 114,             -- lib/macros.lua: the apply clock (3.4)
  factory = 116,            -- lib/factory.lua: a factory set's load clock canceled, marking nothing; its list closed (3.8)
  zones_learn = 117,        -- lib/ui/zones.lua: the zones editor's learn timeout clock (3.5)
  matrix = 118,             -- lib/matrix.lua: matrix learn's timeout clock (3.4)
  notes = 119,              -- lib/notes.lua: the expression flush ends (3.5)
  lfos = 120,               -- lib/lfos.lua: stopped, destinations restored
  playheads = 122,          -- lib/playheads.lua: the playhead clock
  scrub_glide = 124,        -- lib/positions.lua: the scrub glides and the scan holds
  waveforms = 126,          -- lib/waveforms.lua: the peaks read loop
  engine_budget = 127,      -- lib/engine_sync.lua: the deferred sends' flush clock (3.4)
  buffer_start_reload = 128,  -- lib/buffers.lua: a long file's pending start reload
  buffer_polls = 130,       -- lib/buffers.lua: the polls and recording timers
  slices_poll = 131,        -- lib/slices.lua: the bufferOnsets poll stopped, its read clock canceled (3.7)
  record = 132,             -- lib/record.lua: the recordState poll
  freeze_poll = 133,        -- lib/freeze.lua: the freezeEnded poll stopped (3.8, #858)
  input_meter = 135,        -- lib/input_level.lua: the input level polls
  voice_picker = 138,       -- lib/ui/voice_picker.lua: an open picker closed (3.8)
  scale_editor = 139,       -- lib/ui/scale_editor.lua: an open editor closed, its note tap cleared (3.8)
  ui_flash = 140,           -- lib/ui/flash.lua: the header's and hint row's flash clocks
  modal_owners = 141,       -- lib/ui/modal.lua: every owner still open closed from the top down (3.9, #899)
  io_targets = 142,         -- lib/io/targets.lua: every target note ended at once (3.6)
  io_remote_closing = 143,  -- lib/io/remote.lua: the remote's started flag down, before the controllers let their ports go at 146, so a remote waiting on one takes nothing (#1033)
  io_ii = 144,              -- lib/io/ii.lua: while Strata leads, the waiting offs sent, each ii device released (3.6)
  io_crow = 145,            -- lib/io/crow.lua: outputs to 0 V, inputs off, its clocks ended, the hot-plug handlers idle (3.6)
  io_controllers = 146,     -- lib/io/controllers.lua: the echo clock ended, the ports released (3.6)
  io_remote = 147,          -- lib/io/remote.lua: the draw clock, the remote devices cleared, detached and released, before MIDI out (#1010) (3.6)
  io_osc = 148,             -- lib/io/osc.lua: the feedback clock canceled, osc.event cleared (3.6)
  io_tape = 149,            -- lib/io/tape.lua: the tape's voices disabled, the mixer's cut levels put back (3.6)
  midi_handler = 150,       -- lib/midi_in.lua
  io_midi_out = 151,        -- lib/io/midi_out.lua: after the remote let its ports go, which paid the offs owed there (#1010), the MPE zones taken down (#789), the express queue dropped, nothing more sent (3.6)
  io_ports = 152,           -- lib/io/ports.lua: the hot-plug handlers found back, the vport events cleared (3.6)
  voices_off = 160,         -- lib/engine_sync.lua: a voiceOff per running voice (reaches no handler on norns)
  engine_gate = 165,        -- lib/engine_gate.lua: norns' engine funcs back, what waits dropped, its clocks canceled; after the last step that sends (#1391)
  grids_dark = 170,         -- lib/grid/core.lua
  arc_dark = 180,           -- lib/arc/core.lua
  clocks = 190,             -- lib/clocks.lua: the clock helper's retired clocks canceled, after every other step (3.9)
}

return {
  NUM_VOICES = NUM_VOICES,
  NUM_SCENES = NUM_SCENES,
  PATTERN_LENGTH = PATTERN_LENGTH,
  SCENE_DATA_VERSION = SCENE_DATA_VERSION,
  SCENE_FORMAT_FLOOR = SCENE_FORMAT_FLOOR,
  BUFFER_FORMAT_FLOOR = BUFFER_FORMAT_FLOOR,
  PULSE_RES = PULSE_RES,
  NUM_MOD_SLOTS = NUM_MOD_SLOTS,
  NUM_UI_PAGES = NUM_UI_PAGES,
  E1_TICKS_PER_PAGE = E1_TICKS_PER_PAGE,
  MAX_STEP_LEVEL = MAX_STEP_LEVEL,
  NUM_BUFFERS = NUM_BUFFERS,
  STANDARD_BUFFER_SECONDS = STANDARD_BUFFER_SECONDS,
  STANDARD_PERFORMANCE = STANDARD_PERFORMANCE,
  BUFFER_DATA_VERSION = BUFFER_DATA_VERSION,
  NUM_LFOS = NUM_LFOS,
  NUM_BOOKMARKS = NUM_BOOKMARKS,
  NORNS_SAMPLE_RATE = NORNS_SAMPLE_RATE,
  RECORD_SOURCES = RECORD_SOURCES,
  RECORD_SYNC = RECORD_SYNC,
  FILES = FILES,
  WAVEFORMS = WAVEFORMS,
  PLAYHEADS = PLAYHEADS,
  SCRUB = SCRUB,
  WAVEFORM_POINTS = 64,  -- Points of a slot's peak curve (engine waveformPoints)
  NUM_FAST_DESTINATIONS = 5,  -- Engine fast-modulation destinations per voice: pitch, position, size, cutoff, amp (engine numFastDestinations)
  FAST_MOD_NOTE_SLOTS = 1,    -- Fast-modulation note slots per voice: setFastOffset's 0..FAST_MOD_NOTE_SLOTS - 1 (engine fastModNoteSlots; 3.5 keeps 1: per-note values are controls on the note's own synth)
  NOTE_SLOTS = 8,  -- Notes per voice: slot 1 the voice's own, 2-8 from the pool (engine noteSlots)
  NOTE_POOL = {max = 16, standard = 4, high = 8},  -- Extra notes all voices share: the checked maximum (engine notePoolMax) and each tier's default
  GRAIN_MODE_OPTIONS = GRAIN_MODE_OPTIONS,
  SOURCE_SYNTH = SOURCE_SYNTH,
  SOURCE_INPUT = SOURCE_INPUT,
  SOURCE_VOICE_FIRST = SOURCE_VOICE_FIRST,
  SOURCE_OPTIONS = SOURCE_OPTIONS,
  UI_PAGES = UI_PAGES,
  HEADER = HEADER,
  SCENES_FIELDS = SCENES_FIELDS,
  BUFFER_MAIN_PARAM = BUFFER_MAIN_PARAM,
  INPUT_MAIN_PARAM = INPUT_MAIN_PARAM,
  GRID_HOLD = GRID_HOLD,
  GRID_PAGES = GRID_PAGES,
  GRID_PORTS = GRID_PORTS,
  GRID_LEVELS = GRID_LEVELS,
  START_ORDER = START_ORDER,
  UNDO_SECONDS = UNDO_SECONDS,
  ALT_HOLD_SECONDS = ALT_HOLD_SECONDS,
  DETENT = DETENT,
  FINE_DIVISOR = FINE_DIVISOR,
  CLEANUP_ORDER = CLEANUP_ORDER,
  -- 3.4 (design §12): fields of this table, never new locals
  NUM_MACROS = 16,        -- Macros (lib/macros.lua)
  MACRO_BANK_SIZE = 4,    -- Macros a bank shows (MOD, the arc)
  MACRO_TARGETS = 8,      -- Targets per macro
  MATRIX_SLOTS = 16,      -- Modulation matrix routings (lib/matrix.lua)
  NUM_GESTURES = 4,       -- Gesture recorders (lib/gestures.lua)
  SCENE_BANK_SIZE = 8,    -- Scene slots a bank shows
  SCENE_NAME_MAX = 12,    -- Characters in a scene name
  -- The continuous sends' budget (lib/engine_sync.lua): at most
  -- messages_per_window a window_seconds window (the engine gate's), the
  -- deferrable sends and the continuous senders that never wait (the notes'
  -- flush, the arpeggiator's lists at an LFO step: continuous_room) together;
  -- a deferrable send past it waits for the next window, a continuous one
  -- sends what the room holds (this window's budget and the next one's, the
  -- excess carried) and the rest go at a later step with their newest
  -- values. X22: the gate's refill less the hits' reserve
  -- (ENGINE_GATE.refill_per_window - ENGINE_GATE.hit_reserve, 40 - 13), the
  -- fixed share; beside it they yield to the gate (ENGINE_GATE.hit_floor):
  -- none while its queue holds anything or below the floor
  -- (docs/notes/lua/engine-gate.md, The send budget and the gate). 1350 a
  -- second. step_room: what the deferrable sends leave above the hit floor
  -- while a sender that never waits left work at its last LFO step for
  -- lack of room (engine_sync.step_short), so saturating LFOs or a morph
  -- never starve them: the notes' flush (NOTES.sends_per_step, 16) and one
  -- arpeggiator list (ARP.max_steps + 1, 9), 25. Only then: kept always,
  -- it would leave a deferrable burst 100 - 62 - 25 = 13 a window
  ENGINE_BUDGET = {messages_per_window = 27, window_seconds = 0.02, step_room = 25},
  -- #1391: the engine gate (lib/engine_gate.lua). At most
  -- commands_per_window engine commands go out per window_seconds (the
  -- rest wait, in order: the one value the device rig varies); a check of
  -- the per-bucket counts goes check_seconds after a counted command, is
  -- asked again after reply_seconds without an answer, at most
  -- check_retries times; a check repairs at most repairs_per_check
  -- buckets, and a bucket repaired at give_up checks in a row is left.
  -- checks false sends none (the rig's way to measure a loss unrepaired).
  -- Counts are taken modulo count_modulus. voice_commands carry the voice
  -- (0-based) first and count in its bucket, buffer_commands in the
  -- buffers' bucket, uncounted_commands in none (the check itself, and the
  -- two the buffers module sends again until answered: a lost one costs
  -- nothing), every other command in the global one: the engine's
  -- commandBuckets lists the same (a docs test)
  -- hit_floor (X22, fix round 2): the allowance no continuous send draws
  -- below (nor sends while anything waits in the gate), kept for hits: the
  -- worst step, 102 commands, less one window's refill (102 - 40), so a
  -- worst step that finds the allowance at the floor sends 62 at once and
  -- the other 40 at the next window, within a window as from the burst
  -- (100, then 2), and an ordinary step of 40 goes at once with 22 to spare
  -- window_tolerance: a window is floor(time / window_seconds +
  -- window_tolerance), the gate's and the budget's alike, so a clock that
  -- wakes at a window's start (a float hair before it) is in it
  -- refill_per_window (#1391's device run): the gate is a token bucket. A
  -- burst of commands_per_window goes at once, then refill_per_window a
  -- window: 2000 a second, under the 2200 to 2900 sclang served on the
  -- device (a tenth below the slowest), where the fixed 100 a window passed
  -- 5000 a second. While sclang serves at least the refill, the socket
  -- never holds more than the burst and a window's refill (140 datagrams
  -- and the server's few replies) against its 210. hit_reserve (X22): the
  -- refill a window only hits may use (refill_per_window -
  -- ENGINE_BUDGET.messages_per_window): with every continuous send within
  -- the budget the allowance climbs back by it every window, so a step of
  -- 40 commands (seven voices' retrigger and four locks each, 35, and the
  -- gate's few) every thirty-second at 120 BPM (3.125 windows) finds it at
  -- the burst: 40 / 3.125 = 12.8, so 13. A share sized so has no headroom
  -- (0.2 a window), which hit_floor supplies: continuous sends back off
  -- whenever hits need more
  ENGINE_GATE = {window_seconds = 0.02, commands_per_window = 100, refill_per_window = 40, hit_reserve = 13,
    hit_floor = 62, window_tolerance = 1e-6, checks = true, check_seconds = 1, reply_seconds = 0.5,
    check_retries = 2, repairs_per_check = 2, give_up = 3, count_modulus = 2 ^ 24,
    -- a check's number runs 1..check_numbers (the engine's
    -- commandCheckNumbers, a docs test): it fits the answer's float32
    check_numbers = 127,
    -- one console line when this many commands wait: the newest then lands
    -- queue_warning / refill_per_window windows late (500 ms at 1000)
    queue_warning = 1000,
    voice_commands = {"voiceOn", "voiceOff", "retrigger", "setVoiceParam", "setGrainParam", "setGrainSource",
      "setVoiceType", "setModSource", "setModAmpAmt", "setModFreqAmt", "setModSpeed", "setFastOffset", "noteOn",
      "noteOff", "noteExpression", "noteRegion", "syncScan", "prepareStretch"},
    buffer_commands = {"loadBuffer", "recordBuffer", "recordBufferRequest", "recordBufferAfterLoad", "clearBuffer", "stopRecord", "saveBuffer",
      "saveBufferRequest", "analyzeBuffer"},
    uncounted_commands = {"checkCommands", "requestSaveResult", "bindSaveResults"},
    -- global commands a repair never sends again (a clear sent late empties
    -- what came in since): named on the console when the global bucket
    -- differs in a span that sent one
    one_shot_commands = {"clearDelay"}},
  -- 3.9 (design section 3, #870): the clock helper (lib/clocks.lua) cancels
  -- a stopped clock only while its wait's end is farther off than these:
  -- sleep_margin seconds before a sleep's wake (the learns' former
  -- learn_wake_margin), sync_tolerance beats before a sync's landing (a
  -- tick's jitter, lib/quantize.lua's wake_tolerance); sync_epsilon is
  -- matron's FLT_EPSILON, with which it finds that landing
  CLOCKS = {sleep_margin = 0.1, sync_tolerance = 1 / 32, sync_epsilon = 2 ^ -23},
  -- 3.7 (design §0.6): the tempo divisions the delay and the random
  -- sequences share, each name's length in beats (a beat a quarter note)
  DIVISIONS = {
    names = {"1/32", "1/16T", "1/16", "1/16D", "1/8T", "1/8", "1/8D", "1/4T", "1/4", "1/4D", "1/2", "1 bar"},
    beats = {1/8, 1/6, 1/4, 3/8, 1/3, 1/2, 3/4, 2/3, 1, 3/2, 2, 4},
  },
  -- 3.7 (design §5.1): trig conditions (lib/conditions.lua): A:B for B up to
  -- max_b, then the named ones, each followed by its opposite
  CONDITIONS = {max_b = 8, names = {"first", "!first", "pre", "!pre", "nei", "!nei", "fill", "!fill"}},
  -- 3.7 (design §2.4): tempo follow (lib/scan.lua): a ratio that moved by
  -- more than ratio_threshold of itself is sent; repitch's read rate is
  -- clamped to rate_min-rate_max (the engine's followRate clip); a
  -- following voice is synced once every bar_beats beats
  FOLLOW = {ratio_threshold = 0.005, rate_min = 0.25, rate_max = 4, bar_beats = 4},
  -- 3.7 (design §1, §7): the envelopes (lib/envelopes.lua): engine routes
  -- (one per matrix slot, MATRIX_SLOTS), the times' range in s, and the
  -- attack or decay under which Lua's model is marked approximate
  ENVELOPES = {routes = 16, time_min = 0.001, time_max = 10, approximate_under = 0.05},
}
