#!/usr/bin/env python3
"""The device rig's runner: the hardware check (#6) on a norns with nobody
at it. Run through test/device/rig.sh, which gives the host:

    test/device/rig.sh [<host>] <command> [arguments]   (the host, else $STRATA_NORNS_HOST)

Every command writes its evidence under the output folder ($STRATA_RIG_OUT,
or --out), a folder per section, and its verdicts to verdicts.json there,
from which RESULTS.md is written beside it (and to --results, when
given). Commands:

    check [--commit C] [--drafts DIR]   the start-up checks (test/device/startup.py)
    restart                             norns-sclang and norns-main restarted, both REPLs waited for
    load                                Strata loaded and the driver sent
    status                              the driver's status, scene and flash lines
    record SECONDS NAME [--keep]        the unit's output recorded, fetched and measured
    shot NAME                           a screenshot fetched (and removed from the device)
    soak MINUTES [--loads N]            a soak: consoles, CPU, memory, xruns, drops, audio checks
    proof                               each technique shown failing on a broken input
    step NAME                           one of sections.py's steps (sections.STEPS)
    step JUDGE_STEP --drop-override REASON --drop-items ITEM[,ITEM]
                                        an offline judge step (sections.OFFLINE) dropping the named
                                        rows' hand overrides on purpose, each logged; a named row
                                        not dropped is logged by name and the exit is non-zero
    results                             RESULTS.md written again from verdicts.json
    rejudge [ITEM ...]                  verdicts judged again from the saved evidence (no device)
    rejudge ITEM ... --drop-override REASON
                                        the named rows' hand overrides dropped on purpose, each
                                        logged, and the rows judged again
    verdict ITEM VERDICT WHAT [EVIDENCE] --override REASON
                                        a verdict typed by hand, recorded as an override
    publish [SECTION]                   RESULTS.md and the evidence copied to $STRATA_RIG_COPY

See docs/notes/test-harness/device-rig.md.
"""
from collections import Counter
import argparse
import base64
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid

sys.dont_write_bytecode = True  # no __pycache__ beside the rig
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)

import consoles  # noqa: E402
import judge  # noqa: E402
import norns  # noqa: E402
import results  # noqa: E402
import screens  # noqa: E402
import startup  # noqa: E402
import wavmeasure  # noqa: E402

DEVICE_SH = os.path.join(REPO, "tools", "factory", "device.sh")
DATA = "dust/data/strata"
RIG_AUDIO = norns.RIG_AUDIO
ORIGINAL_ON_DEVICE = RIG_AUDIO + "/outside-original.json"
LOCK_ON_DEVICE = RIG_AUDIO + "/rig.lock"
# What a recording takes: Strata's own output (the engine's, before norns'
# mixer, its reverb and compressor: a gap or a click of Strata's reads
# there as it is, where norns' reverb fills a gap and rings after a click),
# or crone's output (what reaches the jacks)
# Shared with Section 12.3's install and ordinary teardown. Remove the
# registered callback while its handle still refers to that function.
SC_CLEAR_ONSET_OBSERVER = (
    '~rigOnsetFn !? { thisProcess.removeOSCRecvFunc(~rigOnsetFn) }; '
    '~rigOnsetFn = nil; ~rigOnsetReceipts = nil; ~rigOnsetLfo = nil; '
)
# A killed run's routine and receive functions in sclang, removed at every
# run's start (preflight): section1388's ~rigTicker (a routine waking every
# millisecond), section1391's ~rigHitFunc and section12's observer and lists;
# section3's \strataSaveBench with the engine's writeChunkWait (the shipped
# 0.001 again) and section17's \rigVoiceOn (#1793); section8_timing's
# marker, \rig8mark with its SynthDef and ~rig8lead (#1796 review)
SC_LEFTOVERS_OFF = ('~rigTicker !? { ~rigTicker.stop }; ~rigTicker = nil; '
                    '~rigHitFunc !? { thisProcess.removeOSCRecvFunc(~rigHitFunc) }; ~rigHitFunc = nil; ~rigHits = nil; '
                    + SC_CLEAR_ONSET_OBSERVER +
                    'OSCdef.all[\\strataSaveBench] !? { arg def; def.free }; '
                    'OSCdef.all[\\rigVoiceOn] !? { arg def; def.free }; '
                    'OSCdef.all[\\rig8mark] !? { arg def; def.free; \\Crone.asClass !? { arg crone; '
                    'crone.server.sendMsg("/d_free", "rig8mark") } }; ~rig8lead = nil; '
                    # Crone through its name: a sclang without norns' classes still compiles the line
                    '\\Crone.asClass !? { arg crone; crone.engine !? { arg engine; '
                    'if (engine.respondsTo(\\writeChunkWait_)) { engine.writeChunkWait = 0.001 } } }; '
                    'postln("rig-leftovers off")')
ENGINE_OUT = ["SuperCollider:out_1", "SuperCollider:out_2"]
CRONE_OUT = ["crone:output_1", "crone:output_2"]


class Rig:
    def __init__(self, host, out, results_path=None, issue=None):
        self.device = norns.Device(host)
        self.host = host
        self.out = os.path.abspath(out)
        os.makedirs(self.out, exist_ok=True)
        # RESULTS.md beside the evidence (outside the repository) unless --results names another place
        self.results_path = os.path.abspath(results_path) if results_path else os.path.join(self.out, "RESULTS.md")
        self.issue = issue or os.path.join(REPO, "test", "fixtures", "device_rig", "issue6.md")
        self.listeners = []
        self.log_path = os.path.join(self.out, "rig.log")
        self.engine_broken = None  # this run's first broken engine probe: (what, evidence)
        self.saw_1386 = False
        # in a counted step (sections.COUNTED): reads this step's in-band
        # counts, so a FAILED verdict says whether #1391 lost commands
        self.counting = None
        # --outside-ok: a deliberately unusual unit's outside state taken as found
        self.outside_ok = False

    # ------------------------------------------------------------ bookkeeping
    def log(self, text):
        line = "%s %s" % (time.strftime("%H:%M:%S"), text)
        print(line, flush=True)
        with open(self.log_path, "a", encoding="utf-8") as handle:
            handle.write(line + "\n")

    def folder(self, section):
        path = os.path.join(self.out, str(section))
        os.makedirs(path, exist_ok=True)
        return path

    def verdict(self, item, verdict, what, evidence="", override=None, judged_from=None, kept=None, capture_ids=None,
                readings=None):
        """One item's verdict into verdicts.json, then RESULTS.md written
        again (and copied beside the evidence). A step computes its verdict
        from its evidence; one typed by hand (rig.sh verdict) is an
        override and carries its reason, which RESULTS.md shows. After an
        engine probe found the engine broken in this run, a computed
        PASSED or PROXY is FAILED, naming the recurrence (nothing passes on
        it; NOT YET and NOT DONE stay), until a whole probe clears it."""
        # `kept`: what a rejudge carries over from the verdict it replaces (the
        # broken engine and the in-band counts its run read), never counted again
        kept = kept or {}
        extra = {"capture_ids": capture_ids} if capture_ids else {}
        if readings:
            extra["readings"] = readings
        if verdict == judge.FAILED and what.startswith(judge.UNDER_PROXY):
            extra["proxy_only"] = True  # RESULTS.md counts it apart from the real device's failures
        broken = kept.get("engine_broken", list(self.engine_broken) if self.engine_broken else None)
        if broken and not override:
            extra["engine_broken"] = broken
            if kept.get("probe_ids"):
                extra["probe_ids"] = kept["probe_ids"]
        retained_failure = kept.get("engine_broken") and not kept.get("probe_on_pass")
        if broken and not override and (verdict in (judge.PASSED, judge.PROXY) or retained_failure):
            what = "engine broken: %s (%s); the step's own reading: %s: %s" % (broken[0], broken[1], verdict, what)
            verdict = "FAILED"
        if (self.counting or kept.get("counted")) and not override:
            # every verdict of a counted step carries its counts; a loss is #1391's, recorded whatever the verdict
            counts = kept["counts"] if kept.get("counted") else self.counting()
            what, lost = judge.with_counts(what, counts)
            extra.update(counted=True, counts=counts)
            if lost and not kept.get("counted"):
                self.recurrence("#1391", "%s: %d of %d engine commands lost" % (
                    item, counts["lua_sent"] - counts["sclang_received"], counts["lua_sent"]), evidence)
        path = os.path.join(self.out, "verdicts.json")
        verdicts = {}
        if os.path.exists(path):
            with open(path, encoding="utf-8") as handle:
                verdicts = json.load(handle)
        verdicts[item] = dict({"verdict": verdict, "what": what, "evidence": evidence},
                              **dict(self.run_of(evidence, judged_from, include_ids=True), **extra))
        if override:
            verdicts[item]["override"] = override
        self.write_results(verdicts=verdicts)  # refuses a bad verdict before anything is written
        self.log("verdict %s: %s: %s" % (item, verdict, what[:160]))

    def read_json(self, name, default):
        path = os.path.join(self.out, name)
        if not os.path.exists(path):
            return default
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)

    def write_json_atomic(self, name, value):
        path = os.path.join(self.out, name)
        with open(path + ".new", "w", encoding="utf-8") as handle:
            json.dump(value, handle, indent=1, sort_keys=True)
        os.replace(path + ".new", path)

    def write_results(self, verdicts=None, recurrences=None):
        """RESULTS.md from verdicts.json and recurrences.json (either given
        replaces the file's), checked before anything is written."""
        verdicts = self.read_json("verdicts.json", {}) if verdicts is None else verdicts
        recurrences = self.read_json("recurrences.json", {}) if recurrences is None else recurrences
        with open(self.issue, encoding="utf-8") as handle:
            items = results.open_items(handle.read())
        notes = self.read_json("header-notes.json", {})
        text = results.render(items, verdicts, recurrences, notes=[notes[key] for key in sorted(notes)])
        self.write_json_atomic("verdicts.json", verdicts)
        self.write_json_atomic("recurrences.json", recurrences)
        for target in sorted({self.results_path, os.path.join(self.out, "RESULTS.md")}):
            with open(target, "w", encoding="utf-8") as handle:
                handle.write(text)

    def recurrence(self, issue, what, evidence="", partial=None):
        """Bind a recurrence to its observed file versions. During a trial,
        save the measurements so far even if the final run never completes."""
        if partial is not None:
            section, name = os.path.split(evidence)
            path = self.save_json(os.path.join(section, "recurrences"), os.path.splitext(name)[0], partial)
            evidence = os.path.relpath(path, self.out)
        ids = self.read_json("evidence-ids.json", {})
        references, missing = [], []
        for name in (path.strip() for path in evidence.split(",") if path.strip()):
            if os.path.exists(os.path.join(self.out, name)):
                if name not in ids:
                    ids[name] = uuid.uuid4().hex
                references.append({"path": name, "id": ids[name]})
            else:
                missing.append(name)
        self.write_json_atomic("evidence-ids.json", ids)
        recurrences = self.read_json("recurrences.json", {})
        entry = {"at": time.strftime("%Y-%m-%d %H:%M:%S"), "what": what,
                 "evidence": ", ".join(ref["path"] for ref in references), "files": references}
        if missing:
            entry["unresolved_evidence"] = missing
        recurrences.setdefault(issue, []).append(entry)
        self.write_results(recurrences=recurrences)
        self.log("recurrence of %s: %s (%s)" % (issue, what, evidence))

    def publish(self, section=None):
        """RESULTS.md and a section's evidence (text and small PNGs, never a
        WAV) copied to $STRATA_RIG_COPY, when set: a folder that outlives
        this workstation's /tmp."""
        target = os.environ.get("STRATA_RIG_COPY")
        if not target:
            return
        os.makedirs(target, exist_ok=True)
        shutil.copy2(os.path.join(self.out, "RESULTS.md"), os.path.join(target, "RESULTS.md"))
        os.makedirs(os.path.join(target, "evidence"), exist_ok=True)
        for name in os.listdir(self.out):  # verdicts.json, recurrences.json, rig.log, ...: what RESULTS.md is made from
            path = os.path.join(self.out, name)
            if os.path.isfile(path) and copyable(path):
                shutil.copy2(path, os.path.join(target, "evidence", name))
        sections = [str(section)] if section is not None else sorted(
            name for name in os.listdir(self.out) if os.path.isdir(os.path.join(self.out, name)))
        for name in sections:
            source = os.path.join(self.out, name)
            if not os.path.isdir(source):
                continue
            for folder, _, files in os.walk(source):
                for file in files:
                    if not copyable(os.path.join(folder, file)):
                        continue
                    relative = os.path.relpath(os.path.join(folder, file), self.out)
                    os.makedirs(os.path.join(target, "evidence", os.path.dirname(relative)), exist_ok=True)
                    shutil.copy2(os.path.join(folder, file), os.path.join(target, "evidence", relative))
        self.log("published RESULTS.md and %s to %s" % (", ".join(sections) or "no section", target))

    def save_json(self, section, name, value, run=None):
        """A step's evidence as <section>/<name>.json; an earlier run's file
        of that name is kept under its own time (keep_earlier), never
        overwritten. `run`: the run its contents come from, when not this
        one (a judge reading an earlier run's file again)."""
        path = self.evidence_path(section, name + ".json", run=run)
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(value, handle, indent=1, sort_keys=True)
        return path

    def evidence_path(self, section, name, run=None):
        """Where an evidence file goes (<section>/<name>), an earlier run's
        file of that name kept first (new_evidence), and the run it comes
        from (the commit of the last `check`, the date) noted in runs.json,
        for the verdicts judged from it."""
        path = os.path.join(self.folder(section), name)
        relative = os.path.relpath(path, self.out)
        runs = self.read_json("runs.json", {})
        moved = keep_earlier(path)
        archive_index_entries(self.out, runs, relative, moved)
        runs[relative] = dict(run or self.this_run())
        # Board-timed evidence already has a shared capture ID. Other saves
        # need an identity even when two writes have identical bytes and dates.
        if "capture" not in runs[relative]:
            runs[relative]["file_id"] = uuid.uuid4().hex
        self.write_json_atomic("runs.json", runs)
        # Only cited versions need identities. Moving a directory moves
        # its members; an already missing file cannot be cited after reuse.
        ids = self.read_json("evidence-ids.json", {})
        if archive_index_entries(self.out, ids, relative, moved):
            self.write_json_atomic("evidence-ids.json", ids)
        # Resolve pre-ID citations before this name can acquire its new contents,
        # including a previously cited file which has since been deleted.
        recurrences, changed = relocate_recurrences(self.out, self.read_json("recurrences.json", {}),
                                                    new_path=None if moved else relative, runs=runs)
        if changed:
            self.write_results(recurrences=recurrences)
        return path

    def this_run(self):
        """The commit the device holds (the last `check`'s, which every
        run's preflight holds it to) and the time, for evidence made now."""
        return {"commit": (self.read_json("expected.json", {}) or {}).get("commit"),
                "date": time.strftime("%Y-%m-%d %H:%M")}

    def run_of(self, evidence, judged_from=None, include_ids=False):
        """The run a verdict comes from: {commit, date, dated_by}, from
        runs.json's record of each evidence file it names (`judged_from`,
        else every path in `evidence`; several runs give their commits
        joined and the latest date). A file saved before runs were
        recorded gives no commit and its own time (dated_by "file"); a
        verdict naming no saved file is this run's."""
        names = [judged_from] if isinstance(judged_from, str) else list(judged_from or [])
        if not names:
            names = [n.strip() for n in (evidence or "").split(",") if n.strip() and "*" not in n]
        runs = self.read_json("runs.json", {})
        found = []
        for name in names:
            if name in runs:
                found.append(dict({"dated_by": "run"}, **runs[name]))
            elif os.path.isfile(os.path.join(self.out, name)):
                stamp = time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(os.path.join(self.out, name))))
                found.append({"commit": None, "date": stamp, "dated_by": "file"})
        if not found:
            return dict(self.this_run(), dated_by="run")
        commits = sorted({f["commit"] for f in found if f["commit"]})
        unrecorded = any(not f["commit"] for f in found)
        origin = {"commit": ", ".join(commits) if commits and not unrecorded else None,
                  "date": max(f["date"] for f in found),
                  "dated_by": "run" if all(f["dated_by"] == "run" for f in found) else "file"}
        if include_ids:
            ids = {name: runs[name].get("file_id") or runs[name].get("capture") for name in names if name in runs}
            if any(ids.values()):
                origin["evidence_ids"] = {name: value for name, value in ids.items() if value}
        return origin

    def write_evidence(self, section, name, text):
        """A text evidence file (<section>/<name>), never over an earlier run's."""
        path = self.evidence_path(section, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    # ------------------------------------------------------------ the device
    def device_sh(self, *arguments, timeout=300):
        done = subprocess.run([DEVICE_SH, self.host] + list(arguments), stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=timeout)
        text = "\n".join(line for line in done.stdout.decode("utf-8", "replace").splitlines()
                         if not norns.SSH_NOISE.search(line))
        return done.returncode, text

    def check(self, commit, drafts=None, section="startup", put_back=True):
        """The start-up checks; the commit and drafts kept (expected.json)
        for every later run's preflight."""
        if put_back and not getattr(self, "locked", False):
            # putting the outside state back is a change: only under the lock (with_lock), never under a run's feet
            raise norns.RigError("check puts the outside state back only while it holds %s" % LOCK_ON_DEVICE)
        expected = self.read_json("expected.json", {}) or {}
        self.write_json_atomic("expected.json", {"commit": commit, "drafts": drafts,
                                                 "set_aside": expected.get("set_aside")})
        if self.outside_original() is None:
            # the outside state as first found, kept before anything changes it
            self.begin_locked() if getattr(self, "locked", False) else self.keep_first_original()
        if put_back:
            self.put_back_outside()
        checks = startup.run(self.device, commit, drafts, put_back=False, original=self.outside_original(),
                             set_aside=self.read_json("expected.json", {}).get("set_aside"))
        text = startup.format_checks(checks)
        path = self.write_evidence(section, "startup-%s.txt" % time.strftime("%H%M%S"), text + "\n")
        self.log("start-up checks (%s):\n%s" % (path, text))
        return all(item["ok"] for item in checks), checks

    def preflight(self, section="startup"):
        """The start-up checks again before a step, soak or proof (the
        commit and drafts of the last `check`): any that fails stops it."""
        expected = self.read_json("expected.json", None)
        if expected is None:
            raise norns.RigError("run `check --commit <commit> [--drafts <dir>]` first: no commit to hold the device to")
        ok, checks = self.check(expected["commit"], expected.get("drafts"), section=section, put_back=False)
        if not ok:
            raise norns.RigError("start-up checks failed: " + "; ".join(c["name"] for c in checks if not c["ok"]))
        # what a killed run left running in sclang: load_gaps' 1 ms ticker and the lateness step's hits
        norns.sc_confirmed(self.device, SC_LEFTOVERS_OFF, "rig-leftovers off",
                           "a killed run's sclang leftovers' removal (rig.SC_LEFTOVERS_OFF)", wait=3)
        if self.strata_loaded():
            self.probe_engine(section)  # a broken engine fails every verdict this run gives

    def strata_loaded(self):
        return self.device.lua_value("norns.state.name") == "strata"

    def set_aside_window(self, kept):
        """The set-aside window the rig opened (the kept folder's name), or
        None once its restore has closed it: the start-up checks accept
        that one kept folder while it is open."""
        expected = self.read_json("expected.json", {}) or {}
        expected["set_aside"] = kept
        self.write_json_atomic("expected.json", expected)

    # ------------------------------------------------------------ outside Strata's folders
    def outside_original(self):
        """The outside state as the rig found it, kept on the device (the
        rig's audio folder), so a run under another output folder after a
        killed one still puts back the state found before it; None after a
        clean end."""
        text = self.device.ssh("cat -- %s 2>/dev/null || true" % ORIGINAL_ON_DEVICE).strip()
        try:
            return json.loads(text) if text else None
        except ValueError:
            raise norns.RigError("the saved outside state on the device is not JSON: %r" % text[:200])

    def store_original(self, original):
        data = base64.b64encode(json.dumps(original).encode()).decode()
        self.device.ssh("mkdir -p %s && echo %s | base64 -d > %s.part && mv -- %s.part %s" % (
            RIG_AUDIO, data, ORIGINAL_ON_DEVICE, ORIGINAL_ON_DEVICE, ORIGINAL_ON_DEVICE))
        self.write_json_atomic("outside-original.json", original)  # the evidence's copy

    def begin_run(self):
        """Before a run: the outside state as found kept on the device
        (once, refused unless it looks like the state norns boots in), or,
        when a run left it changed, put back to that."""
        self.take_lock()
        try:
            self.begin_locked()
        except BaseException:
            self.release_lock()
            raise

    def keep_first_original(self):
        """check's first snapshot of the outside state, under the lock and
        released after it (check is not a run: no end_run follows)."""
        self.begin_run()
        self.release_lock()

    def take_lock(self):
        """The rig is single-instance: rig.lock beside the saved outside
        state, made with O_EXCL (bash's noclobber); a second rig refuses
        with one line naming the holder. end_run removes it."""
        owner = "%s pid %d since %s" % (socket.gethostname(), os.getpid(), time.strftime("%Y-%m-%d %H:%M:%S"))
        import technique4
        reply = self.device.ssh("mkdir -p %s && (set -C; echo '%s' > %s) 2>/dev/null && "
                                "{ echo locked; if test -e %s || test -L %s; then echo midi4-active; fi; } || cat -- %s" % (
                                    RIG_AUDIO, owner.replace("'", ""), LOCK_ON_DEVICE, technique4.JOURNAL,
                                    technique4.JOURNAL, LOCK_ON_DEVICE)).strip()
        if reply not in ("locked", "locked\nmidi4-active"):
            raise norns.RigError("another rig run holds %s (%s); if none is running, remove that file by name"
                                 % (LOCK_ON_DEVICE, reply.replace("\n", " ")))
        self.locked = True
        if reply.endswith("midi4-active"):
            try:
                technique4.recover(self)
            except BaseException:
                self.release_lock()
                raise

    def release_lock(self):
        if getattr(self, "locked", False):
            self.device.ssh("rm -f -- %s" % LOCK_ON_DEVICE)
            self.locked = False

    def begin_locked(self):
        original = self.outside_original()
        now = startup.snapshot_outside(self.device)
        if original is None:
            problems = startup.boot_problems(now, startup.parse_boot(self.device.ssh(startup.BOOT_LISTING)))
            if problems and self.outside_ok:
                # a deliberately unusual unit: its state taken as the original, said in RESULTS.md's header
                notes = self.read_json("header-notes.json", {})
                notes["outside_ok"] = ("Run with --outside-ok: the outside state found was taken as the original "
                                       "although it is not the one norns boots in (%s)." % "; ".join(problems))
                self.write_json_atomic("header-notes.json", notes)
                self.log(notes["outside_ok"])
                problems = []
            if problems:
                raise norns.RigError("the outside state is not the one norns boots in (%s): an earlier run may have "
                                     "left it changed; reboot the unit, or put it back by hand" % "; ".join(problems))
            self.store_original(now)
            return
        commands = startup.put_back_commands(original, now)
        if commands:
            self.log("an earlier run left the outside state changed (%s): putting it back"
                     % "; ".join(startup.outside_differences(original, now)))
            for command in commands:
                self.device.ssh(command, check=False)
            left = startup.outside_differences(original, startup.snapshot_outside(self.device))
            if left:
                # a run on a state the put-back could not restore would measure it (#1796)
                raise norns.RigError("an earlier run left the outside state changed and putting it back left %s: "
                                     "reboot the unit, or put it back by hand (device-rig.md, Must not break: How it leaves the unit)"
                                     % "; ".join(left))

    def put_back_outside(self):
        """What an earlier run cut short left outside Strata's folders, put
        back to the original (under the lock, a second signal ignored)."""
        original = self.outside_original()
        if original is None:
            return
        saved = ignore_signals()
        try:
            for command in startup.put_back_commands(original, startup.snapshot_outside(self.device)):
                self.device.ssh(command, check=False)
        finally:
            restore_signals(saved)

    def end_run(self):
        """After a run, also one that failed: the outside state put back to
        what the rig found, and checked. Returns what still differs. The
        lock goes last, whatever happens."""
        try:
            original = self.outside_original()
            if original is None:
                return []
            now = startup.snapshot_outside(self.device)
            for command in startup.put_back_commands(original, now):
                self.device.ssh(command, check=False)
            differences = startup.outside_differences(original, startup.snapshot_outside(self.device))
            self.log("outside state at the run's end: %s" % ("as found" if not differences else "; ".join(differences)))
            if not differences:
                self.device.ssh("rm -f -- %s" % ORIGINAL_ON_DEVICE)  # a clean end: the next run takes a fresh one
            return differences
        finally:
            self.release_lock()

    def restart(self, limit=180.0):
        """device.sh restart, then both REPLs answering and matron's
        startup done (its status line in norns-main's journal since the
        restart): a script loaded before that is cleared by the startup's
        resume of the last script."""
        since = self.device.ssh("date +%s").strip()
        status, text = self.device_sh("restart", timeout=120)
        self.log("restart (%d): %s" % (status, text))
        started = time.monotonic()
        seconds = self.device.wait_ready(limit=limit)
        state = None
        while time.monotonic() - started < limit:
            state = startup.matron_started(self.device.ssh(
                "journalctl -u norns-main --since @%s --no-pager -o cat 2>/dev/null | "
                "grep 'norns.startup_status' || true" % since))
            if state:
                break
            time.sleep(1)
        if state != "ok":
            raise norns.RigError("matron's startup did not finish after the restart (%s)" % (state or "not yet"))
        self.log("both REPLs answer after %.0f s; matron's startup done after %.0f s"
                 % (seconds, time.monotonic() - started))
        return seconds

    def probe_engine(self, section="probe", wait=20.0, note=True):
        """After a load: the engine probe's reading, each filed finding it
        shows again counted as a recurrence (#1386 a missing mix stage,
        #1387 no engine), its line kept as evidence; not noted (`note`
        False) when the proof broke the engine on purpose. Returns it."""
        token = "p%d" % int(time.time() * 1000)
        reply = self.device.sc(PROBE_SC % token, wait=wait, until="rig-probe " + token)
        probe = None
        for line in reply.splitlines():
            probe = startup.parse_probe(line, token) or probe
        path = self.write_evidence(section, "probe-%s.txt" % time.strftime("%H%M%S"),
                                   (reply if probe is None else json.dumps(probe)) + "\n")
        evidence = os.path.relpath(path, self.out)
        if probe is None:
            raise norns.RigError("the engine probe gave no line within %d s: %r" % (wait, reply[-300:]))
        if note:
            self.note_probe(probe, evidence)
        return probe

    def note_probe(self, probe, evidence):
        """A probe's reading kept: each filed finding it shows counted as a
        recurrence, and a broken engine (startup.engine_broken) held for
        the rest of the run, failing every computed verdict after it."""
        for issue, what in startup.probe_faults(probe):
            self.recurrence(issue, what, evidence)
        if probe.get("missing"):
            self.saw_1386 = True
        broken = startup.engine_broken(probe)
        if not broken and self.engine_broken:
            # a whole probe (after a reload re-allocated the engine) clears it
            self.log("the engine probe found the engine whole again (%s): %s cleared" % (evidence, self.engine_broken[0]))
            self.engine_broken = None
        if broken and not self.engine_broken:
            self.engine_broken = (broken, evidence)
            self.log("the engine probe found the engine broken: %s (%s)" % (broken, evidence))

    def lua(self, text, wait=5.0, until=None):
        return self.device.lua(text, wait=wait, until=until)

    def report(self, text, kind, wait=10.0):
        """Lua text whose run prints one `rig: <kind> ...` line: its fields."""
        reply = self.device.lua(text, wait=wait, until="rig: " + kind)
        for line in reply.splitlines():
            if line.startswith("rig: " + kind):
                return parse_report(line)
        raise norns.RigError("no `rig: %s` line for %s: %r" % (kind, text[:80], reply[-300:]))

    def send_driver(self):
        reply = self.device.lua_file(os.path.join(HERE, "driver.lua"), wait=20)
        answer = self.device.lua_value("rig ~= nil and rig.state() ~= nil")
        if answer != "true":
            raise norns.RigError("the driver did not find the script's state: %s %s" % (answer, reply[-200:]))

    def load_script(self, wait_init=90.0, watch_flash=None):
        """Load Strata through norns' own script load and wait for its
        init, then send the driver. With `watch_flash` seconds, the driver
        goes in as soon as init has run (matron prints `# script init` just
        before calling it, and answers the REPL only after) and watches the
        header's and the hints' flashes from then: the start-up clocks'
        flashes (a first run's set name) come after."""
        started = time.monotonic()
        reply = self.device.lua('norns.script.load("code/strata/strata.lua")', wait=wait_init,
                                until="# script init")
        if "# script init" not in reply:
            raise norns.RigError("Strata's init line did not come within %d s: %r" % (wait_init, reply[-300:]))
        self.init_at = time.time()
        if watch_flash:
            self.send_driver()
            self.device.lua("rig.watch_flash(%s)" % watch_flash, wait=0.3)
        for _ in range(60):
            if self.device.lua_value("norns.state.name") == "strata":
                break
            time.sleep(1)
        if not watch_flash:
            self.send_driver()
        self.last_load_s = round(time.monotonic() - started, 2)
        self.log("Strata loaded in %.1f s" % self.last_load_s)
        probe = self.probe_engine()
        self.last_probe = probe
        if not probe["engine"]:
            raise norns.RigError("Strata loaded but no engine runs (#1387)")
        return reply

    def status(self):
        return self.report("rig.status()", "status")

    def scene(self):
        return self.report("rig.scene()", "scene")

    def flash(self):
        return self.report("rig.flash()", "flash")

    # ------------------------------------------------------------ eyes and ears
    def shot(self, name, section):
        """A screenshot: taken, fetched into the section's folder and
        removed from the data folder by name."""
        safe = "rig-" + "".join(c if c.isalnum() or c in "-_" else "-" for c in name)
        self.report('rig.shot("%s")' % safe, "shot")
        remote = "%s/%s.png" % (DATA, safe)
        local = self.evidence_path(section, safe + ".png")
        for _ in range(20):
            status, _ = self.device.ssh("test -f %s" % remote, check=False)
            if status == 0:
                break
            time.sleep(0.25)
        self.device.fetch(remote, local)
        self.device.ssh("rm -f -- %s" % remote)
        return local

    def capture(self, name, section, state=None, mark=False, matched=False):
        """One frame: the device's screenshot and the script's draw calls of
        it, fetched (and removed from the data folder by name), the calls
        drawn by test/render_pages.py and compared with the screenshot.
        Returns screens.compare's result with the files' paths."""
        font = norns_font()
        if not os.path.isfile(font):
            # Pillow's own font would differ from the OLED's in every text: no comparison at all is honest
            raise norns.RigError("the pixel comparison needs norns' screen font, %s, and it is not there: set "
                                 "$STRATA_NORNS_FONT to norns.ttf (resources/norns.ttf in a norns checkout)" % font)
        safe = "rig-" + "".join(c if c.isalnum() or c in "-_" else "-" for c in name)
        self.report('rig.capture("%s", "%s", %s, %s)' % (
            safe, state or name, "true" if mark else "false", "true" if matched else "false"), "capture")
        folder = self.evidence_path(section, safe)
        os.makedirs(folder, exist_ok=True)
        files = [(".png", "device.png"), (".json", "calls.json")]
        if mark:
            files.append(("-before.png", "before.png"))
        for suffix, local_name in files:
            remote = "%s/%s%s" % (DATA, safe, suffix)
            for _ in range(20):
                if self.device.ssh("test -f %s" % remote, check=False)[0] == 0:
                    break
                time.sleep(0.25)
            self.device.fetch(remote, os.path.join(folder, local_name))
            self.device.ssh("rm -f -- %s" % remote)
        render_dir = os.path.join(folder, "render")
        os.makedirs(render_dir, exist_ok=True)
        with open(os.path.join(folder, "calls.json"), encoding="utf-8") as handle:
            recorded = json.load(handle)
        if recorded.get("calls"):
            # the frame's call log replayed on this tree's screen stub: the
            # render then draws it as the tree's own renders do (fills by
            # cairo's nonzero rule, strokes by the stub's model, #1380)
            replayed = screens.replay(recorded["calls"], recorded.get("page") or "page",
                                      recorded.get("state") or "state")
            with open(os.path.join(render_dir, "calls.json"), "w", encoding="utf-8") as handle:
                json.dump(replayed, handle)
        else:
            shutil.copy(os.path.join(folder, "calls.json"), os.path.join(render_dir, "calls.json"))
        subprocess.run([sys.executable, os.path.join(REPO, "test", "render_pages.py"), render_dir, "--font", font],
                       check=True, stdout=subprocess.DEVNULL)
        device = screens.from_device(screens.read_png(os.path.join(folder, "device.png")))
        render = screens.from_render(screens.read_png(os.path.join(render_dir, "calls.png")))
        result = screens.compare(device, render, recorded)
        if mark:
            before = screens.from_device(screens.read_png(os.path.join(folder, "before.png")))
            result["mark"] = screens.mark_levels(before, device, render)
        if matched:
            result["type_name_gap"] = screens.main_gap(device, recorded)
            result["scenes_box_closed"] = screens.scenes_box(device, recorded)
            try:
                stub = screens.stub_frame(recorded)
            except RuntimeError as error:
                result["stub_error"] = str(error)
            else:
                if stub is not None:
                    with open(os.path.join(folder, "stub-calls.json"), "w", encoding="utf-8") as handle:
                        json.dump(stub, handle, indent=1)
                    result["stub_calls"] = screens.compare_calls(recorded, stub)
        screens.side_by_side(os.path.join(folder, "compare.png"), device, render)
        result["folder"] = folder
        with open(os.path.join(folder, "compare.json"), "w", encoding="utf-8") as handle:
            json.dump(result, handle, indent=1)
        return result

    def record_start(self, seconds, name, ports=None, *, isolate_signals=False, raw_capture=None):
        """A recording of the unit's output started (jack_rec, in the
        background); record_finish fetches and measures it. A separately
        owned session keeps terminal interrupts from ending SSH's wait for jack_rec."""
        safe = "".join(c if c.isalnum() or c in "-_" else "-" for c in name)
        source = None
        if raw_capture is None:
            remote = "%s/%s.wav" % (RIG_AUDIO, safe)
            prepare = "mkdir -p %s && rm -f -- %s" % (RIG_AUDIO, remote)
        else:
            import reverb_raw
            source = reverb_raw.reserve(self, RIG_AUDIO, safe, seconds, raw_capture)
            remote = source["remote"]
            prepare = reverb_raw.owned(source)
        command = "%s && timeout %d jack_rec -f %s -d %s %s" % (
            prepare, int(seconds) + 20, remote, ("%.2f" % seconds), " ".join(ports or ENGINE_OUT))
        if source:
            command = reverb_raw.with_exit_receipt(command, source)
        process = subprocess.Popen(["ssh", "-n", "-o", "BatchMode=yes", self.device.target, command],
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=isolate_signals)
        return {"process": process, "remote": remote, "name": safe, "seconds": seconds, "started": time.time(),
                "raw_source": source, "channels": len(ports or ENGINE_OUT)}

    def record_finish(self, handle, section, keep=False, analyze=True):
        exit_code = handle["process"].wait(timeout=handle["seconds"] + 60)
        if handle.get("raw_source") is not None:
            import reverb_raw
            local = reverb_raw.archive(self, handle["raw_source"], section)
            handle["fetched_wav"] = local
            complete = False
        else:
            complete = handle.get("complete_take")
            local = self.evidence_path(section, handle["name"] + ".wav")
            expected_channels = handle.get("channels", len(ENGINE_OUT) if complete else None)
            interval = (dict(measurement_seconds=handle.get("measurement_seconds", handle["seconds"])) if complete
                        else dict(complete_seconds=handle["seconds"]))
            interval["expected_channels"] = expected_channels
            try:
                self.device.fetch(handle["remote"], local)
            except BaseException as transfer_error:
                # rsync may publish its final name and then lose the reply. evidence_path
                # already moved any older file aside; only a whole new take can qualify.
                if not os.path.islink(local) and os.path.isfile(local):
                    try:
                        wavmeasure.read_wav(local, **interval)
                    except BaseException as check_error:
                        raise transfer_error from check_error
                    handle["fetched_wav"] = local
                raise
            if complete:
                try:
                    rate, channels = wavmeasure.read_wav(local, **interval)
                except Exception as validation_error:
                    handle["unqualified_wav"] = local
                    try:
                        self.device.ssh("rm -f -- %s" % handle["remote"])
                    except BaseException as cleanup_error:
                        raise validation_error from cleanup_error
                    raise
            handle["fetched_wav"] = local
            self.device.ssh("rm -f -- %s" % handle["remote"])
            if complete and isinstance(exit_code, int) and exit_code != 0:
                raise norns.RigError("recorder exited with status %d" % exit_code)
        summary = None
        if analyze:
            if not complete:
                rate, channels = wavmeasure.read_wav(local)
            summary = wavmeasure.analyze(channels, rate)
            summary["started"] = handle["started"]
            self.save_json(section, handle["name"], summary)
        if not keep and analyze:
            os.remove(local)
            local = None
        return local, summary

    def record(self, seconds, name, section, keep=False, ports=None):
        return self.record_finish(self.record_start(seconds, name, ports), section, keep=keep)

    # ------------------------------------------------------------ consoles and samples
    def stop_listeners(self):
        """Give each listener a stop attempt before retrying those still owned."""
        errors = []
        for _ in range(2):
            pending = []
            for listener in self.listeners:
                try:
                    listener.stop()
                except BaseException as error:
                    pending.append(listener)
                    errors.append(error)
            self.listeners = pending
            if not pending:
                break
        if len(errors) > 1:
            raise errors[0] from norns.RigError("; ".join(str(e) or type(e).__name__ for e in errors[1:]))
        if errors:
            raise errors[0]

    def listen(self, section):
        """Both consoles captured to the section's folder until quiet()."""
        stamp = time.strftime("%H%M%S")
        if self.listeners:
            self.stop_listeners()
        try:
            for name, port in (("matron", norns.LUA_PORT), ("sclang", norns.SC_PORT)):
                listener = consoles.Listener(self.host, port, self.evidence_path(section, "%s-%s.txt" % (name, stamp)))
                self.listeners.append(listener)
                listener.start()
            time.sleep(1.5)
            self.console_start = time.time()
        except BaseException as source:
            try:
                self.stop_listeners()
            except BaseException as error:
                raise source from error
            raise
        return [listener.path for listener in self.listeners]

    def read_console_log(self, path):
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.read().splitlines()
        faults = [(os.path.basename(path), kind, line + (" " + judge.PROBE_SAW_1386 if self.saw_1386 and
                                                         "/s_new Group" in line else ""))
                  for kind, line in consoles.scan(lines)]
        return lines, faults

    def unfiled_console_recurrences(self, relative, lines):
        """Occurrences in this log version still missing after quiet() was interrupted."""
        matches = consoles.recurrences(lines)
        if not matches:
            return
        version = self.read_json("evidence-ids.json", {}).get(relative)
        reference = {"path": relative, "id": version}
        filed = Counter((issue, entry.get("what")) for issue, entries in self.read_json("recurrences.json", {}).items()
                        for entry in entries if version and reference in entry.get("files", []))
        for issue, line in matches:
            key = (issue, line[:200])
            if filed[key]:
                filed[key] -= 1
            else:
                yield key

    def collect_console_log(self, listener, window, found, partial):
        """Record this listener's readable lines independently of its coverage."""
        name = "matron" if listener.port == norns.LUA_PORT else "sclang"
        relative = os.path.relpath(listener.path, self.out)
        window["logs"][name] = relative
        try:
            lines, faults = self.read_console_log(listener.path)
        except OSError as error:
            window[name] = "unreadable log: %s" % error
            return
        found.extend(faults)
        if partial is not None:
            partial["faults"] = found
        coverage = consoles.window_coverage(lines, window["start"], window["end"], self.host, listener.port)
        if partial is not None and coverage == "observed":
            if listener in self.listeners or lines[-1].partition(" ")[2] != "rig-console: stopped":
                coverage = "listener stop unconfirmed"
        window[name] = coverage
        # A retained listener may be scanned again after it stops.
        for issue, line in self.unfiled_console_recurrences(relative, lines):
            self.recurrence(issue, line, relative)

    def quiet(self, observation=None, *, preserve_faults=False):
        """Stop both listeners. Section 4 also publishes readable evidence on failure."""
        window = {"start": getattr(self, "console_start", None), "end": time.time(),
                  "matron": "listener missing", "sclang": "listener missing", "logs": {}}
        listeners = self.listeners
        paths = [listener.path for listener in listeners]
        partial = observation if preserve_faults else None
        first_error = None
        try:
            self.stop_listeners()
        except BaseException as error:
            if observation is not None:
                observation["consoles"] = paths
            if partial is None:
                raise
            first_error = error

        found = []
        for listener in listeners:
            try:
                self.collect_console_log(listener, window, found, partial)
            except BaseException as error:
                if partial is None:
                    raise
                detail = str(error) or type(error).__name__
                partial.setdefault("console_read_errors", []).append("%s: %s" % (listener.path, detail))
                if first_error is None:
                    first_error = error
        if observation is not None:
            observation.setdefault("console_coverage", []).append(window)
        if first_error is not None:
            observation["consoles"] = paths
            raise first_error
        return paths, found

    def sample(self, previous=None, read_audio=True):
        """One soak sample: the JACK load and xruns (matron's), each
        process's CPU (from /proc, against the previous sample) and
        resident size, the temperature and the dropped datagrams."""
        raw = self.device.ssh(
            "cat /proc/uptime; for n in norns scsynth sclang; do p=$(pgrep -x $n | head -1); "
            "if [ -n \"$p\" ]; then echo $n $p $(awk '{print $14+$15}' /proc/$p/stat) "
            "$(awk '/VmRSS/ {print $2}' /proc/$p/status); else echo $n none 0 0; fi; done; "
            "cat /sys/class/thermal/thermal_zone0/temp; "
            "awk '$2 ~ /:(DF16|DF20)$/ {print $2, $NF}' /proc/net/udp", timeout=30)
        lines = raw.splitlines()
        sample = {"t": time.time(), "uptime": float(lines[0].split()[0])}
        for line in lines[1:4]:
            name, pid, ticks, rss = line.split()
            key = "matron" if name == "norns" else name
            sample[key + "_pid"] = pid
            sample[key + "_ticks"] = int(ticks)
            sample[key + "_rss_kb"] = int(rss)
        sample["temp"] = int(lines[4]) / 1000.0
        for line in lines[5:]:
            address, drops = line.split()
            sample["df16" if address.endswith(":DF16") else "df20"] = int(drops)
        if previous:
            elapsed = sample["uptime"] - previous["uptime"]
            for key in ("matron", "scsynth", "sclang"):
                if previous.get(key + "_pid") == sample[key + "_pid"] and elapsed > 0:
                    sample[key + "_cpu"] = round((sample[key + "_ticks"] - previous[key + "_ticks"]) / 100.0
                                                 / elapsed * 100, 1)
        try:
            if read_audio:  # another in-band reader may own the clear-on-read xrun counter
                audio = self.report("rig.audio()", "audio")
                sample["jack_cpu"] = float(audio["cpu"])
                sample["xruns"] = int(float(audio["xruns"]))
            sample["matron_lua_kb"] = round(float(self.device.lua_value('collectgarbage("count")')), 1)
        except Exception as problem:  # noqa: BLE001 - a sample without the script still counts
            sample["audio_error"] = str(problem)[:200]
        return sample


# The engine probe (sclang): whether a Strata engine is running (Crone.engine
# an Engine_Strata whose synths hold its mix stages) and which voices' mix
# stage (voiceMix<n>) the server's tree lacks. One line, `rig-probe <token>
# engine=<0|1> voices=<n> missing=<v,...>` (startup.parse_probe)
PROBE_SC = """(
var token = "%s", engine = Crone.engine, synths, ids, keys, voices = 0;
if (engine.notNil and: { engine.class.name == 'Engine_Strata' }) {
    synths = engine.instVarAt(engine.class.instVarNames.indexOf('synths'));
    voices = engine.numVoices;
};
if (synths.isNil or: { synths['voiceMix0'].isNil }) {
    postln("rig-probe " ++ token ++ " engine=0 voices=" ++ voices ++ " missing=");
} {
    ids = voices.collect({ arg v; synths[("voiceMix" ++ v).asSymbol].tryPerform('nodeID') });
    keys = engine.effectKeys.select({ arg k; synths[k].isKindOf(Node) and: { k.asString.beginsWith("voiceMix").not } });
    OSCFunc({ arg msg;
        var missing = (0..(voices - 1)).select({ arg v; msg.includes(ids[v]).not });
        var lost = keys.select({ arg k; msg.includes(synths[k].nodeID).not });
        postln("rig-probe " ++ token ++ " engine=1 voices=" ++ voices ++ " missing=" ++ missing.join(",")
            ++ " nodes=" ++ lost.join(","));
    }, '/g_queryTree.reply', engine.context.server.addr).oneShot;
    engine.context.server.sendMsg("/g_queryTree", 0, 0);
};
)"""


def settle_kept_files(rig):
    """A pending file backup recovered before a window closes: one kept in
    this window goes back into its first-run folder; any other is left to
    the rules of norns.recover_files, which never apply it here. Either way
    the outcome is logged, and the restore goes on: nothing of a backup kept
    inside the window can be applied after it."""
    previous = None
    try:
        previous = norns.file_transaction(rig, "inspect")
        if previous is None:
            return
        norns.recover_files(rig, previous)
        rig.log("restore: a killed step's file backup (token %s) settled before the window closed"
                % previous.get("token"))
    except norns.RigError as error:
        token = (previous or {}).get("token", "unread")
        if previous is not None and "window" in previous and previous["window"] is None:
            rig.log("restore: the player's own file backup (token %s, kept with no window open) waits: once this "
                    "restore closes the window, the next step that keeps files outside a window puts them back "
                    "(%s)" % (token, error))
        elif previous is not None and "window" not in previous:
            rig.log("restore: an earlier rig's file backup (token %s) records no window and is never applied: "
                    "settle it by hand (%s)" % (token, error))
        else:
            rig.log("restore: a pending file backup (token %s) was not settled (%s); one kept inside this window "
                    "is never applied once it closes" % (token, error))


def restore_window(rig, timeout=300):
    """`device.sh restore`, closing the rig's set-aside window on a later
    day too (#1794): device.sh refuses a kept folder not dated today without
    its two-step form, which this runs only for the folder expected.json
    names (the one the rig set aside): the listing, then its value
    confirmed, which copies dust/data/strata to this workstation before it
    restores. Returns the last status and the whole exchange.
    A file backup a killed step kept inside this window is settled first,
    while its data folder is still live (put back, or discarded and logged):
    once the window closes it is never applied (#1792 review)."""
    settle_kept_files(rig)
    status, text = rig.device_sh("restore", timeout=timeout)
    if status == 0:
        return status, text
    match = re.search(r"dust/data/strata-kept-(\d{4}-\d{2}-\d{2}) was set aside on \1, not today", text)
    if not match:
        return status, text
    date = match.group(1)
    by_hand = "tools/factory/device.sh restore --kept %s" % date
    window = (rig.read_json("expected.json", {}) or {}).get("set_aside")
    if window != "strata-kept-" + date:
        return status, "%s\nrig: not the rig's set-aside window (expected.json names %r), so not restored; by hand: " \
                       "%s, then its --confirm line" % (text, window, by_hand)
    listed_status, listing = rig.device_sh("restore", "--kept", date, timeout=timeout)
    values = re.findall(r"restore --kept %s --confirm (\d+)" % re.escape(date), listing)
    text += "\n" + listing
    if listed_status == 0 or len(values) != 1:
        return listed_status or 1, "%s\nrig: the listing gave no value to confirm; by hand: %s, then its --confirm " \
                                   "line" % (text, by_hand)
    status, restored = rig.device_sh("restore", "--kept", date, "--confirm", values[0], timeout=timeout)
    return status, text + "\n" + restored


def new_evidence(path):
    """The path an evidence file is written at, an earlier run's file (or
    folder) there moved aside first (keep_earlier): every evidence write
    takes its path from here (a test walks the rig's writes)."""
    keep_earlier(path)
    return path


def keep_earlier(path):
    """An earlier run's evidence at `path` (a file or a folder) moved aside
    to <name>-<its time, YYYYmmdd-HHMMSS><suffix> (a number added when that
    is taken), so a rerun never overwrites the run before it (the device-rig
    notes' Open findings)."""
    if not os.path.exists(path):
        return None
    base, suffix = (path, "") if os.path.isdir(path) else os.path.splitext(path)
    stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime(os.path.getmtime(path)))
    target, count = "%s-%s%s" % (base, stamp, suffix), 1
    while os.path.exists(target):
        count += 1
        target = "%s-%s-%d%s" % (base, stamp, count, suffix)
    os.rename(path, target)
    return target


KEPT_SUFFIX = r"-(\d{8}-\d{6})(?:-\d+)?"
KEPT_STAMP = re.compile(KEPT_SUFFIX + "$")
KEPT_DIRECTORY_SUFFIXES = re.compile("(?:%s)+" % KEPT_SUFFIX)


def kept_versions(out, relative):
    """The files keep_earlier moved an evidence file's earlier runs aside
    to: [(the time it was written, its path under `out`)], oldest first."""
    folder, name = os.path.split(relative)
    base, suffix = os.path.splitext(name)
    found = []
    if not os.path.isdir(os.path.join(out, folder)):
        return found
    for other in os.listdir(os.path.join(out, folder)):
        if other.startswith(base + "-") and other.endswith(suffix):
            stamp = KEPT_STAMP.match(other[len(base):len(other) - len(suffix)] if suffix else other[len(base):])
            if stamp:
                found.append((time.mktime(time.strptime(stamp.group(1), "%Y%m%d-%H%M%S")),
                              os.path.join(folder, other)))
    return sorted(found)


def archive_index_entries(out, index, relative, moved):
    """Move a file's or folder's run and identity records with the evidence.
    Drop a pruned member's record before that member name can be reused."""
    names = [name for name in index if name == relative or name.startswith(relative + os.sep)]
    for name in names:
        value = index.pop(name)
        if moved:
            archived = moved + name[len(relative):]
            if os.path.exists(archived):
                index[os.path.relpath(archived, out)] = value
    return bool(names)


def directory_version(name, original):
    return name == original or (name.startswith(original) and KEPT_DIRECTORY_SUFFIXES.fullmatch(name[len(original):]))


def legacy_member_path(out, path):
    """Follow each parent through keep_earlier's directory renames while its
    generation is unique. A later directory at the same name can hold an
    unrelated file, even when the earlier directory lost its copy."""
    parts = path.split(os.sep)
    folder = ""
    for index, part in enumerate(parts[:-1]):
        with os.scandir(os.path.join(out, folder)) as entries:
            choices = [entry.name for entry in entries if directory_version(entry.name, part) and entry.is_dir()]
        if len(choices) > 1:
            return None
        if not choices:
            break
        parts[index] = choices[0]
        folder = os.path.join(folder, choices[0])
    return os.path.join(*parts)


def load_gaps_saved_start(out, member):
    """The writer began saving the pre-trial run and engine_broken together
    (#1576). Earlier files and load-xruns have only the save minute."""
    try:
        with open(os.path.join(out, member), encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return False
    return isinstance(data, dict) and "engine_broken" in data


def legacy_recurrence_file(out, path, issue, at, runs, new_path):
    member = legacy_member_path(out, path) if "*" not in path else None
    if member is None:
        return None
    versions = kept_versions(out, member)
    # Only these load trials logged the observation before the file closed.
    section, name = os.path.split(path)
    load_name = name if issue == "#1388" and directory_version(section, "1388") else ""
    pre_close = load_name.startswith(("load-gaps-", "load-xruns-"))
    pending_name = pre_close and not KEPT_STAMP.search(os.path.splitext(name)[0])
    if versions:
        if not pending_name:
            return None
        try:
            stamp = time.mktime(time.strptime(at, "%Y-%m-%d %H:%M:%S"))
        except ValueError:
            return None
        member = next((name for closed, name in versions if stamp <= closed), member)
    if member == new_path:
        return None
    # A settled section can no longer write a missing member.
    awaiting_write = section == "1388" and pending_name and member == path
    if not awaiting_write and not os.path.exists(os.path.join(out, member)):
        return None
    # Older indexes kept directory members under their logical paths. A dated
    # file within that directory has its own run, independent of the new file.
    record = runs.get(member, {})
    if not record and os.path.basename(member) == os.path.basename(path):
        record = runs.get(path, {})
    date = record.get("date") if isinstance(record, dict) else None
    try:
        later = date and at and time.strptime(date, "%Y-%m-%d %H:%M") > time.strptime(at, "%Y-%m-%d %H:%M:%S")
    except (TypeError, ValueError):
        later = False
    if later and (not pre_close or (load_name.startswith("load-gaps-") and load_gaps_saved_start(out, member))):
        return None
    return member


def relocate_recurrences(out, recurrences, *, new_path=None, runs=None):
    """Follow evidence versions through archive renames. Older load trials
    only recorded their observation time before the file closed."""
    index = os.path.join(out, "evidence-ids.json")
    by_id = {}
    if os.path.isfile(index):
        with open(index, encoding="utf-8") as handle:
            by_id = {ident: path for path, ident in json.load(handle).items()}
    if runs is None:
        run_index = os.path.join(out, "runs.json")
        runs = {}
        if os.path.isfile(run_index):
            with open(run_index, encoding="utf-8") as handle:
                runs = json.load(handle)
    changed = False
    for issue, seen in recurrences.items():
        for entry in seen:
            evidence = entry.get("evidence") or ""
            if "files" in entry:
                actual = ", ".join(by_id[ref["id"]] for ref in entry["files"] if ref["id"] in by_id)
                missing = list(entry.get("unresolved_evidence", []))
                for ref in entry["files"]:
                    if ref["id"] not in by_id and ref["path"] not in missing:
                        missing.append(ref["path"])
                if actual != evidence or missing != entry.get("unresolved_evidence", []):
                    entry["evidence"], changed = actual, True
                    if missing:
                        entry["unresolved_evidence"] = missing
                continue

            # A legacy post-write observation cannot use a timestamp to choose
            # between the old and current run. Keep independent compound members.
            held, missing = [], list(entry.get("unresolved_evidence", []))
            for path in (name.strip() for name in evidence.split(",") if name.strip()):
                member = legacy_recurrence_file(out, path, issue, entry.get("at") or "", runs, new_path)
                if member is None:
                    missing.append(path)
                else:
                    held.append(member)
            actual = ", ".join(held)
            if actual != evidence:
                entry["evidence"], changed = actual, True
                if missing:
                    entry["unresolved_evidence"] = missing
    return recurrences, changed


COPY_SUFFIXES = (".txt", ".json", ".md", ".log", ".csv", ".py", ".scd", ".png")
COPY_PNG_BYTES = 200 * 1024


def copyable(path):
    """Whether publish copies a file: text, and PNGs up to 200 KB."""
    if not path.endswith(COPY_SUFFIXES):
        return False
    return not path.endswith(".png") or os.path.getsize(path) <= COPY_PNG_BYTES


def parse_report(line):
    words = line.split()
    fields = {"kind": words[1]}
    for word in words[2:]:
        if "=" in word:
            key, value = word.split("=", 1)
            fields[key] = value
    return fields


def main():
    import sections  # noqa: E402 - the steps need Rig

    parser = argparse.ArgumentParser(description="The device rig (the host comes from rig.sh)")
    parser.add_argument("--host", required=True)
    parser.add_argument("--out", default=os.environ.get("STRATA_RIG_OUT"))
    parser.add_argument("--results")
    parser.add_argument("command")
    parser.add_argument("arguments", nargs="*")
    parser.add_argument("--commit", default="HEAD")
    parser.add_argument("--drafts")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--loads", type=int, default=3)
    parser.add_argument("--override", help="verdict: why a verdict is typed by hand, not computed by a step")
    parser.add_argument("--drop-items", help="an offline judge step's --drop-override: the rows, comma separated")
    parser.add_argument("--drop-override", help="rejudge ITEM ... or an offline judge step: why the hand overrides "
                                                "of the rows it judges are dropped on purpose (logged)")
    parser.add_argument("--outside-ok", action="store_true",
                        help="a deliberately unusual unit (a core limited for good, other governors, an extra JACK "
                             "client): take its outside state as found, said in RESULTS.md's header")
    args = parser.parse_args()
    if not args.out:
        parser.error("name the output folder: --out or $STRATA_RIG_OUT")
    for what, path in (("the output folder", args.out), ("the results path", args.results)):
        # evidence, recordings and RESULTS.md in the checkout would be one `git add` from a commit
        if path and inside_checkout(path):
            parser.error("%s %s is inside the checkout %s: name one outside it" % (what, path, REPO))
    command, rest = args.command, args.arguments
    if args.drop_override and not ((command == "rejudge" and rest) or
                                   (command == "step" and rest and rest[0] in sections.OFFLINE)):
        # dropped only on purpose, for rows named or judged again from saved files, never on a run (#1800)
        parser.error("--drop-override goes with `rejudge ITEM ...` or an offline judge step only")
    if command == "step" and bool(args.drop_override) != bool(args.drop_items) or \
            command != "step" and args.drop_items:
        # an offline step drops the rows named, never every row it writes (#1800)
        parser.error("an offline judge step's --drop-override needs --drop-items ITEM[,ITEM], and only it")
    rig = Rig(args.host, args.out, args.results)
    rig.outside_ok = args.outside_ok
    if command in LOCKED:
        # a SIGTERM or SIGHUP unwinds through with_lock's finally, so the lock is released
        install_signal_handlers()
    if command == "check":
        commit = startup.git("rev-parse", args.commit).decode().strip()
        ok, _ = with_lock(rig, lambda: rig.check(commit, args.drafts))
        return 0 if ok else 1
    if command == "restart":
        with_lock(rig, rig.restart)
        return 0
    if command == "load":
        with_lock(rig, rig.load_script)
        print(rig.status())
        return 0
    if command == "status":
        print(rig.status(), rig.scene(), rig.flash())
        return 0
    if command == "record":
        local, summary = with_lock(rig, lambda: rig.record(float(rest[0]), rest[1], "records", keep=args.keep))
        print(json.dumps(summary, indent=1))
        return 0
    if command == "shot":
        print(with_lock(rig, lambda: rig.shot(rest[0], "shots")))
        return 0
    if command == "results":
        rig.write_results()
        return 0
    if command == "rejudge":  # rejudge [ITEM ...]: the saved evidence judged again by today's rules, no device
        import rejudge
        done = rejudge.rejudge(rig, only=rest or None, drop_override=args.drop_override)
        rig.publish()
        print("rejudged: " + ", ".join(done))
        return 0
    if command == "verdict":  # verdict ITEM VERDICT WHAT [EVIDENCE] --override REASON: a hand override
        if not args.override:
            parser.error("a verdict typed by hand is an override: give its reason with --override")
        rig.verdict(rest[0], rest[1], rest[2], rest[3] if len(rest) > 3 else "", override=args.override)
        return 0
    if command == "publish":  # publish [SECTION]: RESULTS.md and the evidence to $STRATA_RIG_COPY
        rig.publish(rest[0] if rest else None)
        return 0
    if command not in ("soak", "proof", "step", "counts"):
        parser.error("no command " + command)
    if command == "counts":  # counts EVENTS: each event's engine commands, Lua's sent against sclang's received
        rest = ["drops_by_event"] + rest
        command = "step"
    if command == "step" and rest and rest[0] in sections.OFFLINE:  # saved evidence judged again: no device
        import rejudge
        # a hand override stays (#1800), logged under the step's name
        named = [item.strip() for item in (args.drop_items or "").split(",") if item.strip()]
        keeper = rejudge.KeepOverrides(rig, "step " + rest[0], drop=args.drop_override, drop_items=named)
        code = sections.STEPS[rest[0]](keeper, *rest[1:])
        # a named row not dropped is reported by name, the step's own writes kept, and the exit is non-zero
        missed = keeper.unreported_drops()
        rig.publish()
        return code or (1 if missed else 0)
    # a run: the outside state kept (or put back), the start-up checks
    # again, and the outside state put back at the end, whatever happens
    install_signal_handlers()

    def body():
        rig.preflight()
        if command == "soak":
            return sections.soak(rig, float(rest[0]), loads=args.loads)
        if command == "proof":
            return sections.proof(rig, startup.git("rev-parse", args.commit).decode().strip(), args.drafts)
        if rig.strata_loaded():
            rig.send_driver()  # this checkout's driver, not one an earlier run left in matron
        return sections.run_step(rig, rest[0], *rest[1:])
    return run_with_put_back(rig, body)


PUT_BACK_FAILED = 3


def inside_checkout(path):
    """Whether `path` (resolved) is the checkout or under it."""
    real, repo = os.path.realpath(path), os.path.realpath(REPO)
    return real == repo or real.startswith(repo + os.sep)


def norns_font():
    """norns' screen font on the workstation, for the pixel comparison's
    renders: $STRATA_NORNS_FONT, else resources/norns.ttf in a norns
    checkout at ~/src/norns."""
    return os.environ.get("STRATA_NORNS_FONT") or os.path.expanduser(
        os.path.join("~", "src", "norns", "resources", "norns.ttf"))


# The commands that act on the device outside a run: each holds the lock
# while it acts, so none runs under a step's feet (check would put back a
# step's CPU limit and cables)
LOCKED = ("check", "restart", "load", "record", "shot")


def with_lock(rig, body):
    """body() holding the rig's lock (refused, with the holder, while
    another run holds it), released whatever happens."""
    rig.take_lock()
    try:
        return body()
    finally:
        rig.release_lock()



def run_with_put_back(rig, body):
    """body() between begin_run and end_run (and publish), whatever
    happens; its exit status, or PUT_BACK_FAILED when the outside state
    could not be put back as found."""
    rig.begin_run()
    left = []
    try:
        code = body()
    finally:
        ignore_signals()  # a second Ctrl-C, SIGTERM or SIGHUP must not cut the put-back short
        left = rig.end_run()
        rig.publish()
    if left:
        print("rig: the outside state was not put back: " + "; ".join(left), file=sys.stderr)
        return PUT_BACK_FAILED
    return code or 0


def install_signal_handlers():
    """SIGTERM and SIGHUP (a tool's timeout, a closed terminal) unwind
    like Ctrl-C, through the run's put-back, and exit non-zero."""
    import signal

    def stop(number, _frame):
        raise SystemExit(128 + number)
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, stop)


def ignore_signals():
    """From end_run on: SIGINT, SIGTERM and SIGHUP ignored (the run is
    ending; a second Ctrl-C cannot cut the put-back short). Returns the
    handlers they had (restore_signals)."""
    import signal
    saved = {}
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        saved[number] = signal.getsignal(number)
        signal.signal(number, signal.SIG_IGN)
    return saved


def restore_signals(saved):
    import signal
    for number, handler in saved.items():
        signal.signal(number, handler if handler is not None else signal.SIG_DFL)


if __name__ == "__main__":
    sys.exit(main())
