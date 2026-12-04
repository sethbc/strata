"""Section 16.3 owns the recorder output before a transfer can be interrupted."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import rig as driver
import reverb_raw


class ReverbRaw(unittest.TestCase):
    def rig_fixture(self, stack):
        tmp = stack.enter_context(tempfile.TemporaryDirectory())
        root = Path(tmp)
        remote = root / 'remote'
        rig = driver.Rig('offline.invalid', str(root / 'evidence'))
        for prog, body in (
            ('ssh', 'for arg do cmd=$arg; done\nexec sh -c "$cmd"'),
            ('jack_rec', 'while [ "$1" != -f ]; do shift; done\ncat "$SOURCE_WAV" > "$2"'),
        ):
            exe = driver.new_evidence(root / prog)
            exe.write_text('#!/bin/sh\n' + body + '\n')
            exe.chmod(0o700)
        source = driver.new_evidence(root / 'source')
        source.write_bytes(b'first closed recorder contents')
        stack.enter_context(patch.dict(os.environ, PATH=str(root) + ':' + os.environ['PATH'], SOURCE_WAV=str(source)))
        stack.enter_context(patch.object(driver, 'RIG_AUDIO', str(remote)))
        return rig, source

    def test_interrupted_and_short_transfers_preserve_owned_bytes_across_retry(self):
        with ExitStack() as stack:
            rig, source = self.rig_fixture(stack)
            take = {'id': 'a'*32, 'case': '1234567890abcdef'}
            first = rig.record_start(10, 'rt-normal', raw_capture=take)
            self.addCleanup(first['process'].stdout.close)
            self.assertEqual(first['process'].wait(timeout=5), 0)
            for damage in ('interrupt', 'short', 'changed'):
                def damaged(src, dest):
                    data = Path(src).read_bytes()
                    driver.new_evidence(Path(dest)).write_bytes(data[:-1] if damage == 'short' else data[::-1])
                    if damage == 'interrupt':
                        raise KeyboardInterrupt('first error')
                rig.device.fetch = damaged
                with self.assertRaises((KeyboardInterrupt, ValueError)):
                    rig.record_finish(first, '16', keep=True, analyze=False)
                self.assertEqual(Path(first['remote']).read_bytes(), source.read_bytes())
            old = source.read_bytes()
            driver.new_evidence(source).write_bytes(b'second recorder contents')
            second = rig.record_start(10, 'rt-normal', raw_capture=dict(take, id='b'*32))
            self.addCleanup(second['process'].stdout.close)
            self.assertEqual(second['process'].wait(timeout=5), 0)
            self.assertEqual(Path(first['remote']).read_bytes(), old)
            self.assertNotEqual(first['remote'], second['remote'])
            rig.device.fetch = shutil.copyfile
            path, _ = rig.record_finish(second, '16', keep=True, analyze=False)
            self.assertEqual(Path(path).read_bytes(), source.read_bytes())
            self.assertEqual(Path(first['remote']).read_bytes(), old)
            receipts = [json.loads(p.read_text()) for p in Path(rig.out, '16').glob('*source.json')]
            self.assertTrue(any(r['remote'] == first['remote'] and r['id'] == take['id'] for r in receipts))
            original = Path(first['remote'])
            original.rename(original.with_suffix('.saved'))
            driver.new_evidence(original).write_bytes(b'foreign material')
            with self.assertRaises(driver.norns.RigError):
                rig.record_finish(first, '16', keep=True, analyze=False)
            self.assertEqual(original.read_bytes(), b'foreign material')
            original.unlink()
            original.with_suffix('.saved').rename(original)
            # Only the persisted receipt and a new Rig are available after restart.
            receipt = next(r for r in receipts if r['remote'] == first['remote'])
            restarted = driver.Rig('offline.invalid', rig.out)
            restarted.device.fetch = shutil.copyfile
            for foreign in (dict(receipt, target='other'), dict(receipt, local='../other.wav'),
                            dict(receipt, owner=second['raw_source']['owner'])):
                with self.assertRaises((driver.norns.RigError, ValueError)):
                    reverb_raw.archive(restarted, foreign, '16')
            self.assertEqual(original.read_bytes(), old)
            destination = driver.new_evidence(Path(rig.out, '16', receipt['local']))
            destination.write_bytes(b'foreign local recording')
            with self.assertRaises(FileExistsError):
                reverb_raw.archive(restarted, receipt, '16')
            self.assertEqual(destination.read_bytes(), b'foreign local recording')
            self.assertEqual(original.read_bytes(), old)
            destination.unlink()
            saved = reverb_raw.archive(restarted, receipt, '16')
            self.assertEqual(Path(saved).read_bytes(), old)
            self.assertFalse(original.exists())

    def test_recovery_resumes_published_file_and_confirms_lost_release_reply(self):
        for fault in ('publish', 'before-release', 'after-release'):
            with self.subTest(fault=fault), ExitStack() as stack:
                rig, original = self.rig_fixture(stack)
                capture = dict(id='a'*32, case='1234567890abcdef')
                handle = rig.record_start(10, 'rt-normal', raw_capture=capture)
                self.addCleanup(handle['process'].stdout.close)
                rig.device.fetch = shutil.copyfile
                ssh = rig.device.ssh
                def interrupt_release(command):
                    if 'rm -- ' in command:
                        if fault == 'before-release':
                            raise KeyboardInterrupt(fault)
                        ssh(command)
                        raise KeyboardInterrupt(fault)
                    return ssh(command)
                with ExitStack() as faults, self.assertRaises(KeyboardInterrupt):
                    if fault == 'publish':
                        faults.enter_context(patch.object(reverb_raw, '_sync', side_effect=KeyboardInterrupt(fault)))
                    else:
                        faults.enter_context(patch.object(rig.device, 'ssh', side_effect=interrupt_release))
                    rig.record_finish(handle, '16', keep=True, analyze=False)
                folder = Path(rig.out, '16')
                src = json.loads(next(folder.glob('*-source.json')).read_text())
                local = folder / src['local']
                self.assertEqual(local.read_bytes(), original.read_bytes())
                device = Path(src['remote'])
                self.assertEqual(device.exists(), fault != 'after-release')
                restarted = driver.Rig('offline.invalid', rig.out)
                saved = local.with_suffix('.saved')
                local.rename(saved)
                shutil.copyfile(saved, local)
                with self.assertRaises(FileExistsError):
                    reverb_raw.archive(restarted, src, '16')
                self.assertEqual(device.exists(), fault != 'after-release')
                self.assertEqual(local.read_bytes(), original.read_bytes())
                local.unlink()
                saved.rename(local)
                for _ in range(2):
                    self.assertEqual(reverb_raw.archive(restarted, src, '16'), str(local))
                    self.assertFalse(device.exists())
                    self.assertEqual(local.read_bytes(), original.read_bytes())

    def test_fresh_recovery_after_device_files_unlink_and_directory_remains(self):
        for leg in ('rt-normal', 'rt-toggles'):
            for fault in ('nonempty', 'interrupted'):
                with self.subTest(leg=leg, fault=fault), ExitStack() as stack:
                    rig, original = self.rig_fixture(stack)
                    handle = rig.record_start(10, leg, raw_capture=dict(id='c'*32))
                    self.addCleanup(handle['process'].stdout.close)
                    rig.device.fetch = shutil.copyfile
                    self.assertEqual(handle['process'].wait(timeout=5), 0)
                    remote_dir = Path(handle['remote']).parent
                    if fault == 'nonempty':
                        marker = driver.new_evidence(remote_dir / 'unrelated')
                        marker.write_bytes(b'keep me')
                    else:
                        # Interrupt the actual release shell after rm and before rmdir.
                        ssh = rig.device.ssh
                        def interrupt(command):
                            return ssh(command.replace('&& rmdir -- ', '&& kill -TERM $$ && rmdir -- '))
                        stack.enter_context(patch.object(rig.device, 'ssh', side_effect=interrupt))
                    with self.assertRaises(driver.norns.RigError):
                        rig.record_finish(handle, '16', keep=True, analyze=False)
                    self.assertEqual(sorted(p.name for p in remote_dir.iterdir()),
                                     ['unrelated'] if fault == 'nonempty' else [])
                    directory = Path(rig.out, '16')
                    registration = next(directory.glob('*-source.json'))
                    for _ in range(2):
                        src = json.loads(registration.read_text())
                        restarted = driver.Rig('offline.invalid', rig.out)
                        saved = Path(reverb_raw.archive(restarted, src, '16'))
                        self.assertTrue(saved.samefile(directory / src['local_owner']))
                        self.assertEqual(saved.read_bytes(), original.read_bytes())
                        self.assertTrue(src['release_directory_remaining'])
                    if fault == 'nonempty':
                        self.assertEqual(marker.read_bytes(), b'keep me')
                    self.assertTrue(remote_dir.is_dir())

    def test_remaining_directory_needs_unoccupied_device_names_and_verified_local_evidence(self):
        with ExitStack() as stack:
            rig, original = self.rig_fixture(stack)
            h = rig.record_start(10, 'rt-normal', raw_capture=dict(id='d'*32))
            self.addCleanup(h['process'].stdout.close)
            rig.device.fetch = shutil.copyfile
            folder = Path(h['remote']).parent
            foreign = driver.new_evidence(folder / 'foreign')
            foreign.write_bytes(b'foreign')
            with self.assertRaises(driver.norns.RigError):
                rig.record_finish(h, '16', keep=True, analyze=False)
            directory = Path(rig.out, '16')
            source = json.loads(next(directory.glob('*-source.json')).read_text())
            local, witness = [directory / source[k] for k in ('local', 'local_owner')]
            closed = next(directory.glob('*-closed.json'))
            def recover():
                return reverb_raw.archive(driver.Rig('offline.invalid', rig.out), source, '16')
            for entry in (source['remote'], source['owner'], source['owner']+'.exit', source['owner']+'.exit.part'):
                path = Path(entry)
                for symlink in (False, True):
                    if symlink:
                        path.symlink_to(folder / 'missing')
                    else:
                        driver.new_evidence(path).write_bytes(b'foreign')
                    with self.assertRaises(driver.norns.RigError):
                        recover()
                    self.assertTrue(os.path.lexists(path))
                    path.unlink()
            witness.rename(witness.with_suffix('.saved'))
            with self.assertRaises((ValueError, OSError, driver.norns.RigError)):
                recover()
            witness.with_suffix('.saved').rename(witness)
            local.rename(local.with_suffix('.saved'))
            shutil.copyfile(witness, local)
            with self.assertRaises(FileExistsError):
                recover()
            local.unlink()
            local.with_suffix('.saved').rename(local)
            closed.rename(closed.with_suffix('.saved'))
            with self.assertRaises((OSError, ValueError)):
                recover()
            closed.symlink_to(closed.with_suffix('.saved'))
            with self.assertRaises(OSError):
                recover()
            closed.unlink()
            original_close = json.loads(closed.with_suffix('.saved').read_text())
            for changed in (dict(target='wrong'), dict(sha256='0'*64), dict(size=0), dict(returncode=None)):
                driver.new_evidence(closed).write_text(json.dumps(dict(original_close, **changed)))
                with self.assertRaises(ValueError):
                    recover()
                closed.unlink()
            closed.with_suffix('.saved').rename(closed)
            self.assertEqual(Path(recover()).read_bytes(), original.read_bytes())
            # Keep both names on the original inode while damaging its contents.
            with local.open('r+b') as wav:
                wav.write(b'X')
            with self.assertRaises(ValueError):
                recover()
            self.assertEqual(foreign.read_bytes(), b'foreign')

    def test_owned_close_file_cannot_claim_its_device_files_were_released(self):
        for leg in ('rt-normal', 'rt-toggles'):
            with self.subTest(leg=leg), ExitStack() as stack:
                rig, original = self.rig_fixture(stack)
                handle = rig.record_start(10, leg, raw_capture=dict(id='e'*32))
                self.addCleanup(handle['process'].stdout.close)
                rig.device.fetch = shutil.copyfile
                ssh = rig.device.ssh
                def stop_before_release(command):
                    if '&& rmdir --' in command:
                        raise OSError('interrupted before unlink')
                    return ssh(command)
                with patch.object(rig.device, 'ssh', side_effect=stop_before_release), \
                        self.assertRaisesRegex(OSError, 'before unlink'):
                    rig.record_finish(handle, '16', keep=True, analyze=False)
                directory = Path(rig.out, '16')
                registered = json.loads(next(directory.glob('*-source.json')).read_text())
                done = Path(registered['owner'] + '.exit')
                real_close = done.read_bytes()
                for forged in (b'directory-remains', b'released', b'close', b'garbled'):
                    with done.open('r+b') as file:
                        file.seek(0)
                        file.write(forged + b'\n')
                        file.truncate()
                    with self.subTest(forged=forged), self.assertRaises(driver.norns.RigError):
                        reverb_raw.archive(driver.Rig('offline.invalid', rig.out), registered.copy(), '16')
                    self.assertTrue(Path(registered['remote']).samefile(registered['owner']))
                with done.open('r+b') as file:
                    file.write(real_close)
                    file.truncate()
                saved = reverb_raw.archive(driver.Rig('offline.invalid', rig.out), registered, '16')
                self.assertEqual(Path(saved).read_bytes(), original.read_bytes())
                self.assertFalse(Path(registered['remote']).parent.exists())
                self.assertNotIn('release_directory_remaining', registered)

    def test_interrupted_close_receipt_is_repaired_before_device_release(self):
        for legacy_partial in (False, True):
            with self.subTest(legacy_partial=legacy_partial), ExitStack() as stack:
                rig, original = self.rig_fixture(stack)
                capture = dict(id='a'*32, case='1234567890abcdef')
                handle = rig.record_start(10, 'rt-normal', raw_capture=capture)
                self.addCleanup(handle['process'].stdout.close)
                rig.device.fetch = shutil.copyfile
                dump = json.dump
                def cut(value, dest, **kwargs):
                    if isinstance(value, dict) and 'sha256' in value:
                        dest.write('{"returncode":')
                        raise KeyboardInterrupt('close receipt interrupted')
                    return dump(value, dest, **kwargs)
                with patch.object(json, 'dump', side_effect=cut), self.assertRaises(KeyboardInterrupt):
                    rig.record_finish(handle, '16', keep=True, analyze=False)
                self.assertEqual(Path(handle['remote']).read_bytes(), original.read_bytes())
                folder = Path(rig.out, '16')
                closed = folder / ('rt-normal-' + capture['id'] + '-closed.json')
                if legacy_partial:
                    driver.new_evidence(closed).write_bytes(b'{"returncode":')
                else:
                    self.assertFalse(closed.exists())
                source = json.loads(next(folder.glob('*-source.json')).read_text())
                for _ in range(2):
                    restarted = driver.Rig('offline.invalid', rig.out)
                    restarted.device.fetch = shutil.copyfile
                    local = reverb_raw.archive(restarted, source, '16')
                    self.assertEqual(Path(local).read_bytes(), original.read_bytes())
                    self.assertEqual(json.loads(closed.read_bytes())['size'], original.stat().st_size)
                    self.assertFalse(Path(handle['remote']).exists())

    def test_preserves_first_action_exception_when_wait_and_raw_publication_also_fail(self):
        from contextlib import nullcontext
        from unittest.mock import Mock
        import section16
        rig = Mock()
        rig.record_start.return_value = {'process': Mock()}
        rig.record_start.return_value['process'].wait.side_effect = TimeoutError('second error')
        rig.save_json.side_effect = OSError('third error')
        capture = {'id':'a'*32}
        with patch.multiple(section16, play=Mock(), toggle_drive=Mock(), toggle_readbacks=Mock(),
                            run_toggle_sequence=Mock(side_effect=KeyboardInterrupt('first error'))), \
             patch.object(section16.time, 'sleep'), patch.object(section16.toggle_frames, 'observe',
                                                                  return_value=nullcontext('private:frames')):
            with self.assertRaisesRegex(KeyboardInterrupt, 'first error'):
                section16.toggle_tail_take(rig, {}, capture, 'released', 'rt-toggles', 12)
        self.assertEqual(capture['wait_error'], 'second error')
        self.assertEqual(capture['error'], 'first error')
