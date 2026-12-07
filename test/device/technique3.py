"""Technique 3, an input with no cable: norns' own softcut plays a file
made with sox (voices 5 and 6, panned left and right; Strata's tape loop
uses voices 1 and 2 and is off), and its JACK output is connected to
crone's input ports, the path the codec's capture takes to
SuperCollider:in. softcut's level in norns' mix is set to nothing meanwhile
(the main mix stays clean), and put back with the voices and the
connections after. docs/notes/test-harness/device-rig.md (Technique 3)."""
import math
import time

import judge
import norns
import section3
import wavmeasure

SECTION = "3"
RIG_AUDIO = norns.RIG_AUDIO
VOICES = (5, 6)
PORTS = (("softcut:output_1", "crone:input_1"), ("softcut:output_2", "crone:input_2"))
INPUT_SOURCE = "input"
# how far softcut's level may read back from the saved one (dB): the mix
# control's map and unmap round a finite level in its last digits
LEVEL_TOLERANCE_DB = 0.01


def make_signals(rig):
    """section3's files and the input's own: a drum loop at 120 BPM (a
    10 ms noise burst every 0.5 s, 8 s) and a speech-like signal (pink noise
    through a band sweeping 300 to 3000 Hz, in syllables of 0.25 s, 8 s)."""
    signals = section3.make_signals(rig)
    rig.device.ssh(
        "cd %s && ( [ -f drums120.wav ] || sox -n -r 48000 -c 2 -b 16 drums120.wav synth 0.01 whitenoise "
        "fade q 0 0.01 0.009 pad 0 0.49 repeat 15 gain -3 ) && ( [ -f speech.wav ] || sox -n -r 48000 -c 2 -b 16 "
        "speech.wav synth 8 pinknoise sinc 300-3000 tremolo 4 90 gain -3 )" % RIG_AUDIO, timeout=120)
    return dict(signals, drums=norns.home() + "/%s/drums120.wav" % RIG_AUDIO, speech=norns.home() + "/%s/speech.wav" % RIG_AUDIO)


def play(rig, path, seconds):
    """softcut voices 5 and 6 looping `path` (its first `seconds`), its
    level in norns' mix at nothing; returns the level found."""
    found = rig.device.lua_value('params:get("softcut_level")')
    rig.device.lua('params:set("softcut_level", -math.huge); softcut.buffer_clear(); '
                   'softcut.buffer_read_stereo("%s", 0, 0, -1); %s print("rig-softcut on")' % (
                       path, softcut_setup(seconds)), wait=5, until="rig-softcut on")
    return found


def softcut_setup(seconds):
    """softcut voices 5 and 6 on buffers 1 and 2, panned left and right,
    looping the first `seconds`, playing, not recording."""
    parts = []
    for channel, voice in enumerate(VOICES, start=1):
        calls = [("enable", 1), ("buffer", channel), ("level", 1), ("pan", -1 if channel == 1 else 1), ("rate", 1),
                 ("rec", 0), ("loop", 1), ("loop_start", 0), ("loop_end", seconds), ("fade_time", 0.005),
                 ("position", 0), ("play", 1)]
        parts += ["softcut.%s(%d, %s);" % (name, voice, value) for name, value in calls]
    return " ".join(parts)


def lua_level(level):
    """A saved softcut level in a matron REPL command. tostring(-math.huge)
    returns "-inf", which Lua reads as a negated global named inf."""
    return "-math.huge" if level == "-inf" else level


def same_level(found, level):
    """Whether softcut's level read back (`found`, tostring's text) is the
    saved `level` (-inf included; a control's map and unmap can move a
    finite level in its last digits)."""
    try:
        found, level = float(found), float(level)
    except (TypeError, ValueError):
        return False
    if math.isinf(found) or math.isinf(level):
        return found == level
    return abs(found - level) <= LEVEL_TOLERANCE_DB


def stop(rig, level):
    """softcut's voices stopped and its level in norns' mix put back, which
    the next script load saves into system.state: done only when matron
    acknowledged it and the level reads back as saved (#1796)."""
    reply = rig.device.lua(" ".join("softcut.play(%d, 0); softcut.enable(%d, 0);" % (v, v) for v in VOICES)
                           + ' softcut.buffer_clear(); params:set("softcut_level", %s); print("rig-softcut off")'
                           % lua_level(level), wait=5, until="rig-softcut off")
    norns.confirmed(reply, "rig-softcut off", "softcut's put-back (voices 5 and 6, level %s)" % level)
    found = rig.device.lua_value('params:get("softcut_level")')
    if not same_level(found, level):
        raise norns.RigError("softcut's level reads %s after its put-back to %s: put it back by hand "
                             "(device-rig.md, Technique 3's softcut state)" % (found, level))


def cable(rig, on):
    for source, target in PORTS:
        rig.device.ssh("jack_%s %s %s" % ("connect" if on else "disconnect", source, target), check=False)


def input_voice(rig):
    """Voice 1 alone on the input source, its sends at 0; returns what to
    put back (its source and sends)."""
    saved = rig.device.lua_value('params:get("v1_source") .. " " .. params:get("v1_delay_send") .. " " .. '
                                 'params:get("v1_reverb_send")').split()
    index = rig.device.lua_value('(function() local p = params:lookup_param("v1_source") for i, o in '
                                 'ipairs(p.options) do if o == "%s" then return i end end end)()' % INPUT_SOURCE)
    rig.report('rig.stop_all(); rig.mute_all(false); params:set("v1_source", %s); params:set("v1_delay_send", 0); '
               'params:set("v1_reverb_send", 0); toggle_voice(1); rig.status()' % index, "status")
    return saved


def reading(rig, name):
    local, summary = rig.record(5, name, SECTION, keep=True)
    rate, channels = wavmeasure.read_wav(local)
    louder = max(channels[:2], key=wavmeasure.passage_db)
    silent = all(c["silent"] for c in summary["channels"][:2])
    import os
    os.remove(local)
    return {"silent": silent, "rms_db": max(c["rms_db"] for c in summary["channels"][:2]),
            "freq_hz": None if silent else round(wavmeasure.dominant_frequency(louder, rate), 1)}


def proof(rig):
    """The technique shown to fail when its target is broken: the input
    voice read with no cable, cabled, and with the cable pulled again
    (judge.technique3)."""
    signals = make_signals(rig)
    level = rig.device.lua_value('params:get("softcut_level")')
    saved = input_voice(rig)
    out = {}
    try:
        play(rig, signals["tone48"], 20)
        time.sleep(2)
        out["before"] = reading(rig, "t3-before")
        cable(rig, True)
        time.sleep(2)
        out["cabled"] = reading(rig, "t3-cabled")
        cable(rig, False)
        time.sleep(2)
        out["after"] = reading(rig, "t3-after")
    finally:
        try:
            cable(rig, False)
            stop(rig, level)
        finally:
            rig.report('rig.stop_all(); params:set("v1_source", %s); params:set("v1_delay_send", %s); '
                       'params:set("v1_reverb_send", %s); rig.status()' % tuple(saved), "status")
    proved, what = judge.technique3(out)
    out["proved"], out["what"] = proved, what
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "technique3-proof", out)
    rig.log("technique 3 proof: %s: %s" % ("proved" if proved else "NOT proved", what))
    return 0 if proved else 1
