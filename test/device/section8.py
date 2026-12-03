"""The Pi 4 high-tier slot length and long-file start checks in section 8 of #6."""
import json
import os
import re
import shlex
import time

import judge
import norns
import screens
import section7
import section1388

SECTION = "8"
SOURCE = "s8-offset-96k.wav"
START_S = 75
LOAD_TIMEOUT_S = 400  # acquisition deadline only

# Query scsynth itself for both physical buffers of each slot. It may group
# replies. The responder is bounded even when the server never replies.
CAPACITY = r"""(
var e = Crone.engine, server = e.context.server, rings = e.areaState[\rings];
var ids = (e.buffersL ++ e.buffersR ++ rings[\copyL] ++ rings[\copyR]).collect(_.bufnum);
var rows = Dictionary.new, responder;
responder = OSCFunc({ |msg|
    msg.drop(1).clump(4).do({ |row| if(ids.includes(row[0])) { rows[row[0]] = row.keep(3) } });
    if(rows.size == ids.size) {
        responder.free;
        postln("rig-capacity " ++ ids.collect({ |id| rows[id].join(",") }).join(";"));
    };
}, '/b_info', server.addr);
SystemClock.sched(5, { responder.free; nil });
server.sendMsg('/b_query', *ids);
)"""


def numeric(text, convert):
    try:
        return convert(text)
    except (TypeError, ValueError):
        return None


def capacity(rig):
    status = rig.status()
    out = {"run": rig.this_run(), "model": section7.board_model(rig),
           "lua_tier": status.get("tier"), "lua_seconds": numeric(status.get("slot_seconds"), int),
           "engine_tier": rig.device.sc_value("Crone.engine.tier"),
           "server_rate": numeric(rig.device.sc_value("Crone.engine.context.server.sampleRate"), float)}
    reply = rig.device.sc(CAPACITY, wait=6, until="rig-capacity ")
    out["slots"], out["copies"] = [], []
    for line in reply.splitlines():
        if re.fullmatch(r"rig-capacity [0-9,;]+", line):
            rows = [[int(value) for value in row.split(",")] for row in line.split()[1].split(";")]
            out["slots"], out["copies"] = rows[:16], rows[16:]
    return out


def setup_slot_length(rig):
    out = capacity(rig)
    if judge.high_slot_capacity(out)[0] == judge.PASSED:
        old_page = rig.device.lua_value("rig.page()")
        old_label = rig.device.lua_value("rig.state().lib.pages_setup.setup_rows()[rig.state().setup_cursor].label")
        try:
            out["setting"] = numeric(rig.device.lua_value("rig.state().lib.performance.setting().buffer_seconds"), int)
            out["start_setting"] = numeric(rig.device.lua_value("rig.state().performance_start_setting.buffer_seconds"), int)
            reached = rig.device.lua_value('rig.goto_page("SETUP") and rig.setup_goto("buffer length")')
            if reached == "true":
                capture = rig.capture("s8-slot-length-%d" % time.time_ns(), SECTION)
                folder = capture["folder"]
                with open(os.path.join(folder, "calls.json"), encoding="utf-8") as handle:
                    frame = json.load(handle)
                out.update(texts=frame["texts"], page=frame["page"], capture=os.path.relpath(folder, rig.out))
                device = screens.from_device(screens.read_png(os.path.join(folder, "device.png")))
                render = screens.from_render(screens.read_png(os.path.join(folder, "render", "calls.png")))
                out["pixels"] = setup_pixels(frame["texts"], device, render)
        finally:
            rig.device.lua('rig.setup_goto(%s); rig.goto_page(%s)' % (norns.lua_quote(old_label), norns.lua_quote(old_page)))
    rig.save_json(SECTION, "setup-slot-length", out)
    rig.verdict("8.11", *judge.setup_slot_length(out), evidence="8/setup-slot-length.json")
    return 0


def setup_pixels(texts, device, render):
    # SETUP's rows are seven pixels apart. Include both the label and right-aligned value on the field row.
    ys = {t["y"] for t in texts if t["text"] == "buffer length" or t["text"].startswith("running:")
          or " -> " in t["text"] or "(next start)" in t["text"]}
    scanlines = sorted({r for y in ys for r in range(y - 6, y + 1) if 0 <= r < screens.HEIGHT})
    label = next((t for t in texts if t["text"] == "buffer length"), {})
    value = next((t for t in texts if t["y"] == label.get("y") and t.get("align") == "right"), {})
    blanked = [row[:] for row in device]
    if value:
        # The sensitivity control removes the displayed setting's glyphs from a copy of the real capture.
        right = min(screens.WIDTH - 1, int(value["x"]) + 1)
        left = max(0, int(value["x"]) - screens.GLYPH * len(value["text"]))
        for y in range(value["y"] - 6, value["y"] + 1):
            blanked[y][left:right + 1] = [0] * (right + 1 - left)

    boxes = screens.primitives({"texts": [value]}) if value else []

    def differences(actual):
        return sum(a != b and not screens.shift_explains(actual, render, x, y, boxes)
                   for y in scanlines for x, (a, b) in enumerate(zip(actual[y], render[y])))

    running_ink = 0
    for text in texts:
        if text["text"].startswith("running:"):
            left = int(text.get("x", 0))
            right = min(screens.WIDTH, left + screens.GLYPH * len(text["text"]))
            running_ink += sum(p > 0 for y in range(max(0, text["y"] - 6), min(screens.HEIGHT, text["y"] + 1))
                               for p in device[y][left:right])
    return {"visible": sum(p > 0 for y in scanlines for p in render[y]), "running_ink": running_ink,
            "different": differences(device), "blanked_value_diff": differences(blanked)}


# A deterministic signed stereo pattern whose phase identifies the frame
# in each 32-frame block and whose amplitude identifies the source second.
# Read the references from the finished WAV, independently of its writer.
MAKE_SOURCE = """import hashlib, json, os, struct, sys, wave
path, slot_frames = sys.argv[1], int(sys.argv[2])
rate, seconds = 96000, 300
os.makedirs(os.path.dirname(path), exist_ok=True)
with wave.open(path + '.part', 'wb') as output:
    output.setparams((2, 2, rate, 0, 'NONE', 'not compressed'))
    for sec in range(seconds):
        block = b''.join(struct.pack('<hh', (sec + 1) * (i - 15), (sec + 7) * (16 - i)) for i in range(32))
        output.writeframesraw(block * (rate // 32))
os.replace(path + '.part', path)
with open(path, 'rb') as source:
    digest = hashlib.sha256()
    for block in iter(lambda: source.read(1024 * 1024), b''):
        digest.update(block)
with wave.open(path, 'rb') as source:
    indexes = [0, slot_frames // 2, slot_frames - 1]
    refs = {}
    for start in (0, int(sys.argv[3])):
        refs[str(start)] = []
        for index in indexes:
            source.setpos(start * source.getframerate() + index)
            refs[str(start)].extend(struct.unpack('<hh', source.readframes(1)))
    print(json.dumps(dict(rate=source.getframerate(), frames=source.getnframes(), width=source.getsampwidth(),
                          channels=source.getnchannels(), indexes=indexes, pcm=refs, sha256=digest.hexdigest())))
"""


def source_command(path, slot_frames):
    return "python3 -c %s %s %d %d" % (shlex.quote(MAKE_SOURCE), shlex.quote(path), slot_frames, START_S)


# First/middle/last from the live left and right buffers. Indexes are
# returned by /b_set, so an unrelated reply cannot supply a reference.
PCM = r"""(
var e = Crone.engine, server = e.context.server, ids = [e.buffersL[%d].bufnum, e.buffersR[%d].bufnum];
var indexes = [%s], sides = Dictionary.new, responder;
responder = OSCFunc({ |msg|
    var pairs = msg.drop(2).clump(2);
    if(ids.includes(msg[1]) and: { pairs.collect(_.first) == indexes }) {
        sides[msg[1]] = pairs.collect({ |pair| (pair[1] * 32768).round.asInteger });
        if(sides.size == 2) {
            responder.free;
            postln("rig-pcm " ++ indexes.size.collect({ |i| ids.collect({ |id| sides[id][i] }) }).flat.join(","));
        };
    };
}, '/b_set', server.addr);
SystemClock.sched(5, { responder.free; nil });
ids.do({ |id| server.sendMsg('/b_get', id, *indexes) });
)"""

# The action, elapsed time, matron gaps and terminal state share matron's
# clock. A previous load's "loaded" cannot end a new acquisition.
LOAD = """clock.run(function()
local S = rig.state(); local slot = %d; local b = S.buffers[slot]; local before = b.loads_sent
local began = util.time(); local last, gap, wakes = began, 0, 0
%s
repeat
  clock.sleep(0.01)
  local now = util.time(); gap = math.max(gap, now - last); last = now; wakes = wakes + 1
until (b.loads_sent > before and S.lib.buffers.status(slot) == "loaded") or last - began >= %d
local reading = {before=before, sent=b.loads_sent, start=b.sent_start, seconds=b.seconds, state=S.lib.buffers.status(slot),
  elapsed=last-began, wakes=wakes, matron_gap_s=gap}
print("rig-offset " .. rig.encode_json(reading))
end)"""


def offset_trial(rig, slot, action, indexes):
    rig.device.sc(section1388.SC_TICK_RESET, wait=3, until="rig-tick reset")
    reply = rig.device.lua(LOAD % (slot, action, LOAD_TIMEOUT_S), wait=LOAD_TIMEOUT_S + 3, until="rig-offset ")
    found = [line[len("rig-offset "):] for line in reply.splitlines() if line.startswith("rig-offset ")]
    trial = json.loads(found[-1]) if found else {}
    trial["engine_gap_s"] = section1388.tick_read(rig)
    index = slot - 1
    info = rig.device.sc_value("[Crone.engine.bufferLoads[%d],Crone.engine.bufferFrames[%d],"
                               "Crone.engine.bufferSampleRates[%d]].join(\",\")" % (index, index, index))
    if len(info.split(",")) == 3:
        received, frames, rate = (numeric(value, float) for value in info.split(","))
        trial.update(received=received, frames=frames, rate=rate)
    reply = rig.device.sc(PCM % (index, index, ",".join(map(str, indexes))), wait=6, until="rig-pcm ")
    for line in reply.splitlines():
        if re.fullmatch(r"rig-pcm [-0-9,]+", line):
            trial["pcm"] = list(map(int, line.split()[1].split(",")))
    return trial


def file_start(rig):
    out = capacity(rig)
    if judge.high_slot_capacity(out)[0] == judge.PASSED and out["lua_seconds"] == 300 and out["server_rate"] == 48000:
        # An empty slot lets the run restore the previous live audio exactly, including unsaved takes in other slots.
        free = rig.device.lua_value('(function() local S=rig.state(); for i=8,1,-1 do if S.lib.buffers.status(i)=="empty" '
                                    'and #S.buffers[i].pending_saves==0 then return i end end end)()')
        if free.isdigit() and 1 <= int(free) <= 8:
            slot = out["slot"] = int(free)
            path = norns.home() + "/" + norns.RIG_AUDIO + "/" + SOURCE
            out["source"] = json.loads(rig.device.ssh(source_command(path, int(out["server_rate"] * out["lua_seconds"])),
                                                       timeout=300))
            out["path"] = path
            kept = norns.keep_files(rig, [(section1388.DATA, "buf%d.peaks" % slot), (section1388.DATA, "buffers.data")])
            try:
                measure_offsets(rig, out)
            except norns.RigError as error:
                out["measurement_error"] = str(error)
            finally:
                try:
                    rig.device.sc(section1388.SC_TICK_OFF, wait=3, until="rig-tick off")
                finally:
                    # Let the slot's queued buffers.data write finish before restoring its original.
                    rig.report("clear_buffer(%d); clock.run(function() while rig.state().buffer_file.save_clock do "
                               "clock.sleep(0.05) end; rig.status() end)" % slot, "status")
                    norns.put_back_files(rig, kept)
    rig.save_json(SECTION, "file-start", out)
    rig.verdict("8.6", *judge.file_start(out), evidence="8/file-start.json")
    return 0


def measure_offsets(rig, out):
    slot, path = out["slot"], out["path"]
    rig.device.sc(section1388.SC_TICK_ON, wait=3, until="rig-tick on")
    rig.device.sc(section1388.SC_TICK_RESET, wait=3, until="rig-tick reset")
    out["stall_s"] = section1388.STALL_S
    rig.device.sc(section1388.SC_STALL % out["stall_s"], wait=5, until="rig-stalled")
    out["proof_gap_s"] = section1388.tick_read(rig)
    reply = rig.device.sc(section1388.SC_DECODES % (path, out["lua_seconds"]), wait=30, until="rig-decodes ")
    matches = re.findall(r"^rig-decodes ([\d.,eE+-]+)", reply, re.M)
    out["decodes"] = [float(d) for d in matches[-1].split(",")] if matches else []
    rig.device.sc(section1388.SC_TICK_RESET, wait=3, until="rig-tick reset")
    time.sleep(section1388.QUIET_S)
    out["quiet_gap_s"] = section1388.tick_read(rig)
    indexes = out["source"]["indexes"]
    out["initial"] = offset_trial(rig, slot, "load_buffer(slot, %s)" % norns.lua_quote(path), indexes)
    if out["initial"].get("pcm") == out["source"]["pcm"]["0"]:
        out["moved"] = offset_trial(rig, slot, "S.lib.buffers.set_start(slot, %d)" % START_S, indexes)
