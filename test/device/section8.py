"""The Pi 4 high-tier slot length and long-file start checks in section 8 of #6."""
import json
import math
import os
import re
import shlex
import subprocess
import sys
import time
import uuid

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
        position = json.loads(rig.device.lua_value("rig.encode_json(rig.setup_position())"))
        if not position:
            out["measurement_error"] = "the prior SETUP position was unread"
    else:
        position = None
    if position:
        out["prior_position"] = position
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
                masks = setup_note_masks(rig, frame["texts"], folder)
                out["pixels"] = setup_pixels(frame["texts"], device, render, masks)
        except Exception as error:
            out["measurement_error"] = str(error)
        finally:
            try:
                out["position_restored"] = rig.device.lua_value("rig.restore_setup_position(%s, %s, %d)" % (
                    norns.lua_quote(position["page"]), norns.lua_quote(position["label"]), position["tail"])) == "true"
            except Exception as error:
                out["position_restored"] = False
                out["restore_error"] = str(error)
    rig.save_json(SECTION, "setup-slot-length", out)
    rig.verdict("8.11", *judge.setup_slot_length(out), evidence="8/setup-slot-length.json")
    return int(bool(out.get("measurement_error")) or (bool(out.get("prior_position")) and out.get("position_restored") is not True))


def setup_note_masks(rig, texts, folder):
    """Render only the note glyphs, lit even when the script painted them black."""
    from rig import norns_font
    notes = [t for t in texts if " -> " in t["text"] or "(next start)" in t["text"]]
    if not notes:
        return {}
    target = os.path.join(folder, "note-glyphs")
    for i, note in enumerate(notes):
        rig.save_json(os.path.relpath(target, rig.out), str(i), {"texts": [dict(note, level=15, align="left", x=8)]})
    renderer = os.path.join(os.path.dirname(__file__), "..", "render_pages.py")
    subprocess.run([sys.executable, renderer, target, "--font", norns_font()], check=True, stdout=subprocess.DEVNULL)
    return {note["text"]: screens.from_render(screens.read_png(os.path.join(target, "%d.png" % i)))
            for i, note in enumerate(notes)}


def setup_pixels(texts, device, render, note_masks=None):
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
    result = {"visible": sum(p > 0 for y in scanlines for p in render[y]), "running_ink": running_ink,
              "different": differences(device), "blanked_value_diff": differences(blanked)}
    if note_masks is not None:
        result["notes"] = {}
        for note, mask in note_masks.items():
            glyphs = [(x, y) for y, row in enumerate(mask) for x, pixel in enumerate(row) if pixel]
            result["notes"][note] = {"glyph_pixels": len(glyphs), "missing": sum(device[y][x] == 0 for x, y in glyphs)}
    return result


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
            postln("%s" ++ indexes.size.collect({ |i| ids.collect({ |id| sides[id][i] }) }).flat.join(","));
        };
    };
}, '/b_set', server.addr);
SystemClock.sched(5, { responder.free; nil });
ids.do({ |id| server.sendMsg('/b_get', id, *indexes) });
)"""

SLOT_SETTLE_S = 5  # acquisition deadline for outstanding reads and peaks-file writes
SLOT_FIELDS = ("pid", "instance", "loads", "changes", "superseded", "frames",
               "checks", "deferred", "snapshots", "peaks", "take")
SLOT_STATE = r"""{ var e=Crone.engine, i=%d, b=e.areaState[\buffers];
    var snapshots=b[\snapshots].keys.count({ |key| key.split($.).last.split($-).first == i.asString });
    [thisProcess.pid, e.instanceTag, e.bufferLoads[i], e.slotChanges[i], e.loadsSuperseded(i), e.bufferFrames[i],
     b[\checks][i].size, b[\deferredLoads][i].notNil.binaryValue, snapshots,
     e.areaState[\waveform][\pendingActions][i].notNil.binaryValue,
     (e.slotRecording(i) or: { e.takeEnding(i) }).binaryValue].join(",") }.value"""


def read_slot(rig, slot, state):
    state["raw"] = rig.device.sc_value(SLOT_STATE % (slot - 1), mark="rig-slot-" + uuid.uuid4().hex + " ")
    fields = (state["raw"] or "").split(",")
    if len(fields) != len(SLOT_FIELDS) or any(not re.fullmatch(r"[0-9]+", value) for value in fields):
        raise norns.RigError("incomplete engine slot state: %r" % state["raw"])
    state.update(zip(SLOT_FIELDS, map(int, fields)))


def empty_engine_slot(state):
    return not any(state[name] for name in ("frames", "checks", "deferred", "snapshots", "peaks", "take"))


def offset_trial(rig, out, key, start):
    slot = out["slot"]
    token = uuid.uuid4().hex
    mark = "rig-offset-" + token + " "
    trial = out[key] = {"token": token, "raw": {}, "errors": {}}
    raw, errors = trial["raw"], trial["errors"]
    # Keep the in-progress dict attached to the evidence. Interrupts can
    # arrive after any one of these independent reads and still need cleanup.
    def observe(name, read):
        try:
            read()
        except Exception as error:
            errors[name] = "%s: %s" % (type(error).__name__, error)

    def reset():
        raw["reset"] = rig.device.sc(section1388.SC_TICK_RESET, wait=3, until="rig-tick reset")
        if "rig-tick reset" not in (raw["reset"] or "").splitlines():
            raise norns.RigError("ticker reset was not acknowledged")

    def matron():
        expected = out["initial"]["sent"] if start else out["slot_baseline"]["loads"]
        command = "rig.file_offset(%d, %s, %d, %d, %s, %d)" % (
            slot, norns.lua_quote(out["path"]), start, expected, norns.lua_quote(token), LOAD_TIMEOUT_S)
        raw["matron"] = rig.device.lua(command, wait=LOAD_TIMEOUT_S + 3, until=mark)
        receipts = [line[len(mark):] for line in (raw["matron"] or "").splitlines() if line.startswith(mark)]
        if len(receipts) != 1:
            raise norns.RigError("expected one terminal receipt for this offset trial")
        reading = json.loads(receipts[0])
        if not isinstance(reading, dict) or not isinstance(reading.get("state"), str):
            raise norns.RigError("invalid terminal offset receipt: %r" % reading)
        for field in ("before", "sent", "wakes"):
            if type(reading.get(field)) is not int or reading[field] < 0:
                raise norns.RigError("invalid offset receipt field " + field)
        for field in ("start", "seconds", "elapsed", "matron_gap_s"):
            value = reading.get(field)
            if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                raise norns.RigError("invalid offset receipt field " + field)
        for field in ("before", "sent", "wakes", "start", "seconds", "elapsed", "matron_gap_s", "state"):
            trial[field] = reading[field]

    def tick():
        gap = section1388.tick_read(rig)
        if "reset" not in errors:
            trial["engine_gap_s"] = gap

    index = slot - 1
    def metadata():
        raw["engine"] = rig.device.sc_value("[Crone.engine.bufferLoads[%d],Crone.engine.bufferFrames[%d],"
                                            "Crone.engine.bufferSampleRates[%d]].join(\",\")" % (index, index, index),
                                            mark="rig-engine-" + token + " ")
        fields = (raw["engine"] or "").split(",")
        if len(fields) != 3:
            raise norns.RigError("expected the engine load count, frame count and rate")
        values = [float(value) for value in fields]
        if any(not math.isfinite(value) or value < 0 for value in values):
            raise norns.RigError("invalid engine load count, frame count or rate")
        trial.update(zip(("received", "frames", "rate"), values))

    def pcm():
        indexes = ",".join(map(str, out["source"]["indexes"]))
        marker = "rig-pcm-" + token + " "
        raw["pcm"] = rig.device.sc(PCM % (index, index, indexes, marker), wait=6, until=marker)
        readings = [line[len(marker):] for line in (raw["pcm"] or "").splitlines() if line.startswith(marker)]
        if len(readings) != 1 or not re.fullmatch(r"-?\d+(,-?\d+){5}", readings[0]):
            raise norns.RigError("expected one reading of six stereo samples for this offset trial")
        trial["pcm"] = list(map(int, readings[0].split(",")))

    for name, read in (("reset", reset), ("matron", matron), ("ticker", tick), ("engine", metadata), ("pcm", pcm)):
        if name == "matron":
            rig.save_json(SECTION, "file-start-progress", out)  # leave the request token before dispatch
        observe(name, read)
        if name in ("matron", "pcm"):
            rig.save_json(SECTION, "file-start-progress", out)


def file_start(rig):
    out = {"run": rig.this_run()}
    try:
        out.update(capacity(rig))
        if judge.high_slot_capacity(out)[0] == judge.PASSED and out["lua_seconds"] == 300 and out["server_rate"] == 48000:
            path = norns.home() + "/" + norns.RIG_AUDIO + "/" + SOURCE
            free = rig.device.lua_value("(function() local slot, why = rig.file_start_slot(%s); return slot or why end)()"
                                        % norns.lua_quote(path))
            if isinstance(free, str) and free.isdigit() and 1 <= int(free) <= 8:
                slot = out["slot"] = int(free)
                out["path"] = path
                preflight = out["slot_preflight"] = {}
                read_slot(rig, slot, preflight)
                if not empty_engine_slot(preflight):
                    raise norns.RigError("the selected Lua slot is occupied or busy in the engine")
                names = ("buf%d.peaks" % slot, "buffers.data", "samples.data")
                kept = norns.keep_files(rig, [(section1388.DATA, name) for name in names])
                out["prior_files"] = {name: present for (_, name), present in kept.items()}
                out["file_transaction"] = kept.record.get("token")
                try:
                    out["source_reply"] = rig.device.ssh(source_command(path, int(out["server_rate"] * out["lua_seconds"])),
                                                         timeout=300)
                    source = json.loads(out["source_reply"])
                    if not isinstance(source, dict):
                        raise norns.RigError("invalid source reference: %r" % source)
                    out["source"] = source
                    measure_offsets(rig, out)
                finally:
                    file_start_cleanup(rig, out, kept)
            else:
                out["precondition"] = free or "the empty-slot precondition was unread"
    except (Exception, KeyboardInterrupt, SystemExit) as error:
        out["measurement_error"] = "%s: %s" % (type(error).__name__, error)
        if not isinstance(error, Exception):
            raise
    finally:
        rig.save_json(SECTION, "file-start", out)
        rig.verdict("8.6", *judge.file_start(out), evidence="8/file-start.json")
    return int(bool(out.get("measurement_error")) or any(out.get(key, {}).get("errors") for key in ("initial", "moved"))
               or any(value != "restored" for value in out.get("cleanup", {}).values()))


def file_start_cleanup(rig, out, kept):
    """Attempt every restoration even when a different service has stopped."""
    cleanup = out["cleanup"] = {}
    readbacks = out["recovery_readbacks"] = {}
    stop = None

    def failed(step, error):
        nonlocal stop
        cleanup[step] = "%s: %s" % (type(error).__name__, error)
        if stop is None and isinstance(error, (KeyboardInterrupt, SystemExit)):
            stop = error

    def checkpoint():
        try:
            rig.save_json(SECTION, "file-start-recovery", out)
        except (Exception, KeyboardInterrupt, SystemExit) as error:
            failed("recovery evidence", error)

    def attempt(step, action):
        try:
            action()
            cleanup[step] = "restored"
        except (Exception, KeyboardInterrupt, SystemExit) as error:
            failed(step, error)
        checkpoint()

    def stop_ticker():
        reply = rig.device.sc(section1388.SC_TICK_OFF, wait=3, until="rig-tick off")
        readbacks["ticker"] = reply
        if "rig-tick off" not in (reply or "").splitlines():
            raise norns.RigError("ticker stop was not acknowledged")

    def clear_slot():
        token = uuid.uuid4().hex
        state = rig.report("rig.finish_file_start(%d, %s, %s, %s)" % (
            out["slot"], norns.lua_quote(out["path"]), norns.lua_quote(token),
            "true" if "initial" in out else "false"), "offset-cleanup-" + token)
        readbacks["matron"] = state
        if state.get("slot") != "empty" or state.get("samples") != "true":
            raise norns.RigError("slot or sample settings still need recovery: %s" % state)

    def engine_slot():
        state = readbacks["engine"] = {}
        read_slot(rig, out["slot"], state)  # independent even if matron never replied
        baseline = out.get("slot_baseline") if "initial" in out else out.get("slot_preflight")
        lua = readbacks.get("matron") or {}
        sent = numeric(lua.get("loads"), int)
        if not baseline or sent is None or lua.get("cleared") not in ("true", "false"):
            raise norns.RigError("missing baseline or Lua clear/load receipt")
        issued = sent - baseline["loads"]
        cleared = lua["cleared"] == "true"
        if not 0 <= issued <= sum(key in out for key in ("initial", "moved")) or cleared != (issued > 0):
            raise norns.RigError("the Lua clear and issued loads do not match this trial")
        # Each accepted fixture load advances slotChanges once, even while
        # its frames are still zero. Require the additional clear generation.
        # A load canceled before being accepted can leave fewer changes; keep
        # its originals when the distinct clear cannot be proved.
        expected = (baseline["pid"], baseline["instance"], sent,
                    baseline["changes"] + issued + int(cleared), sent if cleared else baseline["superseded"])
        deadline = time.monotonic() + SLOT_SETTLE_S
        while True:
            observed = tuple(state[name] for name in ("pid", "instance", "loads", "changes", "superseded"))
            if observed == expected and empty_engine_slot(state):
                return
            if time.monotonic() >= deadline or observed[:2] != expected[:2]:
                raise norns.RigError("no settled engine confirmation of the fixture loads and clear: %s" % state["raw"])
            readbacks.setdefault("earlier_engine_reads", []).append(state["raw"])
            time.sleep(0.1)
            read_slot(rig, out["slot"], state)

    def restore_file(entry):
        retain = cleanup["slot"] != "restored" or cleanup["engine slot"] != "restored"
        if retain:
            original = kept.original(entry)
            out.setdefault("retained_originals", []).append(original)
        norns.put_back_files(rig, kept, retain_original=retain, entries=[entry])

    checkpoint()  # preserve the measurement even if the first cleanup stage is interrupted
    attempt("ticker", stop_ticker)
    attempt("slot", clear_slot)
    attempt("engine slot", engine_slot)
    for entry in kept:
        attempt(entry[1], lambda: restore_file(entry))
    if stop is not None:
        raise stop


def measure_offsets(rig, out):
    path = out["path"]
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
    baseline = out["slot_baseline"] = {}
    read_slot(rig, out["slot"], baseline)
    if (not empty_engine_slot(baseline) or
            ("slot_preflight" in out and any(baseline[k] != out["slot_preflight"][k] for k in SLOT_FIELDS))):
        raise norns.RigError("engine slot changed before the initial load")
    offset_trial(rig, out, "initial", 0)
    initial = out["initial"]
    # A matching PCM measurement alone can belong to an earlier, still loaded slot.
    if (initial.get("state") == "loaded" and initial["sent"] == initial["before"] + 1
            and initial.get("received") == initial["sent"] and initial.get("start") == 0
            and initial.get("frames") == out["lua_seconds"] * out["server_rate"]
            and initial.get("rate") == out["source"]["rate"]
            and initial.get("seconds") == initial["frames"] / initial["rate"]
            and initial.get("pcm") == out["source"]["pcm"]["0"]):
        offset_trial(rig, out, "moved", START_S)
