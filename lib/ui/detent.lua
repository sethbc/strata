-- lib/ui/detent.lua
-- Every encoder and arc ring change of a param goes through here: center
-- detents (a param whose range spans 0 holds at 0 for DETENT.encoder_detents
-- detents, or DETENT.arc_ticks arc ticks, after reaching or crossing it, for
-- at most DETENT.hold_seconds) and
-- ALT+E3 fine adjustment (a control param moves 1 / FINE_DIVISOR of its raw
-- step). delta_with_detent and enc_param_delta are global; pages call
-- enc_param_delta from enc, rings call arc_sweep_param (lib/arc/core.lua).
-- The hold left per param id is local to this module.

return function(S)
  local M = {}
  local DETENT = S.constants.DETENT
  local FINE_DIVISOR = S.constants.FINE_DIVISOR
  local UI_PAGES = S.constants.UI_PAGES

  -- A hold counted in units both kinds of turn use up in whole numbers: a
  -- whole hold is HOLD_UNITS, an encoder detent uses DETENT.arc_ticks of
  -- them and an arc tick DETENT.encoder_detents. So a hold the arc started
  -- and an encoder finishes (or the other way) lasts as long either way
  local HOLD_UNITS = DETENT.encoder_detents * DETENT.arc_ticks

  -- Per param id: {units = the hold units left while it sits at 0, started =
  -- util.time() when it reached 0} (nil: no hold)
  local detent_holds = {}

  -- The id of the param a turn is setting right now (nil otherwise): an
  -- encoder detent or arc tick (delta_with_detent), the PARAMS menu's own
  -- delta (lib/params_setup.lua) or a mutation step (lib/mutation.lua) moves
  -- a param from its stored value, and a param filter (the quantized freq's,
  -- lib/variation.lua) is told so (its fourth argument). Every other set is
  -- a value in its own right (#318)
  S.turning_param = nil

  -- Run fn as a turn of param_id. The mark never outlives an error in a
  -- param action: the mark before it comes back, then the error is raised
  -- again, with its traceback
  function M.as_turn(param_id, fn)
    local outer = S.turning_param
    S.turning_param = param_id
    local turned, turn_error = xpcall(fn, with_traceback)
    S.turning_param = outer
    if not turned then error(turn_error, 0) end
  end

  -- The id of the param delta_with_detent is setting right now (nil
  -- otherwise): the detent path alone (its apply and its stop at 0), never
  -- the PARAMS menu's own delta or a mutation step, which are turns too. A
  -- matrix learn's hold keeps through it only (#927: the turn that learned
  -- going on; S.lib.mutation's note_param_edit reads it). Call-scoped as
  -- S.turning_param is: put back on every exit, an error's too
  local detent_param = nil

  local function as_detent(param_id, fn)
    local outer = detent_param
    detent_param = param_id
    local done, detent_error = xpcall(fn, with_traceback)
    detent_param = outer
    if not done then error(detent_error, 0) end
  end

  -- The param the detent path is setting right now, or nil
  function M.detent_param() return detent_param end

  -- No turn is marked between events, nor a detent
  S.register_invariant("param turn", function()
    if S.turning_param ~= nil then return "turning_param is still " .. tostring(S.turning_param) end
    if detent_param ~= nil then return "the detent mark is still " .. tostring(detent_param) end
  end)

  -- Whether a move from old to new reaches or passes 0 (old is not 0)
  local function reaches_zero(old, new)
    return (old < 0 and new >= 0) or (old > 0 and new <= 0)
  end

  -- Run the touch hooks (S.registry.param_touch, 3.4) after a user edit has
  -- set param_id: source is "enc", "arc", "grid" (lib/grid/faders.lua's
  -- set_param_from_column calls this too) or "midi" (an E16 turn or a fader
  -- box's move, lib/io/controllers.lua), with before, the value from before
  -- the edit (#927: a matrix learn's undo puts it back)
  function M.run_touch_hooks(param_id, source, before)
    for _, hook in ipairs(S.registry.param_touch) do hook(param_id, source, before) end
  end

  -- Change a param by an encoder's d detents (as params:delta takes them) or,
  -- with opts.arc_ticks = n, by n arc ticks (d unused: the raw value moves
  -- n / UI_PAGES.ARC_TICKS_PER_SWEEP, control params only). opts.fine (an
  -- encoder only) moves a control param d * quantum / FINE_DIVISOR in raw;
  -- number and option params ignore it and keep whole steps.
  -- A param whose range spans 0 (param_spans_zero) stops at exactly 0 when a
  -- change reaches or crosses it, however large the change (an accelerated
  -- encoder delta of 2-5 included), and holds there for a whole hold: each
  -- later change while it is still 0 uses up |d| detents or |n| ticks, and the
  -- change that uses up more than is left applies in full. A hold ends when
  -- the value is found away from 0 (something else moved it) or
  -- DETENT.hold_seconds after it started (so a hold left over from a turn
  -- long ago never swallows a detent, even if the value is back at 0).
  -- Every change that set the param then runs the touch hooks once, with
  -- opts.source when given (an arc ring's whole steps pass "arc"), else
  -- "arc" for arc ticks and "enc" for detents, and the value before the
  -- change; a detent the hold swallows runs none
  function delta_with_detent(param_id, d, opts)
    opts = opts or {}
    local param = params:lookup_param(param_id)
    local spec = param.controlspec
    local raw_delta, units  -- raw_delta nil: a whole-step params:delta
    if opts.arc_ticks then
      if not spec then error("delta_with_detent: arc ticks need a control param, not " .. param_id, 2) end
      raw_delta = opts.arc_ticks / UI_PAGES.ARC_TICKS_PER_SWEEP
      units = math.abs(opts.arc_ticks) * DETENT.encoder_detents
    else
      if spec then raw_delta = d * spec.quantum / (opts.fine and FINE_DIVISOR or 1) end
      units = math.abs(d) * DETENT.arc_ticks
    end
    local source = opts.source or (opts.arc_ticks and "arc" or "enc")
    local before = params:get(param_id)

    -- a turn, marked as one (S.turning_param); the hold's own set to 0
    -- below is a set. Both are the detent path's (as_detent)
    local function apply()
      as_detent(param_id, function()
        M.as_turn(param_id, function()
          if raw_delta then
            params:set_raw(param_id, params:get_raw(param_id) + raw_delta)
          else
            params:delta(param_id, d)
          end
        end)
      end)
      M.run_touch_hooks(param_id, source, before)
    end

    -- a wrapping range has no center to stop at
    if not param_spans_zero(param_id) or (spec and spec.wrap) then
      apply()
      return
    end

    local old = params:get(param_id)
    local hold = detent_holds[param_id]
    if hold then
      detent_holds[param_id] = nil
      if old == 0 and util.time() - hold.started < DETENT.hold_seconds then
        if hold.units - units >= 0 then
          hold.units = hold.units - units  -- still held: the value stays 0
          detent_holds[param_id] = hold
          return
        end
        apply()  -- the hold is used up: this change applies, from 0
        return
      end
      -- moved away from 0 by something else, or expired: the hold has ended
    end

    local new
    if raw_delta then
      new = spec:map(util.clamp(params:get_raw(param_id) + raw_delta, 0, 1))
    else
      new = util.clamp(old + d, param.min, param.max)
    end
    if old ~= 0 and reaches_zero(old, new) then
      as_detent(param_id, function() params:set(param_id, 0) end)
      detent_holds[param_id] = {units = HOLD_UNITS, started = util.time()}
      M.run_touch_hooks(param_id, source, before)
    else
      apply()
    end
  end

  -- A page's encoder n turning param_id by d detents: ALT+E3 is fine
  -- adjustment, E2 (with or without ALT) never is. Pages call it from enc for
  -- every param edit
  function enc_param_delta(n, param_id, d)
    delta_with_detent(param_id, d, {fine = n == 3 and S.alt_held})
  end

  return M
end
