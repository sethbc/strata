"""Phase 3: prove both real virtual MIDI directions, then replay #1423 on that input."""
import concurrent.futures
import hashlib
import json
import math
import os
import re
import shlex
import subprocess
import tempfile
import time
import uuid

import norns
import startup


CASES = ("in_off", "in_on", "out_off", "out_on", "w0", "w1", "w7")
ROOT = norns.RIG_AUDIO
JOURNAL = ROOT + "/midi4-original.json"
HERE = os.path.dirname(os.path.abspath(__file__))
FIXED = "af5cc6ab"
SECTION = "proof4"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def differences(before, after):
    return sorted(key for key in before.keys() | after.keys() if key not in before or key not in after
                  or before[key] != after[key])


def measure_steps(rows):
    """The last hit of every identified step, in the sclang receiver's clock."""
    starts = []
    marks, hits = {}, {}
    last_time = -math.inf
    for kind, at, *args in rows:
        require(isinstance(at, (int, float)) and math.isfinite(at) and at >= last_time, "invalid receipt time")
        last_time = at
        if kind == "start":
            require(not args and not starts, "duplicate start")
            starts.append(at)
        elif kind == "step":
            step, = args
            require(len(starts) == 1 and step == len(marks) + 1 and 1 <= step <= 76, "unexpected step mark")
            marks[step] = at
        elif kind == "hit":
            voice, velocity = args
            step, index = divmod(round(velocity * 8192) - 1, 40)
            index += 1
            require(velocity == (step * 40 + index) / 8192 and step in marks and
                    voice == (index - 1) % 7 and (step, index) not in hits, "wrong or duplicate hit")
            hits[step, index] = at
        else:
            require(kind == "bend" and len(args) == 2, "unexpected receipt")
    require(len(starts) == 1 and len(marks) == 76 and len(hits) == 76 * 40, "missing step or hit")
    waits, late = [], []
    for step, mark in marks.items():
        due = starts[0] + .3 + (step - 1) / 16
        require(mark > due - 1/16, "step arrived a full scheduled slot early")
        last = max(hits[step, k] for k in range(1, 41))
        waits.append((last - mark) * 1000)
        late.append((last - (starts[0] + .3 + (step - 1) / 16)) * 1000)
    return dict(steps=len(marks), hits=len(hits), worst_last_hit_ms=max(late), worst_gate_wait_ms=max(waits),
                step_last_hit_ms=late)


def lua_value(value):
    if value is True or value is False:
        return str(value).lower()
    if isinstance(value, (int, float)) and math.isfinite(value):
        return str(value)
    if isinstance(value, str):
        # Byte escapes also keep newlines and embedded NULs out of the REPL.
        return '"' + ''.join('\\%03d' % n for n in value.encode()) + '"'
    if isinstance(value, dict):
        return "{" + ",".join("[" + lua_value(k) + "]=" + lua_value(v) for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "{" + ",".join(map(lua_value, value)) + "}"
    raise ValueError("unsupported value in MIDI proof state")


def lua_call(rig, method, *args):
    expression = "rig_midi." + method + "(" + ",".join(map(lua_value, args)) + ")"
    marker = "rig-midi-" + uuid.uuid4().hex + " "
    line = "rig_midi.emit(" + expression + "," + lua_value(marker) + ")"
    if len(line) > 1000:  # The factory REPL sends a file as small, individually quoted Lua lines.
        with tempfile.NamedTemporaryFile(mode="w", encoding="ascii") as chunk:
            chunk.write(line)
            chunk.flush()
            reply = rig.device.lua_file(chunk.name)
    else:
        reply = rig.device.lua(line, wait=8, until=marker)
    return json.loads(norns.value_after(reply, marker, method))


def matron_driver(rig, token, digest):
    rig.send_driver()
    identity = {"token": token, "sha256": digest}
    with open(os.path.join(HERE, "midi_proof.lua"), "rb") as source:
        driver = source.read()
    require(hashlib.sha256(driver).hexdigest() == digest, "local MIDI driver hash differs")
    with tempfile.NamedTemporaryFile() as chunk:
        chunk.write(("local proof_load = " + lua_value(identity) + "\n").encode("ascii") + driver)
        chunk.flush()
        reply = rig.device.lua_file(chunk.name)
    require("rig-midi-loaded " + token + " " + digest in reply.splitlines(),
            "Matron did not acknowledge this MIDI driver")
    require(lua_call(rig, "identity") == identity, "different MIDI driver is active")


def remote_json(device, path):
    command = ('if test -L %s; then exit 1; elif test -e %s; then test -f %s && cat -- %s; '
               'else echo null; fi') % ((shlex.quote(path),) * 4)
    return json.loads(device.ssh(command, timeout=12))


def read_record(rig):
    return remote_json(rig.device, JOURNAL)


def create_record(rig, record):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8") as handle:
        json.dump(record, handle, allow_nan=False)
        handle.flush()
        stage = folder_for(record) + "/original.json"
        rig.device.send(handle.name, stage)
        rig.device.ssh("ln -- %s %s" % (shlex.quote(stage), JOURNAL))
    require(read_record(rig) == record, "MIDI original journal readback differs")


def folder_for(record):
    token = record["token"]
    require(isinstance(token, str) and re.fullmatch("[a-f0-9]{32}", token), "invalid MIDI journal token")
    return ROOT + "/midi4-" + token


def retire(rig, record):
    require(read_record(rig) == record, "MIDI recovery journal changed")
    rig.device.ssh("rm -- " + JOURNAL)


def installed_ref(rig):
    ref = rig.this_run()["commit"]
    require(isinstance(ref, str) and re.fullmatch(r"[a-f0-9]{7,40}", ref), "missing device commit from preflight")
    commit = startup.git("rev-parse", "--verify", ref + "^{commit}").decode().strip()
    result = subprocess.run(["git", "-C", norns.REPO, "merge-base", "--is-ancestor", FIXED, commit], check=False)
    require(result.returncode == 0, "checked device commit does not include the merged #1423 fix")
    return commit


PROOF_FILES = {"transport_sha256": "midi_alsa.py", "matron_driver_sha256": "midi_proof.lua",
               "runner_sha256": "technique4.py"}


def check_git_sources(source):
    """Rejudge only a known fixed product and a reproducible rig, even offline."""
    for key in ("product", "rig"):
        require(re.fullmatch("[0-9a-f]{40}", source[key]), "invalid " + key + " commit")
    try:
        startup.git("merge-base", "--is-ancestor", FIXED, source["product"])
        for key, name in PROOF_FILES.items():
            stored = startup.git("show", source["rig"] + ":test/device/" + name)
            require(hashlib.sha256(stored).hexdigest() == source[key], "unversioned proof source: " + name)
    except subprocess.CalledProcessError as err:
        raise ValueError("product or rig source unavailable, or #1423 absent") from err


def validate_original(original):
    import midi_alsa
    require(original["version"] == 1 and folder_for(original), "invalid original journal")
    source = original["source"]
    require(source["product"] == original["commit"] and source["fixed_ancestor"] == FIXED, "mixed journal provenance")
    health = original["health"]
    require(health == {"engine":True,"voices":7,"missing":[],"nodes":[]}, "incomplete or unhealthy engine probe")
    state = original["before"]
    require(re.fullmatch(r"/home/[a-z_][a-z0-9_-]*", state["home"]), "invalid Matron user home")
    require(re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", state["boot"]) and
            re.fullmatch(r"[1-9][0-9]* [1-9][0-9]*", state["matron"]) and re.fullmatch("[0-9a-f]{64}", state["binary"]),
            "invalid boot or Matron identity")
    names = ["dust/data/system.state", "dust/data/system.pset", "dust/data/strata/io.data"]
    require(len(state["files"]) == len(names) and all(re.fullmatch(r"(absent |[a-f0-9]{64}  )" + re.escape(name), row)
            for name, row in zip(names, state["files"])), "incomplete persistent file readback")
    peer = original["alsa"]
    midi_alsa.address(peer["target"])
    require(peer["subscriptions"] == [] and peer["pid"] == int(state["matron"].split()[0]) and
            midi_alsa.choose_target([peer], lambda _: peer["exe"], norns_home=state["home"]) == peer, "foreign or occupied ALSA peer")
    outside = original["outside"]
    require(type(outside["virmidi"]) is bool and len(outside["cpus"]) == 4 and
            all(isinstance(gov,str) and gov and type(freq) is int and freq > 0 for gov,freq in outside["cpus"]) and
            outside["connections"] and all(len(edge) == 2 and all(isinstance(v,str) and v for v in edge)
                                          for edge in outside["connections"]), "incomplete outside state")
    lua = original["lua"]
    require(lua["driver"] == {"token":original["token"],"sha256":source["matron_driver_sha256"]},
            "different loaded driver")
    slots, ports, params = lua["slots"], lua["ports"], lua["params"]
    require(lua["instance"].startswith(state["boot"] + "/" + state["matron"].replace(" ","/") + "/") and
            type(lua["virtual_id"]) is int and lua["virtual_id"] >= 0 and lua["problems"] == [] and
            lua["voices"] == [False]*7 and all(type(v) is bool for v in lua["voices"]) and lua["bend"] == [1]*7,
            "missing identity or non-idle Strata input")
    require(len(ports) == 16 and len(slots) == len(set(slots)) == 2 and
            all(type(v) is int and 1 <= v <= 16 for v in slots), "missing routes or disposable slots")
    for index, port in enumerate(ports, 1):
        require(all(isinstance(port[k],str) for k in ("name","device","owner","listener")) and
                type(port["id"]) is int and port["handled"] is False and type(port["clock"]) is int and
                port["clock"] == 0 and isinstance(port["listeners"],list) and
                all(isinstance(row["name"],str) and isinstance(row["callback"],str) and row["callback"]
                    for row in port["listeners"]), "incomplete virtual port snapshot")
        if index in slots:
            require(not port["listeners"], "disposable vport has a listener")
            require((port["name"],port["device"],port["id"],port["owner"],port["listener"],port["clock"],port["handled"]) ==
                    ("none","",-1,"","",0,False), "disposable vport occupied")
    require(params["midi_device"] in range(1,17) and params["midi_device"] not in slots and
            params["midi_note_off"] in (1,2) and params["midi_channel_mode"] in range(1,5) and
            math.isfinite(params["v1_freq"]) and params["v1_freq"] > 0 and params["v1_out_port"] == 0 and
            params["v1_out_channel"] in range(1,17) and params["v1_out_mode"] in (1,2) and
            params["clock_source"] == 1 and params["clock_crow_out"] == 1 and type(params["clock_midi_in"]) is int, "incomplete original MIDI settings")
    selected = ports[params["midi_device"]-1]
    require(selected["device"] == selected["owner"] == "" and selected["listener"] and selected["id"] == -1
            and [row["name"] for row in selected["listeners"]] == ["midi_in"],
            "original input has a foreign owner or listener")
    gate = lua["gate"]
    require(gate["burst"] == 100 and gate["refill"] == 40 and gate["checks"] is True and gate["wrapped"] is True, "uncalibrated engine gate")


def system_state(rig):
    # Record these files read-only. The proof never writes norns' saved system configuration.
    command = """set -eu
cat /proc/sys/kernel/random/boot_id
printf '%s\\n' "$HOME"
p=$(pgrep -x norns); test "$(echo "$p" | wc -l)" = 1
printf '%s ' "$p"; awk '{print $22}' "/proc/$p/stat"
sha256sum "/proc/$p/exe" | cut -d' ' -f1
for f in dust/data/system.state dust/data/system.pset dust/data/strata/io.data; do
  if test -e "$f"; then sha256sum "$f"; else echo "absent $f"; fi
done"""
    boot, home, matron, binary, *files = rig.device.ssh(command).splitlines()
    require(len(files) == 3 and re.fullmatch("[0-9a-f]{64}", binary), "incomplete system readback")
    return dict(boot=boot, home=home, matron=matron, binary=binary, files=files)


def require_helper(rig, record):
    helper = folder_for(record) + "/midi_alsa.py"
    digest = rig.device.ssh("test ! -L %s && sha256sum -- %s" % (helper, helper)).split()[0]
    require(digest == record["source"]["transport_sha256"], "uploaded transport hash differs")


def topology(rig, record):
    helper = folder_for(record) + "/midi_alsa.py"
    return json.loads(rig.device.ssh("python3 -B %s inspect" % helper, timeout=12))


def wait_topology(rig, record):
    # A remote helper owns its subscriptions. After SSH loss it has its own
    # deadline. A new run must wait out that lease even if it had not opened
    # its ports when the previous host disappeared.
    end = time.monotonic() + 20
    while True:
        observed = topology(rig, record)
        if observed == record["alsa"] or time.monotonic() >= end:
            return observed
        time.sleep(.25)


def sc_checked(rig, text, ack):
    response = rig.device.sc(text, wait=8, until=ack)
    require(ack in response.splitlines(), "sclang did not acknowledge " + ack)


def stop_observer(rig, token):
    ack = "midi4-stop-" + uuid.uuid4().hex
    sc_checked(rig, ('(var s = ~rigMidi4; if(s.isNil or: {s[0] == "%s"}, {'
                     'if(s.notNil, {thisProcess.removeOSCRecvFunc(s[1]); ~rigMidi4 = nil}); "%s".postln}))')
               % (token, ack), ack)


def restore(rig, record, interrupted=False):
    before = record["before"]
    seen = system_state(rig)
    require(seen["boot"] == before["boot"] and seen["matron"] == before["matron"] and
            seen["binary"] == before["binary"], "boot or Matron changed; journal kept, old state not applied")
    if interrupted:
        # A helper might have been launched just as its SSH connection died.
        # Its hard outer lease is 18 s, including startup and any pending go.
        time.sleep(19)
    require(rig.strata_loaded() and lua_call(rig, "identity") == record["lua"]["driver"],
            "different live MIDI driver; journal retained")
    lua = lua_call(rig, "snapshot")
    require(lua["instance"] == record["lua"]["instance"], "script changed; original MIDI journal retained")
    # An unavailable sclang observer must not strand the active MIDI route.
    # Keep all independent put-back attempts and their readbacks in evidence.
    errors = []
    try:
        stop_observer(rig, record["token"])
    except Exception as err:
        errors.append("observer: " + str(err))
    try:
        require(lua_call(rig, "restore", record["lua"]) is True, "Matron MIDI restore failed")
    except Exception as err:
        errors.append("MIDI route: " + str(err))
    expected = {"system": before, "alsa": record["alsa"], "lua": record["lua"], "outside": record["outside"]}
    after = {}
    for key, read in (("system", lambda: system_state(rig)), ("alsa", lambda: wait_topology(rig,record)),
                      ("lua", lambda: lua_call(rig,"snapshot")), ("outside", lambda: startup.snapshot_outside(rig.device))):
        try:
            after[key] = read()
        except Exception as err:
            errors.append(key + ": " + str(err))
    return {"before": expected, "after": after, "differences": differences(expected, after) + errors}


def recover(rig):
    record = read_record(rig)
    require(isinstance(record, dict) and record.get("version") == 1, "unrecognized MIDI recovery journal")
    try:
        validate_original(record)
        check_git_sources(record["source"])
        require_helper(rig, record)
        proof = restore(rig, record, interrupted=True)
        rig.save_json(SECTION, "interrupted-" + record["token"], proof)
        require(not proof["differences"], "interrupted MIDI restoration differs: " + str(proof["differences"]))
        retire(rig, record)
    except Exception as err:
        rig.save_json(SECTION, "recovery-error", {"error": str(err), "original": record})
        raise


def start_observer(rig, token, nonce):
    # Only the authenticated cue opens a bounded, in-memory capture. No console work per hit.
    require(re.fullmatch("[a-f0-9]{32}", nonce), "invalid MIDI marker nonce")
    cmd = '''(var rows = List.new(6000), enabled = false, overflow = false, fn, steps = IdentityDictionary.new(76);
    76.do({ |i| steps[("/rig/midi4/%(nonce)s/step/" ++ (i+1)).asSymbol] = i+1 });
    fn = { |msg| var path = msg[0], row, at = Main.elapsedTime;
      if((path == '/rig/midi4/%(nonce)s/start') and: {msg.size == 1}, {
        enabled = true; row = ["start", at]
      });
      if(enabled, {
        if((msg.size == 1) and: {steps.includesKey(path)}, {row = ["step", at, steps[path]]});
        if(path == '/command/retrigger', {row = ["hit", at, msg[1], msg[2]]});
        if((path == '/command/setVoiceParam') and: {msg[2].asString == "bend"}, {row = ["bend", at, msg[1], msg[3]]});
        if(row.notNil, {if(rows.size < 6000, {rows.add(row)}, {overflow = true})})
      })
    };
    if(~rigMidi4.isNil, {
      ~rigMidi4 = ["%(token)s", fn, rows, {overflow}]; thisProcess.addOSCRecvFunc(fn);
      "midi4-observing-%(nonce)s".postln
    }))'''
    sc_checked(rig, cmd % dict(token=token, nonce=nonce), "midi4-observing-" + nonce)


def receipts(rig, token, trial_dir):
    name = "receipts.tsv"
    ack = "midi4-saved-" + uuid.uuid4().hex
    path = norns.home() + "/" + trial_dir + "/" + name
    code = '''(var s = ~rigMidi4;
    if(s.notNil and: {s[0] == "%s"} and: {s[3].value.not}, {
        File.use("%s", "w", { |f| s[2].do({ |row|
            f.write(row.collect({ |v| if(v.isFloat, {v.asStringPrec(16)}, {v.asString}) }).join(Char.tab));
            f.write(Char.nl.asString)
        }) }); "%s".postln
    }))''' % (token, path, ack)
    sc_checked(rig, code, ack)
    local = rig.evidence_path(SECTION, token + "-" + os.path.basename(trial_dir) + "-receipts.tsv")
    rig.device.fetch(path, local)
    rows = []
    with open(local, encoding="ascii") as stream:
        for line in stream:
            kind, *values = line.rstrip("\n").split("\t")
            rows.append([kind] + [float(x) for x in values])
    return rows


def run_transport(rig, record, case, nonce, note, velocity):
    base = folder_for(record)
    local_dir = base + "/" + case
    target = record["alsa"]["target"]
    require(re.fullmatch(r"[0-9]+:[0-9]+", target), "unrecognized ALSA address")
    rig.device.ssh("mkdir -m 700 -- " + local_dir)
    args = ["timeout", "-k", "1", "16", "python3", "-B", base + "/midi_alsa.py",
            "trial", local_dir, target, case, nonce]
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        worker = pool.submit(rig.device.ssh, " ".join(map(shlex.quote, args)), timeout=20)
        end = time.monotonic() + 6
        while True:
            ready = remote_json(rig.device, local_dir + "/ready.json")
            if ready:
                break
            if worker.done():
                worker.result()
                raise norns.RigError("MIDI helper ended before becoming ready")
            require(time.monotonic() < end, "MIDI helper not ready")
            time.sleep(.05)
        require(ready["case"] == case and ready["nonce"] == nonce and ready["target"] == target,
                "foreign MIDI readiness record")
        rig.device.ssh("set -C; : > " + local_dir + "/go")
        started = None
        if case.startswith("out_"):
            end = time.monotonic() + 2
            while True:
                started = remote_json(rig.device, local_dir + "/started.json")
                if started:
                    break
                require(time.monotonic() < end and not worker.done(), "output capture did not start")
                time.sleep(.02)
            require(started["nonce"] == nonce and started["target"] == target and started["case"] == case
                    and type(started["start_ns"]) is int, "foreign capture start")
            require(lua_call(rig, "fire_output", note, velocity) is True, "output stimulus did not fire")
        worker.result()
    # rsync uses bounded chunks; the seven-wheel trace has >10,000 samples.
    local = rig.evidence_path(SECTION, nonce + "-" + case + "-transport.json")
    rig.device.fetch(local_dir + "/transport.json", local)
    with open(local, encoding="utf-8") as stream:
        raw = json.load(stream)
    return ready, raw, local_dir, started


def run_case(rig, record, case, evidence):
    import midi_alsa
    nonce = uuid.uuid4().hex
    msg = midi_alsa.fingerprint(nonce)["output" if case.startswith("out") else "input"][0]
    trial = {"nonce": nonce}
    evidence["cases"][case] = trial
    try:
        require(lua_call(rig, "setup", record["lua"], case, nonce, msg[1], msg[2]) is True, "Matron setup failed")
        if case.startswith("w"):
            deadline = time.monotonic() + 5
            while rig.device.lua_value("rig.state().lib.engine_gate.waiting()") != "0":
                require(time.monotonic() < deadline, "seven voice start burst failed to drain")
                time.sleep(.06)
            start_observer(rig, record["token"], nonce)
        ready, raw, folder, started = run_transport(rig, record, case, nonce, msg[1], msg[2])
        trial.update(ready=ready, transport=raw)
        if started is not None:
            trial["started"] = started
        if case.startswith("w"):
            # Allow a backlogged gate to deliver the end of the run. Missing
            # receipts remain visible in the saved observer trace.
            time.sleep(2)
            trial["receipts"] = receipts(rig, record["token"], folder)
        trial["matron"] = lua_call(rig, "evidence")
    finally:
        trial["restoration"] = restore(rig, record)
        require(not trial["restoration"]["differences"], "MIDI trial put-back differed")


def proof(rig):
    import judge
    token = uuid.uuid4().hex
    evidence = {"version": 1, "token": token, "cases": {}}
    try:
        require(rig.strata_loaded(), "load the disposable Strata session before proof4")
        require(not rig.engine_broken, "preflight found a broken engine")
        health = rig.probe_engine(SECTION)
        require(not startup.engine_broken(health), "live engine probe failed")
        source = installed_ref(rig)
        evidence["commit"] = source
        require(read_record(rig) is None, "an earlier MIDI transaction still needs recovery")
        evidence["source"] = {"product": source, "fixed_ancestor": FIXED,
                              "rig": startup.git("rev-parse", "HEAD").decode().strip()}
        for key, name in PROOF_FILES.items():
            with open(os.path.join(HERE, name), "rb") as stream:
                contents = stream.read()
                evidence["source"][key] = hashlib.sha256(contents).hexdigest()
                if key == "transport_sha256":
                    helper = contents.decode("utf-8")
        check_git_sources(evidence["source"])
        record = {"version": 1, "token": token, "commit": source, "source":evidence["source"], "health": health}
        matron_driver(rig, token, evidence["source"]["matron_driver_sha256"])
        # The same inspected bytes will be installed after these admission checks.
        inspect = "python3 -B -c " + shlex.quote(helper) + " inspect"
        record.update(before=system_state(rig), alsa=json.loads(rig.device.ssh(inspect, timeout=12)),
                      lua=lua_call(rig, "snapshot"), outside=startup.snapshot_outside(rig.device))
        evidence["original"] = record
        require(not record["alsa"]["subscriptions"] and str(record["alsa"]["pid"]) == record["before"]["matron"].split()[0],
                "Matron virtual endpoint is busy or its PID differs")
        allowed = lua_call(rig, "check", record["lua"])
        require(allowed is True, "MIDI preflight: " + str(allowed))
        validate_original(record)
        folder = folder_for(record)
        rig.device.ssh("mkdir -m 700 -- " + folder)
        rig.device.send(os.path.join(HERE, "midi_alsa.py"), folder + "/midi_alsa.py")
        require_helper(rig, record)
        create_record(rig, record)
        try:
            for case in CASES:
                run_case(rig, record, case, evidence)
        finally:
            evidence["restoration"] = restore(rig, record)
            rig.save_json(SECTION, "restore-" + token, evidence["restoration"])
            if not evidence["restoration"]["differences"]:
                retire(rig, record)
    except Exception as problem:
        evidence["error"] = str(problem)
    finally:
        rig.save_json(SECTION, "virtual-midi", evidence)
    proved, summary = judge.virtual_midi(evidence)
    rig.log("virtual MIDI transport: " + json.dumps(summary, allow_nan=False))
    return 0 if proved else 1


def rejudge(rig):
    import judge
    src = rig.read_json(SECTION + "/virtual-midi.json", {})
    proved, result = judge.virtual_midi(src)
    rig.log("virtual MIDI transport: " + json.dumps(result, allow_nan=False))
    return 0 if proved else 1


def check_restore(result, original):
    expected = dict(system=original["before"], alsa=original["alsa"], lua=original["lua"], outside=original["outside"])
    require(result["before"] == expected and result["after"] == expected and result["differences"] == [],
            "original and restored system, ALSA, Matron or outside state differ")


def check_transport(case, nonce, trial, peer):
    import midi_alsa
    raw, ready = trial["transport"], trial["ready"]
    require(raw["ok"] is True and raw["case"] == case and raw["nonce"] == nonce, "foreign or failed trial")
    src, sink, target = ready["source"], ready["sink"], peer["target"]
    for address in (src, sink, target):
        midi_alsa.address(address)
    require(src != sink and src.split(":")[0] == sink.split(":")[0] != target.split(":")[0],
            "source and capture are not independent of the peer")
    links = ([[src, target]] if case.startswith("w") or case == "in_on"
             else [[target, sink]] if case == "out_on" else [])
    meta = dict(peer, case=case, nonce=nonce, source=src, sink=sink, subscriptions=links)
    require(ready == meta and all(raw[k] == v for k, v in ready.items()), "link readback differs from trial")
    require(set(raw["loss_before"]) == {"peer", "capture"} and
            all(type(x) is int and x >= 0 for x in raw["loss_before"].values()) and
            raw["loss_before"] == raw["loss_after"], "missing or increased ALSA loss counters")
    start, end = raw["start_ns"], raw["end_ns"]
    require(type(start) is int and type(end) is int and start > 0 and end >= start + (5 if case.startswith("w") else 3) * 10**9,
            "incomplete monotonic capture interval")
    if case.startswith("out_"):
        require(trial["started"] == dict(case=case, nonce=nonce, target=target, start_ns=start),
                "output capture start differs")
    sent, plan = raw["sent"], list(midi_alsa.schedule(case, nonce))
    require(len(sent) == len(plan), "missing or extra sent MIDI events")
    last, worst = start, 0
    for (offset, msg), row in zip(plan, sent):
        deadline = start + offset
        actual = row["ns"]
        require(row["bytes"] == msg and row["deadline_ns"] == deadline and type(actual) is int and
                max(deadline, last) <= actual <= end, "raw event or monotonic deadline disagrees")
        worst = max(worst, actual - deadline)
        last = actual
    captured = raw["captured"]
    wanted = midi_alsa.fingerprint(nonce)["output"] if case == "out_on" else []
    require([row["bytes"] for row in captured] == wanted, "external output fingerprint differs")
    last = start
    for row in captured:
        require(row["source"] == target and row["dest"] == sink and type(row["ns"]) is int and
                last <= row["ns"] <= end, "unexpected source, destination or receipt timestamp")
        last = row["ns"]
    return {"sent": len(sent), "captured": len(captured), "sender_worst_late_ms": worst / 1e6}


def check_matron(case, nonce, trial, original):
    import midi_alsa
    info = trial["matron"]
    expected = midi_alsa.fingerprint(nonce)
    incoming = case.startswith("in")
    key = expected["output" if case.startswith("out") else "input"][0]
    require(info["case"] == case and info["nonce"] == nonce and info["device"] == "virtual"
            and info["port"] == original["lua"]["slots"][1 if case.startswith("out") else 0]
            and info["note"] == key[1] and info["velocity"] == key[2] and info["overflow"] is False,
            "Matron route, fingerprint or capture status differs")
    if incoming:
        rows = info["input"]
        require([row["bytes"] for row in rows] == (expected["input"] if case == "in_on" else []),
                "Matron input fingerprint differs")
        if rows:
            ratio = 2 ** (((expected["input"][1][1] + 128 * expected["input"][1][2]) - 8192) / 8192 / 6)
            for row, (event, playing) in zip(rows, (("note-on", True), ("bend", True), ("note-off", False))):
                require(row.get("held") is playing and row.get("active") is playing,
                        "Strata's held or playing state differs after input " + event)
            require(math.isclose(rows[1]["bend"], ratio, rel_tol=1e-6), "Strata did not bend the input")
        return {}
    if case.startswith("out"):
        require(info["fired"] is True, "Strata did not fire the output stimulus")
        return {}
    wheels = int(case[1:])
    require(info["sequence_errors"] == 0 and info["cues"] == 1 and info["steps"] == 76 and info["received"] == [1500] * wheels + [0] * (7-wheels),
            "missing Matron wheel samples, workload cue or step")
    require(type(info["queue_peak"]) is int and info["queue_peak"] >= 0, "missing gate queue observation")
    rows = trial["receipts"]
    figures = measure_steps(rows)
    figures.update(queue_peak=info["queue_peak"], bend_counts=[], receipt_bins_20ms=[])
    start = next(row[1] for row in rows if row[0] == "start")
    for voice in range(1, 8):
        times = [(row[1], row[3]) for row in rows if row[0] == "bend" and row[2] == voice - 1]
        bins = {}
        for at, value in times:
            require(math.isfinite(value), "bad bend receipt")
            bucket = int((at - start) / .02)
            bins[bucket] = bins.get(bucket, 0) + 1
        figures["receipt_bins_20ms"].append(bins)
        figures["bend_counts"].append(len(times))
        if voice <= wheels:
            final = midi_alsa.wheel_value(voice, 1499)
            ratio = 2 ** ((final - 8192) / 8192 / 6)
            require(info["last_wheel"][voice-1] == final and math.isclose(info["bend"][voice-1], ratio, rel_tol=1e-6)
                    and len(times) >= 2 and math.isclose(times[-1][1], ratio, rel_tol=1e-6),
                    "wrong or absent final engine bend for voice %d" % voice)
        else:
            require(not times and info["last_wheel"][voice-1] == -1, "unexpected engine wheel send")
    require(all(row[2] in range(7) for row in rows if row[0] == "bend"), "out of range engine wheel voice")
    return figures


def evaluate(evidence):
    results = {}
    try:
        require(isinstance(evidence, dict) and "error" not in evidence and evidence["version"] == 1,
                "no complete proof: " + str(evidence.get("error", "wrong version")))
        original, cases = evidence["original"], evidence["cases"]
        require(bool(re.fullmatch(r"[a-f0-9]{40}", evidence["commit"])) and original["commit"] == evidence["commit"]
                and original["token"] == evidence["token"] and folder_for(original) and set(cases) == set(CASES),
                "missing or mixed source, owner or cases")
        provenance = evidence["source"]
        require(provenance["product"] == evidence["commit"] and provenance["fixed_ancestor"] == FIXED and
                re.fullmatch("[0-9a-f]{40}", provenance["rig"]) and
                all(re.fullmatch("[0-9a-f]{64}", provenance[k]) for k in ("transport_sha256", "matron_driver_sha256")),
                "missing driver or product provenance")
        require(original["source"] == provenance, "journal source differs")
        check_git_sources(provenance)
        validate_original(original)
        check_restore(evidence["restoration"], original)
        nonces = set()
        for case in CASES:
            trial = cases[case]
            nonce = trial["nonce"]
            require(nonce not in nonces and bool(re.fullmatch("[0-9a-f]{32}", nonce)), "invalid or repeated trial nonce")
            nonces.add(nonce)
            check_restore(trial["restoration"], original)
            stats = check_transport(case, nonce, trial, original["alsa"])
            stats.update(check_matron(case, nonce, trial, original))
            results[case] = stats
            if case in ("w1", "w7"):
                require(stats["sender_worst_late_ms"] < 1000 / 300,
                        "sender missed a 300 Hz sample period in " + case)
        last_hit = {n: results["w"+str(n)]["worst_last_hit_ms"] for n in (0,1,7)}
        return True, {"software_loopback": "proved", "trials": results, "timing": "measured only",
                      "seven_minus_one_last_hit_ms": last_hit[7]-last_hit[1],
                      "seven_minus_zero_last_hit_ms": last_hit[7]-last_hit[0]}
    except (IndexError, KeyError, TypeError, ValueError, AttributeError, ArithmeticError) as problem:
        return False, {"software_loopback": "NOT YET", "reason": str(problem), "trials": results}
