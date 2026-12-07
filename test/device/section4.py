"""Section 4 of #6 (the 3.2 sound features), by ear (`step freeze_hold`,
`loop_region`, `variation`, `filter_sends`): voice 1 alone (the other
voices muted, the scene tour and the patterns stopped), its params at
their defaults but for what each measure sets, test signals made with sox
loaded into buffer 8, Strata's output recorded and measured. Every measure
has its proof (a control the measure must tell apart). Voice 1's and voice
7's params, the globals each step sets, every voice's mute, buffer 8's
files and the tour and patterns are put back."""
from contextlib import contextmanager
import math
import os
import re
import time
import uuid

import judge
import norns
import late
import section3
import wavmeasure

SECTION = "4"
RIG_AUDIO = late.RIG_AUDIO
BUFFER_SOURCE = late.BUFFER_SOURCE
GLOBALS = ("drift_amount", "scale", "root", "delay_mix", "reverb_mix", "delay_bypass", "reverb_bypass", "delay_time",
           "delay_feedback", "reverb_size", "reverb_damp", "filter_mix", "shimmer_delay", "shimmer_reverb")
TYPE_WAVE, MODE_SPECTRAL, MODE_HOLD, SCALE_MAJOR, ROOT_C = 8, 2, 1, 2, 1
MAJOR = [0, 2, 4, 5, 7, 9, 11]
F1, F2 = 220.0, 330.0
AMP_PLAIN, AMP_LOW = 0.3, 0.05  # the voice's default amp, and 15.6 dB under it

# Kept in the Lua global rig_kept4: every number, option, control and
# binary param of voices 1 and 7, each voice's mute, and GLOBALS; put back
# with the types first, then the sources, then the rest in sorted order (a
# loop's length before its start). Keep the drift centers alongside the
# params: putting back a drifted value runs its ordinary param action.
KEEP = ('assert(not rig_owner4 and not rig_restore4, "Section 4 parameter restoration pending"); local S = rig.state(); rig_kept4 = {}; rig_kept4_centers = {}; '
        'for _, v in ipairs({1, 7}) do rig_kept4_centers[v] = {S.grain_pitch_base[v], S.buf_pos_base[v]} end; '
        'local globals = {%s}; for _, p in ipairs(params.params) do local id = p.id; '
        'if id and ({[1] = true, [2] = true, [3] = true, [5] = true, [9] = true})[p.t] and (id:match("^v[17]_") or '
        'id:match("^v%%d_mute$") or globals[id]) then rig_kept4[id] = params:get(id) end end; '
        'local n = 0; for _ in pairs(rig_kept4) do n = n + 1 end; print("rig-kept " .. n)')
# A normal workload keeps this sorted list and its position across restore
# attempts. A late reply can be acknowledged again without reapplying edits.
PARAM_RESTORER = """
local function restorer(values, centers)
  local ids = {}
  for id in pairs(values) do ids[#ids + 1] = id end
  local function rank(id) return id:match("_type$") and 0 or id:match("_source$") and 1 or 2 end
  table.sort(ids, function(a, b)
    if rank(a) ~= rank(b) then return rank(a) < rank(b) end
    return a < b
  end)
  assert(#ids > 0 and centers[1] and centers[7], "incomplete Section 4 parameter snapshot")
  local next_id = 1
  return function()
    local S = rig.state()
    while next_id <= #ids do
      local id = ids[next_id]
      params:set(id, assert(values[id]))
      -- A regular set also changes this field's drift center. Finish both
      -- before advancing so a retry leaves a later player edit intact.
      local voice, field = id:match("^v([0-9]+)_(.+)$")
      voice = tonumber(voice)
      local center = centers[voice]
      if center and field == "grain_pitch" then S.grain_pitch_base[voice] = center[1]
      elseif center and field == "buf_pos" then S.buf_pos_base[voice] = center[2] end
      next_id = next_id + 1
    end
    rig_kept4, rig_kept4_centers = nil, nil
    return #ids
  end
end
"""
ARM_RESTORE = PARAM_RESTORER + """
local token = "%s"
local restore = restorer(rig_kept4, rig_kept4_centers)
rig_restore4 = function(owner)
  assert(owner == nil or owner == token, "different Section 4 snapshot")
  local count = restore()
  rig_restored4 = {token=token, count=count}
  rig_owner4, rig_restore4, rig_undo_setup4 = nil, nil, nil
end
rig.say("section4-ready-" .. token, {})
"""



def signals(rig):
    """The section's files, made once with sox in the rig's audio folder
    (16 s, 48 kHz, stereo): a sweep 200 to 3200 Hz, four tones a quarter
    each (300, 600, 1200, 2400 Hz), 0.1 s upward chirps 500 to 4000 Hz, a
    C4 tone and white noise."""
    rig.device.ssh(
        "mkdir -p {d} && cd {d} && "
        "( [ -f s4-sweep.wav ] || sox -n -r 48000 -c 2 -b 16 s4-sweep.wav synth 16 sine 200/3200 gain -12 ) && "
        "( [ -f s4-tones.wav ] || ( for f in 300 600 1200 2400; do sox -n -r 48000 -c 2 -b 16 s4-t$f.wav synth 4 "
        "sine $f gain -12; done; sox s4-t300.wav s4-t600.wav s4-t1200.wav s4-t2400.wav s4-tones.wav && "
        "rm -f -- s4-t300.wav s4-t600.wav s4-t1200.wav s4-t2400.wav ) ) && "
        "( [ -f s4-chirps.wav ] || sox -n -r 48000 -c 2 -b 16 s4-chirps.wav synth 0.1 sine 500-4000 gain -12 "
        "repeat 159 ) && "
        "( [ -f s4-chirps-rev.wav ] || sox s4-chirps.wav s4-chirps-rev.wav reverse ) && "
        "( [ -f s4-c4.wav ] || sox -n -r 48000 -c 2 -b 16 s4-c4.wav synth 16 sine 261.63 gain -12 ) && "
        "( [ -f s4-noise.wav ] || sox -n -r 48000 -c 2 -b 16 s4-noise.wav synth 16 whitenoise gain -18 )".format(
            d=RIG_AUDIO), timeout=120)
    return {name: norns.home() + "/%s/s4-%s.wav" % (RIG_AUDIO, name)
            for name in ("sweep", "tones", "chirps", "chirps-rev", "c4", "noise")}


# Keep the setup separate from parameter edit actions. In particular, the mute
# action ends sounding IO notes and the FX actions can discard a player's undo.
SETUP = """
local S, changed = rig.state(), {}
local function write(id, value, voice, mute)
  -- Even a silent norns control set echoes its mapping. Keep the player's
  -- mapping intact while setting this measurement's internal parameter.
  local maps = norns.pmap and norns.pmap.data
  local mapping = maps and maps[id]
  if mapping then maps[id] = nil end
  local ok, err = pcall(params.set, params, id, value, true)
  if mapping then maps[id] = mapping end
  if not ok then error(err) end
  if voice then S.voices[voice].values.mute = mute end
  send_param_to_engine(id, value)
end
rig_undo_setup4 = function()
  local errors = {}
  for i = #changed, 1, -1 do
    local row = changed[i]
    local ok, err = pcall(function()
      local current = params:get(row.id)
      if current == row.target or current == row.before then
        write(row.id, row.before, row.voice, row.mute)
      end
    end)
    if ok then table.remove(changed, i) else errors[#errors + 1] = tostring(err) end
  end
  update_voice_list()
  assert(#errors == 0, table.concat(errors, ", "))
  rig_undo_setup4 = nil
end
local function set(id, target, voice)
  local before = params:get(id)
  if before == target then return end
  changed[#changed + 1] = {id=id, before=before, target=target, voice=voice,
    mute=voice and S.voices[voice].values.mute}
  write(id, target, voice, target)
end
for v = 2, 7 do set("v" .. v .. "_mute", 1, v) end
for _, id in ipairs({"drift_amount", "filter_mix", "shimmer_delay", "shimmer_reverb", "delay_mix", "reverb_mix"}) do
  set(id, 0)
end
update_voice_list()
"""


def restore_parameters(rig, token, count, started, allow_lost=False):
    """The workstation journal decides which writes the caller could have made.
    With `allow_lost` (a killed run's recovery), a matron holding no Section 4
    snapshot at all (a script load cleared its globals, and with them the
    params to put back) answers "lost" instead of failing (#1795); returns
    whether the parameters were lost."""
    receipt = uuid.uuid4().hex
    if started:
        marker = "rig-put-" + receipt
        command = ('local token = "%s"; if rig_restore4 then rig_restore4(token) end; '
                   'assert(rig_restored4 and rig_restored4.token == token, "snapshot was not restored"); '
                   'print("rig-put-" .. "%s" .. " " .. rig_restored4.count)') % (token, receipt)
        expected = marker + " " + str(count)
        if allow_lost:
            command = ('if not rig_owner4 and not rig_restore4 and not rig_restored4 then '
                       'print("rig-put-" .. "%s" .. " lost") else %s end') % (receipt, command)
            reply = rig.device.lua(command, wait=10, until=marker)
            if marker + " lost" in (line.strip() for line in reply.splitlines()):
                return True
            if expected not in (line.strip() for line in reply.splitlines()):
                raise norns.RigError("Section 4 parameter restoration unconfirmed: %r" % reply[-200:])
            return False
    else:
        marker = expected = "rig-setup-restored " + receipt
        command = ('assert(not rig_owner4 or rig_owner4 == "%s", "different Section 4 snapshot"); '
                   'if rig_owner4 then if rig_undo_setup4 then rig_undo_setup4() end; '
                   'rig_owner4, rig_restore4, rig_kept4, rig_kept4_centers = nil, nil, nil, nil end; '
                   'print("rig-setup-restored " .. "%s")') % (token, receipt)
    reply = rig.device.lua(command, wait=10, until=marker)
    if expected not in (line.strip() for line in reply.splitlines()):
        raise norns.RigError("Section 4 %s restoration unconfirmed: %r" %
                             ("parameter" if started else "setup", reply[-200:]))
    return False


def begin(rig, files=None):
    """Recover the previous transaction before replacing either of its snapshots."""
    token = uuid.uuid4().hex
    kept = norns.keep_files(rig, late.KEPT if files is None else files, defer_workload=True)
    count = None
    try:
        prepare = ('assert(not rig_owner4 and not rig_restore4, "Section 4 restoration outstanding"); '
                   'if rig_undo_setup4 then rig_undo_setup4() end; rig_restored4 = nil; ')
        reply = rig.device.lua(prepare + KEEP % ", ".join('["%s"] = true' % g for g in GLOBALS),
                               wait=5, until="rig-kept")
        counts = re.findall(r"^\s*rig-kept ([1-9][0-9]*)\s*$", reply, re.MULTILINE)
        if len(counts) != 1:
            raise norns.RigError("the params were not kept: %r" % reply[-200:])
        count = int(counts[0])
        ownership = " section4 %s %d" % (token, count)
        norns.file_workload_phase(kept, "prepared" + ownership)
        kind = "section4-setup-" + token
        rig.report('rig_owner4 = "%s"; ' % token + SETUP + 'rig.say("section4-setup-" .. "%s", {})' % token, kind)
        rig.report(ARM_RESTORE % token, "section4-ready-" + token)
        norns.file_workload_phase(kept, "started" + ownership)
        return {"files": kept, "token": token, "count": count}
    except BaseException as source_error:
        try:
            if count is not None:
                # Even if publishing "started" got interrupted after the rename,
                # this caller has not received the files. Keep the prepared journal
                # and its originals when the provisional rollback is unconfirmed.
                norns.file_workload_phase(kept, "prepared" + ownership)
                restore_parameters(rig, token, count, started=False)
            norns.discard_unused_files(rig, kept)
        except BaseException as error:
            raise source_error from error
        raise


def end(rig, kept, finish_slot=None):
    kept.pop("cleanup_errors", None)
    slot_error = None
    try:
        if not kept.get("slot_finished"):
            if finish_slot is None:
                rig.report("rig.stop_all(); clear_buffer(8); rig.status()", "status")
                time.sleep(0.5)
            else:
                rig.report("rig.stop_all(); rig.status()", "status")
                finish_slot()
            kept["slot_finished"] = True
    except BaseException as error:
        slot_error = error
    try:
        restore_parameters(rig, kept["token"], kept["count"], started=True)
    except BaseException as error:
        if slot_error is None:
            raise
        kept["cleanup_errors"] = "slot cleanup: %s; parameter restore: %s" % (
            str(slot_error) or type(slot_error).__name__, str(error) or type(error).__name__)
        raise slot_error from error
    if slot_error is not None:
        raise slot_error
    norns.put_back_files(rig, kept["files"])


def error_detail(error):
    details = []
    seen = set()
    while error is not None and id(error) not in seen:
        seen.add(id(error))
        details.append(str(error) or type(error).__name__)
        error = error.__cause__
    return "; ".join(details)


@contextmanager
def measurement(rig, out, item, name, judge_audio, *, capture=None, prepare=None):
    """Close the observation and restore the fixture. A partial-aware judge can publish a stopped capture."""
    errors = []
    kept = None
    # Existing callers enter with their listeners running. A prepared capture
    # stages its signals before either opening listeners or touching the player.
    listening = prepare is None
    try:
        prepared = None
        if prepare is not None:
            prepared = prepare(rig)
            rig.listen(SECTION)
            listening = True
        kept = begin(rig)
        yield prepared
    except BaseException as error:
        out["acquisition_error"] = error_detail(error)
        errors.append(error)

    if kept is not None:
        try:
            end(rig, kept)
        except BaseException as error:
            out["restore_error"] = kept.get("cleanup_errors") or error_detail(error)
            errors.append(error)
    if listening:
        try:
            out["consoles"], out["faults"] = rig.quiet(out, preserve_faults=True)
        except BaseException as error:
            out["console_error"] = error_detail(error)
            errors.append(error)
    if capture is not None or "acquisition_error" not in out:
        try:
            rig.save_json(SECTION, name, out, run=capture)
            rig.verdict(item, *judge_audio(out), evidence=SECTION + "/" + name + ".json")
        except BaseException as error:
            errors.append(error)
    if len(errors) > 1:
        raise errors[0] from errors[1]
    if errors:
        raise errors[0]
    # Keep interrupted, failed and pending recordings under their original names.
    # The published result also incorporates engine probes and command counts.
    if capture is None or os.environ.get("RIG_KEEP_WAVS"):
        return
    verdict = rig.read_json("verdicts.json", {}).get(item, {})
    if (verdict.get("verdict") == judge.PASSED
            and verdict.get("evidence_ids", {}).get(SECTION + "/" + name + ".json") == capture["capture"]):
        for receipt in out["recordings"].values():
            os.remove(os.path.join(rig.out, receipt["path"]))


def voice_plain(rig, voice=1, source=None, **values):
    """The voice's params at their defaults (its mute off), a short attack
    and release, then `values` (v<voice>_<key>); source: a v_source index."""
    sets = "".join('params:set("v%d_%s", %s); ' % (voice, key, value) for key, value in values.items())
    rig.report('rig.stop_all(); for _, p in ipairs(params.params) do if p.id and p.id:match("^v%d_") and p.set_default '
               'and not p.id:match("_mute$") then p:set_default() end end; params:set("v%d_mute", 0); '
               'params:set("v%d_attack", 0.05); params:set("v%d_release", 0.1); %s%s rig.status()' % (
                   voice, voice, voice, voice, ('params:set("v%d_source", %d); ' % (voice, source)) if source else "",
                   sets), "status")


def load(rig, path):
    rig.report('load_buffer(8, "%s"); rig.status()' % path, "status")
    time.sleep(0.3)
    return section3.wait_loaded(rig, 8)


def sets(rig, **values):
    rig.report("".join('params:set("%s", %s); ' % (k, v) for k, v in values.items()) + "rig.status()", "status")


def capture_wav(rig, capture_record, name, local, *, incomplete=None):
    """Bind a completed take to its capture before the next acoustic measurement."""
    from section8_timing import digest
    receipt = {"path": os.path.relpath(local, rig.out), "size": os.path.getsize(local), "sha256": digest(local)}
    if incomplete is None:
        capture_record["recordings"][name] = receipt
    else:
        receipt["reason"] = error_detail(incomplete)
        capture_record.setdefault("incomplete_recordings", {})[name] = receipt
    return receipt


def take(rig, seconds, name, capture_record=None):
    """Read a take. A capture that owns its WAVs decides when it is safe to discard them."""
    if capture_record is None:
        local, summary = rig.record(seconds, name, SECTION, keep=True)
        rate, channels = wavmeasure.read_wav(local)
        if not os.environ.get("RIG_KEEP_WAVS"):
            os.remove(local)
    else:
        from rig import ENGINE_OUT
        # jack_rec accepts whole seconds. Keep the raw take, but score only
        # the requested interval on both normal and interrupted transfers.
        handle = rig.record_start(math.ceil(seconds), name + "-" + capture_record["capture"])
        handle.update(complete_take=True, measurement_seconds=seconds)
        expected = handle.get("channels", len(ENGINE_OUT))

        def read_capture(local):
            try:
                decoded = wavmeasure.read_wav(local, measurement_seconds=seconds, expected_channels=expected)
            except BaseException as error:
                capture_wav(rig, capture_record, name, local, incomplete=error)
                raise
            receipt = capture_wav(rig, capture_record, name, local)
            receipt["expected_channels"] = expected
            return decoded

        try:
            local, summary = rig.record_finish(handle, SECTION, keep=True)
        except BaseException as source:
            # Fetch can succeed before recorder cleanup or its audio summary fails.
            try:
                if handle.get("fetched_wav"):
                    read_capture(handle["fetched_wav"])
                elif handle.get("unqualified_wav"):
                    capture_wav(rig, capture_record, name, handle["unqualified_wav"], incomplete=source)
            except BaseException as error:
                raise source from error
            raise
        rate, channels = read_capture(local)
    return rate, channels, summary


@contextmanager
def measured_take(rig, seconds, name, capture_record, *, summarize=False):
    """Measure a fully fetched WAV before propagating a later recorder error."""
    try:
        reading = take(rig, seconds, name, capture_record)
    except BaseException as source:
        receipt = capture_record["recordings"].get(name)
        if not receipt:
            raise
        try:
            from section8_timing import digest
            path = os.path.join(rig.out, receipt["path"])
            if os.path.getsize(path) != receipt["size"] or digest(path) != receipt["sha256"]:
                raise ValueError("fetched WAV differs from its capture receipt")
            rate, channels = wavmeasure.read_wav(path, measurement_seconds=seconds,
                                                 expected_channels=receipt.get("expected_channels"))
            summary = None
            if summarize:
                try:
                    summary = wavmeasure.analyze(channels, rate)
                except Exception as error:
                    receipt["summary_error"] = error_detail(error)
            yield rate, channels, summary
        except BaseException as reading_error:
            raise source from reading_error
        raise
    yield reading


def clicks_of(summary):
    return max(len(channel.get("clicks") or []) for channel in summary["channels"][:2])


def window_dominants(samples, rate, seconds=1.0, skip=1.5):
    """Pitch and AC RMS for each complete window. Silence has no pitch."""
    step = int(seconds * rate)
    pitches, levels = [], []
    for i in range(int(skip * rate), len(samples) - step + 1, step):
        window = samples[i:i + step]
        mean = sum(window) / step
        audio = [x - mean for x in window]
        # A tone between the two FFTs can make the full second audible while both FFTs see silence.
        size, frames = 8192, 2
        level = min(wavmeasure.spectrum_frame_levels(audio, size, frames))
        hz = wavmeasure.dominant_frequency(audio, rate, size=size, frames=frames) if level >= judge.LATE_SILENT_DB else None
        levels.append(round(level, 2))
        pitches.append(round(hz, 2) if hz else None)
    return pitches, levels


def pitch_ratio(pitches, harmonic=False):
    if not pitches or None in pitches:
        return None
    ratio = wavmeasure.harmonic_ratio(pitches) if harmonic else max(pitches) / min(pitches)
    return round(ratio, 3)


def tone_hz(samples, rate, skip=1.5):
    return round(wavmeasure.dominant_frequency(samples[int(skip * rate):], rate, size=16384, frames=4), 2)


def series(samples, rate, skip=1.5):
    return wavmeasure.series_levels(samples[int(skip * rate):], rate, F1, F2)


def line(samples, rate, skip=1.5):
    stands, hz = wavmeasure.am_prominence(samples[int(skip * rate):], rate, step_hz=judge.BUZZ_STEP_HZ)
    return [round(stands, 2), round(hz, 2)]


def buzz(samples, rate, skip=1.5):
    depth, hz = wavmeasure.am_line(samples[int(skip * rate):], rate)
    return [round(depth, 2), round(hz, 2)]


SWEEP = (300.0, 700.0, 80, 0.05)  # 4.1's sweep in the voice ring: from, to (Hz, no octave apart), steps, s a step
RING_SCAN = 0.25  # the frozen read point moved back through the ring (ring lengths a second): hold mode replays it
# the spectral writer goes on from the write head (docs/notes/engine/freeze.md), so the 4 s ring holds the
# sweep until it has written round it once: the scanning grains read that older audio until then
SPECTRAL_FILL_S = 5.0
SWEEP_LUA = ('clock.run(function() for i = 0, %d do params:set("v1_freq", %g * (%g / %g) ^ (i / %d)); '
             'clock.sleep(%g) end; print("rig-swept") end)')
MODE_LINE = 'postln("rig-mode " ++ Crone.engine.areaState[\\freeze][\\mode][0])'
# 4.1's buzz proof: what Strata plays, modulated 10 % deep at 40 Hz for
# 6 s (a buzz as BUZZ_DB defines one), at the root
# node's tail (after the master), freed by its own envelope
BUZZ = ("{ var e = Line.kr(1, 1, 6, doneAction: 2); "
        "ReplaceOut.ar(0, In.ar(0, 2) * (1 + (0.1 * SinOsc.ar(%g)))); Silent.ar }"
        ".play(RootNode(Crone.server), 0, nil, \\addToTail); postln(\"rig: injected buzz\")" % judge.BUZZ_PROOF_HZ)


def sweep_then_freeze(rig, mode):
    """Voice 1 (a running synth voice) unfrozen, its freeze mode set, a
    sweep played into its ring, then frozen; the mode the engine holds."""
    sets(rig, v1_freeze=0)
    sets(rig, v1_freeze_mode=mode, v1_freq=SWEEP[0])
    time.sleep(0.5)
    low, high, steps, step_s = SWEEP
    rig.device.lua(SWEEP_LUA % (steps, low, high, low, steps, step_s), wait=steps * step_s + 5, until="rig-swept")
    sets(rig, v1_freeze=1)
    time.sleep(0.5)
    reply = rig.device.sc(MODE_LINE, wait=5, until="rig-mode")
    found = [line.split("rig-mode ", 1)[1].strip() for line in reply.splitlines() if "rig-mode " in line]
    return found[-1] if found else None


def spectral_buzz_proof(rig, out):
    """Finish the recording even when the in-flight buzz injection is interrupted."""
    name = "freeze-spectral-buzz-proof"
    handle = rig.record_start(6, name + "-" + out["capture"])
    handle["complete_take"] = True
    errors = []
    try:
        time.sleep(0.5)
        rig.device.sc(BUZZ, wait=1)
    except BaseException as error:
        errors.append(error)
    injected = not errors
    try:
        local, _ = rig.record_finish(handle, SECTION, keep=True)
    except BaseException as error:
        errors.append(error)
        local = handle.get("fetched_wav")
    try:
        if local:
            try:
                rate, channels = wavmeasure.read_wav(local, complete_seconds=6, expected_channels=2)
            except Exception as error:
                capture_wav(rig, out, name, local, incomplete=error)
                raise
            capture_wav(rig, out, name, local)
            if injected:
                out["spectral"]["line_proof"] = line(channels[0][int(2.5 * rate):int(5.5 * rate)], rate, skip=0)
        elif handle.get("unqualified_wav"):
            capture_wav(rig, out, name, handle["unqualified_wav"], incomplete=errors[-1])
    except BaseException as error:
        errors.append(error)
    if len(errors) > 1:
        raise errors[0] from errors[1]
    if errors:
        raise errors[0]


def spectral_sweeps(rig, out):
    """Save each mode and recording as it is measured, including sweeps completed before a later interruption."""
    trials = []
    only = {}
    spectral = out["spectral"] = {"trials": trials, "only_spectral": only, "max_band_db": []}
    modes = set()

    def spectral_mode():
        mode = sweep_then_freeze(rig, MODE_SPECTRAL)
        modes.add(mode)
        wrong = sorted(m for m in modes if m is not None and m != "spectral")
        spectral["mode"] = "/".join(wrong) if wrong else (None if None in modes else "spectral")
        return mode

    sets(rig, v1_grain_spread=1, v1_buf_scan=RING_SCAN)
    for trial in range(judge.SPECTRAL_TRIALS):
        mode = spectral_mode()
        time.sleep(SPECTRAL_FILL_S)
        with measured_take(rig, 6, "freeze-spectral-%d" % (trial + 1), out, summarize=True) as (rate, channels, summary):
            reading = {"mode": mode}
            trials.append(reading)
            if summary is not None:
                reading["clicks"] = clicks_of(summary)
                spectral["scan_clicks"] = sum(t["clicks"] for t in trials)
            pitches, levels = window_dominants(channels[0], rate)
            reading.update(hz=pitches, fft_window_db=levels, ratio=pitch_ratio(pitches, harmonic=True))
            if reading["ratio"] is not None:
                only["spectral_ratio"] = max(t["ratio"] for t in trials if t["ratio"] is not None)
            reading["line"] = line(channels[0], rate)
            spectral["line"] = max((t["line"] for t in trials), key=lambda value: value[0])
            reading["buzz"] = buzz(channels[0], rate)
            spectral["buzz"] = max((t["buzz"] for t in trials), key=lambda value: value[0])
            held = channels[0][int(1.5 * rate):]
            reading["max_band_db"] = round(wavmeasure.spectral_drift(held, rate, span_db=10)["max_band_db"], 2)
            spectral["max_band_db"].append(reading["max_band_db"])
    spectral_buzz_proof(rig, out)
    only["hold_mode_read"] = sweep_then_freeze(rig, MODE_HOLD)
    with measured_take(rig, 6, "freeze-spectral-hold-mode", out) as (rate, channels, _):
        pitches, spectral["hold_fft_db"] = window_dominants(channels[0], rate)
        only.update(hold_ratio=pitch_ratio(pitches, harmonic=True), hold_hz=pitches)
    # Scanned holds cross the writer head. Only the unscanned hold supplies the player's click count.
    sets(rig, v1_buf_scan=0)
    mode = spectral_mode()
    time.sleep(1)
    with measured_take(rig, 6, "freeze-spectral-unscanned", out, summarize=True) as (rate, channels, summary):
        unscanned = spectral["unscanned"] = {"mode": mode, "scanned": False}
        if summary is not None:
            unscanned["clicks"] = spectral["clicks"] = clicks_of(summary)
        trials.append(unscanned)
        _, unscanned["fft_window_db"] = window_dominants(channels[0], rate)
        unscanned["line"] = line(channels[0], rate)
        spectral["line"] = max(spectral["line"], unscanned["line"], key=lambda value: value[0])
    sets(rig, v1_freeze=0, v1_freeze_mode=MODE_HOLD, v1_grain_spread=0, v1_buf_scan=0)


def freeze_hold(rig):
    """4.1 (see judge.freeze_hold)."""
    norns.require_window(rig, "freeze_hold")
    capture = dict(rig.this_run(), capture=uuid.uuid4().hex)
    out = {"f1": F1, "f2": F2, "capture": capture["capture"], "recordings": {}}
    with measurement(rig, out, "4.1", "freeze-hold", judge.freeze_hold, capture=capture, prepare=signals) as files:
        tier = out["tier"] = rig.device.lua_value("rig.state().performance.tier")
        # 100 grains a second: the grains' own rate stays above am_line's band (15-80 Hz), so a line there is a buzz
        voice_plain(rig, source=1, type=TYPE_WAVE, freq=F1, grain_density=100)
        rig.report("toggle_voice(1); rig.status()", "status")
        out["voice"] = {key: rig.device.lua_value('params:string("v1_%s")' % key)
                        for key in ("type", "freq", "source", "grain_spread", "freeze_mode")}
        time.sleep(2)
        sets(rig, v1_freq=F2)
        time.sleep(1)
        with measured_take(rig, 4.5, "freeze-synth-control", out) as (rate, channels, _):
            synth = out["synth"] = {"control": series(channels[0], rate)}
            synth["control_hz"] = tone_hz(channels[0], rate)
        sets(rig, v1_freq=F1)
        time.sleep(4.5)  # the voice ring (4 s) holds only f1
        sets(rig, v1_freeze=1)
        time.sleep(0.5)
        sets(rig, v1_freq=F2)
        time.sleep(0.5)
        with measured_take(rig, 5, "freeze-synth", out, summarize=True) as (rate, channels, summary):
            if summary is not None:
                synth["clicks"] = clicks_of(summary)
            synth["frozen"] = series(channels[0], rate)
            synth["frozen_hz"] = tone_hz(channels[0], rate)
            synth["buzz"] = buzz(channels[0], rate)
        sets(rig, v1_freeze=0, v1_freq=F1)
        out["spectral"] = None
        if tier == "high":
            spectral_sweeps(rig, out)
        rig.report("rig.stop_all(); rig.status()", "status")
        out["buffer_seconds"] = load(rig, files["sweep"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_spread=0, buf_scan=1)
        rig.report("toggle_voice(1); rig.status()", "status")
        time.sleep(1)
        with measured_take(rig, 6, "freeze-buffer-control", out) as (rate, channels, _):
            moving, moving_db = window_dominants(channels[0], rate)
            buffer = out["buffer"] = {"control_hz": moving, "control_fft_db": moving_db, "control_ratio": pitch_ratio(moving)}
        sets(rig, v1_freeze=1)
        time.sleep(0.5)
        with measured_take(rig, 6, "freeze-buffer", out, summarize=True) as (rate, channels, summary):
            if summary is not None:
                buffer["clicks"] = clicks_of(summary)
            held, held_db = window_dominants(channels[0], rate)
            buffer.update(frozen_hz=held, frozen_fft_db=held_db, frozen_ratio=pitch_ratio(held))
        sets(rig, v1_freeze=0)
    return 0


TONES = (300, 600, 1200, 2400)


def tone_bands(samples, rate, skip=1.5):
    levels = wavmeasure.band_levels(samples[int(skip * rate):], rate, [(f * 0.95, f * 1.05) for f in TONES], size=8192)
    return {str(f): round(level, 2) for f, level in zip(TONES, levels)}


def onset_tones(samples, rate):
    """Each separate grain's first tone: counts by TONES (within 8 %), and
    the share on the region's (600 Hz)."""
    peaks = wavmeasure.frame_peaks(samples, rate, size=1024, hop_ms=5, floor_db=-60)
    counts = {}
    onsets = wavmeasure.grain_onsets(peaks, hop_ms=5)
    for _, f in onsets:
        near = [tone for tone in TONES if abs(f / tone - 1) < 0.08]
        key = str(near[0]) if near else "other"
        counts[key] = counts.get(key, 0) + 1
    return {"onsets": len(onsets), "tones": counts, "inside": round(counts.get("600", 0) / max(1, len(onsets)), 3)}


SHORT_S = 0.15  # 4.2's short region (s)
ESCAPE_OVER, ESCAPE_TAKES = 0.04, 6  # the escape proof's region this much too long, read over these takes


def loop_region(rig):
    """4.2 (see judge.loop_region)."""
    norns.require_window(rig, "loop_region")
    capture = dict(rig.this_run(), capture=uuid.uuid4().hex)
    out = {"spill": {}, "capture": capture["capture"], "recordings": {}}
    with measurement(rig, out, "4.2", "loop-region", judge.loop_region, capture=capture, prepare=signals) as files:
        out["buffer_seconds"] = load(rig, files["tones"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.05, grain_density=10, grain_spread=1, buf_scan=1,
                    loop_length=0.25, loop_start=0.25)
        rig.report("toggle_voice(1); rig.status()", "status")
        for name, values in (("forward", {"v1_reverse": 0}), ("reverse", {"v1_reverse": 100}),
                             ("proof", {"v1_reverse": 0, "v1_loop_length": 0.3})):
            sets(rig, **values)
            time.sleep(1)
            with measured_take(rig, 7.5, "loop-" + name, out) as (rate, channels, _):
                out[name] = onset_tones(channels[0][int(1.5 * rate):], rate)
        # a short region (SHORT_S) at a tone's edge, every grain an edge grain: forward from the 300|600 Hz
        # boundary (a start before it begins on 300 Hz), reversed up to the 600|1200 Hz boundary (a start past
        # it begins on 1200 Hz)
        short_length = SHORT_S / out["buffer_seconds"][0]
        out["short"] = {"onsets": 0, "outside": 0}
        for name, start, reverse in (("forward", 0.25, 0), ("reverse", 0.5 - short_length, 100)):
            sets(rig, v1_reverse=reverse, v1_loop_length=short_length)
            sets(rig, v1_loop_start=start)
            time.sleep(1)
            region = [rig.device.lua_value('params:get("v1_loop_%s")' % key) for key in ("start", "length")]
            with measured_take(rig, 7.5, "loop-short-" + name, out) as (rate, channels, _):
                result = onset_tones(channels[0][int(1.5 * rate):], rate)
                result.update(region=region, outside=result["onsets"] - result["tones"].get("600", 0))
                out["short"][name] = result
                out["short"]["onsets"] += result["onsets"]
                out["short"]["outside"] += result["outside"]
        # the escape proof: the region 4 % too long (into the 1200 Hz quarter), forward, over ESCAPE_TAKES takes
        sets(rig, v1_reverse=0, v1_loop_length=0.25)
        sets(rig, v1_loop_start=0.25, v1_loop_length=0.25 * (1 + ESCAPE_OVER))
        time.sleep(1)
        out["escape"] = {"over": ESCAPE_OVER, "onsets": 0, "outside": 0, "takes": [], "expected_takes": ESCAPE_TAKES,
                         "region": [rig.device.lua_value('params:get("v1_loop_%s")' % key) for key in ("start", "length")]}
        for trial in range(ESCAPE_TAKES):
            with measured_take(rig, 7.5, "loop-escape-%d" % (trial + 1), out) as (rate, channels, _):
                result = onset_tones(channels[0][int(1.5 * rate):], rate)
                out["escape"]["takes"].append(result)
                out["escape"]["onsets"] += result["onsets"]
                out["escape"]["outside"] += result["onsets"] - result["tones"].get("600", 0)
        # long grains, told: they play on past the region (as designed)
        sets(rig, v1_loop_length=0.25)
        sets(rig, v1_loop_start=0.25, v1_grain_size=0.5, v1_grain_density=20)
        for name, reverse in (("forward", 0), ("reverse", 100)):
            sets(rig, v1_reverse=reverse)
            time.sleep(1)
            with measured_take(rig, 5.5, "loop-spill-" + name, out) as (rate, channels, _):
                out["spill"][name] = tone_bands(channels[0], rate)
    return 0


CHIRP_REFERENCE_SECONDS = 4  # the source-file window used to calibrate the rising fraction
QUANT_GRAIN = (0.08, 4)  # 4.3's separate grains: size (s), density (a second): 170 ms of silence between
QUANT_SETTLE = 9  # hops after a grain's first voiced frame: the 2048-sample frame read inside the grain


def grain_pitches(samples, rate):
    """Each separate grain's pitch, read by a frame inside it."""
    peaks = wavmeasure.frame_peaks(samples, rate, size=2048, hop_ms=5, floor_db=-50)
    return [f for _, f in wavmeasure.grain_onsets(peaks, hop_ms=5, settle=QUANT_SETTLE)]


def quantize_takes(rig, setting, out):
    """Record the number of grains and in-key grains contributed by each take."""
    by_take = []
    out["quantize"][setting] = {"by_take": by_take}
    pitches = out["grain_hz"][setting] = []
    for trial in range(judge.MIN_QUANTIZE_TAKES):
        with measured_take(rig, 7.5, "quantize-%s-%d" % (setting, trial + 1), out) as (rate, channels, _):
            frequencies = grain_pitches(channels[0][int(1.5 * rate):], rate)
            fraction = wavmeasure.in_scale_fraction([(0, hz, 0) for hz in frequencies], 0, MAJOR)
            by_take.append({"grains": len(frequencies), "in_key": round(fraction * len(frequencies))})
            pitches.extend(round(hz, 1) for hz in frequencies)


def file_rising(rig, path, name, out):
    """rising_fraction of a sox file itself (4 s of its first channel)."""
    name = "reference-" + name
    local = rig.evidence_path(SECTION, "%s-%s.wav" % (name, out["capture"]))
    try:
        rig.device.fetch(path, local)
    except BaseException as source:
        # rsync may already have published the destination before its reply was lost.
        if not os.path.islink(local) and os.path.isfile(local):
            try:
                wavmeasure.read_wav(local, require_complete=True)
                capture_wav(rig, out, name, local)
            except BaseException as error:
                raise source from error
        raise
    rate, channels = wavmeasure.read_wav(local, require_complete=True)
    capture_wav(rig, out, name, local)
    frames = CHIRP_REFERENCE_SECONDS * rate
    if len(channels[0]) < frames:
        raise norns.RigError("%s has fewer than %s seconds of reference audio" % (name, CHIRP_REFERENCE_SECONDS))
    peaks = wavmeasure.frame_peaks(channels[0][:frames], rate, size=1024, hop_ms=5, floor_db=-60)
    return round(wavmeasure.rising_fraction(peaks), 3)


def variation(rig):
    """4.3 (see judge.variation)."""
    norns.require_window(rig, "variation")
    capture = dict(rig.this_run(), capture=uuid.uuid4().hex)
    out = {"capture": capture["capture"], "recordings": {}, "rising": {}, "spread": {}, "in_scale": {},
           "references": {}, "quantize": {}, "grain_hz": {}}
    with measurement(rig, out, "4.3", "variation", judge.variation, capture=capture, prepare=signals) as files:
        load(rig, files["chirps"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.05, grain_density=10, grain_spread=1)
        rig.report("toggle_voice(1); rig.status()", "status")
        for reverse in ("0", "100"):
            sets(rig, v1_reverse=reverse)
            time.sleep(1)
            with measured_take(rig, 5.5, "reverse-" + reverse, out) as (rate, channels, _):
                peaks = wavmeasure.frame_peaks(channels[0][int(1.5 * rate):], rate, size=1024, hop_ms=5, floor_db=-60)
                out["rising"][reverse] = round(wavmeasure.rising_fraction(peaks), 3)
        rig.report("rig.stop_all(); rig.status()", "status")
        # the references: sox's chirps read as files, and its reversed chirps through Strata at reverse 0
        out["references"]["straight_file"] = file_rising(rig, files["chirps"], "chirps", out)
        out["references"]["reversed_file"] = file_rising(rig, files["chirps-rev"], "chirps-rev", out)
        load(rig, files["chirps-rev"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.05, grain_density=10, grain_spread=1)
        rig.report("toggle_voice(1); rig.status()", "status")
        time.sleep(1)
        with measured_take(rig, 5.5, "reverse-reference", out) as (rate, channels, _):
            peaks = wavmeasure.frame_peaks(channels[0][int(1.5 * rate):], rate, size=1024, hop_ms=5, floor_db=-60)
            out["references"]["reversed_through"] = round(wavmeasure.rising_fraction(peaks), 3)
        rig.report("rig.stop_all(); rig.status()", "status")
        load(rig, files["c4"])
        # quantize per grain: short separate grains, each one's pitch read inside it, over several takes
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=QUANT_GRAIN[0], grain_density=QUANT_GRAIN[1],
                    grain_spread=0, pitch_jitter=12)
        sets(rig, scale=SCALE_MAJOR, root=ROOT_C)
        rig.report("toggle_voice(1); rig.status()", "status")
        for name, quantize in (("on", 1), ("off", 0)):
            sets(rig, v1_quantize=quantize)
            time.sleep(1)
            quantize_takes(rig, name, out)
        rig.report("rig.stop_all(); rig.status()", "status")
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.2, grain_density=5, grain_spread=0)
        rig.report("toggle_voice(1); rig.status()", "status")
        for name, values in (("0", {"v1_pitch_jitter": 0, "v1_quantize": 0}),
                             ("12", {"v1_pitch_jitter": 12, "v1_quantize": 0}),
                             ("on", {"v1_pitch_jitter": 12, "v1_quantize": 1})):
            sets(rig, **values)
            time.sleep(1)
            with measured_take(rig, 7.5, "jitter-" + name, out) as (rate, channels, _):
                peaks = wavmeasure.frame_peaks(channels[0][int(1.5 * rate):], rate, size=4096, hop_ms=20, floor_db=-50)
                if name == "on":
                    out["in_scale"]["on"] = round(wavmeasure.in_scale_fraction(peaks, 0, MAJOR), 3)
                else:
                    out["spread"][name] = round(wavmeasure.pitch_spread(peaks), 3)
                if name == "12":
                    out["in_scale"]["off"] = round(wavmeasure.in_scale_fraction(peaks, 0, MAJOR), 3)
    return 0


FILTER_BANDS = {"low": (150, 300), "mid": (900, 1100), "high": (4000, 8000)}


def per_hz_bands(samples, rate, skip=1.5):
    names = list(FILTER_BANDS)
    levels = wavmeasure.band_levels(samples[int(skip * rate):], rate, [FILTER_BANDS[n] for n in names], size=8192)
    return {n: round(level - 10 * math.log10(FILTER_BANDS[n][1] - FILTER_BANDS[n][0]), 2)
            for n, level in zip(names, levels)}


def level_db(channels, rate, skip=1.5):
    return round(max(wavmeasure.passage_db(c[int(skip * rate):]) for c in channels[:2]), 2)


def burst_tail_start(channels, rate):
    """Find one end of the stereo burst: the last 50 ms window on either
    return within 3 dB of the loudest. Skip 0.3 s to reach its tail."""
    windows = [wavmeasure.window_levels(samples, rate, 50.0) for samples in channels]
    loudest = max((max(levels) for levels, _ in windows if levels), default=None)
    if loudest is None or loudest == wavmeasure.FLOOR_DB:
        return None
    burst_end = max((i + 1) * size for levels, size in windows for i, level in enumerate(levels)
                    if level >= loudest - 3)
    return burst_end + int(0.3 * rate)


def tail_reading(tail, rate):
    mean = sum(tail) / len(tail) if tail else 0.0
    audio = [x - mean for x in tail]
    reading = {"seconds": len(tail) / rate, "rms_db": round(wavmeasure.passage_db(audio), 2)}
    reading["ringing_db"] = wavmeasure.tail_ringing(audio, rate, evidence=reading)
    reading["ringing_db_unrounded"] = True
    return reading


# The same disposable burst drives the ordinary takes and the proof, upstream
# of the master filter and FDN. Only the proof adds a decaying 1 kHz mode.
FDN_BURST = (r"{ |ring| var b = EnvGen.ar(Env([0, 1, 1, 0], [0.002, 1.2, 0.002])); "
             r"var r = EnvGen.ar(Env([0, 0, 1, 0.001], [1.202, 0.002, 1.5], [0, 0, \exp]), doneAction: 2); "
             r"(WhiteNoise.ar(0.58) * b) + (SinOsc.ar(1000) * ring * r) }")


def record_during(rig, seconds, name, action, keep=False, attempt=None):
    """Finish the recorder once, retaining the raw take if its stimulus is interrupted."""
    handle = rig.record_start(seconds, name)
    local = None
    try:
        try:
            action()
        except BaseException as source_error:
            try:
                local, _ = rig.record_finish(handle, SECTION, keep=True, analyze=False)
            except BaseException as capture_error:
                raise source_error from capture_error
            raise
        local, summary = rig.record_finish(handle, SECTION, keep=keep)
        return local, summary
    finally:
        if attempt is not None:
            # Removal or analysis can fail after this recorder's fetch succeeds.
            fetched = local or (handle.get("fetched_wav") if isinstance(handle, dict) else None)
            if fetched:
                attempt["wav"] = os.path.basename(fetched)


def fdn_tail(rig, name, ring=0, attempt=None):
    """Keep the raw take, its full-scale peaks and the same tail window on both returns."""
    token = uuid.uuid4().hex
    ended = "rig-fdn-ended-" + token
    burst = (r'{ Out.ar(Crone.engine.mixBus(\reverbSend).index, (%s.value(%s)) ! 2); '
             r'Silent.ar }.play(RootNode(Crone.server), 0, nil, \addToHead)'
             r'.onFree({ ("rig-fdn-ended-" ++ "%s").postln });') % (FDN_BURST, ring, token)
    def play():
        time.sleep(1)
        if ended not in rig.device.sc(burst, wait=5, until=ended):
            raise norns.RigError("FDN burst end unobserved for " + name)

    local, _ = record_during(rig, 6, name, play, keep=True, attempt=attempt)
    rate, channels = wavmeasure.read_wav(local)
    channels = channels[:2]
    start = burst_tail_start(channels, rate)
    end = start + int(judge.FDN_TAIL_S * rate) if start is not None else 0
    readings = []
    for samples in channels:
        reading = tail_reading(samples[start:end], rate)
        reading["capture_peak_db"] = wavmeasure.db(max(map(abs, samples), default=0.0))
        readings.append(reading)
    return {"wav": os.path.basename(local), "ring_amp": ring,
            "start_s": start / rate if start is not None else None, "channels": readings}


def bypass_returns(rig):
    """Each effect's return alone (voice 1's dry at 0, only that send):
    its level before the bypass, bypassed (after its fade) and lifted
    again; the C4 tone in buffer 8."""
    for name in judge.BYPASS_EFFECTS:
        other = "reverb" if name == "delay" else "delay"
        rig.report("rig.stop_all(); rig.status()", "status")
        time.sleep(4)  # the other effect's tail has gone
        voice_plain(rig, source=BUFFER_SOURCE, dry=0, **{name + "_send": 1, other + "_send": 0})
        sets(rig, **{name + "_mix": 1, other + "_mix": 0, name + "_bypass": 0})
        rig.report("toggle_voice(1); rig.status()", "status")
        time.sleep(2)
        for phase, bypassed in (("before", 1), ("bypassed", 0), ("after", None)):
            rate, channels, _ = take(rig, 4, "bypass-%s-%s" % (name, phase))
            yield name, phase, level_db(channels, rate)
            if bypassed is not None:
                sets(rig, **{name + "_bypass": bypassed})
                time.sleep(2)  # its fade and, lifted, the node made again and filled
    sets(rig, delay_mix=0.5, reverb_mix=0.5)


def measure_filter_sends(rig, out, files):
    load(rig, files["noise"])
    sets(rig, delay_mix=0, reverb_mix=0)
    voice_plain(rig, source=BUFFER_SOURCE, grain_spread=1, filter_freq=1000, filter_mix=1)
    rig.report("toggle_voice(1); rig.status()", "status")
    for name, values in (("lowpass", {"v1_filter_type": 1}), ("highpass", {"v1_filter_type": 2}),
                         ("bandpass", {"v1_filter_type": 3}), ("off", {"v1_filter_mix": 0})):
        sets(rig, **values)
        time.sleep(1)
        rate, channels, _ = take(rig, 5, "filter-" + name)
        out["filters"][name] = per_hz_bands(channels[0], rate)
    rig.report("rig.stop_all(); rig.status()", "status")
    sets(rig, delay_feedback=0, delay_time=0.25)
    for voice in (1, 7):
        time.sleep(5)  # what sounded before has gone
        voice_plain(rig, voice=voice, source=BUFFER_SOURCE, dry=0, delay_send=0, reverb_send=0)
        result = out["sends"].setdefault(str(voice), {})
        rig.report("toggle_voice(%d); rig.status()" % voice, "status")
        for name, values in (("delay_off", {"delay_mix": 1}), ("delay", {"v%d_delay_send" % voice: 1}),
                             ("reverb_off", {"v%d_delay_send" % voice: 0, "delay_mix": 0, "reverb_mix": 1}),
                             ("reverb", {"v%d_reverb_send" % voice: 1})):
            sets(rig, **values)
            time.sleep(1)
            rate, channels, _ = take(rig, 4, "send-%d-%s" % (voice, name))
            result[name] = level_db(channels, rate)
        sets(rig, reverb_mix=0, **{"v%d_mute" % voice: 1 if voice != 1 else 0})
        rig.report("rig.stop_all(); rig.status()", "status")
    # bypass: a C4 tone through both effects, untoggled, then each bypass on and off
    load(rig, files["c4"])
    voice_plain(rig, source=BUFFER_SOURCE)
    sets(rig, delay_mix=0.5, reverb_mix=0.5, delay_feedback=0.3)
    rig.report("toggle_voice(1); rig.status()", "status")
    time.sleep(2)
    _, _, summary = take(rig, 8, "bypass-control")
    bypass = out["bypass"] = {"control_clicks": clicks_of(summary), "toggles": 0, "returns": {}}
    def toggle():
        time.sleep(2.5)
        for effect in ("delay_bypass", "reverb_bypass"):
            for value in (1, 0):
                sets(rig, **{effect: value})
                bypass["toggles"] += 1
                time.sleep(1)

    _, summary = record_during(rig, 9, "bypass-toggles", toggle)
    bypass["clicks"] = clicks_of(summary)
    for effect, phase, level in bypass_returns(rig):
        bypass["returns"].setdefault(effect, {})[phase] = level
    rig.report("rig.stop_all(); rig.status()", "status")
    fdn = out["fdn"]
    if fdn["tier"] == "high":
        # Reproduce the default FDN room and damping regardless of the player's previous scene.
        sets(rig, delay_mix=0, reverb_mix=1, reverb_size=0.8, reverb_damp=0.5)
        fdn["tails"] = []
        for trial in range(judge.FDN_TRIALS):
            time.sleep(5)  # the tail before has gone
            fdn["tails"].append(measure_fdn_take(rig, fdn, "fdn-ringing_db-%d" % (trial + 1)))
        time.sleep(5)
        fdn["proof_tail"] = measure_fdn_take(rig, fdn, "fdn-proof_ringing_db", ring=0.20)
        fdn["proof_kind"] = "rings"


def measure_fdn_take(rig, fdn, name, ring=0):
    attempt = {"name": name, "ring_amp": ring}
    try:
        return fdn_tail(rig, name, ring=ring, attempt=attempt)
    except BaseException:
        fdn["failed_take"] = attempt
        raise


def filter_sends(rig):
    """Save this run's evidence after cleanup, including on interruption."""
    norns.require_window(rig, "filter_sends")
    out = {"filters": {}, "sends": {}, "fdn": {}}
    errors = []
    kept = None
    listening = False

    def remember(stage, error):
        errors.append(error)
        detail = str(error) or type(error).__name__
        if stage == "restore" and kept.get("cleanup_errors"):
            detail = kept["cleanup_errors"]
        elif error.__cause__ is not None:
            detail += " (" + str(error.__cause__) + ")"
        out.setdefault("acquisition_errors", []).append(stage + ": " + detail)

    try:
        files = signals(rig)
        out["fdn"]["tier"] = rig.device.lua_value("rig.state().performance.tier")
        rig.listen(SECTION)
        listening = True
        kept = begin(rig)
        measure_filter_sends(rig, out, files)
    except BaseException as error:
        remember("acquisition", error)

    if kept is not None:
        try:
            end(rig, kept)
        except BaseException as error:
            remember("restore", error)
    if listening:
        try:
            out["consoles"], out["faults"] = rig.quiet(out, preserve_faults=True)
        except BaseException as error:
            remember("console", error)
    try:
        rig.save_json(SECTION, "filter-sends", out)
        rig.verdict("4.4", *judge.filter_sends(out), evidence="4/filter-sends.json")
    except BaseException as error:
        if errors:
            raise errors[0] from error
        raise
    if errors:
        raise errors[0]
    return 0
