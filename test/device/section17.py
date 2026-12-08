"""Section 17 of the hardware check (#6), the factory sets, and the two
measurements that run in its set-aside window (#1272's preset reload).
Each step is a function of a Rig (rig.py), registered in sections.STEPS.
See docs/notes/test-harness/device-rig.md.
"""
from contextlib import ExitStack
import json
import os
import re
import time
import uuid

import judge
import rig as rig_module
import startup
import wavmeasure

SECTION = "17"
BOTH = rig_module.ENGINE_OUT + rig_module.CRONE_OUT  # channels 1-2 Strata's, 3-4 the jacks'
CLICK = ("{ var e = Line.kr(1, 1, 0.05, doneAction: 2); (Impulse.ar(0) * 0.5 * e) ! 2 }"
         ".play(RootNode(Crone.server), 0, nil, \\addToTail); postln(\"rig: time mark\")")


# each voiceOn the engine receives, timed in sclang: a second OSCdef on
# the command's path (the engine's own stays), freed after the run
VOICE_WATCH_ON = ("OSCdef(\\rigVoiceOn, { |msg| postln(\"rig-voiceon \" ++ msg[1] ++ \" \" ++ Main.elapsedTime) }, "
                  "'/command/voiceOn'); postln(\"rig: voice watch on\")")
VOICE_WATCH_OFF = "OSCdef(\\rigVoiceOn).free; postln(\"rig: voice watch off\")"
START_WINDOW_S = 5.0
FACTORY_LINE = re.compile(r"^(factory: |error loading factory file|error: factory file)")


def factory_lines(lines):
    """The factory module's own lines in a console capture (a set loading,
    refusing or failing), without their time stamps."""
    out = []
    for line in lines:
        text = line.split(" ", 1)[1] if re.match(r"^\d+\.\d+ ", line) else line
        if FACTORY_LINE.match(text.strip()):
            out.append(text.strip())
    return out


def drop_rises(readings):
    """[(label, rise)]: each labeled DF20 reading against the one before
    it (the first is the starting count)."""
    return [(label, count - before) for (_, before), (label, count) in zip(readings, readings[1:])]


REFUSED = re.compile(r"refused|not loaded|skipped")


def refused_lines(lines):
    """A set's factory lines that refuse, skip or fail something (17.4:
    on the CM3 nothing is refused)."""
    return [line for line in lines if REFUSED.search(line)]


def voice_starts(lines, window_s=START_WINDOW_S):
    """Each voice's first voiceOn (Lua's voice numbers) within window_s of
    the first one, against the first, from sclang's `rig-voiceon` lines:
    {order: [[voice, s]], spread_s, counts: {voice: voiceOns}, later:
    [[voice, s]] (each voice whose first voiceOn falls outside the window,
    a later scene's or a late one, judge.voice_order), window_s}, or None."""
    seen = []
    for line in lines:
        match = re.search(r"rig-voiceon (\d+) ([\d.]+)", line)
        if match:
            seen.append((float(match.group(2)), int(match.group(1)) + 1))
    if not seen:
        return None
    first = min(t for t, _ in seen)
    early = sorted((t, v) for t, v in seen if t - first <= window_s)
    order, counts = {}, {}
    for t, voice in early:
        order.setdefault(voice, round(t - first, 3))
        counts[str(voice)] = counts.get(str(voice), 0) + 1
    ranked = sorted(([v, t] for v, t in order.items()), key=lambda pair: (pair[1], pair[0]))
    later = {}
    for t, voice in sorted(seen):
        if voice not in order:
            later.setdefault(voice, round(t - first, 3))
    return {"order": ranked, "spread_s": round(max(order.values()) - min(order.values()), 3), "counts": counts,
            "later": sorted(([v, t] for v, t in later.items()), key=lambda pair: (pair[1], pair[0])),
            "window_s": window_s}


def into_dwell(polls):
    """Seconds since the last landing (a poll with fading false after one
    fading or on another scene), at the last poll; None while fading or
    with no landing seen."""
    if not polls or polls[-1].get("fading") != "false":
        return None
    landed = None
    for previous, poll in zip(polls, polls[1:]):
        if poll.get("fading") == "false" and (previous.get("fading") == "true" or
                                              previous.get("scene") != poll.get("scene")):
            landed = poll["t"]
    return None if landed is None else round(polls[-1]["t"] - landed, 2)


def wait_mid_dwell(rig, low=5.0, high=11.0, limit=120.0):
    """Polls the scene playing until `low` to `high` seconds into a dwell:
    (the polls, the seconds into it)."""
    polls, began = [], time.time()
    while time.time() - began < limit:
        polls.append(dict(rig.scene(), t=round(time.time() - began, 2)))
        into = into_dwell(polls)
        if into is not None and low <= into <= high:
            return polls, into
        time.sleep(0.5)
    raise rig_module.norns.RigError("no dwell found in %.0f s: %s" % (limit, polls[-6:]))


def data_sums(rig, folder="dust/data/strata"):
    """Every file's sha256 in a data folder, by path inside it."""
    text = rig.device.ssh("cd %s && find . -type f -exec sha256sum {} +" % folder, timeout=120)
    return startup.read_sums(text, "./")


NO_SYNCED = re.compile(r"no \S+ from the server within")


def socket_reading(rig):
    """Read each UDP socket's inode and cumulative count from the same row."""
    if rig.device is None:
        return {}, {}
    text = rig.device.ssh("cat /proc/sys/kernel/random/boot_id && tr -d '\\000' </proc/device-tree/model && echo && "
                          "awk '$2 ~ /:(DF16|DF20)$/ {print $2, $10, $NF}' /proc/net/udp")
    lines = text.splitlines()
    if len(lines) < 2:
        return {}, {}
    source = {"boot": lines[0], "model": lines[1], "commit": rig.this_run()["commit"]}
    counts, seen = {}, set()
    for line in lines[2:]:
        address, inode, value = line.split()
        port = address.rsplit(":", 1)[-1]
        if port in seen:
            source.pop(port, None)
            counts.pop(port, None)
        elif inode.isdecimal() and int(inode) > 0 and value.isdecimal():
            source[port], counts[port] = inode, int(value)
        seen.add(port)
    return source, counts


def console_mark(rig, marker):
    rig.device.lua('print("%s")' % marker, until=marker)
    rig.device.sc('"%s".postln' % marker, until=marker)


def workload_console(root, paths, start, end):
    """Read only the marked span on each continuously attached console."""
    result = []
    if len(paths) != 2:
        return None
    for path in paths:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = [line.rstrip("\n").partition(" ")[2] for line in handle]
        if lines.count(start) != 1 or lines.count(end) != 1 or lines.index(start) >= lines.index(end):
            return None
        span = lines[lines.index(start)+1:lines.index(end)]
        if any(line.startswith("rig-console:") for line in span):
            return None
        result.extend("%s: %s" % (os.path.relpath(path, root), line) for line in span if NO_SYNCED.search(line))
    return result


def lost_replies(rig):
    """Qualify the workload only when the terminal reading identifies the same sockets."""
    source, counts = socket_reading(rig)
    board = judge.socket_board(source)
    previous = rig.read_json("17/lost-replies.json", {})
    boards = {name: row for name, row in (previous.get("boards") or {}).items()
              if name != board and (row.get("source") or {}).get("commit") == source.get("commit")}
    work = rig.read_json("17/session-workload.json", {})
    if not judge.socket_source(source) or work.get("source") != source:
        work = {}
    boards[board] = {"source": source, "counts": counts, "workload": work}
    report = {"commit": source.get("commit"), "boards": boards, "synced_lines": work.get("synced_lines") or []}
    rig.save_json(SECTION, "lost-replies", report)
    rig.verdict("17.8", *judge.lost_replies_report(report), evidence="17/lost-replies.json")
    return 0


# Engine commands counted on both sides of sclang's socket: each
# _norns.send_command matron makes (core/engine.lua calls it by name at each
# command), and each /command/ message sclang receives (an OSC receive
# function beside Crone's OSCdefs); both taken out by COUNT_OFF
LUA_COUNT_ON = ('if not _norns.rig_send then _norns.rig_send = _norns.send_command end; '
                '_norns.send_command = function(id, ...) _norns.rig_sent = (_norns.rig_sent or 0) + 1; '
                'local ids = _norns.rig_ids or {}; _norns.rig_ids = ids; local name = ids[id]; '
                'if not name then for key, entry in pairs(engine.commands or {}) do ids[entry.id] = key end; '
                'name = ids[id] or ("#" .. tostring(id)) end; '
                'local names = _norns.rig_names or {}; _norns.rig_names = names; names[name] = (names[name] or 0) + 1; '
                'return _norns.rig_send(id, ...) end; _norns.rig_sent = 0; _norns.rig_names = {}; print("rig-count on")')
LUA_COUNT_OFF = ('if _norns.rig_send then _norns.send_command = _norns.rig_send; _norns.rig_send = nil end; '
                 '_norns.rig_ids = nil; _norns.rig_epoch = nil; print("rig-count off")')
# Zeroed and read in band: matron sends a marker to sclang through the
# crone address its engine commands use, in the same chunk as its own zero
# or read, and sclang's receive function handles it in arrival order with
# the commands, so both counts cover one span (two separate zeroings, a
# REPL round trip apart, read 10 commands apart with nothing lost). Each
# side also counts by command name (#1391: what a burst holds, and which
# commands were lost)
# sclang's hook runs for every message it receives (the server's replies
# too), so a path seen before costs one lookup and one store: it counts
# every path, and only a path not seen yet (the zero, each read, a first
# message) takes the slow way; the commands are summed from the paths at
# the read (a string made per message lost more commands with the hooks
# on: 1391/hook-cost.json)
SC_COUNT_ON = ('~rigPaths = IdentityDictionary.new; ~rigEpoch = nil; ~rigResult = nil; ~rigNamesAt = nil; '
               '~rigCommandsIn = { arg paths; var n = 0; paths.keysValuesDo({ arg key, count; '
               'if (key.asString.beginsWith("/command/")) { n = n + count } }); n }; '
               '~rigCount = ~rigCount ?? { { arg msg; var p = msg[0].asSymbol, c = ~rigPaths[p], s; '
               'if (c.notNil) { ~rigPaths[p] = c + 1 } { s = p.asString; '
               'if (s.beginsWith("/rig/zero/")) { ~rigPaths = IdentityDictionary.new; ~rigEpoch = s.split($/).last; '
               '~rigResult = nil } { '
               'if (s.beginsWith("/rig/read/")) { var fields = s.split($/); ~rigNamesAt = ~rigPaths.copy; '
               '~rigResult = fields[3] ++ "-" ++ (~rigEpoch ? "unset") ++ " " ++ ~rigCommandsIn.(~rigNamesAt) '
               '++ " " ++ fields.last '
               '} { ~rigPaths[p] = 1 } } } '
               '} }; '
               'thisProcess.removeOSCRecvFunc(~rigCount); thisProcess.addOSCRecvFunc(~rigCount); postln("rig-count on")')
SC_COUNT_OFF = ('if (~rigCount.notNil) { thisProcess.removeOSCRecvFunc(~rigCount) }; ~rigCount = nil; '
                '~rigPaths = nil; ~rigNamesAt = nil; ~rigEpoch = nil; ~rigCommandsIn = nil; ~rigResult = nil; postln("rig-count off")')
SC_READ = ('postln("rig-result " ++ (~rigResult ? "pending") ++ " " ++ (~rigNamesAt ? ()).keys.asArray'
           '.select({ arg key; key.asString.beginsWith("/command/") }).sort.collect({ arg key; '
           'key.asString.copyToEnd(9) ++ "=" ++ ~rigNamesAt[key] }).join(" "))')
LUA_ZERO = ('osc.send_crone("/rig/zero/EPOCH"); _norns.rig_epoch = "EPOCH"; _norns.rig_sent = 0; '
            '_norns.rig_names = {}; print("rig-zeroed EPOCH")')
# the count rides in the path: osc.send_crone's arguments never reach the
# message (core/osc.lua passes them second, matron's _osc_send_crone reads a third)
LUA_READ = ('local sent = math.floor(_norns.rig_sent); osc.send_crone("/rig/read/TOKEN/" .. sent); local rig_list = {}; '
            'for name, count in pairs(_norns.rig_names or {}) do rig_list[#rig_list + 1] = name .. "=" .. count end; '
            'table.sort(rig_list); print("rig-names-lua TOKEN-" .. tostring(_norns.rig_epoch) .. " " .. sent .. " " '
            '.. table.concat(rig_list, " "))')
SETTLE_S = 8.0


def parse_snapshot(reply, tag, marker, totals):
    """One complete reply for this request, with its totals and command names."""
    prefix = "%s %s " % (tag, marker)
    rows = [line[len(prefix):].split() for line in reply.split("\n")[:-1] if line.startswith(prefix)]
    if len(rows) != 1:
        return None
    fields = rows[0]
    if len(fields) < totals or not all(re.fullmatch(r"[0-9]+", n) for n in fields[:totals]):
        return None
    names = {}
    for field in fields[totals:]:
        match = re.fullmatch(r"([^=\s]+)=([0-9]+)", field)
        if not match or match[1] in names:
            return None
        names[match[1]] = int(match[2])
    return [int(n) for n in fields[:totals]], names


def names_lost(counts):
    """Per command name, Lua's sent less sclang's received where they
    differ (a name only sclang counted reads negative), or None when the
    counts carry no names."""
    if not counts or counts.get("lua_names") is None or counts.get("sclang_names") is None:
        return None
    lua, sc = counts["lua_names"], counts["sclang_names"]
    differences = {name: lua.get(name, 0) - sc.get(name, 0) for name in set(lua) | set(sc)}
    return {name: lost for name, lost in differences.items() if lost}


def read_counts(rig):
    """Capture both peers at this UDP marker. A previous read can have
    exactly the same sent count, so each marker carries a fresh identity."""
    if not getattr(rig, "count_epoch", None):
        return None
    marker = uuid.uuid4().hex
    receipt = marker + "-" + rig.count_epoch
    tag = "rig-names-lua"
    reply = rig.device.lua(LUA_READ.replace("TOKEN", marker), wait=2, until=tag + " " + receipt + " ")
    lua = parse_snapshot(reply, tag, receipt, 1)
    if not lua:
        return None
    (lua_sent,), lua_names = lua
    for _ in range(10):
        reply = rig.device.sc(SC_READ, wait=2, until="rig-result ")
        sc = parse_snapshot(reply, "rig-result", receipt, 2)
        if sc:
            (received, sent), sc_names = sc
            counts = {"lua_sent": sent, "sclang_received": received, "lua_names": lua_names, "sclang_names": sc_names}
            return counts if lua_sent == sent and judge.consistent_counts(counts) else None
        time.sleep(0.2)
    return None


def counter_command(send, code, wait, ack):
    reply = send(code, wait=wait, until=ack)
    if ack not in reply.splitlines():
        raise rig_module.norns.RigError("counter command reply missing: " + ack)


def install_counters(rig):
    counter_command(rig.device.lua, LUA_COUNT_ON, 2, "rig-count on")
    counter_command(rig.device.sc, SC_COUNT_ON, 3, "rig-count on")


def zero_counts(rig):
    """Both peers must independently echo this interval on subsequent reads."""
    rig.count_epoch = None
    epoch = uuid.uuid4().hex
    counter_command(rig.device.lua, LUA_ZERO.replace("EPOCH", epoch), 2, "rig-zeroed " + epoch)
    rig.count_epoch = epoch


def counting_on(rig):
    """A counted step (sections.COUNTED, #1391): both counters on and
    zeroed, with every verdict reading the counters at its own marker."""
    install_counters(rig)
    zero_counts(rig)
    rig.counting = lambda: read_counts(rig)


def counting_off(rig):
    """Both counters taken out, each in its own try: a failed removal on
    one side never leaves the other's hook in place (the first failure is
    raised after both were tried)."""
    rig.counting = None
    rig.count_epoch = None
    failed = None
    for send, code, wait in ((rig.device.sc, SC_COUNT_OFF, 3), (rig.device.lua, LUA_COUNT_OFF, 2)):
        try:
            counter_command(send, code, wait, "rig-count off")
        except BaseException as error:  # noqa: BLE001 - the other side is still taken out
            failed = failed or error
    if failed is not None:
        raise failed


def counted(rig, label, action, *, evidence_key=None):
    """One event's DF20 rise and its engine commands: Lua's sent against
    sclang's received, from just before the event to SETTLE_S after."""
    zero_counts(rig)
    before = drops(rig).get("DF20")
    observation = action()
    time.sleep(SETTLE_S)
    counts = read_counts(rig)
    after = drops(rig).get("DF20")
    rise = after - before if before is not None and after is not None else None
    event = dict({"event": label, "df20_rise": rise, "at": time.strftime("%H:%M:%S")},
                 **(counts or {"lua_sent": None, "sclang_received": None}))
    if evidence_key is not None:
        event[evidence_key] = observation
    rig.log("drops: %s" % judge.event_text(event))
    return event


EVENTS = ("reload", "first_run", "save", "switches", "restart", "load", "take", "freeze", "scenes")


def event_labels(events):
    """`events` split, each one of EVENTS or set:<key>; ValueError otherwise."""
    labels = [label for label in events.split(",") if label]
    unknown = [label for label in labels if label not in EVENTS and not label.startswith("set:")]
    if unknown:
        raise ValueError("no event %s (events: %s, set:<key>)" % (", ".join(unknown), ", ".join(EVENTS)))
    if "restart" in labels[1:]:
        raise ValueError("restart only first: the counting hooks do not survive it")
    return labels


def switches(rig):
    """section7's fast source switches with all seven voices playing on
    their synths (7.3's sequence), the voices stopped after."""
    import section7
    rig.report('rig.mute_all(false); for v = 1, 7 do params:set("v" .. v .. "_source", 1) end; rig.start_all(); '
               'rig.status()', "status")
    time.sleep(3)
    rig.device.lua(section7.SWITCHES, wait=20, until="rig: switches done")


# the events that write the player's data (buffer 8 saved, loaded or
# recorded into; and set:<key>): run only inside the set-aside window (#1792)
WINDOW_EVENTS = ("save", "load", "take")


def drops_by_event(rig, events="reload,reload,reload,save,save"):
    """17.8 attributed (#1387): each event in `events` (reload: Strata
    loaded again; save: buffer 8 saved; first_run: Strata loaded on a
    set-aside data folder; set:<key>: a factory set loaded) with its DF20
    rise and the engine commands lost on the way, appended to
    17/drops-by-event.json; switches: 7.3's fast source switches. Run as
    `rig.sh counts <events>` (#1391's fix checks with it)."""
    labels = event_labels(events)
    if any(label in WINDOW_EVENTS or label.startswith("set:") for label in labels):
        rig_module.norns.require_window(rig, "drops_by_event")
    out = rig.read_json(os.path.join(SECTION, "drops-by-event.json"), [])
    if not labels or labels[0] != "restart":
        return collect_events(rig, labels, out)
    rig.restart()
    source, _ = socket_reading(rig)
    marker = "rig-session-" + uuid.uuid4().hex
    paths = rig.listen(SECTION)
    out = []
    try:
        console_mark(rig, marker)
        rig.load_script()
        out.append({"event": "restart and script load", "df20_rise": drops(rig).get("DF20"),
                    "at": time.strftime("%H:%M:%S"), "lua_sent": None, "sclang_received": None})
        return collect_events(rig, labels[1:], out)
    finally:
        # Keep completed events even when a later operation or console read failed.
        try:
            console_mark(rig, marker + "-end")
        finally:
            rig.quiet()
            terminal, _ = socket_reading(rig)
            if terminal == source:
                rig.save_json(SECTION, "session-workload", {
                    "source": source, "events": out, "consoles": [os.path.relpath(p, rig.out) for p in paths],
                    "synced_lines": workload_console(rig.out, paths, marker, marker + "-end")})


def collect_events(rig, labels, out):
    import section3
    before = section3.saved_paths_before(rig)
    with ExitStack() as cleanup:
        cleanup.callback(section3.remove_new_saves, rig, before)
        cleanup.callback(counting_off, rig)
        install_counters(rig)
        for label in labels:
            if label == "switches":
                out.append(counted(rig, "fast source switches", lambda: switches(rig)))
                rig.report("rig.stop_all(); rig.status()", "status")
            elif label in ("reload", "first_run"):
                out.append(counted(rig, "script load" if label == "reload" else "first run", rig.load_script))
            elif label == "save":
                if rig.device.lua_value("rig.state().lib.buffers.status(8)") != "loaded":
                    rig.report('load_buffer(8, "%s"); rig.status()' % section3.make_signals(rig)["tone48"], "status")
                    section3.wait_loaded(rig, 8)
                saved_before = section3.saved_paths_before(rig)
                def save():
                    return rig.device.lua_value('(function() if not save_buffer(8) then return "" end '
                                                'local pending = rig.state().buffers[8].pending_saves; '
                                                'return pending[#pending].path end)()')
                event = counted(rig, "buffer save", save, evidence_key="requested")
                event["saved"] = sorted(section3.saved_paths_before(rig) - saved_before)
                out.append(event)
            elif label.startswith("set:"):
                key = label.split(":", 1)[1]
                out.append(counted(rig, "set load (%s)" % key, lambda: load_set(rig, key)))
            elif label == "load":
                path = section3.make_signals(rig)["long"]
                def load():
                    prior = rig.device.lua_value("rig.state().buffers[8].loads_sent")
                    rig.report('load_buffer(8, "%s"); rig.status()' % path, "status")
                    try:
                        seconds, status = section3.wait_loaded(rig, 8)
                    except rig_module.norns.RigError as err:
                        return {"prior":int(prior), "requested":path, "unread":str(err)}
                    now = rig.device.lua_value("rig.state().buffers[8].loads_sent")
                    confirmed = rig.device.lua_value("rig.state().buffers[8].path")
                    tracked = rig.device.lua_value('(function() local b = rig.state().buffers[8]; '
                                                   'for _, load in ipairs(b.pending_loads) do '
                                                   'if load.number == b.loads_sent and load.path == b.path then '
                                                   'return load.number end end; return nil end)()')
                    return {"prior": int(prior), "number": int(now), "seconds": seconds, "status": status,
                            "requested":path, "path":confirmed, "tracked":int(tracked) if tracked.isdecimal() else None}
                out.append(counted(rig, "buffer load", load, evidence_key="loaded"))
            elif label == "take":
                out.append(counted(rig, "recording", lambda: session_take(rig), evidence_key="take"))
            elif label == "freeze":
                out.append(counted(rig, "freezes", lambda: session_freezes(rig), evidence_key="freeze"))
            elif label == "scenes":
                out.append(counted(rig, "scene changes", lambda: session_scenes(rig), evidence_key="landed"))
            rig.save_json(SECTION, "drops-by-event", out)
    return 0


RECORD_PARAMS = ("record_source", "record_duration", "record_feedback", "record_loop", "record_threshold",
                 "record_sync")  # 17.8's take sets these as 3.1's does (PSET-only), each put back after


RECORD_POLL_SLOTS = 8
SESSION_TAKE_SLOT = 8
SESSION_TAKE_WAIT_S = 16.0
SESSION_TAKE_POLL_S = 0.25
RECORD_PHASES = ("armed", "recording", "ended", "canceled")
MAX_RECORD_NUMBER = 2**24 // (len(RECORD_PHASES) * RECORD_POLL_SLOTS) - 1


def session_take(rig):
    """A 4 s take through K3 on BUFFER. Keep only engine reports for the
    new take in this slot. Lua's loaded status can be audio from before it."""
    kept = {name: rig.device.lua_value('params:get("%s")' % name) for name in RECORD_PARAMS}
    slot = SESSION_TAKE_SLOT
    try:
        number = int(rig.device.lua_value("rig.state().buffers[%d].records_sent" % slot)) % MAX_RECORD_NUMBER + 1
    except (ValueError, rig_module.norns.RigError):
        return {"number": None, "states": []}
    states = []
    try:
        rig.report('params:set("record_source", 2); params:set("record_duration", 4); params:set("record_feedback", 0); '
                   'params:set("record_loop", 1); params:set("record_threshold", 1); params:set("record_sync", 1); '
                   'rig.goto_page("BUFFER"); rig.buffer_goto(%d); rig.press(3); rig.status()' % slot, "status")
        states = record_states(rig, slot, number, SESSION_TAKE_WAIT_S)[0]
    finally:
        rig.report("".join('params:set("%s", %s); ' % (k, v) for k, v in kept.items()) + 'rig.goto_page("MAIN"); '
                   'rig.status()', "status")
    return {"number": number, "states": states}


def record_states(rig, slot, number, wait_s, end_s=None):
    """The engine's recordState reports for recording `number` in `slot`,
    each phase once in order, read from sclang every SESSION_TAKE_POLL_S
    until it ends or is canceled or `wait_s` passes; how many of the reads
    sclang answered; and how many of those were sent `end_s` or more after
    the start, when the recording should have ended (17.8's take and 7.5's,
    #2033)."""
    states, answered, answered_after_end = [], 0, 0
    start = time.monotonic()
    deadline = start + wait_s
    while time.monotonic() < deadline:
        sent = time.monotonic() - start
        try:
            value = int(rig.device.sc_value("(Crone.engine.recordStatePoll.value ? 0).asInteger",
                                            wait=SESSION_TAKE_POLL_S))
            answered += 1
            if end_s is not None and sent >= end_s:
                answered_after_end += 1
        except (ValueError, rig_module.norns.RigError):
            value = 0  # unread
        # The magnitude carries the slot, phase and number. Only a numbered start reports negative values.
        report, index = divmod(-value, RECORD_POLL_SLOTS)
        reported_number, phase = divmod(report, len(RECORD_PHASES))
        if value < 0 and index == slot - 1 and reported_number == number:
            state = RECORD_PHASES[phase]
            if not states or states[-1] != state:
                states.append(state)
            if state in ("ended", "canceled"):
                break
        time.sleep(SESSION_TAKE_POLL_S)
    return states, answered, answered_after_end


def session_freezes(rig):
    """Voice 1 started and frozen, then released; the reverb frozen, then
    released; the voice stopped."""
    status = rig.report("if not rig.state().voices[1].active then toggle_voice(1) end; rig.status()", "status")
    tier = status.get("tier")
    observed = {"tier":tier, "active":(status.get("running") or "").startswith("1")}
    targets = [("v1_freeze", "voice", "Crone.engine.freezeKind(0)")]
    if tier == "high":
        targets.append(("reverb_freeze", "reverb", r"Crone.engine.areaState[\effects][\controls][\reverb][\frozen].asInteger"))
    try:
        for param, key, state in targets:
            observed[key] = []
            for value in (0, 1, 0):
                rig.report('params:set("%s", %d); rig.status()' % (param,value), "status")
                time.sleep(2)
                marker = "rig-freeze-" + uuid.uuid4().hex + " "
                observed[key].append(rig.device.sc_value(state, mark=marker))
    finally:
        release = 'params:set("v1_freeze", 0); '
        if tier == "high":
            release += 'params:set("reverb_freeze", 0); '
        rig.report(release + "rig.stop_all(); rig.status()", "status")
    return observed


SESSION_SCENES = (2, 3, 1)  # 17.8's scene changes, each recalled SESSION_SCENE_S after the last


def session_scenes(rig):
    landed = []
    for scene in SESSION_SCENES:
        rig.report("recall_scene(%d); rig.status()" % scene, "status")
        time.sleep(SESSION_SCENE_S)
        landed.append(rig.scene().get("scene"))
    return landed


SESSION_SCENE_S = 4.0


def drops(rig):
    text = rig.device.ssh("awk '$2 ~ /:(DF16|DF20)$/ {print $2, $NF}' /proc/net/udp")
    out = {}
    for line in text.splitlines():
        address, count = line.split()
        out["DF16" if address.endswith("DF16") else "DF20"] = int(count)
    return out


def calls_text(result):
    with open(os.path.join(result["folder"], "calls.json"), encoding="utf-8") as handle:
        return [t["text"] for t in json.load(handle)["texts"]]


def mark_offset(rig, handle):
    """A click at a known time near a recording's start (in silence, before
    the script loads): the wall time of the file's sample 0 is the click's
    wall time less its place in the file, found after the recording."""
    time.sleep(2.0)
    at = time.time()
    rig.device.sc(CLICK, wait=1)
    return at


def file_offset(rate, channels, marked_at):
    """The wall time of sample 0, from the time mark's click in channel 1."""
    first = wavmeasure.clicks(channels[0][:rate * 6], rate)
    if not first:
        return None
    return marked_at - first[0][0]


def segment_levels(rate, channels, start_s, end_s):
    a, b = max(0, int(start_s * rate)), min(len(channels[0]), int(end_s * rate))
    if b - a < rate // 10:
        return None
    return [round(wavmeasure.stats(c[a:b])["rms_db"], 1) for c in channels]


# `step restore` reads the window listing up to WINDOW_READ_TRIES times, WINDOW_READ_WAIT_S apart, before it
# refuses: 17.3 is judged only for the window first_run opened, which only its identity tells (#2146)
WINDOW_READ_TRIES = 3
WINDOW_READ_WAIT_S = 2.0
# The way to a 17.3 once a window first_run did not open (or one whose identity is unknown) is open or closed
WAY_OUT_OPEN = "Way out: `step restore` (it closes this window with no 17.3), then `step first_run`, then `step restore`"
WAY_OUT_CLOSED = ("Way out, if the session has no 17.3 yet: `step first_run` (it opens a new window and records it), "
                  "then `step restore`")


def engine_fault_text(text):
    """What a device.sh stop at "sclang answers that the engine is still
    there" is, in plain words, or "" without that line: no item of the
    checklist judges the engine's free on a cleared script (#2146)."""
    line = next((line for line in text.splitlines() if judge.ENGINE_STILL_THERE in line), None)
    if line is None:
        return ""
    return (" This is not the connection or the tool: Strata's engine was still running after the script was "
            "cleared (sclang answered every question that it was still there), a suspected fault in Strata; report "
            "it with this line: %s" % line.strip().removeprefix("device.sh: "))


def first_run(rig, seconds="170"):
    """17.9 (the helper's first set-aside line), then 17.1: the first run,
    the data set aside, recorded on both Strata's output and the jacks and
    polled a second apart for the scene playing, from the load through the
    tour's six scenes and back to the first."""
    seconds = float(seconds)
    # the player's folder in place: with a kept folder there, set-aside's refusal is no 17.9 verdict
    rig_module.norns.require_no_window(rig, "first_run")
    before = drops(rig)
    sums_before = data_sums(rig)
    status, text = rig.device_sh("set-aside", timeout=180)
    rig.write_evidence(SECTION, "set-aside.txt", text + "\n")
    rig.log("set-aside (%d):\n%s" % (status, text))
    if status != 0 and rig_module.norns.KEPT_EXISTS in text:
        raise rig_module.norns.RigError(rig_module.norns.no_window_text("first_run", "a kept folder") + ": "
                                        + text[-300:])
    unreadable = [line for line in text.splitlines() if "could not be read" in line]
    verdicts_path = os.path.join(rig.out, "verdicts.json")
    first = not (os.path.exists(verdicts_path) and "17.9" in json.load(open(verdicts_path, encoding="utf-8")))
    if status != 0:
        engine = [line for line in text.splitlines() if judge.SET_ASIDE_ENGINE_UNREAD in line]
        if engine and first:
            # 17.9's own failure, shown whatever stopped the set-aside after it
            rig.verdict("17.9", "FAILED", "the fallback line: %s (then the set-aside stopped: %s)" % (
                engine[0], text.splitlines()[-1][-200:]), "17/set-aside.txt")
            return 1
        answered = not engine and any(line in text for line in judge.SET_ASIDE_ENGINE_ANSWERED)
        if answered and first:
            # the session's first set-aside got past sclang's answer, read with no fallback line: 17.9 shown
            # passing there, recorded before the refusal (a later set-aside says nothing about the first)
            rig.verdict("17.9", "PASSED", "the first set-aside read sclang's answer about the engine, no fallback "
                        "line to copy (then it stopped: %s)" % text.splitlines()[-1][-200:], "17/set-aside.txt")
        # the connection, a listing or REPL it could not read, a precondition of the tool (#2146)
        raise rig_module.norns.RigError(
            "device.sh set-aside stopped (exit %d) before the window opened, so no verdict is recorded beyond %s "
            "(17.1 did not run); what it said: %s. Act on its words, then rerun `step first_run` (17/set-aside.txt).%s"
            % (status, "17.9 (PASSED: the answer was read)" if answered and first else "none (17.9 is judged by the "
               "session's first set-aside that reaches sclang's answer)", " ".join(text.split())[-300:],
               engine_fault_text(text)))
    first and rig.verdict("17.9", "PASSED" if not unreadable else "FAILED",
                ("the first set-aside read sclang's answer (`the engine is freed, and no write of its is left`): "
                 "no fallback line to copy" if not unreadable else "the fallback line: " + unreadable[0]),
                "17/set-aside.txt")
    kept = re.search(r"strata-kept-\d{4}-\d{2}-\d{2}", text).group(0)
    rig.write_evidence(SECTION, "kept.txt", kept + "\n")
    rig.set_aside_window(kept)
    # this window's name and identity, so `step restore` judges 17.3 only when it closes this window (#2146)
    try:
        window, window_id = rig_module.norns.open_window_identity(rig)
    except rig_module.norns.RigError as error:
        window, window_id = kept, None
        rig.log("first_run: the window's identity could not be read (%s), so `step restore` will judge no 17.3 on "
                "this window. %s." % (error, WAY_OUT_OPEN))
    # what set-aside kept, to compare with what restore puts back (17.3);
    # the live folder's before it, for what the set-aside's unload wrote
    rig.save_json(SECTION, "data-sums-set-aside", {"before": sums_before, "kept": data_sums(rig, "dust/data/" + kept),
                                                   "window": window, "window_id": window_id})
    rig.listen(SECTION)
    try:
        rig.device.sc(VOICE_WATCH_ON, wait=1)
        handle = rig.record_start(seconds, "first-run", ports=BOTH)
        marked = mark_offset(rig, handle)
        time.sleep(1.0)
        loaded_at = time.time()
        rig.load_script(watch_flash=60)
        init_s = round(rig.init_at - loaded_at, 2)
        polls, shots = [], {}
        while time.time() - loaded_at < seconds - 8:
            moment = time.time()
            try:
                polls.append(dict(rig.scene(), t=round(moment - loaded_at, 2)))
            except Exception as problem:  # noqa: BLE001 - a missed poll is noted, not fatal
                polls.append({"t": round(moment - loaded_at, 2), "error": str(problem)[:120]})
            if "header" not in shots and moment - loaded_at > 1.0:
                shots["header"] = rig.capture("first-run-header", SECTION)
                shots["header_flash"] = rig.flash()
                shots["status"] = rig.status()
            if "scenes" not in shots and moment - loaded_at > 30:
                rig.report('rig.goto_page("SCENES"); rig.status()', "status")
                shots["scenes"] = rig.capture("first-run-scenes", SECTION)
                rig.report('rig.goto_page("MAIN"); rig.status()', "status")
            time.sleep(max(0.0, 1.0 - (time.time() - moment)))
        local, _ = rig.record_finish(handle, SECTION, keep=True, analyze=False)
    finally:
        # the watch is sclang's, outliving every script load: out on every exit (#1793)
        rig_module.norns.sc_confirmed(rig.device, VOICE_WATCH_OFF, "rig: voice watch off",
                                      "the voice watch's removal (section17.VOICE_WATCH_OFF)")
    first_set, first_active = first_scene_active(rig)  # the voices scene 1 must start (#1801)
    observation = {}
    paths, faults = rig.quiet(observation)
    with open(paths[1], encoding="utf-8", errors="replace") as console:
        starts = voice_starts(console.read().splitlines())
    rate, channels = wavmeasure.read_wav(local)
    zero = file_offset(rate, channels, marked)
    # the tour: each change of the scene playing, and its fade
    changes, last = [], None
    for poll in polls:
        if "scene" not in poll:
            continue
        key = (poll["scene"], poll["fading"])
        if key != last:
            changes.append({"t": poll["t"], "scene": int(poll["scene"]), "name": poll["name"],
                            "fading": poll["fading"] == "true", "running": poll["running"], "tour": poll["tour"]})
            last = key
    landings = [c for c in changes if not c["fading"] and c["scene"] > 0]
    scenes_visited = [c["scene"] for c in landings]
    dwell = [round(b["t"] - a["t"], 1) for a, b in zip(landings, landings[1:])]
    fades = []
    for index, change in enumerate(changes):
        if change["fading"] and index + 1 < len(changes):
            fades.append(round(changes[index + 1]["t"] - change["t"], 1))
    # the sound at each change: clicks and dropouts within a second of it,
    # on Strata's output, and each scene's level
    near, levels = [], []
    if zero is not None:
        offset = loaded_at - zero  # the load's place in the file
        engine = channels[:2]
        for change in changes:
            at = offset + change["t"]
            window = [c[max(0, int((at - 1) * rate)):int((at + 7) * rate)] for c in engine]
            clicks = [wavmeasure.clicks(c, rate) for c in window]
            gaps = [wavmeasure.dropouts(c, rate, relative=True) for c in window]
            zeros = [wavmeasure.zero_runs(c, rate) for c in window]
            near.append({"t": change["t"], "scene": change["scene"], "fading": change["fading"],
                         "clicks": [[(round(t - 1, 3), round(v, 3)) for t, v in c] for c in clicks],
                         "dropouts": [[(round(t - 1, 3), round(d, 3)) for t, d in g] for g in gaps],
                         "zero_runs": [[(round(t - 1, 3), round(d, 4)) for t, d in z] for z in zeros]})
        for a, b in zip(landings, landings[1:] + [{"t": seconds - 10}]):
            levels.append({"scene": a["scene"], "name": a["name"],
                           "rms_db": segment_levels(rate, channels, offset + a["t"] + 1, offset + b["t"])})
        whole = wavmeasure.analyze([c[int((offset + 0.5) * rate):] for c in channels], rate)
        start = int(max(0.0, offset) * rate)
        heard = [wavmeasure.onset(c[start:], rate) for c in engine]
        heard = [round(h, 2) for h in heard if h is not None]
        sound_s = min(heard) if heard else None
    else:
        whole = wavmeasure.analyze(channels, rate)
        sound_s = None
    flashes = []
    for line in open(paths[0], encoding="utf-8", errors="replace"):
        if "rig: flashes" in line:
            flashes.append(line.split("rig: flashes", 1)[1].strip())
    after = drops(rig)
    report = {**observation, "kept": kept, "init_s": init_s, "sound_s": sound_s, "flashes": flashes,
              "load_to_first_poll_s": polls[0]["t"] if polls else None, "polls": polls,
              "changes": changes, "landings": scenes_visited, "dwell_s": dwell, "fades_s": fades,
              "near_changes": near, "levels": levels, "whole": whole, "file_zero_found": zero is not None,
              "starts": starts, "first_run_set": first_set, "first_scene_active": first_active,
              "console_faults": faults, "consoles": paths, "drops_before": before, "drops_after": after,
              "header_texts": calls_text(shots["header"]) if "header" in shots else None,
              "header_flash": shots.get("header_flash"), "status": shots.get("status"),
              "scenes_texts": calls_text(shots["scenes"]) if "scenes" in shots else None,
              "screens_flagged": {k: v["flagged"] for k, v in shots.items() if isinstance(v, dict) and "flagged" in v}}
    rig.save_json(SECTION, "first-run", report)
    if not judge.change_faults(near):
        os.remove(local)  # kept when a change shows a fault: a finding (or a misreading) rests on it
    rig.log("first run: landings %s, dwell %s, fades %s, starts %s, faults %s" % (scenes_visited, dwell, fades,
                                                                                 starts, faults))
    rig.verdict("17.1", *judge.first_run(report), evidence="17/first-run.json, 17/sclang-*.txt, 17/rig-first-run-*")
    return 0


def tour_stop(rig, touring=None):
    """17.2: the tour stopped on SCENES' seq field (E3 left) holds its
    scene; cuts loaded from SETUP's factory sets list ends on its first
    scene; a reload of Strata loads no set by itself. With `touring` (a
    set's key), that set is loaded first and its tour waited for."""
    rig_module.norns.require_window(rig, "tour_stop")
    out = {"drops": [("start", drops(rig))]}
    rig.listen(SECTION)
    if touring:
        out["touring_load_s"] = load_set(rig, touring)
        for _ in range(60):
            if rig.scene().get("tour") == "true":
                break
            time.sleep(1)
    # the field shown first, then the turn made mid-dwell: 5 to 11 s after
    # a landing, no fade running before or after it
    rig.report('rig.goto_page("SCENES"); rig.scenes_goto_field("scene_sequencer_enabled"); rig.status()', "status")
    out["seq_field"] = rig.capture("tour-seq-field", SECTION)
    polls, out["into_dwell_s"] = wait_mid_dwell(rig)
    out["before"] = polls[-1]
    rig.report("rig.turn(3, -1); rig.status()", "status")
    stopped = rig.scene()
    out["stopped"] = stopped
    out["seq_param"] = rig.device.lua_value('params:get("scene_sequencer_enabled")')
    held = []
    for _ in range(40):
        held.append(rig.scene()["scene"])
        time.sleep(1)
    out["held_40s"] = held
    out["drops"].append(("after 40 s held", drops(rig)))
    out["seq_field_after"] = rig.capture("tour-seq-off", SECTION)
    rig.report('rig.goto_page("SETUP"); rig.setup_goto("factory sets"); rig.press(3); rig.status()', "status")
    out["list"] = rig.capture("factory-list", SECTION)
    rig.device.lua("rig.watch_flash(40)", wait=0.3)
    turns = list_turns(rig.device.lua(SETS_LISTED, wait=3, until="rig-sets-end"), "cuts")
    out["list_turns"] = turns
    rig.report("rig.turn(2, -20); rig.turn(2, %d); rig.press(3); rig.status()" % turns, "status")
    time.sleep(0.5)
    out["after_first_k3"] = rig.capture("factory-list-k3", SECTION)
    out["flash_after_k3"] = rig.flash()
    loading = rig.device.lua_value("rig.state().lib.factory.loading()")
    confirm = rig.device.lua_value("rig.state().lib.pages_setup.SETUP_PAGE.load_texts.confirm")
    out["confirm_text"] = confirm
    if loading != "true" and confirm in calls_text(out["after_first_k3"]):
        # not loading after the first K3: the list asks for a second (a scene of this session not on disk)
        rig.report("rig.press(3); rig.status()", "status")
        out["second_k3"] = True
    for _ in range(120):
        if rig.device.lua_value("rig.state().lib.factory.loading()") == "false":
            break
        time.sleep(1)
    time.sleep(1)
    out["drops"].append(("after cuts loaded", drops(rig)))
    out["after_load_scene"] = rig.scene()
    out["after_load_flash"] = rig.flash()
    out["after_load_shot"] = rig.capture("cuts-loaded", SECTION)
    rig.device.lua("print('rig-wait')", wait=40, until="rig: flashes")
    paths, faults = rig.quiet(out)
    out["faults_load"] = faults
    with open(paths[0], encoding="utf-8", errors="replace") as handle:
        lines = handle.read().splitlines()
    out["flashes"] = [line.split("rig: flashes", 1)[1].strip() for line in lines if "rig: flashes" in line]
    out["loaded_sets"] = judge.loaded_sets(lines)  # #1409: the set shown loaded, and its own first scene
    out["first_scene_name"] = first_scene_name(rig, "cuts")
    # a reload: no set loads by itself
    rig.listen(SECTION)
    rig.load_script()
    time.sleep(15)
    out["drops"].append(("15 s after a reload", drops(rig)))
    out["reload_status"] = rig.status()
    out["reload_scene"] = rig.scene()
    paths, faults = rig.quiet(out)
    out["faults_reload"] = faults
    found = []
    for path in paths:
        with open(path, encoding="utf-8", errors="replace") as handle:
            found += factory_lines(handle.read().splitlines())
    out["reload_factory_lines"] = found
    for key in ("seq_field", "seq_field_after", "list", "after_first_k3", "after_load_shot"):
        out[key] = {"texts": calls_text(out[key]), "flagged": out[key]["flagged"]}
    rig.save_json(SECTION, "tour-stop", out)
    rig.log("tour stop: %s" % json.dumps({k: out[k] for k in ("into_dwell_s", "before", "stopped", "seq_param",
                                                                "after_load_scene", "reload_status")}))
    rig.verdict("17.2", *judge.tour_stop(out), evidence="17/tour-stop.json, 17/rig-tour-*, 17/rig-factory-*")
    return 0


def preset_reload(rig, counts="0,8,16"):
    """#1272's measurement inside the set-aside window: for each bank, a
    fresh matron (a restart), Strata loaded, test/hardware/preset_reload.lua
    run with the kept folder's name."""
    rig_module.norns.require_window(rig, "preset_reload")
    with open(os.path.join(rig.folder(SECTION), "kept.txt")) as handle:
        kept = handle.read().strip()
    lines = {}
    for count in [int(c) for c in counts.split(",")]:
        rig.restart()
        rig.load_script()
        time.sleep(5)
        reply = rig.device.lua(
            'local ok, err = pcall(function() return dofile(_path.code .. "strata/test/hardware/preset_reload.lua")'
            '(%d, "%s") end); if not ok then print("preset reload FAILED: " .. tostring(err)) end' % (count, kept),
            wait=200, until="preset reload")
        found = [line for line in reply.splitlines() if line.startswith("preset reload")]
        lines[count] = found[-1] if found else "no line: " + reply[-300:]
        rig.log("#1272 bank %d: %s" % (count, lines[count]))
    rig.save_json(SECTION, "preset-reload-1272", lines)
    return 0


SCENE_NAMES = ('local names = {} for slot = 1, 16 do names[#names + 1] = rig.state().lib.scenes.name(slot) or "-" end '
               'print("rig-names " .. table.concat(names, "|"))')


def scene_names(rig):
    reply = rig.device.lua(SCENE_NAMES, wait=3, until="rig-names")
    lines = [line for line in reply.splitlines() if line.startswith("rig-names ")]
    return lines[-1][len("rig-names "):].split("|") if lines else None


def restore_text(kept, status_line, names, tour_names):
    named = [n for n in (names or []) if n not in ("", "-")]
    return ("restore accepted the folder and removed it (%s left); Strata then started on the unit's own data: no "
            "first run (%s), its own slot length (%s s), voices %s started as with no set, scene names %s where the "
            "tour's were %s" % ("none" if not kept else kept, status_line.get("first_run"),
                                status_line.get("slot_seconds"), status_line.get("running"),
                                ", ".join(named) if named else "all unnamed",
                                ", ".join(n for n in (tour_names or []) if n not in ("", "-")) or "unknown"))


def restore(rig):
    """17.3: device.sh restore accepts the first run's folder, removes it
    and puts the data back; Strata then starts with the unit's own scenes
    (no first run, no kept folder, the scene names not the tour's). With no
    kept folder on the device there is nothing to restore: it refuses,
    recording no 17.3 verdict (the step's precondition). 17.3 is judged
    only for the window `first_run` opened, its name and identity recorded
    with its checksums: another window (one `backups_and_restore` or
    `record_load` left open), or one first_run recorded no identity for, is
    closed with no verdict. A listing it cannot read is read again, and at
    every try unreadable it refuses before anything is restored, the window
    left open, so a clean restore of first_run's window never goes
    unjudged (#2146)."""
    for attempt in range(WINDOW_READ_TRIES):
        try:
            name, identity = rig_module.norns.open_window_identity(rig)
            break
        except rig_module.norns.RigError as error:
            unread = error
            if attempt + 1 < WINDOW_READ_TRIES:
                time.sleep(WINDOW_READ_WAIT_S)
    else:
        raise rig_module.norns.RigError(
            "restore could not read the set-aside window from the device (%d tries %g s apart; the last: %s), so it "
            "cannot tell whether this is the window `step first_run` opened, the one 17.3 judges: nothing was "
            "restored and no verdict is recorded, and the window stays open. Way out: `step restore` once the device "
            "answers the listing" % (WINDOW_READ_TRIES, WINDOW_READ_WAIT_S, unread))
    if not name:
        raise rig_module.norns.RigError(
            "restore closes the set-aside window, but no set-aside window is open (no kept folder on the device): "
            "nothing to restore, and no 17.3 verdict is recorded; `step first_run` opens one")
    try:
        with open(os.path.join(rig.folder(SECTION), "data-sums-set-aside.json"), encoding="utf-8") as handle:
            set_aside = json.load(handle)
    except FileNotFoundError:
        set_aside = {}
    if not (set_aside.get("window_id") is not None
            and (set_aside.get("window"), set_aside.get("window_id")) == (name, identity)):
        return restore_other_window(rig, name, identity, set_aside)
    tour_names = None
    try:
        tour_names = scene_names(rig)
    except Exception:  # noqa: BLE001 - Strata not loaded: no names to compare
        pass
    status, text = rig_module.restore_window(rig)
    rig.write_evidence(SECTION, "restore.txt", text + "\n")
    rig.log("restore (%d):\n%s" % (status, text))
    if judge.device_sh_stopped_short(status, text, judge.RESTORE_REFUSES_FOLDER):
        # the connection, a listing or REPL it could not read, a precondition of the tool: 17.3 never ran (#2146)
        raise rig_module.norns.RigError(
            "device.sh restore stopped (exit %d) before it judged the folder, so no 17.3 verdict is recorded (the "
            "check did not run); what it said: %s. Act on its words, then rerun `step restore` (17/restore.txt).%s"
            % (status, " ".join(text.split())[-300:], engine_fault_text(text)))
    if status != 0:
        rig.verdict("17.3", "FAILED", "device.sh restore refused: " + text[-300:], "17/restore.txt")
        return status
    errors = {}
    def read(label, action):
        try:
            return action()
        except Exception as error:  # keep independent restore observations when one reader fails
            errors[label] = str(error)
            return None

    kept = read("directory", lambda: rig.device.ssh("find dust/data -maxdepth 1 -name 'strata-kept-*' -print").splitlines())
    if not kept:  # device.sh restore exits 0 only once the kept folder is renamed back: closed, even if unread
        rig.set_aside_window(None)
    sums_restored = read("restored checksums", lambda: data_sums(rig))  # before Strata starts writing
    read("reload", rig.load_script)
    time.sleep(8)
    status_line = read("status", rig.status) if "reload" not in errors else None
    names = read("scenes", lambda: scene_names(rig))
    before = set_aside.get("before") or {}
    out = {"restore": text, "read_errors": errors, "kept_left": kept, "status": status_line, "names": names, "tour_names": tour_names,
           "sums_set_aside": set_aside.get("kept"), "sums_restored": sums_restored,
           "changed_by_the_set_aside_unload": sorted(k for k in set(before) | set(set_aside.get("kept") or {})
                                                      if before.get(k) != (set_aside.get("kept") or {}).get(k))}
    rig.save_json(SECTION, "restore", out)
    rig.verdict("17.3", *judge.restore(out), evidence="17/restore.json, 17/data-sums-set-aside.json, 17/restore.txt")
    return 0



def restore_other_window(rig, name, identity, set_aside):
    """`step restore` on a window `first_run` did not open (or one it
    recorded no identity for): closed through the rig's own restore, its
    kept files settled first, the exchange logged, and no 17.3 verdict, so
    the session's 17.3 and its evidence stand; each message names the way
    to a 17.3 (#2146)."""
    why = ("`step first_run` recorded no window (17/data-sums-set-aside.json)" if not set_aside.get("window") else
           "`step first_run` recorded no identity for its window" if set_aside.get("window_id") is None else
           "it is not the window `step first_run` opened (%s, %s)" % (set_aside.get("window"), set_aside.get("window_id")))
    status, text = rig_module.restore_window(rig)
    rig.log("restore of %s (%d), no 17.3 verdict: %s:\n%s" % (rig_module.norns.window_text(name, identity), status,
                                                              why, text))
    if status != 0:
        raise rig_module.norns.RigError(
            "device.sh restore stopped (exit %d) on a window 17.3 does not judge (%s), so no verdict is recorded; what "
            "it said: %s. Act on its words. %s.%s"
            % (status, why, " ".join(text.split())[-300:], WAY_OUT_OPEN, engine_fault_text(text)))
    try:
        kept = rig.device.ssh("find dust/data -maxdepth 1 -name 'strata-kept-*' -print").splitlines()
    except Exception as error:  # noqa: BLE001 - the restore succeeded: the window is closed whatever this read says
        kept = None
        rig.log("restore: the kept folders could not be listed after the restore (%s)" % error)
    if not kept:  # device.sh restore exits 0 only once the kept folder is renamed back
        rig.set_aside_window(None)
    rig.load_script()
    print("restore closed the window with no 17.3 verdict: %s. %s." % (why, WAY_OUT_CLOSED))
    return 0


SETS = ("tide", "cuts", "mirror", "chime")
POPULATED = ('local s = {} for slot = 1, 16 do if rig.state().scenes[slot] and rig.state().scenes[slot].populated then '
             's[#s + 1] = slot end end print("rig-populated " .. table.concat(s, ","))')
QUIET_LINES = ("<ok>", "rig:", "rig-", "rig-console")


def console_lines(path, since):
    """matron's lines after `since` (epoch s) that are not the rig's own
    or the REPL's <ok>: what a load printed."""
    out = []
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            stamp, _, text = line.rstrip("\n").partition(" ")
            text = text.strip()
            try:
                if float(stamp) < since:
                    continue
            except ValueError:
                continue
            if text and not text.startswith(QUIET_LINES) and not re.match(r"^\d+$", text):
                out.append(text)
    return out


SETS_LISTED = ('for i, s in ipairs(rig.state().lib.factory.sets()) do print("rig-set " .. i .. " " .. s.key) end; '
               'print("rig-sets-end")')


def list_turns(reply, key):
    """E2's turns from the top of SETUP's factory sets list to `key`
    (SETS_LISTED's reply: the list's order is the index's, never assumed)."""
    for index, found in re.findall(r"rig-set (\d+) (\w+)", reply):
        if found == key:
            return int(index) - 1
    raise rig_module.norns.RigError("set %s is not in SETUP's list: %r" % (key, reply[-200:]))


def first_scene_name(rig, key):
    """The name of a set's own first scene, from its installed scenes file
    (read through Strata's data_files, as a load reads it); None if unread."""
    reply = rig.device.lua('local t = rig.state().lib.data_files.read(_path.code .. "strata/factory/%s/set.scenes.data"); '
                           'print("rig-first-scene " .. tostring(t and t.scenes and t.scenes[1] and t.scenes[1].name))'
                           % key, wait=3, until="rig-first-scene")
    found = re.findall(r"rig-first-scene (.*)", reply)
    return found[-1].strip() if found and found[-1].strip() != "nil" else None


# the installed index's first-run set and its own scene 1's voices, as a load reads them (data_files)
FIRST_SCENE_ACTIVE = (
    'local f, n = rig.state().lib.data_files, rig.state().constants.NUM_VOICES; '
    'local i = f.read(_path.code .. "strata/factory/index.data"); local key = i and i.first_run; '
    'local t = key and f.read(_path.code .. "strata/factory/" .. key .. "/set.scenes.data"); '
    'local s = t and t.scenes and t.scenes[1] and t.scenes[1].data; local v = s and s.voices; local out = {}; '
    'for voice = 1, n do local e = v and v[voice]; out[voice] = type(e) ~= "table" and "?" or '
    '(e.active == true and "1" or (e.active == false and "0" or "?")) end; '
    'print("rig-first-scene-voices " .. tostring(key) .. " " .. table.concat(out))')


def first_scene_active(rig):
    """17.1's expected voices (review of #1801): the installed first-run
    set's key and its scene 1's voices, "1" a voice it runs ("1110000"),
    read off the device's own files; (key or None, mask or None) when any
    part is unread."""
    try:
        reply = rig.device.lua(FIRST_SCENE_ACTIVE, wait=3, until="rig-first-scene-voices")
    except Exception:  # noqa: BLE001 - an unread mask is a check not made, judged NOT YET
        return None, None
    found = re.findall(r"rig-first-scene-voices (\S+) (\S+)", reply or "")
    if not found or found[-1][0] == "nil":
        return None, None
    key, mask = found[-1]
    return key, mask if re.fullmatch(r"[01]+", mask) else None


def load_set(rig, key, limit=180):
    rig_module.norns.require_window(rig, "a set load (%s)" % key, rig_module.norns.WINDOW_SET_LOAD)
    began = time.time()
    rig.report('rig.state().lib.factory.load("%s"); rig.status()' % key, "status")
    for _ in range(limit * 2):
        if rig.device.lua_value("rig.state().lib.factory.loading()") == "false":
            break
        time.sleep(0.5)
    return round(time.time() - began, 2)


def installed(rig, key):
    """The installed copies of a set's samples: name, size and mtime."""
    text = rig.device.ssh("cd dust/audio/strata/factory 2>/dev/null && for f in %s-*/*; do [ -f \"$f\" ] && "
                          "stat -c '%%n %%s %%Y' -- \"$f\"; done; true" % key)
    return sorted(text.split("\n")) if text.strip() else []


def scene_sound(rig, name, seconds=5.0):
    """A scene's 5 s on Strata's output, measured; the WAV kept (for its
    clicks to be explained) only when a click was found."""
    local, summary = rig.record(seconds, name, SECTION, keep=True)
    channels = summary["channels"]
    clicks = [len(c["clicks"]) for c in channels]
    if not any(clicks):
        os.remove(local)
    return {"rms_db": [c["rms_db"] for c in channels], "peak_db": [c["peak_db"] for c in channels],
            "silent": any(c["silent"] for c in channels), "flat_tops": [c["flat_tops"]["runs"] for c in channels],
            "clicks": clicks, "dropouts": [len(c["dropouts"]) for c in channels],
            "zero_runs": [len(c.get("zero_runs") or []) for c in channels]}


KARPLUS_KINDS = ("karplus", "wave", "fm")
PLUCK_WINDOW_MS = 300
# the voice from 3 s (after jack_rec has joined) for 7.5 s: excite's free
# plucks every 3.3 s give two or three plucks whatever its phase
RECORD_S, VOICE_FROM_S, VOICE_FOR_S = 11, 3, 7.5


ATTACK_S = 0.01  # the same fast attack on all three types


def pluck_mean(windows):
    """A mean of the plucks' windows: {start_s, rms_db, peak_db} (dB means)."""
    return {"start_s": windows[0]["start_s"], "rms_db": round(sum(w["rms_db"] for w in windows) / len(windows), 2),
            "peak_db": round(sum(w["peak_db"] for w in windows) / len(windows), 2)}


def karplus_level(rig, pitches="110,330,990", plucks="20"):
    """#1350: voice 1 alone (the others stopped), its sends at 0, its
    quantize at its first option and its attack at 0.01 s (karplus's own),
    as karplus, wave and fm at its own amp, at each pitch, the voice started
    3 s into a recording (after jack_rec has joined): karplus for `plucks`
    of excite's free plucks, each pluck's loudest 300 ms measured and their
    mean taken (one pluck varies by several dB); wave and fm for 7.5 s, its
    loudest 300 ms. Voice 1's type, pitch, sends, quantize and attack are
    put back after."""
    keep = ('(function() return params:get("v1_type") .. " " .. params:get("v1_freq") .. " " .. '
            'params:get("v1_delay_send") .. " " .. params:get("v1_reverb_send") .. " " .. params:get("v1_quantize") '
            '.. " " .. params:get("v1_attack") end)()')
    saved = rig.device.lua_value(keep).split()
    plucks = int(plucks)
    out = {"pitches_hz": [int(p) for p in pitches.split(",")], "readings": {}, "saved": saved, "attack_s": ATTACK_S,
           "amp": rig.device.lua_value('params:get("v1_amp")'), "plucks": plucks}
    rig.listen(SECTION)
    rig.report('rig.stop_all(); rig.mute_all(false); params:set("v1_source", 1); params:set("v1_delay_send", 0); '
               'params:set("v1_reverb_send", 0); params:set("v1_quantize", 1); params:set("v1_attack", %s); '
               'rig.goto_page("MAIN"); rig.status()' % ATTACK_S, "status")
    out["quantize"] = rig.device.lua_value('params:string("v1_quantize")')
    time.sleep(3)
    try:
        for kind in KARPLUS_KINDS:
            index = rig.device.lua_value('rig.state().lib.types.record("%s").index' % kind)
            out["readings"][kind] = {}
            for pitch in out["pitches_hz"]:
                rig.report('params:set("v1_type", %s); params:set("v1_freq", %d); rig.status()' % (index, pitch),
                           "status")
                excite = None
                if kind == "karplus":
                    try:
                        excite = float(rig.device.lua_value('params:get("v1_excite")'))
                    except (TypeError, ValueError):
                        excite = 0.3  # karplus's default
                    out["excite_hz"] = excite
                voice_for = plucks / excite + 1.5 if excite else VOICE_FOR_S
                time.sleep(1)
                handle = rig.record_start(VOICE_FROM_S + voice_for + 1, "karplus-level-%s-%d" % (kind, pitch))
                time.sleep(VOICE_FROM_S)
                started = time.time()
                rig.report("toggle_voice(1); rig.status()", "status")
                time.sleep(voice_for)
                rig.report("rig.stop_all(); rig.status()", "status")
                local, summary = rig.record_finish(handle, SECTION, keep=True)
                rate, channels = wavmeasure.read_wav(local)
                # the louder channel (the voice's pan may favor one), from the voice's start on
                heard = max((c[int(rate * VOICE_FROM_S):] for c in channels[:2]), key=wavmeasure.passage_db)
                reading = {"freq": rig.device.lua_value('params:get("v1_freq")'),
                           "started_s": round(started - handle["started"], 2),
                           "peak_db": max(c["peak_db"] for c in summary["channels"])}
                if excite:
                    windows = wavmeasure.loudest_windows(heard, rate, PLUCK_WINDOW_MS, plucks, 0.8 / excite)
                    reading.update(loudest=pluck_mean(windows) if windows else None, plucks=len(windows),
                                   spread_db=[min(w["rms_db"] for w in windows), max(w["rms_db"] for w in windows)]
                                   if windows else None)
                    reading["peak_db"] = reading["loudest"]["peak_db"] if windows else reading["peak_db"]
                else:
                    reading["loudest"] = wavmeasure.loudest_window(heard, rate, PLUCK_WINDOW_MS)
                out["readings"][kind][str(pitch)] = reading
                os.remove(local)
                time.sleep(2.5)  # the release ends
    finally:
        rig.report('rig.stop_all(); params:set("v1_type", %s); params:set("v1_freq", %s); params:set("v1_delay_send", %s); '
                   'params:set("v1_reverb_send", %s); params:set("v1_quantize", %s); params:set("v1_attack", %s); '
                   'rig.status()' % tuple(saved), "status")
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "karplus-level", out)
    rig.verdict("#1350", *judge.karplus_level(out), evidence="17/karplus-level.json")
    return 0


TIERS = {"pi4": "Pi 4", "cm3-proxy": "CM3 proxy"}


def factory_probes(rig, files, kept):
    """The probes that belong to the selected tier captures in runs.json."""
    runs = rig.read_json("runs.json", {})
    required = kept.get("probe_ids", [])
    if len(required) == 1 and kept.get("engine_broken"):
        # Migrate a uniquely attributed tier's earlier verdict-only probe before
        # a second tier's independent failure becomes the one shown on the row.
        for path in files:
            run = runs.get(path, {})
            if (run.get("file_id") or run.get("capture")) == required[0] and "engine_broken" not in run:
                run["engine_broken"] = kept["engine_broken"]
                rig.write_json_atomic("runs.json", runs)
    if rig.counting and rig.engine_broken:
        # A counted caller with older unannotated files can identify its new
        # tier if just one capture changed. A first pair has no such attribution.
        old = rig.read_json("verdicts.json", {}).get("17.4", {}).get("evidence_ids", {})
        current = rig.run_of("", files, include_ids=True).get("evidence_ids", {})
        changed = [p for p in files if p in current and old.get(p) != current[p]]
        if len(changed) == 1 and "engine_broken" not in runs[changed[0]]:
            runs[changed[0]]["engine_broken"] = list(rig.engine_broken)
            rig.write_json_atomic("runs.json", runs)
    for path in files:
        run = runs.get(path, {})
        probe = run.get("engine_broken")
        ident = run.get("file_id") or run.get("capture")
        if probe and ident:
            return {"engine_broken": probe, "probe_ids": [ident]}
    return {}


def judge_each_set(rig):
    """17.4, 17.6 and 17.7 from every tier's each-set file there is."""
    outs = {}
    for slug, tier in TIERS.items():
        path = os.path.join(rig.folder(SECTION), "each-set-%s.json" % slug)
        if os.path.exists(path):
            with open(path, encoding="utf-8") as handle:
                outs[tier] = json.load(handle)
    import rejudge
    files = ["17/each-set-%s.json" % s for s, t in TIERS.items() if t in outs]
    for item, (verdict, what) in judge.each_set(outs).items():
        kept = rejudge.grouped_observations(rig, item, files)
        probes = factory_probes(rig, files, kept)
        if rig.counting:
            # The new tier supplies its own counts and any new probe. A failed
            # probe from the other tier still applies while that capture is used.
            kept = {} if rig.engine_broken else {k: v for k, v in kept.items() if k in ("engine_broken", "probe_ids")}
        kept.update(probes)
        rig.verdict(item, verdict, what, evidence=", ".join(files), judged_from=files, kept=kept)


def each_set(rig, keys=",".join(SETS), tier="pi4"):
    """17.4, 17.6 and 17.7 on this Pi 4 (the high tier): each set loaded in
    turn (its console lines kept; the scene it ends on); the tour off and
    the patterns stopped, each populated scene recalled at once and 5 s of
    Strata's output measured 3 s on (silent? the level, the peak, flat tops
    at a ceiling); then the patterns playing (K2 on SEQ) and each scene
    again; `cuts` loaded a second time, its installed samples compared."""
    rig_module.norns.require_window(rig, "each_set")
    out = {}
    if tier == "cm3-proxy":
        startup.set_cpu_limit(rig.device, startup.CM3_PROXY_KHZ)  # put back by the run's end (rig.end_run)
    for key in keys.split(","):
        entry = {}
        before_install = installed(rig, key) if key == "cuts" else None
        rig.listen(SECTION)
        since = time.time()
        entry["load_s"] = load_set(rig, key)
        time.sleep(1)
        entry["ends_on"] = rig.scene()
        rig.report('params:set("scene_sequencer_enabled", 0); if rig.state().pattern_playing then pattern_toggle() end; '
                   'rig.goto_page("MAIN"); rig.status()', "status")
        reply = rig.device.lua(POPULATED, wait=3, until="rig-populated")
        slots = [int(s) for s in re.findall(r"rig-populated ([\d,]*)", reply)[-1].split(",") if s]
        entry["scenes"] = slots
        for playing in (False, True):
            if playing:
                rig.report('rig.goto_page("SEQ"); rig.press(2); rig.goto_page("MAIN"); rig.status()', "status")
                entry["patterns_on"] = rig.device.lua_value("rig.state().pattern_playing")
            for slot in slots:
                scene = rig.report("recall_scene(%d, 0); rig.scene()" % slot, "scene")
                time.sleep(3)
                capture_start = rig.scene()
                sound = scene_sound(rig, "%s-s%d-%s" % (key, slot, "steps" if playing else "still"))
                sound["capture"] = [capture_start, rig.scene()]
                sound["name"], sound["running"] = scene.get("name"), scene.get("running")
                entry.setdefault("steps" if playing else "still", {})[slot] = sound
            if playing:
                rig.report('if rig.state().pattern_playing then rig.goto_page("SEQ"); rig.press(2) end; '
                           'rig.goto_page("MAIN"); rig.status()', "status")
        paths, faults = rig.quiet(entry)
        entry["console"] = console_lines(paths[0], since)
        entry["faults"] = faults
        entry["first_scene_name"] = first_scene_name(rig, key)  # #1409, with the console's scenes line
        if tier == "cm3-proxy":
            # the proxy held through the set; nothing refused; a spectral
            # freeze mode the set asks for holds as hold on standard
            entry["tier"] = rig.status().get("tier")
            entry["cpu_limited"] = startup.cpu_limited(startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING)),
                                                       startup.CM3_PROXY_KHZ)
            entry["refused"] = refused_lines(factory_lines(entry["console"]))
            if key == "mirror":
                modes = rig.device.lua_value('(function() local t = {} for v = 1, 7 do t[#t + 1] = '
                                             'params:string("v" .. v .. "_freeze_mode") end return table.concat(t, ",") end)()')
                entry["freeze_modes"] = modes
                entry["freeze_modes_hold"] = bool(modes) and all(m == "hold" for m in modes.split(","))
        if key == "cuts":
            after_first = installed(rig, key)
            rig.listen(SECTION)
            since = time.time()
            entry["second_load_s"] = load_set(rig, key)
            time.sleep(1)
            after_second = installed(rig, key)
            paths, faults = rig.quiet(entry)
            entry["second_console"] = console_lines(paths[0], since)
            entry["second_faults"] = faults
            entry["install"] = {"before": before_install, "after_first": after_first, "after_second": after_second,
                                "second_copied_nothing": after_first == after_second and bool(after_first)}
        out[key] = entry
        rig.save_json(SECTION, "each-set-" + tier, out, run=dict(rig.this_run(), engine_broken=rig.engine_broken))
        rig.log("set %s: ends on %s, scenes %s, quietest still %s dB, loudest peak %s dB, faults %s" % (
            key, entry["ends_on"].get("scene"), slots,
            min((min(s["rms_db"]) for s in entry["still"].values()), default=None),
            max((max(s["peak_db"]) for s in list(entry["still"].values()) + list(entry["steps"].values())),
                default=None), faults))
    judge_each_set(rig)
    return 0
