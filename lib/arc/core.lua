-- lib/arc/core.lua
-- The arc Strata follows (S.arc_device, S.arc_connected) and what every
-- page's rings share: the sweep, the plain and bipolar ring fills, the
-- carried ticks of whole-step rings (S.arc_ticks), attaching the vport,
-- hot-plug, and the dispatch to the page records' arc_delta and arc_redraw
-- (arc_alt_delta and arc_alt_redraw while ALT is held) and arc_button
-- (lib/arc/<page>.lua set the ring fields, lib/pages/<page>.lua the
-- button), or to a pushed modal owner's (lib/ui/modal.lua). The functions
-- that were global stay global, defined here.

return function(S)
  local M = {}
  local UI_PAGES = S.constants.UI_PAGES

  -- A bipolar ring at exactly 0 lights LED 1 this dim, so it never looks dead
  local ARC_BIPOLAR_ZERO_LEVEL = 3

  -- Arc device (the arc vport from arc.connect, or a virtual arc). Whether
  -- it is connected is M.connected(), read from the device (#932);
  -- S.arc_connected, which SETUP and VOICE read, is its copy, written only
  -- from M.connected() (and false at a removal, which norns completes
  -- after arc.remove returns)
  S.arc_device = nil
  S.arc_connected = false

  -- Whether Strata follows an arc: the followed vport, or virtual arc,
  -- holds a device
  function M.connected()
    return S.arc_device ~= nil and S.arc_device.device ~= nil
  end

  -- Keep S.arc_connected in step with M.connected()
  local function note_connection() S.arc_connected = M.connected() end

  -- Per key (any string, e.g. "lfo:4"): the ticks a whole-step ring has
  -- turned that are not yet worth a whole step (arc_whole_steps)
  S.arc_ticks = {}

  -- Arc functions

  -- Arc pages follow the screen page: S.registry.pages[S.ui_page].arc_delta
  -- handles ring turns and its arc_redraw draws the rings between
  -- arc_redraw's clear and refresh; while ALT is held (S.alt_held) its
  -- arc_alt_delta and arc_alt_redraw do, when it has them. A page without
  -- rings (SETUP) ignores turns and leaves its rings off.

  -- A continuous ring: UI_PAGES.ARC_TICKS_PER_SWEEP ticks sweep the control
  -- param's whole range. The ticks move its 0-1 raw value by delta /
  -- ARC_TICKS_PER_SWEEP (delta_with_detent, lib/ui/detent.lua, which also
  -- holds a range through 0 at 0 for DETENT.arc_ticks ticks), so the sweep
  -- follows the warp (exp params sweep evenly) and the step only quantizes
  -- the value read back. The arc has no fine mode.
  -- Control params only.
  function arc_sweep_param(param_id, delta)
    delta_with_detent(param_id, nil, {arc_ticks = delta})
  end

  -- Fill ring n from 0 to fraction (0-1) of a turn. Every ring draws through
  -- here or arc_ring_fill_bipolar: the end angle stays just below a full
  -- turn, so a ring at its maximum lights all 64 LEDs instead of none
  function arc_ring_fill(arc_port, ring, fraction, level)
    local turn = math.pi * 2
    local clamped = math.max(0, math.min(1, fraction))
    arc_port:segment(ring, 0, math.min(clamped * turn, turn - UI_PAGES.ARC_FULL_TURN_MARGIN), level)
  end

  -- Fill a ring that shows a whole-step position (a cursor, a level, a row):
  -- LED 1 is the first position, at full level at every position so the
  -- ring never looks off, and the other 63 LEDs the range, so the fill ends
  -- (1 + fraction * 63) / 64 of a turn. A step then moves the fill by a
  -- level or more of segment's rounding whenever the range has fewer than
  -- 63 * level steps, so neighboring steps look different (#510, #1952);
  -- a finer range (the slice editor's tempo in 0.1 BPM) shares looks
  function arc_ring_fill_position(arc_port, ring, fraction, level)
    local leds = UI_PAGES.ARC_RING_LEDS
    local clamped = math.max(0, math.min(1, fraction))
    arc_ring_fill(arc_port, ring, (1 + clamped * (leds - 1)) / leds, level)
  end

  -- Fill ring n from 12 o'clock toward the param's value, measured from the
  -- param's own 0 (param_value_fraction(id, 0), not the ring's middle):
  -- clockwise for a value above 0, counter-clockwise below it. Like
  -- arc_ring_fill, a fill stays just short of a whole turn, so it never lights
  -- nothing. At exactly 0 only LED 1 lights, at ARC_BIPOLAR_ZERO_LEVEL.
  function arc_ring_fill_bipolar(arc_port, ring, param_id, level)
    local turn = math.pi * 2
    local fraction = math.max(-1, math.min(1, param_fraction(param_id) - param_value_fraction(param_id, 0)))
    local angle = fraction * turn
    local limit = turn - UI_PAGES.ARC_FULL_TURN_MARGIN
    if angle > 0 then
      arc_port:segment(ring, 0, math.min(angle, limit), level)
    elseif angle < 0 then
      arc_port:segment(ring, turn + math.max(angle, -limit), turn, level)
    else
      arc_port:led(ring, 1, ARC_BIPOLAR_ZERO_LEVEL)
    end
  end

  -- Fill a ring showing a param: bipolar when its range spans 0
  -- (param_spans_zero); else an option or number param (no controlspec),
  -- whose ring steps whole values, as a position (its first value lights
  -- LED 1, #1952); else from 0 like every other ring
  function arc_ring_fill_param(arc_port, ring, param_id, level)
    if param_spans_zero(param_id) then
      arc_ring_fill_bipolar(arc_port, ring, param_id, level)
    elseif params:lookup_param(param_id).controlspec == nil then
      arc_ring_fill_position(arc_port, ring, param_fraction(param_id), level)
    else
      arc_ring_fill(arc_port, ring, param_fraction(param_id), level)
    end
  end

  -- Per key: the context its carried ticks were turned in (arc_whole_steps'
  -- context, any value compared with ==; nil for a ring that passes none).
  -- One entry a key, so it stays as small as S.arc_ticks
  local carry_contexts = {}

  -- Whole steps in a ring's carried ticks plus delta, for rings that step
  -- whole values (ticks_per_step ticks a step); the rest is kept under key
  -- for the next turn. Carried ticks belong to what they were turned on
  -- (#933): context names it (a param, a "<voice>:<step>", a view), and
  -- ticks carried under another context are forgotten before delta is
  -- added. A page change forgets every key's carry (set_ui_page)
  function arc_whole_steps(key, delta, ticks_per_step, context)
    if carry_contexts[key] ~= context then
      S.arc_ticks[key] = nil
      carry_contexts[key] = context
    end
    local ticks = (S.arc_ticks[key] or 0) + delta
    local steps = ticks >= 0 and math.floor(ticks / ticks_per_step) or -math.floor(-ticks / ticks_per_step)
    S.arc_ticks[key] = ticks - steps * ticks_per_step
    return steps
  end

  -- Forget the carried ticks of key, or of every key when key is nil (a
  -- context kept for a key holds nothing once its ticks are gone)
  function forget_arc_ticks(key)
    if key == nil then
      S.arc_ticks = {}
    else
      S.arc_ticks[key] = nil
    end
  end

  -- LFO ring 4's carried ticks belong to one LFO's clocked rate: forget them
  -- when the selected LFO (E2 on the LFO page) or its mode changes, so they
  -- never step another param. lib/arc/lfo.lua keys its rings "lfo:<ring>"
  function forget_arc_lfo_period_ticks()
    forget_arc_ticks("lfo:4")
  end

  -- Arc handlers live on the vport only (as for grids): norns fires both
  -- device.delta/key and vports[port].delta/key, so setting them on the device
  -- as well would run every turn twice.
  local function follow_device(device)
    if S.arc_device and S.arc_device ~= device then
      -- following another device now: the old one (e.g. the empty port-1
      -- fallback from init, or a virtual arc) must not keep handlers
      S.arc_device.delta = nil
      S.arc_device.key = nil
    end
    S.arc_device = device
    S.arc_device.delta = arc_delta
    S.arc_device.key = arc_key
    note_connection()
  end

  local function attach_arc(port) follow_device(arc.connect(port)) end

  -- 3.6 (design §0.1): an arc that is no norns device (a remote arc): a
  -- table with a truthy device field and the methods all, refresh, segment
  -- and led. It is S.arc_device only while no monome arc is connected: a
  -- monome arc that arrives takes over, and one that leaves hands back
  local virtual = {device = nil}

  local function is_virtual_arc(device)
    if type(device) ~= "table" or not device.device then return false end
    for _, method in ipairs({"all", "refresh", "segment", "led"}) do
      if type(device[method]) ~= "function" then return false end
    end
    return true
  end

  local function following_virtual() return virtual.device ~= nil and S.arc_device == virtual.device end

  -- No monome arc to follow: the virtual arc when there is one (true),
  -- else nothing changes (false)
  local function fall_back_to_virtual()
    if virtual.device == nil then return false end
    follow_device(virtual.device)
    return true
  end

  -- The first arc vport (in port order) holding a device, other than
  -- skipped_port; nil when there is none
  function first_arc_port(skipped_port)
    for candidate = 1, UI_PAGES.ARC_PORTS do
      if candidate ~= skipped_port and arc.connect(candidate).device then
        return candidate
      end
    end
    return nil
  end

  -- Strata follows one arc: at init the first vport holding a device (port 1
  -- preferred by being first); later, a hot-plugged arc connects only while none
  -- is connected, and removing the connected arc moves to the first other
  -- vport holding one, or disconnects.
  function arc_init()
    local port = first_arc_port()
    if port or not fall_back_to_virtual() then
      attach_arc(port or UI_PAGES.ARC_PORT)  -- the first frame draws its rings
    end
  end

  function arc.add(device)
    local port = device.port
    -- an arc norns gave no vport is on no vport at all: never followed
    if port == nil or port < 1 or port > UI_PAGES.ARC_PORTS then return end
    -- already following another monome arc (a virtual one gives way)
    if S.arc_connected and S.arc_device ~= arc.connect(port) and not following_virtual() then return end
    attach_arc(port)
    request_redraw()  -- its rings, and SETUP shows the arc state
    print("arc connected")
  end

  function arc.remove(device)
    local port = device.port
    if port == nil or port < 1 or port > UI_PAGES.ARC_PORTS then return end  -- never the followed arc
    if S.arc_device ~= arc.connect(port) then return end  -- not the arc Strata follows
    -- norns clears the removed vport only after arc.remove returns: skip it
    local next_port = first_arc_port(port)
    if next_port then
      attach_arc(next_port)
      print("arc disconnected; following the arc on port " .. next_port)
    elseif fall_back_to_virtual() then
      print("arc disconnected; following the virtual arc")
    else
      -- norns empties the removed vport only after arc.remove returns, so
      -- M.connected() is still true here: false is what it will read
      S.arc_connected = false
      print("arc disconnected")
    end
    request_redraw()  -- the rings of the arc now followed, and SETUP's arc state
  end

  -- SYSTEM > DEVICES moves an arc to another port through norns'
  -- update_devices() alone (lua/core/menu/devices.lua): no arc.add, no
  -- arc.remove. Run as the norns menu closes: when the followed vport holds
  -- no device, follow the first vport holding one, or disconnect; when it
  -- holds one, it is connected. A virtual arc followed gives way to a vport
  -- that holds a device, and is followed in place of an emptied one
  function M.reconcile()
    if S.arc_device == nil or S.arc_device.device == nil or following_virtual() then
      local port = first_arc_port()
      if port then
        attach_arc(port)
        print("arc connected on port " .. port)
      elseif following_virtual() then
        note_connection()  -- read from its device (#932), never taken as true
      elseif fall_back_to_virtual() then
        print("arc disconnected; following the virtual arc")
      elseif S.arc_connected then
        note_connection()
        print("arc disconnected")
      end
    else
      note_connection()
    end
    request_redraw()  -- the rings of the arc now followed, and SETUP's arc state
  end

  S.register_menu_close(function() M.reconcile() end)

  -- Follow device as the virtual arc (a remote arc, 3.6): at once while no
  -- monome arc is connected, else once none is. A new one replaces the old.
  -- false for a device without its fields
  function M.follow_virtual(device)
    if not is_virtual_arc(device) then return false end
    local old = virtual.device
    virtual.device = device
    if old and old ~= device and S.arc_device == old then
      follow_device(device)
    elseif not S.arc_connected then
      follow_device(device)
    end
    request_redraw()  -- its rings, and SETUP's arc state
    return true
  end

  -- The virtual arc goes: when it was followed, its handlers are cleared and
  -- Strata follows the first vport holding an arc, else port 1's, unconnected
  function M.unfollow_virtual()
    local device = virtual.device
    virtual.device = nil
    if device == nil or S.arc_device ~= device then return end
    attach_arc(first_arc_port() or UI_PAGES.ARC_PORT)
    request_redraw()
  end

  -- The current page's ring handler: alt_field (arc_alt_delta,
  -- arc_alt_redraw) while ALT is held and the page has it, else plain_field;
  -- nil when the page has neither
  local function page_ring_handler(plain_field, alt_field)
    local record = S.registry.pages[S.ui_page]
    if S.alt_held and record[alt_field] then return record[alt_field] end
    return record[plain_field]
  end

  -- While a modal owner is pushed (S.lib.ui_modal.top(), lib/ui/modal.lua)
  -- the turns, the button and the rings are its own (its arc_delta,
  -- arc_key, arc_redraw), never the page's; one without them ignores the
  -- arc and leaves the rings off
  function arc_delta(n, delta)
    local owner = S.lib.ui_modal.top()
    local turn = owner and owner.arc_delta
    if not owner then turn = page_ring_handler("arc_delta", "arc_alt_delta") end
    if turn then turn(n, delta) end  -- nil: the page ignores turns
    request_redraw()
  end

  -- The button (2025 arc models): a press calls the page record's
  -- arc_button (MAIN's is K3); a page without one ignores it. A modal
  -- owner's arc_key gets presses and releases
  function arc_key(n, s)
    local owner = S.lib.ui_modal.top()
    if owner then
      if owner.arc_key then
        owner.arc_key(n, s)
        request_redraw()
      end
      return
    end
    if s ~= 1 then return end
    local button = S.registry.pages[S.ui_page].arc_button
    if button then
      button()
      request_redraw()
    end
  end

  function arc_redraw()
    if S.arc_device == nil or S.arc_device.device == nil then return end
    S.lib.ui_cursors.clamp_all()  -- rows may have shrunk under a cursor (lib/ui/cursors.lua)

    S.arc_device:all(0)
    local owner = S.lib.ui_modal.top()
    local draw = owner and owner.arc_redraw
    if not owner then draw = page_ring_handler("arc_redraw", "arc_alt_redraw") end
    if draw then draw(S.arc_device) end  -- nil: rings stay off
    S.arc_device:refresh()
  end

  -- Connect the arc at init
  S.register_start(S.constants.START_ORDER.arc, function()
    arc_init()
  end)

  -- SETUP's "arc: connected" is exactly the followed vport holding a device
  -- (M.connected())
  S.register_invariant("arc connection", function()
    local holds_device = M.connected()
    if S.arc_connected ~= holds_device then
      return "S.arc_connected is " .. tostring(S.arc_connected) .. " but the followed vport "
        .. (holds_device and "holds" or "holds no") .. " device"
    end
  end)

  -- On exit clear the followed vport's handlers and leave the arc dark, the
  -- last cleanup step, and hand hot-plug back (no-ops; norns' arc.cleanup()
  -- restores its own at a script change): norns' SLEEP runs only cleanup()
  -- before the system shuts down, so a turn meanwhile reaches nothing (#468)
  S.register_cleanup(S.constants.CLEANUP_ORDER.arc_dark, function()
    if S.arc_device then
      S.arc_device.delta = nil
      S.arc_device.key = nil
      S.arc_device:all(0)
      S.arc_device:refresh()
    end
    arc.add = function() end
    arc.remove = function() end
  end)

  return M
end
