"""Virtual MIDI proof controls and durable recovery, without MIDI hardware."""
from contextlib import ExitStack
import copy
import hashlib
import json
import shlex
import shutil
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import technique4 as proof


class WheelReceipts(unittest.TestCase):
    def observer(self):
        rows = [["start", 100.0]]
        for step in range(1, 77):
            due = 100.3 + (step - 1) / 16
            rows.append(["step", due, step])
            for hit in range(1, 41):
                rows.append(["hit", due + .001, (hit - 1) % 7, (step * 40 + hit) / 8192])
        return rows

    def test_every_identified_step_and_hit_required(self):
        rows = self.observer()
        stats = proof.measure_steps(rows)
        self.assertAlmostEqual(stats["worst_last_hit_ms"], 1)
        for broken in (rows[:-1], rows + [rows[-1]], rows[:5] + rows[6:]):
            with self.assertRaises(ValueError):
                proof.measure_steps(broken)

    def test_a_late_step_is_measured_even_if_its_hits_follow_the_mark_immediately(self):
        rows = self.observer()
        for row in rows[-41:]:
            row[1] += .5
        stats = proof.measure_steps(rows)
        self.assertAlmostEqual(stats["worst_last_hit_ms"], 501)
        self.assertAlmostEqual(stats["worst_gate_wait_ms"], 1)

    def test_invalid_time_and_wrong_voice_are_refused(self):
        for index, field, bad in ((2, 1, float("nan")), (3, 1, 0), (2, 2, 6), (2, 3, 0)):
            rows = self.observer()
            rows[index][field] = bad
            with self.assertRaises(ValueError):
                proof.measure_steps(rows)


class Recovery(unittest.TestCase):
    def admission_device(self, original):
        """Use a temporary device home for the actual shell, upload and journal operations."""
        stack = ExitStack()
        self.addCleanup(stack.close)
        home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        (home / proof.ROOT).mkdir(parents=True)
        (home / proof.ROOT / "existing").touch()
        peer, lua = original["alsa"], original["lua"]
        rig = Mock(engine_broken=False)
        rig.probe_engine.return_value = original["health"]

        def ssh(command, **options):
            if command.endswith(" inspect"):
                return json.dumps(peer)
            return subprocess.run(["sh", "-c", command], cwd=home, check=True,
                                  text=True, capture_output=True).stdout

        def driver(_rig, token, digest):
            lua["driver"] = dict(token=token, sha256=digest)

        rig.device.ssh.side_effect = ssh
        rig.device.send.side_effect = lambda source, dest: shutil.copyfile(source, home / dest)
        for target, name, value in [(proof, "installed_ref", original["commit"]),
                                    (proof, "check_git_sources", None),
                                    (proof, "system_state", original["before"]),
                                    (proof.startup, "snapshot_outside", original["outside"])]:
            stack.enter_context(patch.object(target, name, return_value=value))
        stack.enter_context(patch.object(proof, "matron_driver", side_effect=driver))
        stack.enter_context(patch.object(proof, "lua_call", side_effect=lambda _rig, method, *args:
                                      lua if method == "snapshot" else True))
        return rig, home

    @staticmethod
    def inventory(home):
        return {str(p.relative_to(home)): p.read_bytes() if p.is_file() else None for p in home.rglob("*")}

    def test_busy_pi4_endpoint_creates_no_files_on_either_refusal_then_admits_a_clean_retry(self):
        # Landing 18 physical run 20261204T031421Z-OZtoo0, including both live routes.
        busy = [["129:0", "130:0"], ["130:0", "129:1"]]
        Evidence.setUpClass()
        original = copy.deepcopy(Evidence.evidence["original"])
        original["alsa"].update(target="130:0", pid=21210, client_name="Client-130",
                                port_name="Virtual RawMIDI", caps=127, subscriptions=copy.deepcopy(busy))
        original["before"]["matron"] = "21210 2378670"
        original["lua"]["instance"] = original["before"]["boot"] + "/21210/2378670/table: 0x791100"
        rig, home = self.admission_device(original)
        initial = self.inventory(home)

        def admitted(_rig, record, case, evidence):
            self.assertEqual(proof.read_record(rig), record)
            proof.require_helper(rig, record)
            self.assertEqual(record["alsa"]["subscriptions"], [])

        with patch.object(proof, "run_case", side_effect=admitted) as trial, \
                patch.object(proof, "restore", return_value={"differences": []}):
            for _ in range(2):
                self.assertEqual(proof.proof(rig), 1)
                measured = rig.save_json.call_args.args[-1]
                self.assertIn("endpoint is busy", measured["error"])
                self.assertEqual(measured["original"]["alsa"]["subscriptions"], busy)
                self.assertEqual(measured["cases"], {})
                trial.assert_not_called()
                self.assertEqual(self.inventory(home), initial)
            helper = (Path(proof.HERE) / "midi_alsa.py").read_text()
            inspections = [call.args[0] for call in rig.device.ssh.call_args_list if call.args[0].endswith(" inspect")]
            self.assertEqual([shlex.split(command) for command in inspections],
                             [["python3", "-B", "-c", helper, "inspect"]] * 2)
            rig.device.send.assert_not_called()
            original["alsa"]["subscriptions"] = []
            proof.proof(rig)
            self.assertEqual(trial.call_count, len(proof.CASES))
            self.assertIsNone(proof.read_record(rig))

    def test_mkdir_collision_and_lost_publication_reply_preserve_existing_files_and_journal(self):
        Evidence.setUpClass()
        rig, home = self.admission_device(copy.deepcopy(Evidence.evidence["original"]))
        token = "a" * 32
        foreign = home / proof.ROOT / ("midi4-" + token)
        foreign.mkdir()
        (foreign / "midi_alsa.py").touch()
        initial = self.inventory(home)
        with patch.object(proof.uuid, "uuid4", return_value=Mock(hex=token)), patch.object(proof, "run_case") as trial:
            self.assertEqual(proof.proof(rig), 1)
            self.assertIn("mkdir", rig.save_json.call_args.args[-1]["error"])
            trial.assert_not_called()
            rig.device.send.assert_not_called()
            self.assertEqual(self.inventory(home), initial)

        ssh = rig.device.ssh.side_effect
        def lose_reply(command, **options):
            result = ssh(command, **options)
            if command.startswith("ln -- "):
                raise TimeoutError("publication reply lost")
            return result
        rig.device.ssh.side_effect = lose_reply
        with patch.object(proof, "run_case") as trial:
            self.assertEqual(proof.proof(rig), 1)
            self.assertEqual(rig.save_json.call_args.args[-1]["error"], "publication reply lost")
            journal = proof.read_record(rig)
            self.assertTrue((home / proof.JOURNAL).samefile(home / proof.folder_for(journal) / "original.json"))
            retained = self.inventory(home)
            self.assertEqual(proof.proof(rig), 1)
            self.assertIn("earlier MIDI transaction", rig.save_json.call_args.args[-1]["error"])
            self.assertEqual(self.inventory(home), retained)
            trial.assert_not_called()
        with patch.object(proof, "restore", return_value={"differences": []}) as restored:
            proof.recover(rig)
            restored.assert_called_once_with(rig, journal, interrupted=True)
            self.assertIsNone(proof.read_record(rig))
            self.assertEqual((foreign / "midi_alsa.py").read_bytes(), b"")

    def test_changed_boot_keeps_journal_and_never_writes_the_old_state(self):
        rig = Mock()
        Evidence.setUpClass()
        record = Evidence.evidence["original"]
        with patch.object(proof, "system_state", return_value=dict(record["before"],boot="different")), \
                patch.object(proof, "lua_call") as call, patch.object(proof, "stop_observer") as stop:
            with self.assertRaisesRegex(ValueError, "boot or Matron changed"):
                proof.restore(rig, record, interrupted=True)
            call.assert_not_called()
            stop.assert_not_called()

    def test_failed_trial_attempts_put_back_after_every_boundary(self):
        Evidence.setUpClass()
        record = Evidence.evidence["original"]
        rig = Mock()
        for fault in ("setup","capture","evidence"):
            with self.subTest(fault=fault):
                def lua(_rig, method, *args):
                    if method == fault:
                        raise ValueError(fault)
                    return True
                with patch.object(proof,"lua_call",side_effect=lua), \
                        patch.object(proof,"run_transport",
                                     side_effect=ValueError(fault) if fault=="capture" else None,
                                     return_value=({}, {}, "folder", None)), \
                        patch.object(proof,"restore",return_value={"differences":[]}) as restored:
                    with self.assertRaisesRegex(ValueError,fault):
                        proof.run_case(rig,record,"in_on",{"cases":{}})
                    restored.assert_called_once_with(rig,record)

    def test_observer_timeout_still_releases_the_matron_input_and_keeps_evidence(self):
        Evidence.setUpClass()
        record = Evidence.evidence["original"]
        rig = Mock()
        def lua(_rig, method, *unused):
            return {"identity":record["lua"]["driver"], "snapshot":record["lua"], "restore":True}[method]
        with patch.object(proof,"system_state",return_value=record["before"]), \
                patch.object(proof,"lua_call",side_effect=lua) as calls, \
                patch.object(proof,"stop_observer",side_effect=ValueError("sclang timeout")), \
                patch.object(proof,"wait_topology",return_value=record["alsa"]), \
                patch.object(proof.startup,"snapshot_outside",return_value=record["outside"]):
            result = proof.restore(rig,record)
            self.assertTrue(any(call.args[1]=="restore" for call in calls.call_args_list))
            self.assertIn("observer: sclang timeout",result["differences"])

    def test_restore_mismatch_never_retires_evidence(self):
        left = {"clock": [0, 1, 0], "route": 1}
        right = copy.deepcopy(left)
        right["clock"][1] = 0
        self.assertEqual(proof.differences(left, right), ["clock"])


class Evidence(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import midi_alsa
        token = "9" * 32
        peer = dict(target="128:0", pid=123, exe="/home/musician/norns/build/norns/norns", client_name="Virtual RawMIDI",
                    port_name="VirMIDI", caps=99, subscriptions=[])
        boot = "b1282055-3bf3-4442-b1b0-7cedfc26210e"
        params = dict(midi_device=1, midi_note_off=1, midi_channel_mode=1, v1_freq=220., v1_out_port=0,
                      v1_out_mode=1, v1_out_channel=1, clock_source=1, clock_midi_in=1, clock_crow_out=1)
        port = dict(name="none",device="",id=-1,clock=0,owner="",handled=False,listener="",listeners=[])
        files = ["absent dust/data/" + file for file in ("system.state", "system.pset", "strata/io.data")]
        original = dict(version=1, token=token, commit="1" * 40, before=dict(home="/home/musician",matron="123 12345",boot=boot,binary="e"*64,files=files),
                        outside=dict(virmidi=False,cpus=[["ondemand",1500000]]*4,connections=[["a","b"]]), alsa=peer,
                        lua=dict(slots=[15,16],instance=boot+"/123/12345/table: 0xbeef",virtual_id=17,ports=[port]*16,
                                 problems=[],params=params,voices=[False]*7,bend=[1]*7,gate=dict(burst=100,refill=40,checks=True,wrapped=True)))
        original["lua"]["ports"][0] = dict(port, listener="function: 0x1",
                                            listeners=[dict(name="midi_in",callback="function: 0x2")])
        side = dict(system=original["before"], alsa=peer, lua=original["lua"], outside=original["outside"])
        restored = dict(before=side, after=side, differences=[])
        cls.evidence = dict(version=1, token=token, commit=original["commit"], original=original, cases={},
                            restoration=restored, source=dict(product=original["commit"], rig="3"*40,
                            fixed_ancestor=proof.FIXED, transport_sha256="4"*64, matron_driver_sha256="5"*64, runner_sha256="6"*64))
        original.update(source=copy.deepcopy(cls.evidence["source"]), health=dict(engine=True, voices=7, missing=[], nodes=[]))
        original["lua"]["driver"] = dict(token=token,sha256=cls.evidence["source"]["matron_driver_sha256"])
        for index, case in enumerate(proof.CASES):
            nonce = "%032x" % index
            fingerprint = midi_alsa.fingerprint(nonce)
            msg = fingerprint["output" if case.startswith("out") else "input"][0]
            source, sink = "129:0", "129:1"
            links = ([[source, peer["target"]]] if case.startswith("w") or case=="in_on"
                     else [[peer["target"],sink]] if case=="out_on" else [])
            ready = dict(peer, nonce=nonce, case=case, source=source, sink=sink, subscriptions=links)
            start = 10**9
            raw = dict(ready, ok=True, start_ns=start, end_ns=start + 6*10**9, sent=[], captured=[],
                       loss_before=dict(peer=0,capture=0), loss_after=dict(peer=0,capture=0))
            for offset, data in midi_alsa.schedule(case, nonce):
                raw["sent"].append(dict(bytes=data, deadline_ns=start+offset, ns=start+offset+100))
            info = dict(case=case, nonce=nonce, port=16 if case.startswith("out") else 15, device="virtual",
                        note=msg[1], velocity=msg[2], overflow=False, input=[], fired=case.startswith("out"))
            entry = dict(ready=ready, transport=raw, matron=info, restoration=restored, nonce=nonce)
            cls.evidence["cases"][case] = entry
            if case=="in_on":
                bend = fingerprint["input"][1]
                ratio = 2 ** ((bend[1] + 128*bend[2]-8192)/8192/6)
                info["input"] = [dict(bytes=data, held=i < 2, active=i < 2, bend=ratio)
                                 for i,data in enumerate(fingerprint["input"])]
            if case.startswith("out_"):
                entry["started"] = dict(case=case,nonce=nonce,target=peer["target"],start_ns=start)
            if case=="out_on":
                raw["captured"] = [dict(bytes=data, source=peer["target"], dest=sink, ns=start + i+1)
                                   for i,data in enumerate(fingerprint["output"])]
            if case.startswith("w"):
                count = int(case[1:])
                rows = WheelReceipts().observer()
                info.update(received=[1500]*count + [0]*(7-count), cues=1, steps=76, queue_peak=0, sequence_errors=0,
                            last_wheel=[-1]*7, bend=[1]*7)
                for voice in range(count):
                    value = midi_alsa.wheel_value(voice+1, 1499)
                    info["last_wheel"][voice] = value
                    info["bend"][voice] = 2 ** ((value-8192)/8192/6)
                    rows.extend([["bend",100.001,voice,1],["bend",105.,voice,info["bend"][voice]]])
                entry["receipts"] = sorted(rows,key=lambda r:r[1])

    def setUp(self):
        # Synthetic commit IDs stand in for versioned artifacts. An independent
        # test below checks real git ancestor/digest enforcement.
        self.build = patch.object(proof, "check_git_sources").start()
        self.addCleanup(patch.stopall)

    def test_input_voice_is_held_and_playing_until_note_off(self):
        import judge
        saved = copy.deepcopy(self.evidence)
        rows = saved["cases"]["in_on"]["matron"]["input"]
        for row, expected in zip(rows, (True, True, False)):
            for field in ("active", "held"):
                for wrong in (not expected, int(expected), None):
                    with self.subTest(message=row["bytes"], field=field, value=wrong):
                        if wrong is None:
                            del row[field]
                        else:
                            row[field] = wrong
                        proved, result = judge.virtual_midi(saved)
                        self.assertFalse(proved)
                        self.assertEqual(result["software_loopback"], "NOT YET")
                    row[field] = expected
        self.assertTrue(judge.virtual_midi(saved)[0])

    def test_incomplete_original_matching_its_own_readbacks_fails_closed(self):
        for key in ("ports","params","gate","instance"):
            sample = copy.deepcopy(self.evidence)
            del sample["original"]["lua"][key]
            self.assertFalse(proof.evaluate(sample)[0], key)

    def test_all_controls_sources_and_readbacks_prove_only_the_software_loopback(self):
        ok, result = proof.evaluate(self.evidence)
        self.assertTrue(ok, result)
        self.assertEqual(result["timing"], "measured only")

    def test_unhealthy_engine_stale_driver_and_unpaced_gate_are_rejected(self):
        for edit in (lambda o:o["health"].update(missing=[0]), lambda o:o["health"].pop("nodes"),
                     lambda o:o["lua"]["driver"].update(token="a"*32), lambda o:o["lua"]["gate"].update(wrapped=False)):
            saved = copy.deepcopy(self.evidence)
            edit(saved["original"])
            self.assertFalse(proof.evaluate(saved)[0])

    def test_one_missing_leg_duplicate_nonce_or_forged_readback_cannot_pass(self):
        for edit in (lambda e: e["cases"].pop("out_off"),
                     lambda e: e["cases"]["in_off"]["matron"]["input"].append({"bytes":[144,60,64]}),
                     lambda e: e["cases"]["out_on"]["transport"]["captured"][0].update(source="80:0"),
                     lambda e: e["cases"]["w1"]["matron"]["received"].__setitem__(0,1499),
                     lambda e: e["cases"]["out_on"]["started"].update(start_ns=0),
                     lambda e: e["cases"]["w7"]["transport"]["sent"][0].update(ns=10**9 + 10**7),
                     lambda e: e["cases"]["w7"]["receipts"].pop(),
                     lambda e: e["cases"]["w7"].update(nonce=e["cases"]["w0"]["nonce"]),
                     lambda e: e["cases"]["w7"].update(restoration=dict(after={},before={},differences=[])),
                     lambda e: e["source"].update(product="2"*40)):
            evidence = copy.deepcopy(self.evidence)
            edit(evidence)
            self.assertFalse(proof.evaluate(evidence)[0])

    def test_catching_up_after_a_scheduler_stall_never_proves_the_wheel_load(self):
        saved = copy.deepcopy(self.evidence)
        rows = saved["cases"]["w1"]["transport"]["sent"]
        for row in rows:
            if row["ns"] - 10**9 < 20_000_000:
                row["ns"] = 10**9 + 20_000_000
        ok, info = proof.evaluate(saved)
        self.assertFalse(ok)
        self.assertIn("missed a 300 Hz", info["reason"])


class Provenance(unittest.TestCase):
    def test_reply_from_previous_matron_call_cannot_supply_the_current_observation(self):
        rig = Mock()
        rig.device.lua.return_value = 'rig-midi true'
        with self.assertRaises(Exception):
            proof.lua_call(rig,"restore",{})

    def test_unversioned_runner_and_unknown_product_are_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            device = Path(folder, "test", "device")
            device.mkdir(parents=True)
            # startup.git locates its checkout relative to startup.py. Run its
            # real Git commands against an independent history, even in CI's
            # single-commit checkout.
            with patch.object(proof.startup, "__file__", str(device / "startup.py")):
                git = proof.startup.git
                git("init", "-q", "--object-format=sha1")
                git("config", "user.email", "fixture@example.invalid")
                git("config", "user.name", "provenance fixture")
                git("config", "commit.gpgSign", "false")
                git("commit", "-qm", "before fix", "--allow-empty")
                old = git("rev-parse", "HEAD").decode().strip()
                git("commit", "-qm", "fixed product", "--allow-empty")
                fixed = git("rev-parse", "HEAD").decode().strip()
                hashes = {}
                for key, name in proof.PROOF_FILES.items():
                    blob = (name + "\n").encode()
                    oid = git("hash-object", "-w", "--stdin", data=blob).decode().strip()
                    git("update-index", "--add", "--cacheinfo", "100644", oid, "test/device/" + name)
                    hashes[key] = hashlib.sha256(blob).hexdigest()
                git("commit", "-qm", "versioned proof files")
                head = git("rev-parse", "HEAD").decode().strip()
                source = dict(hashes, product=head, rig=head)
                with patch.object(proof, "FIXED", fixed):
                    proof.check_git_sources(source)
                    for changed in (dict(product=old), dict(product="0"*40), dict(rig=fixed),
                                    *({key: "0"*64} for key in hashes)):
                        with self.subTest(changed=changed), self.assertRaises(ValueError):
                            proof.check_git_sources(dict(source, **changed))

    def test_generic_file_terminator_does_not_authenticate_loaded_driver(self):
        rig = Mock()
        rig.device.lua_file.return_value = "rig-file-done"
        with self.assertRaisesRegex(ValueError,"acknowledge"):
            proof.matron_driver(rig, "a"*32, hashlib.sha256((Path(proof.HERE)/"midi_proof.lua").read_bytes()).hexdigest())

    def test_successful_interrupted_recovery_archives_before_retiring(self):
        Evidence.setUpClass()
        record = Evidence.evidence["original"]
        rig = Mock()
        restored = Evidence.evidence["restoration"]
        with patch.object(proof,"read_record",return_value=record), patch.object(proof,"check_git_sources"), \
                patch.object(proof,"require_helper"), patch.object(proof,"restore",return_value=restored) as restore, \
                patch.object(proof,"retire",side_effect=lambda *args:rig.save_json.assert_called_once()) as retired:
            proof.recover(rig)
            restore.assert_called_once_with(rig, record, interrupted=True)
            retired.assert_called_once_with(rig,record)
