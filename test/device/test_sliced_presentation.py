"""Stock playback unions, active source attribution and physical frame timing (#1744)."""
import copy
import hashlib
import unittest
from types import SimpleNamespace
import sliced_link_time as timing

NONCE = "0123456789abcdfe" * 2
NAME = "strata_" + NONCE[:16]


def graph():
    ports = {}
    for lane in range(2):
        sc, cin, cout, sink, probe = (f"SuperCollider:out_{lane+1}", f"crone:input_{lane+5}",
                                      f"crone:output_{lane+1}", f"system:playback_{lane+1}",
                                      f"{NAME}:probe_{lane+1}")
        ports.update({sc: [2, 0, 384, [cin], 0, 128], cin: [1, 0, 384, [sc, probe], 0, 128],
                      probe: [2, 0, 384, [cin], 0, 0], cout: [2, 384, 384, [sink], 0, 128],
                      sink: [21, 384, 384, [cout], 0, 128]})
    return ports


class PhysicalOutput(unittest.TestCase):
    def test_port_and_client_generations_are_independent_of_optional_pid(self):
        from sliced_presentation import graph_identity
        ports = graph()
        for i, row in enumerate(ports.values(), 1):
            row.append(i)
        snapshot = {"ports": ports, "clients": {"crone": "8589934597", "SuperCollider": "8589934598"},
                    "crone_pid": 0}
        identity = graph_identity(snapshot, NAME)
        swapped = copy.deepcopy(snapshot)
        swapped["ports"]["system:playback_2"][-1] = 10001
        self.assertNotEqual(graph_identity(swapped, NAME), identity)
        for field in ("crone", "SuperCollider"):
            changed = copy.deepcopy(snapshot)
            changed["clients"][field] = None
            with self.assertRaises(ValueError):
                graph_identity(changed, NAME)

    def test_direct_output_range_survives_stock_input_union(self):
        from sliced_presentation import physical_route
        ports = graph()
        for lane, path in enumerate(physical_route(ports, NAME)):
            self.assertEqual(path[0], (f"crone:output_{lane+1}", [2, 384, 384]))
        bad = copy.deepcopy(ports)
        bad[NAME + ":probe_1"][3].append("softcut:input_1")
        with self.assertRaises(ValueError):
            physical_route(bad, NAME)
        bad = copy.deepcopy(ports)
        bad["system:playback_1"][3].append("foreign:output")
        self.assertEqual(physical_route(bad, NAME, channel=1), physical_route(ports, NAME, channel=1))
        with self.assertRaises(ValueError):
            physical_route(bad, NAME)

    def test_stamped_nonce_qualifies_only_the_matching_receiver_and_clean_group_sums(self):
        from sliced_presentation import witness_channel
        rate, period, n = 48000, 128, 48000
        first_frame = (1 << 32) - 8192
        track = SimpleNamespace(first=0, last=n-1, start_frame=first_frame, valid_from=0, period=period)
        table = hashlib.shake_256(bytes.fromhex(NONCE)+b"/presentation/"+bytes([0])).digest(1<<20)
        def code(i):
            f=(first_frame+i)&0xffffffff
            bit=((table[(f>>4)%len(table)]>>(f//2%8))&1)^(f%2)
            return (8 if bit else -8)/32768
        # Full onset, preceded by the silent leading handle. The lag must survive as an observation.
        engine = [0 if i<2000 else ((71*i%3000)+20)/32768 for i in range(n)]
        for lag in (0, 128):
            receiver = [(engine[i-lag] if i>=lag else 0)+code(i) for i in range(n)]
            result = witness_channel(engine,receiver,track,NONCE,0,1000,n-900)
            self.assertEqual(result["source_delay_frames"], lag)
            self.assertEqual(result["probe_delay_frames"], 0)
            foreign = [engine[max(0,i-lag)] for i in range(n)]
            with self.assertRaises(ValueError):
                witness_channel(engine,foreign,track,NONCE,0,1000,n-900)
            receiver[12000:12128] = foreign[12000:12128]
            with self.assertRaises(ValueError):
                witness_channel(engine,receiver,track,NONCE,0,1000,n-900)

    def test_physical_delay_can_change_without_moving_the_score_grid(self):
        from sliced_presentation import witness_channel
        n, period, origin = 16000, 128, 64000
        track = SimpleNamespace(first=0, last=n-1, start_frame=origin, valid_from=0, period=period)
        table = hashlib.shake_256(bytes.fromhex(NONCE) + b"/presentation/" + bytes([1])).digest(1 << 20)
        engine = [((j * 113 % 1799) - 850) / 32768 for j in range(n)]
        marked = []
        for j, sample in enumerate(engine):
            frame = origin + j
            positive = ((table[(frame >> 4) % len(table)] >> ((frame >> 1) & 7)) & 1) ^ (frame & 1)
            marked.append(sample + (8 if positive else -8) / 32768)
        output = [marked[j - (period if j >= 8192 else 0)] for j in range(n)]
        result = witness_channel(engine, output, track, NONCE, 1, 1024, 15360)
        self.assertEqual(result["spans"], [[1024, 8192, 0], [8192, 15360, 128]])
        for lane, nonce in ((0, NONCE), (1, "f" * 32)):
            with self.assertRaises(ValueError):
                witness_channel(engine, output, track, nonce, lane, 1024, 15360)

    def test_ordered_source_grid_keeps_fixed_delay_and_refuses_event_substitution(self):
        from sliced_presentation import source_grid
        grid = [(i, i + 1) for i in range(2048, 12000, 1024)]
        # An actual mixer delay moves the tap's grid earlier. It leaves the
        # final grid, including the possible absolute lateness, untouched.
        fixed = {"engine_minus_probe_frames": 128, "spans": [[128, 15360, 1200]]}
        self.assertEqual(source_grid(fixed, grid, [3000, 6000], [(3500, 3700)]),
                         [(lo-1328, hi-1328) for lo, hi in grid])
        for changed in (
            [[128, 8192, 0], [8192, 12000, 4096], [12000, 15360, 0]],
            [[128, 6128, 0], [6128, 8192, 256], [8192, 15360, 0]],
        ):
            with self.assertRaises(ValueError):
                source_grid({"engine_minus_probe_frames": 0, "spans": changed}, grid,
                            [3000, 6000], [(3500, 3700)])

    def test_fixed_fifo_verifies_every_observable_frame_before_the_score(self):
        from sliced_presentation import witness_channel
        n, period, delay = 20000, 128, 1440
        track = SimpleNamespace(first=0, last=n-1, start_frame=100000, valid_from=0, period=period)
        source = [((i * 101 % 3200) - 1600) / 32768 for i in range(n)]
        table = hashlib.shake_256(bytes.fromhex(NONCE) + b"/presentation/" + bytes([0])).digest(1 << 20)
        def marked(i):
            frame = track.start_frame + i
            bit = ((table[(frame >> 4) % len(table)] >> ((frame >> 1) & 7)) & 1) ^ (frame & 1)
            return (source[i] if i >= 0 else 0) + (8 if bit else -8)/32768
        final = [marked(i-delay) for i in range(n)]
        proof = witness_channel(source, final, track, NONCE, 0, 128, 19072, first_required=8192)
        self.assertEqual((proof["first"], proof["source_delay_frames"]), (delay, delay))
        # A corrupt frame after the source is available invalidates its attribution.
        final[delay+4] += 1/32768
        with self.assertRaises(ValueError):
            witness_channel(source, final, track, NONCE, 0, 128, 19072, first_required=8192)

    def test_engine_registration_survives_only_downstream_identity_changes(self):
        from sliced_presentation import engine_identity
        ports = graph()
        ports[NAME + ":stamp"] = [2, 0, 0, [], 0, 0]
        for i, row in enumerate(ports.values(), 1):
            row.append(i)
        baseline = {"ports": ports, "clients": {"crone": "1000", "SuperCollider": "2100"}}
        identity = engine_identity(baseline, NAME)
        changed = copy.deepcopy(baseline)
        changed["clients"]["crone"] = None
        self.assertEqual(engine_identity(changed, NAME), identity)
        duplicate = copy.deepcopy(baseline)
        duplicate["clients"]["crone"] = duplicate["clients"]["SuperCollider"]
        with self.assertRaises(ValueError):
            engine_identity(duplicate, NAME)
        changed["clients"]["SuperCollider"] = "2101"
        self.assertNotEqual(engine_identity(changed, NAME), identity)
        changed["ports"][NAME + ":stamp"][-1] = changed["ports"]["SuperCollider:out_1"][-1]
        with self.assertRaises(ValueError):
            engine_identity(changed, NAME)
