"""Section 4 of #6 (the 3.2 sound features), by ear (`step freeze_hold`,
`loop_region`, `variation`, `filter_sends`): voice 1 alone (the other
voices muted, the scene tour and the patterns stopped), its params at
their defaults but for what each measure sets, test signals made with sox
loaded into buffer 8, Strata's output recorded and measured. Every measure
has its proof (a control the measure must tell apart). Voice 1's and voice
7's params, the globals each step sets, every voice's mute, buffer 8's
files and the tour and patterns are put back."""
import math
import os
import time

import judge
import norns
import late
import section3
import wavmeasure

SECTION = "4"
RIG_AUDIO = late.RIG_AUDIO
BUFFER_SOURCE = late.BUFFER_SOURCE
GLOBALS = ("drift_amount", "scale", "root", "delay_mix", "reverb_mix", "delay_bypass", "reverb_bypass", "delay_time",
           "delay_feedback", "reverb_size", "filter_mix", "shimmer_delay", "shimmer_reverb")
TYPE_WAVE, MODE_SPECTRAL, MODE_HOLD, SCALE_MAJOR, ROOT_C = 8, 2, 1, 2, 1
MAJOR = [0, 2, 4, 5, 7, 9, 11]
F1, F2 = 220.0, 330.0
AMP_PLAIN, AMP_LOW = 0.3, 0.05  # the voice's default amp, and 15.6 dB under it

# Kept in the Lua global rig_kept4: every number, option, control and
# binary param of voices 1 and 7, each voice's mute, and GLOBALS; put back
# with the types first, then the sources, then the rest in sorted order (a
# loop's length before its start)
KEEP = ('rig_kept4 = {}; local globals = {%s}; for _, p in ipairs(params.params) do local id = p.id; '
        'if id and ({[1] = true, [2] = true, [3] = true, [5] = true, [9] = true})[p.t] and (id:match("^v[17]_") or '
        'id:match("^v%%d_mute$") or globals[id]) then rig_kept4[id] = params:get(id) end end; '
        'local n = 0; for _ in pairs(rig_kept4) do n = n + 1 end; print("rig-kept " .. n)')
PUT_BACK = ('local ids = {}; for id in pairs(rig_kept4 or {}) do ids[#ids + 1] = id end; table.sort(ids, function(a, b) '
            'local function rank(id) return id:match("_type$") and 0 or id:match("_source$") and 1 or 2 end; '
            'if rank(a) ~= rank(b) then return rank(a) < rank(b) end; return a < b end); '
            'for _, id in ipairs(ids) do params:set(id, rig_kept4[id]) end; rig_kept4 = nil; print("rig-put " .. #ids)')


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
        "( [ -f s4-c4.wav ] || sox -n -r 48000 -c 2 -b 16 s4-c4.wav synth 16 sine 261.63 gain -12 ) && "
        "( [ -f s4-noise.wav ] || sox -n -r 48000 -c 2 -b 16 s4-noise.wav synth 16 whitenoise gain -18 )".format(
            d=RIG_AUDIO), timeout=120)
    return {name: norns.home() + "/%s/s4-%s.wav" % (RIG_AUDIO, name) for name in ("sweep", "tones", "chirps", "c4", "noise")}


def begin(rig):
    """The step's state kept and voice 1 alone; returns what end() needs."""
    reply = rig.device.lua(KEEP % ", ".join('["%s"] = true' % g for g in GLOBALS), wait=5, until="rig-kept")
    if "rig-kept" not in reply:
        raise RuntimeError("the params were not kept: %r" % reply[-200:])
    kept = {"files": norns.keep_files(rig, late.KEPT)}  # (the tour and the patterns: sections.QUIET)
    rig.report('for v = 2, 7 do params:set("v" .. v .. "_mute", 1) end; params:set("drift_amount", 0); '
               'params:set("filter_mix", 0); params:set("shimmer_delay", 0); params:set("shimmer_reverb", 0); '
               'params:set("delay_mix", 0); params:set("reverb_mix", 0); rig.status()', "status")
    return kept


def end(rig, kept):
    rig.report("rig.stop_all(); clear_buffer(8); rig.status()", "status")
    time.sleep(0.5)
    rig.device.lua(PUT_BACK, wait=10, until="rig-put")
    norns.put_back_files(rig, kept["files"])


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


def take(rig, seconds, name):
    """Strata's output for `seconds`: (rate, channels, summary); the WAV is removed."""
    local, summary = rig.record(seconds, name, SECTION, keep=True)
    rate, channels = wavmeasure.read_wav(local)
    if not os.environ.get("RIG_KEEP_WAVS"):  # kept only to look into a surprise
        os.remove(local)
    return rate, channels, summary


def clicks_of(summary):
    return max(len(channel.get("clicks") or []) for channel in summary["channels"][:2])


def window_dominants(samples, rate, seconds=1.0, skip=1.5):
    """The dominant frequency of each `seconds` window after `skip` s (jack_rec's start)."""
    step = int(seconds * rate)
    return [wavmeasure.dominant_frequency(samples[i:i + step], rate, size=8192, frames=2)
            for i in range(int(skip * rate), len(samples) - step + 1, step)]


def tone_hz(samples, rate, skip=1.5):
    return round(wavmeasure.dominant_frequency(samples[int(skip * rate):], rate, size=16384, frames=4), 2)


def series(samples, rate, skip=1.5):
    return wavmeasure.series_levels(samples[int(skip * rate):], rate, F1, F2)


def buzz(samples, rate, skip=1.5):
    depth, hz = wavmeasure.am_line(samples[int(skip * rate):], rate)
    return [round(depth, 2), round(hz, 2)]


def freeze_hold(rig):
    """4.1 (see judge.freeze_hold)."""
    files = signals(rig)
    tier = rig.device.lua_value("rig.state().performance.tier")
    out = {"f1": F1, "f2": F2, "tier": tier}
    rig.listen(SECTION)
    kept = begin(rig)
    try:
        # 100 grains a second: the grains' own rate stays above am_line's band (15-80 Hz), so a line there is a buzz
        voice_plain(rig, source=1, type=TYPE_WAVE, freq=F1, grain_density=100)
        rig.report("toggle_voice(1); rig.status()", "status")
        out["voice"] = {key: rig.device.lua_value('params:string("v1_%s")' % key)
                        for key in ("type", "freq", "source", "grain_spread", "freeze_mode")}
        time.sleep(2)
        sets(rig, v1_freq=F2)
        time.sleep(1)
        rate, channels, control = take(rig, 4.5, "freeze-synth-control")
        out["synth"] = {"control": series(channels[0], rate), "control_hz": tone_hz(channels[0], rate)}
        sets(rig, v1_freq=F1)
        time.sleep(4.5)  # the voice ring (4 s) holds only f1
        sets(rig, v1_freeze=1)
        time.sleep(0.5)
        sets(rig, v1_freq=F2)
        time.sleep(0.5)
        rate, channels, summary = take(rig, 5, "freeze-synth")
        out["synth"].update(frozen=series(channels[0], rate), frozen_hz=tone_hz(channels[0], rate),
                            clicks=clicks_of(summary), buzz=buzz(channels[0], rate))
        sets(rig, v1_freeze=0, v1_freq=F1)
        out["spectral"] = None
        if tier == "high":
            # the spectral freeze holds the voice's spectrum: its level stays when the amp falls 15.6 dB, while the
            # unfrozen control's falls with it (a retune is no test here: the magnitudes hold, the phases are the
            # running voice's)
            time.sleep(4.5)
            sets(rig, v1_freeze_mode=MODE_SPECTRAL)
            sets(rig, v1_freeze=1)
            time.sleep(1)
            rate, channels, _ = take(rig, 4.5, "freeze-spectral-before")
            before = level_db(channels, rate)
            sets(rig, v1_amp=AMP_LOW)
            time.sleep(0.5)
            rate, channels, summary = take(rig, 6, "freeze-spectral")
            held = channels[0][int(1.5 * rate):]
            out["spectral"] = {"level_change_db": round(level_db(channels, rate) - before, 2),
                               "clicks": clicks_of(summary), "buzz": buzz(channels[0], rate),
                               "max_band_db": round(wavmeasure.spectral_drift(held, rate, span_db=10)["max_band_db"], 2)}
            sets(rig, v1_freeze=0, v1_freeze_mode=MODE_HOLD, v1_amp=AMP_PLAIN)
            time.sleep(4.5)
            rate, channels, _ = take(rig, 4.5, "freeze-spectral-control-before")
            before = level_db(channels, rate)
            sets(rig, v1_amp=AMP_LOW)
            time.sleep(4.5)  # the ring holds only the quieter voice
            rate, channels, _ = take(rig, 4.5, "freeze-spectral-control")
            out["spectral"]["control_change_db"] = round(level_db(channels, rate) - before, 2)
            sets(rig, v1_amp=AMP_PLAIN)
        rig.report("rig.stop_all(); rig.status()", "status")
        out["buffer_seconds"] = load(rig, files["sweep"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_spread=0, buf_scan=1)
        rig.report("toggle_voice(1); rig.status()", "status")
        time.sleep(1)
        rate, channels, control = take(rig, 6, "freeze-buffer-control")
        moving = window_dominants(channels[0], rate)
        sets(rig, v1_freeze=1)
        time.sleep(0.5)
        rate, channels, summary = take(rig, 6, "freeze-buffer")
        held = window_dominants(channels[0], rate)
        out["buffer"] = {"control_hz": [round(f, 1) for f in moving], "frozen_hz": [round(f, 1) for f in held],
                         "control_ratio": round(max(moving) / min(moving), 3),
                         "frozen_ratio": round(max(held) / min(held), 3), "clicks": clicks_of(summary)}
        sets(rig, v1_freeze=0)
    finally:
        end(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "freeze-hold", out)
    rig.verdict("4.1", *judge.freeze_hold(out), evidence="4/freeze-hold.json")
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


def loop_region(rig):
    """4.2 (see judge.loop_region)."""
    files = signals(rig)
    out = {"spill": {}}
    rig.listen(SECTION)
    kept = begin(rig)
    try:
        out["buffer_seconds"] = load(rig, files["tones"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.05, grain_density=10, grain_spread=1, buf_scan=1,
                    loop_length=0.25, loop_start=0.25)
        rig.report("toggle_voice(1); rig.status()", "status")
        for name, values in (("forward", {"v1_reverse": 0}), ("reverse", {"v1_reverse": 100}),
                             ("proof", {"v1_reverse": 0, "v1_loop_length": 0.3})):
            sets(rig, **values)
            time.sleep(1)
            rate, channels, _ = take(rig, 7.5, "loop-" + name)
            out[name] = onset_tones(channels[0][int(1.5 * rate):], rate)
        # long grains, told: they play on past the region (as designed)
        sets(rig, v1_loop_length=0.25, v1_grain_size=0.5, v1_grain_density=20)
        for name, reverse in (("forward", 0), ("reverse", 100)):
            sets(rig, v1_reverse=reverse)
            time.sleep(1)
            rate, channels, _ = take(rig, 5.5, "loop-spill-" + name)
            out["spill"][name] = tone_bands(channels[0], rate)
    finally:
        end(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "loop-region", out)
    rig.verdict("4.2", *judge.loop_region(out), evidence="4/loop-region.json")
    return 0


def variation(rig):
    """4.3 (see judge.variation)."""
    files = signals(rig)
    out = {"rising": {}, "spread": {}, "in_scale": {}}
    rig.listen(SECTION)
    kept = begin(rig)
    try:
        load(rig, files["chirps"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.05, grain_density=10, grain_spread=1)
        rig.report("toggle_voice(1); rig.status()", "status")
        for reverse in ("0", "100"):
            sets(rig, v1_reverse=reverse)
            time.sleep(1)
            rate, channels, _ = take(rig, 5.5, "reverse-" + reverse)
            peaks = wavmeasure.frame_peaks(channels[0][int(1.5 * rate):], rate, size=1024, hop_ms=5, floor_db=-60)
            out["rising"][reverse] = round(wavmeasure.rising_fraction(peaks), 3)
        rig.report("rig.stop_all(); rig.status()", "status")
        load(rig, files["c4"])
        voice_plain(rig, source=BUFFER_SOURCE, grain_size=0.2, grain_density=5, grain_spread=0)
        sets(rig, scale=SCALE_MAJOR, root=ROOT_C)
        rig.report("toggle_voice(1); rig.status()", "status")
        for name, values in (("0", {"v1_pitch_jitter": 0, "v1_quantize": 0}),
                             ("12", {"v1_pitch_jitter": 12, "v1_quantize": 0}),
                             ("on", {"v1_pitch_jitter": 12, "v1_quantize": 1})):
            sets(rig, **values)
            time.sleep(1)
            rate, channels, _ = take(rig, 7.5, "jitter-" + name)
            peaks = wavmeasure.frame_peaks(channels[0][int(1.5 * rate):], rate, size=4096, hop_ms=20, floor_db=-50)
            if name == "on":
                out["in_scale"]["on"] = round(wavmeasure.in_scale_fraction(peaks, 0, MAJOR), 3)
            else:
                out["spread"][name] = round(wavmeasure.pitch_spread(peaks), 3)
            if name == "12":
                out["in_scale"]["off"] = round(wavmeasure.in_scale_fraction(peaks, 0, MAJOR), 3)
    finally:
        end(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "variation", out)
    rig.verdict("4.3", *judge.variation(out), evidence="4/variation.json")
    return 0


FILTER_BANDS = {"low": (150, 300), "mid": (900, 1100), "high": (4000, 8000)}


def per_hz_bands(samples, rate, skip=1.5):
    names = list(FILTER_BANDS)
    levels = wavmeasure.band_levels(samples[int(skip * rate):], rate, [FILTER_BANDS[n] for n in names], size=8192)
    return {n: round(level - 10 * math.log10(FILTER_BANDS[n][1] - FILTER_BANDS[n][0]), 2)
            for n, level in zip(names, levels)}


def level_db(channels, rate, skip=1.5):
    return round(max(wavmeasure.passage_db(c[int(skip * rate):]) for c in channels[:2]), 2)


def burst_tail(samples, rate):
    """The tail after a burst: from 0.3 s after the last 50 ms window within
    3 dB of the loudest, for 1.7 s."""
    levels, size = wavmeasure.window_levels(samples, rate, 50.0)
    loudest = max(levels)
    last = max(i for i, level in enumerate(levels) if level >= loudest - 3)
    start = (last + 1) * size + int(0.3 * rate)
    return samples[start:start + int(1.7 * rate)]


def filter_sends(rig):
    """4.4 (see judge.filter_sends)."""
    files = signals(rig)
    tier = rig.device.lua_value("rig.state().performance.tier")
    out = {"filters": {}, "sends": {}, "fdn": {"tier": tier}}
    rig.listen(SECTION)
    kept = begin(rig)
    try:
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
            result = {}
            rig.report("toggle_voice(%d); rig.status()" % voice, "status")
            for name, values in (("delay_off", {"delay_mix": 1}), ("delay", {"v%d_delay_send" % voice: 1}),
                                 ("reverb_off", {"v%d_delay_send" % voice: 0, "delay_mix": 0, "reverb_mix": 1}),
                                 ("reverb", {"v%d_reverb_send" % voice: 1})):
                sets(rig, **values)
                time.sleep(1)
                rate, channels, _ = take(rig, 4, "send-%d-%s" % (voice, name))
                result[name] = level_db(channels, rate)
            out["sends"][str(voice)] = result
            sets(rig, reverb_mix=0, **{"v%d_mute" % voice: 1 if voice != 1 else 0})
            rig.report("rig.stop_all(); rig.status()", "status")
        # bypass: a C4 tone through both effects, untoggled, then each bypass on and off
        load(rig, files["c4"])
        voice_plain(rig, source=BUFFER_SOURCE)
        sets(rig, delay_mix=0.5, reverb_mix=0.5, delay_feedback=0.3)
        rig.report("toggle_voice(1); rig.status()", "status")
        time.sleep(2)
        _, _, summary = take(rig, 8, "bypass-control")
        control = clicks_of(summary)
        handle = rig.record_start(9, "bypass-toggles")
        time.sleep(2.5)
        for bypass in ("delay_bypass", "reverb_bypass"):
            for value in (1, 0):
                sets(rig, **{bypass: value})
                time.sleep(1)
        _, summary = rig.record_finish(handle, SECTION)
        out["bypass"] = {"clicks": clicks_of(summary), "control_clicks": control, "toggles": 4}
        rig.report("rig.stop_all(); rig.status()", "status")
        if tier == "high":
            # the proof: a steady tone's tail, a narrow line the measure must find
            for name, path in (("ringing_db", files["noise"]), ("proof_ringing_db", files["c4"])):
                load(rig, path)
                time.sleep(5)
                voice_plain(rig, source=BUFFER_SOURCE, dry=0, delay_send=0, reverb_send=1)
                sets(rig, delay_mix=0, reverb_mix=1)
                handle = rig.record_start(6, "fdn-" + name)
                time.sleep(1)
                rig.report("toggle_voice(1); rig.status()", "status")
                time.sleep(1.5)
                rig.report("rig.stop_all(); rig.status()", "status")
                local, _ = rig.record_finish(handle, SECTION, keep=True)
                rate, channels = wavmeasure.read_wav(local)
                os.remove(local)
                out["fdn"][name] = round(wavmeasure.tail_ringing(burst_tail(channels[0], rate), rate), 2)
    finally:
        end(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "filter-sends", out)
    rig.verdict("4.4", *judge.filter_sends(out), evidence="4/filter-sends.json")
    return 0
