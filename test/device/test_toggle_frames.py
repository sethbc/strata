import copy
import unittest


class ToggleFrames(unittest.TestCase):
    def fixture(self, release=True):
        # One 10 ms JACK period. Device frame 8192 is stereo WAV frame zero.
        tag = '1234567890abcdef1234567890abcdef'
        rate, period = 48000, 480
        origin = 8192
        frames = (12 if release else 10) * rate
        marker = {"id": tag, "blocks": [[n, origin + n] for n in range(0, frames, period)]}
        nodes = [1111, 2222]
        events = {"frozen": [], "gate": []}
        for t in range(0, frames, period):
            index = min(10, max(0, (t - 3 * rate) // 9600 + 1))
            events["frozen"].append([origin + t, origin + t + 12, index % 2 if release else 0])
            stop = 220800 if release else 192000
            if t <= stop:
                events["gate"].append([origin + t, origin + t + 12, int(t < stop)])
        return {"id": tag, "timing_method": "JACK frame marker", "rate": rate, "frames": frames, "server_nodes": nodes, "fdn_after": nodes[1],
                "frame_clock": {"marker": marker, "record": {"id": tag, "nodes": nodes,
                                "period": period, "rate": rate, "xruns": 0, "observations": events}}}

    def test_independent_stop_and_applied_release_are_bracketed_on_the_stereo_recording(self):
        import section16
        import judge
        capture = self.fixture()
        self.assertTrue(hasattr(section16, 'toggle_frames'), "no recorder-frame anchor in the collector")
        bounds = section16.toggle_frames.event_frames(capture, 'released')
        self.assertLessEqual(bounds['stop'][0], 220800)
        self.assertGreaterEqual(bounds['stop'][1], 220800)
        self.assertLessEqual(bounds['release'][0], 230400)
        self.assertGreaterEqual(bounds['release'][1], 230400)
        self.assertLess(bounds['stop'][1], bounds['release'][0])
        self.assertEqual(section16.toggle_frames.fall_placement(4.65, 48000, bounds), 'after stop, before release')
        self.assertEqual(section16.toggle_frames.fall_placement(4.79, 48000, bounds), 'overlaps release interval')
        self.assertEqual(section16.toggle_frames.fall_placement(4.85, 48000, bounds), 'after release')
        self.assertEqual(set(section16.toggle_frames.event_frames(self.fixture(False), 'reference')), {'stop'})

    def test_missing_stale_or_discontinuous_frame_or_server_receipt_never_places_an_event(self):
        import section16
        self.assertTrue(hasattr(section16, 'toggle_frames'), "no recorder-frame anchor in the collector")
        for fault in ('marker_id', 'record_id', 'missing_block', 'drifting_clock', 'wrong_node', 'underrun',
                      'node_type', 'rate_type', 'no_stop', 'wrong_ninth', 'late_stop', 'missing_reference', 'replaced_return', 'clock_error'):
            with self.subTest(fault=fault):
                c = self.fixture(); marker, record = c['frame_clock'].values()
                if fault == 'marker_id': marker['id'] = '0' * 32
                if fault == 'record_id': record['id'] = '0' * 32
                if fault == 'missing_block': marker['blocks'].pop(215)
                if fault == 'drifting_clock': marker['blocks'][200][1] += 10
                if fault == 'wrong_node': record['nodes'] = [4444,2222]
                if fault == 'node_type': record['nodes'] = [1111.,2222.]
                if fault == 'rate_type': record['rate'] = 48000.
                if fault == 'underrun': record['xruns'] = 1
                if fault == 'replaced_return': c['fdn_after'] = 3333
                if fault == 'clock_error': c['frame_clock']['error'] = 'truncated origin receipt'
                if fault == 'no_stop': record['observations']['gate'].pop()
                if fault == 'wrong_ninth':
                    for row in record['observations']['frozen']:
                        if row[0] >= 8192 + 220800: row[2] = 0
                if fault == 'late_stop':
                    for row in record['observations']['gate']: row[0] += 20000; row[1] += 20000
                if fault == 'missing_reference': del c['frame_clock']['marker']
                self.assertIsNone(section16.toggle_frames.event_frames(c, 'released'))

    def test_full_observation_order_includes_frames_outside_the_recording(self):
        import toggle_frames as frames
        for released in (False, True):
            leg = 'released' if released else 'reference'
            capture = self.fixture(released)
            origin = frames.recorded_origin(capture)
            end = origin + capture['frames']
            bounds = frames.event_frames(capture, leg)
            self.assertIsNotNone(bounds)
            for control in ('gate', 'frozen'):
                with self.subTest(leg=leg, control=control):
                    marked = copy.deepcopy(capture)
                    rows = marked['frame_clock']['record']['observations'][control]
                    # Legitimate pre/post observations have different states.
                    rows.insert(0, [origin - 500, origin - 490, 1 - rows[0][2]])
                    rows.append([end + 500, end + 510, 1 - rows[-1][2]])
                    self.assertEqual(frames.event_frames(marked, leg), bounds)
                    rows.append([end + 509, end + 520, 1])  # overlaps the previous off-WAV reply
                    self.assertIsNone(frames.event_frames(marked, leg))
                    rows.pop()
                    rows.insert(len(rows) // 2, [end + 200, end + 210, 1])
                    self.assertIsNone(frames.event_frames(marked, leg))

    def test_ordinary_frozen_observations_cover_the_stop(self):
        import section16
        c = self.fixture(False)
        c['frame_clock']['record']['observations']['frozen'] = c['frame_clock']['record']['observations']['frozen'][5:6]
        self.assertIsNone(section16.toggle_frames.event_frames(c, 'reference'))

    def test_stereo_recording_contains_its_own_frame_origin_even_after_late_port_connection(self):
        import section16
        self.assertTrue(hasattr(section16, 'toggle_frames'), "no marker channel decoder")
        tag = '1234567890abcdef1234567890abcdef'
        period = 64
        def packet(frame, token):
            return [-0.75] + [(.125 + b / 512) for b in bytes.fromhex(token) + frame.to_bytes(4, 'big')]
        data = [0.] * 640
        for i in range(72, len(data) - 20, period):
            data[i:i + 21] = packet(3000 + i, tag)
        decoded = section16.toggle_frames.marker_blocks(data, tag)
        self.assertEqual(decoded['blocks'][0], [72, 3072])
        self.assertEqual(decoded['id'], tag)
        self.assertIsNone(section16.toggle_frames.marker_blocks(data, 'a' * 32))
        data[72 + 64:72 + 64 + 21] = packet(3136, 'a' * 32)
        self.assertIsNone(section16.toggle_frames.marker_blocks(data, tag))

    def test_normal_16_3_replay_separates_early_overlapping_and_post_release_falls(self):
        import judge, rejudge, section16
        from tests import Section16Remaining
        fixture = Section16Remaining()
        case = fixture.transitions()
        toggles = case['toggles']
        toggles['console_token'] = 'take-case'
        for leg, wav, seconds, fall in (('released', 'rt-toggles.wav', 12, 4.65),
                                        ('reference', 'rt-normal.wav', 10, 4.25)):
            c = self.fixture(leg == 'released')
            if leg == 'reference':
                c['id'] = c['frame_clock']['marker']['id'] = c['frame_clock']['record']['id'] = 'a' * 32
            settings = {"size": .8, "damp": .5, "frozen": 0, "shimmer": 0}
            c.update(wav=wav, case=toggles['console_token'], returncode=0, action_s=[13,15.6],
                     recorder_s=[10,10+seconds+.5], applied={"frozen":0,"stopped":1},
                     before=dict(settings, playing=1), after=dict(settings, stopped=1),
                     drive_before=fixture.toggle_drive_reading(True), drive_after=fixture.toggle_drive_reading(False))
            toggles[leg + '_capture'] = c
            # A complete, stock-failing low tail with a late 100 ms re-entry.
            def samples(start):
                return [.1 * (1 if i < int(start*100) else .001 if not 700 <= i < 710 else .02)
                        for i in range(seconds*100) for _ in range(480)]
            readings = section16.stereo_tails([samples(fall), samples(5.0)],48000)
            toggles[leg + '_channels'] = [dict(row, channel=i, capture=c['id']) for i,row in enumerate(readings)]
        evaluate = next(rule for key, _, rule in rejudge.ENTRIES if key == '16.3')
        verdict, result = evaluate(None,case)
        self.assertEqual(verdict,judge.FAILED)
        self.assertIn('released left fall after stop, before release',result)
        self.assertIn('matched right:',result)
        self.assertNotIn('matched left:',result)
        self.assertIn('ninth stop',result)
        self.assertIn('tenth release',result)
        # Only the reference's acquisition order changes. The independently
        # measurable rebound must survive loss of its timing comparison.
        broken = copy.deepcopy(case)
        clock = broken['toggles']['reference_capture']['frame_clock']['record']
        rows = clock['observations']['frozen']
        rows.insert(len(rows) // 2, [1000000, 1000012, 1])
        status, report = evaluate(None, broken)
        self.assertEqual(status, judge.FAILED)
        self.assertIn('reference frame timing unverified', report)
        self.assertIn('reference right: WAV fall', report)
        self.assertIn('tenth release at WAV frames', report)
        self.assertNotIn('ordinary stop at WAV frames', report)
        self.assertNotIn('matched right:', report)
        for fault in ('case', 'failed', 'leg', 'domain', 'duplicate', 'trace', 'missing_toggles', 'different_epoch'):
            broken = copy.deepcopy(case)
            observations = broken['toggles']
            c = observations['released_capture']
            if fault == 'case': c['case'] = 'foreign'
            if fault == 'failed': c['returncode'] = 1
            if fault == 'different_epoch': c['action_s'] = [12,12.5]
            if fault == 'leg': c['wav'] = 'rt-normal.wav'
            if fault == 'domain': c['timing_method'] = 'other clock'
            if fault == 'duplicate': observations['reference_capture']['id'] = c['id']
            if fault == 'trace': observations['released_channels'][0]['capture'] = 'another take'
            if fault == 'missing_toggles': del observations['events']
            status, report = evaluate(None, broken)
            with self.subTest(fault=fault):
                self.assertEqual(status, judge.FAILED)
                self.assertNotIn('released left fall after stop', report)
                if fault == 'trace':
                    self.assertIn('released right fall after release', report)
                    self.assertIn('ninth stop at WAV frames', report)
                else:
                    self.assertNotIn('ninth stop at WAV frames', report)
        c=toggles['released_capture']
        c['frame_clock']['marker']['id'] = 'b' * 32
        c['action_s'][1]=14.8  # even a permissive host estimate cannot certify this marked take
        verdict,result=evaluate(None,case)
        self.assertEqual(verdict,judge.FAILED)
        self.assertNotIn('matched right:',result)
        self.assertIn('frame timing unverified',result)
        del c['frame_clock']
        self.assertNotIn('matched right:',evaluate(None,case)[1])

    def test_reads_node_and_control_from_the_addressed_server_and_rejects_another_reply(self):
        import importlib.util, socket, struct, threading
        self.assertIsNotNone(importlib.util.find_spec("toggle_frame_probe"), "device observer missing")
        import toggle_frame_probe as probe
        def osc(s):
            raw = s.encode() + b'\0'
            return raw + b'\0' * (-len(raw) % 4)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
            server.bind(('127.0.0.1',0))
            def serve():
                for node in (1501,1502):
                    data, peer = server.recvfrom(512)
                    if data == osc('/s_get')+osc(',is')+struct.pack('>i',1501)+osc('frozen'):
                        server.sendto(osc('/n_set')+osc(',isf')+struct.pack('>i',node)+osc('frozen')+struct.pack('>f',0), peer)
            worker = threading.Thread(target=serve,daemon=True); worker.start()
            with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as client:
                client.connect(server.getsockname()); client.settimeout(.3)
                self.assertEqual(probe.read_control(client,1501,'frozen'),0)
                with self.assertRaises(ValueError):
                    probe.read_control(client,1501,'frozen')
            worker.join(1)

    def test_normal_take_puts_only_the_private_clock_on_the_third_port(self):
        from contextlib import contextmanager
        from unittest.mock import Mock, patch
        import section16
        c = self.fixture(False)
        rig = Mock()
        rig.record_start.return_value = {'process': Mock()}
        rig.record_start.return_value['process'].wait.return_value = 0
        recorded = [[], [], []]
        @contextmanager
        def observe(rig, capture):
            yield 'private:frames'
        with patch.object(section16.toggle_frames, 'observe', observe, create=True), \
             patch.object(section16, 'finish_toggle_channels', return_value=(48000,recorded,{}),create=True), \
             patch.multiple(section16, play=Mock(),stop=Mock(),toggle_readbacks=Mock(),toggle_drive=Mock(),
                            time=Mock(),stereo_tails=Mock(return_value=[]),finish_channels=Mock(return_value=(48000,recorded,{}))):
            out = {}
            section16.toggle_tail_take(rig,out,c,'reference','rt-normal',10)
            self.assertEqual(rig.record_start.call_args.kwargs.get('ports'),
                             ['SuperCollider:out_1','SuperCollider:out_2','private:frames'])
            self.assertEqual(len(section16.stereo_tails.call_args.args[0]),2)

    def test_failed_probe_upload_cleans_private_directory_and_the_stock_take_can_run(self):
        from unittest.mock import Mock
        import toggle_frames
        rig = Mock()
        rig.device.sc_value.return_value = '57110 31 32 strataSaw strataReverbFDN'
        rig.device.send.side_effect = OSError('could not upload helper')
        commands = []
        def ssh(command):
            commands.append(command)
            if 'touch stop' in command:
                raise OSError('no observer was launched')
            return ''
        rig.device.ssh.side_effect = ssh
        capture = {'id':'f' * 32}
        with toggle_frames.observe(rig,capture) as port:
            self.assertIsNone(port)
        self.assertIn('could not upload helper', capture['frame_clock']['error'])
        self.assertTrue(any('rmdir' in command for command in commands))
        self.assertFalse(any('touch stop' in command for command in commands))

    def test_setup_interrupt_stops_launched_observer_and_transfer_timeout_falls_back_to_stereo(self):
        import subprocess
        from unittest.mock import Mock
        import toggle_frames
        for interruption in ('ready interrupted', 'transfer timeout'):
            rig = Mock()
            rig.device.sc_value.return_value = '57110 31 32 strataSaw strataReverbFDN'
            commands = []
            def ssh(command):
                commands.append(command)
                if 'test -s stream' in command:
                    raise KeyboardInterrupt()
                return '{}'
            rig.device.ssh.side_effect = ssh
            c = {'id':'a' * 32}
            if interruption == 'transfer timeout':
                rig.device.send.side_effect = subprocess.TimeoutExpired('rsync',1)
                with toggle_frames.observe(rig,c) as port: self.assertIsNone(port)
                self.assertIn('timed out', c['frame_clock']['error'])
            else:
                with self.assertRaises(KeyboardInterrupt):
                    with toggle_frames.observe(rig,c): self.fail('interrupt was lost')
                self.assertTrue(any('touch stop' in command for command in commands))
            self.assertTrue(any('rmdir' in command for command in commands))

    def test_real_observer_preserves_the_first_error_and_each_cleanup_receipt(self):
        from unittest.mock import Mock
        import toggle_frames
        action_error = OSError('toggle failed')
        endpoint_error = KeyboardInterrupt('endpoint interrupted')
        exit_error = SystemExit(129)
        original_interrupt = KeyboardInterrupt('first interrupt')
        cases = (
            (None, None, None, None),
            (action_error, None, None, action_error),
            (action_error, endpoint_error, None, action_error),
            (original_interrupt, None, exit_error, original_interrupt),
            (action_error, endpoint_error, exit_error, action_error),
            (None, endpoint_error, exit_error, endpoint_error),
            (None, None, exit_error, exit_error),
            (None, OSError('endpoint unavailable'), None, None),
        )
        for action, endpoint, retirement, expected in cases:
            with self.subTest(action=action, endpoint=endpoint, retirement=retirement):
                capture = {'id': 'a' * 32}
                rig = Mock()
                rig.device.sc_value.side_effect = ['57110 31 32 strataSaw strataReverbFDN', endpoint or '32']
                seen = []
                def ssh(command):
                    seen.append(command)
                    if 'sed -n' in command:
                        return 'strata16-' + 'a' * 16 + ':frames'
                    if 'touch stop' in command:
                        if retirement is not None:
                            raise retirement
                        return '{"observations":{"gate":[[21,22,0]]}}'
                    return ''
                rig.device.ssh.side_effect = ssh
                raised = None
                try:
                    with toggle_frames.observe(rig, capture) as port:
                        self.assertTrue(port)
                        capture['returncode'] = 0
                        if action is not None:
                            raise action
                except BaseException as error:
                    raised = error
                self.assertIs(raised, expected)
                clock = capture['frame_clock']
                self.assertEqual(capture['returncode'], 0)
                self.assertTrue(any('touch stop' in command for command in seen))
                self.assertEqual(any('rmdir' in command for command in seen), retirement is None)
                if endpoint is None:
                    self.assertEqual(capture['fdn_after'], 32)
                else:
                    self.assertNotIn('fdn_after', capture)
                    self.assertIn(str(endpoint), clock['fdn_after_error'])
                    self.assertIn(type(endpoint).__name__, clock['fdn_after_error'])
                if retirement is None:
                    self.assertEqual(clock['record']['observations']['gate'], [[21,22,0]])
                    self.assertNotIn('recovery_folder', clock)
                else:
                    self.assertIn(str(retirement), clock['cleanup_error'])
                    self.assertIn(type(retirement).__name__, clock['cleanup_error'])
                    self.assertTrue(clock['recovery_folder'].endswith(capture['id']))
