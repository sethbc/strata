import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


class SlicedClockOwner(unittest.TestCase):
    def test_an_interrupted_clock_write_is_recoverable_and_foreign_clock_changes_survive(self):
        import sliced_clock_owner as clock

        token = "a" * 32
        old = {"clock_source": 1, "clock_tempo": 70, "link_quantum": 4, "link_start_stop_sync": 2}
        linked = dict(old, clock_source=3, link_start_stop_sync=1)
        rig = Mock()
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td) / token
            directory.mkdir()
            state = dict(old)

            marked = set()

            def ack(rig, token, remove=False):
                yes = token in marked
                if remove:
                    marked.discard(token)
                return yes

            def restore(rig, allowed, original, ack_token=None, ack_state=None):
                if ack_token:
                    marked.add(ack_token)
                self.assertIn(dict(state), allowed)
                state.update(original)
                return dict(state)

            with (
                patch.object(clock, "read", side_effect=lambda rig: dict(state)),
                patch.object(clock, "conditional_change", side_effect=restore),
                patch.object(clock, "clock_marker", side_effect=ack),
            ):
                owner = clock.ClockOwner(rig, directory, token)
                clock.recover(rig, directory, token)
                owner.begin(old)
                owner.allow(dict(link_start_stop_sync=1, link_quantum=4, clock_source=3))
                state.update(linked)
                owner.allow({"clock_tempo": 90})
                state["clock_tempo"] = 91
                with self.assertRaisesRegex(ValueError, "different clock"):
                    clock.recover(rig, directory, token)
                self.assertEqual(state["clock_tempo"], 91)
                state["clock_tempo"] = 90
                clock.recover(rig, directory, token)
                self.assertEqual(state, old)
                state.update(linked, clock_tempo=90)
                clock.recover(rig, directory, token)
                self.assertEqual(state["clock_tempo"], 90)

    def test_matron_checks_live_state_against_ownership_in_the_same_callback_as_the_writes(self):
        import subprocess
        from types import SimpleNamespace
        import sliced_clock_owner as clock

        original = {"clock_source": 1, "clock_tempo": 70, "link_quantum": 8, "link_start_stop_sync": 2}
        allowed = dict(original, clock_source=3, clock_tempo=90, link_quantum=4)

        def run_with(now):
            code = "local keys={'clock_source','clock_tempo','link_quantum','link_start_stop_sync'}\n"
            code += "local p={" + ",".join(f"{k}={v}" for k, v in now.items()) + "}; params={}\n"
            code += "function params:get(k) return p[k] end; function params:set(k,v) p[k]=v end\n"
            code += 'rig={encode_json=function(o) local a={} for _,k in ipairs(keys) do a[#a+1]=string.format(\'"%s":%s\',k,o[k]) end return "{"..table.concat(a,",").."}" end}\n'

            def lua(expr):
                return subprocess.check_output(["lua", "-"], input=code + "print(" + expr + ")", text=True)

            return clock.conditional_change(
                SimpleNamespace(device=SimpleNamespace(lua_value=lua)), [allowed], original
            )

        self.assertEqual(run_with(allowed), original)
        foreign = dict(allowed, clock_tempo=91)
        self.assertEqual(run_with(foreign), foreign)

    def test_late_player_edit_between_the_clock_journal_and_the_matron_write_survives(self):
        import sliced_clock_owner as clock
        from unittest.mock import Mock, patch

        token = "c" * 32
        base = dict(clock_source=3, clock_tempo=110, link_quantum=4, link_start_stop_sync=1)
        foreign = dict(base, clock_tempo=91)
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td, token)
            directory.mkdir()
            rig = Mock()
            owner = clock.ClockOwner(rig, directory, token)
            with (
                patch.object(clock, "read", return_value=base),
                patch.object(clock, "conditional_change", return_value=foreign) as change,
            ):
                owner.begin(base)
                with self.assertRaisesRegex(ValueError, "different clock"):
                    owner.change({"clock_tempo": 90})
                self.assertEqual(change.call_args.args[1], [base])

    def test_lost_successful_restore_reply_preserves_a_later_matching_user_clock(self):
        import sliced_clock_owner as clock
        from unittest.mock import Mock, patch

        token = "e" * 32
        base = dict(clock_source=1, clock_tempo=70, link_quantum=4, link_start_stop_sync=1)
        link = dict(base, clock_source=3, clock_tempo=90)
        with tempfile.TemporaryDirectory() as td:
            folder = Path(td, token)
            folder.mkdir()
            rig = Mock()
            current = dict(base)
            remote_marker = set()

            def manage(rig, tok, remove=False):
                present = tok in remote_marker
                if remove:
                    remote_marker.discard(tok)
                return present

            def apply(rig, allowed, original, ack_token=None, ack_state=None):
                current.update(original)
                if ack_token:
                    remote_marker.add(ack_token)
                    raise ConnectionError("lost successful matron reply")
                return dict(current)

            with (
                patch.object(clock, "read", side_effect=lambda rig: dict(current)),
                patch.object(clock, "clock_marker", side_effect=manage),
                patch.object(clock, "conditional_change", side_effect=apply) as write,
            ):
                owner = clock.ClockOwner(rig, folder, token)
                owner.begin(base)
                owner.allow(link)
                current.update(link)
                with self.assertRaises(ConnectionError):
                    clock.recover(rig, folder, token)
                self.assertEqual(current, base)
                current.update(link)
                clock.recover(rig, folder, token)
                self.assertEqual(current, link)
                self.assertEqual(write.call_count, len(clock.KEYS))
                self.assertFalse(remote_marker)

    def test_matron_publishes_the_exact_owner_inode_before_its_reply(self):
        import json
        import subprocess
        from types import SimpleNamespace
        import norns
        import sliced_clock_owner as c
        from sliced_link_fixture import OWNER
        from rig import new_evidence

        token = "f" * 32
        original = dict(clock_source=1, clock_tempo=70, link_quantum=4, link_start_stop_sync=1)
        with tempfile.TemporaryDirectory() as td:
            owner_path = new_evidence(Path(td, OWNER))
            owner_path.parent.mkdir(parents=True)
            owner_path.write_text(json.dumps(dict(token=token)))
            device = Mock()
            device.ssh.side_effect = lambda command: subprocess.check_output(
                command, shell=True, cwd=td, text=True
            )

            def lua(expr):
                program = """
local p={clock_source=3,clock_tempo=90,link_quantum=4,link_start_stop_sync=1}
params={get=function(_,key) return p[key] end, set=function(_,key,v) p[key]=v end}
rig={encode_json=function(q)
return string.format('{"clock_source":%d,"clock_tempo":%d,"link_quantum":%d,"link_start_stop_sync":%d}',q.clock_source,q.clock_tempo,q.link_quantum,q.link_start_stop_sync)
end}
"""
                return subprocess.check_output(
                    ["lua", "-"], input=program + "print(" + expr + ")", cwd=td, text=True
                )

            device.lua_value.side_effect = lua
            rig = SimpleNamespace(device=device)
            with patch.object(norns, "home", return_value=td):
                self.assertFalse(c.clock_marker(rig, token))
                result = c.conditional_change(
                    rig, [dict(original, clock_source=3, clock_tempo=90)], original, ack_token=token
                )
                self.assertEqual(result, original)
                self.assertTrue(c.clock_marker(rig, token))
                self.assertTrue(c.clock_marker(rig, token, remove=True))
                self.assertFalse(c.clock_marker(rig, token))
            self.assertEqual(list(owner_path.parent.iterdir()), [owner_path])

    def test_original_int_and_float_clock_literals_survive_restore_journal_and_matron(self):
        import json
        import subprocess
        import sliced_clock_owner as clock
        from types import SimpleNamespace

        token = "b" * 32
        for integer, quantum in (("70", "8"), ("70.0", "8.0"), ("70.5", "8")):
            old = dict(clock_source="1", clock_tempo=integer, link_quantum=quantum, link_start_stop_sync="2")
            with tempfile.TemporaryDirectory() as td:
                folder = Path(td, token)
                folder.mkdir()
                observed = clock.values(old)

                def lua(expr):
                    script = """
local p={clock_source=3,clock_tempo=90,link_quantum=4,link_start_stop_sync=1}
params={get=function(_,k)return p[k] end,set=function(_,k,v)p[k]=v end}
rig={encode_json=function(p)
return string.format('{"clock_source":%s,"clock_tempo":%s,"link_quantum":%s,"link_start_stop_sync":%s}',p.clock_source,p.clock_tempo,p.link_quantum,p.link_start_stop_sync) end}
"""
                    return subprocess.check_output(
                        ["lua", "-"], input=script + "print(" + expr + ")", text=True
                    )

                rig = SimpleNamespace(device=SimpleNamespace(lua_value=lua))
                with patch.object(clock, "read", return_value=observed):
                    owner = clock.ClockOwner(rig, folder, token)
                    owner.begin(old)
                    owner.allow({"clock_tempo": 90})
                original = json.loads(next(folder.glob("clock-change-*.json")).read_text())["original"]
                restored = clock.conditional_change(
                    rig,
                    [dict(clock_source=3, clock_tempo=90, link_quantum=4, link_start_stop_sync=1)],
                    original,
                )
                self.assertEqual(str(restored["clock_tempo"]), integer)
                self.assertEqual(str(restored["link_quantum"]), quantum)

    def test_resume_an_own_partial_restore_and_refuse_a_different_intermediate_clock(self):
        import sliced_clock_owner as c

        token = "d" * 32
        original = dict(clock_source=1, clock_tempo=70, link_quantum=8, link_start_stop_sync=2)
        linked = dict(clock_source=3, clock_tempo=90, link_quantum=4, link_start_stop_sync=1)
        with tempfile.TemporaryDirectory() as td:
            folder = Path(td, token)
            folder.mkdir()
            state = dict(original)
            failed = False
            marker = []

            def change(rig, allowed, updates, ack_token=None, ack_state=None):
                nonlocal failed
                self.assertIn(state, allowed)
                for key, value in updates.items():
                    state[key] = value
                    if key == "clock_tempo" and not failed:
                        failed = True
                        raise RuntimeError("tempo action failed after storing its value")
                if ack_token:
                    marker.append(ack_token)
                return dict(state)

            rig = Mock()
            with (
                patch.object(c, "read", side_effect=lambda rig: dict(state)),
                patch.object(c, "conditional_change", side_effect=change),
                patch.object(c, "clock_marker", side_effect=lambda rig, token, remove=False: bool(marker)),
            ):
                owner = c.ClockOwner(rig, folder, token)
                owner.begin(original)
                owner.allow(linked)
                state.update(linked)
                with self.assertRaisesRegex(RuntimeError, "tempo action"):
                    c.recover(rig, folder, token)
                partial = dict(state)
                state["link_quantum"] = 7
                with self.assertRaisesRegex(ValueError, "different clock"):
                    c.recover(rig, folder, token)
                self.assertEqual(state["link_quantum"], 7)
                state.update(partial)
                c.recover(rig, folder, token)
                self.assertEqual(state, original)

    def test_equal_external_tempo_is_restored_with_its_original_subtype_without_an_extra_action(self):
        import sliced_clock_owner as c
        import subprocess
        from types import SimpleNamespace

        original = dict(clock_source=1, clock_tempo=90.0, link_quantum=8, link_start_stop_sync=2)

        def lua(expr):
            program = """
local n={t=1,id="clock_tempo",value=90}
local p={clock_source=1,clock_tempo=90,link_quantum=8,link_start_stop_sync=2}
local writes=0
params={get=function(_,k) return k=='clock_tempo' and n.value or p[k] end,
lookup_param=function(_,k) assert(k==n.id);return n end,
set=function(_,k,v) if k==n.id and n.value~=v then writes=writes+1; n.value=v end end}
rig={encode_json=function(r) return string.format('{"clock_source":%s,"clock_tempo":%s,"link_quantum":%s,"link_start_stop_sync":%s}',r.clock_source,r.clock_tempo,r.link_quantum,r.link_start_stop_sync) end}
"""
            return subprocess.check_output(
                ["lua", "-"], input=program + "print(" + expr + ");assert(writes==0)", text=True
            )

        result = c.conditional_change(
            SimpleNamespace(device=SimpleNamespace(lua_value=lua)),
            [original],
            {"clock_tempo": 90.0},
            ack_state=original,
        )
        self.assertEqual(str(result["clock_tempo"]), "90.0")
