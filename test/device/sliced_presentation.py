"""Qualify a stereo physical-output tap against Strata and a stamped engine-input challenge."""
from array import array
from bisect import bisect_left
import hashlib

ENGINE = ["SuperCollider:out_1", "SuperCollider:out_2"]
OUTPUT = ["crone:output_1", "crone:output_2"]
CODE_BYTES = 1 << 20  # 349.5 seconds of unique sample positions at 48 kHz per lane
AMPLITUDE = 8  # PCM16 units; successive frames are opposite so the scorer's four-frame mean cancels them


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def _client_id(snapshot, name):
    clients = snapshot["clients"]
    owner = clients[name]
    require(isinstance(owner, str) and owner.isdecimal() and int(owner) > 0, "unidentified JACK client " + name)
    ids = [int(value) for value in clients.values()
           if type(value) is int or isinstance(value, str) and value.isdecimal()]
    require(ids.count(int(owner)) == 1, "ambiguous JACK client " + name)
    return owner


def _port_ids(ports, names):
    ids = [ports[name][6] for name in names]
    all_ids = [row[6] for row in ports.values() if len(row) >= 7]
    require(all(type(value) is int and value > 0 and all_ids.count(value) == 1 for value in ids),
            "ambiguous JACK port identity")
    return ids


def engine_identity(snapshot, helper, channel=None):
    """The directly recorded source and frame stamp have independent JACK IDs."""
    ports = snapshot["ports"]
    names = (ENGINE if channel is None else [ENGINE[channel]]) + [helper + ":stamp"]
    require(all(ports[name][0] & 3 == 2 for name in names), "invalid engine or stamp output")
    return _client_id(snapshot, "SuperCollider"), _port_ids(ports, names)


def graph_identity(snapshot, helper, channel=None):
    """JACK identifies the named registrations independently of Linux service metadata."""
    owners = [_client_id(snapshot, name) for name in ("SuperCollider", "crone")]
    names = []
    for i in (range(2) if channel is None else (channel,)):
        names.extend((ENGINE[i], OUTPUT[i], f"crone:input_{i+5}", f"system:playback_{i+1}", f"{helper}:probe_{i+1}"))
    pid = snapshot["crone_pid"]
    require(type(pid) is int and pid >= 0, "invalid optional JACK crone PID")
    return owners, _port_ids(snapshot["ports"], names), pid


def physical_route(ports, helper, recorder=None, *, attached=True, channel=None):
    """Exclude the recorder sink from the terminal range after verifying both branches."""
    routes = []
    for lane, (engine, output) in enumerate(zip(ENGINE, OUTPUT), 1):
        if channel is not None and channel != lane - 1:
            continue
        target = f"crone:input_{lane+4}"
        sink = f"system:playback_{lane}"
        probe = f"{helper}:probe_{lane}"
        source_ports = [engine, output, probe]
        for name in (*source_ports, target, sink):
            row = ports[name]
            require(len(row) >= 6 and 0 <= row[1] <= row[2] and 0 <= row[4] <= row[5],
                    "invalid JACK port latency or missing capture range")
        require(ports[sink][0] & 23 == 21 and ports[sink][3] == [output],
                "terminal playback input does not exclusively receive crone output")
        require(ports[target][0] & 3 == 1 and set(ports[target][3]) == ({engine, probe} if attached else {engine}),
                "engine or challenge wired to wrong crone input")
        for name, destination in zip(source_ports, [target, sink, target]):
            flags, low, high, peers = ports[name][:4]
            require(flags & 3 == 2, "expected JACK output port")
            expected = {destination} if name != probe or attached else set()
            physical = {p for p in peers if not (recorder and p.startswith(recorder + ":"))}
            require(physical == expected and (name != probe or set(peers) == expected),
                    "unexpected playback branch or challenge connection")
            if peers:
                require([low, high] == [min(ports[p][1] for p in peers), max(ports[p][2] for p in peers)],
                        "producer latency disagrees with its downstream inputs")
        # Changes to either range can invalidate timing. Adding jack_rec can
        # legitimately lower an output's exported minimum to zero.
        routes.append([(output, [ports[output][0], *ports[sink][1:3]]),
                       (target, ports[target][0]), (sink, ports[sink][:3])])
    return routes


def codebook(nonce, lane):
    return hashlib.shake_256(bytes.fromhex(nonce) + b"/presentation/" + bytes([lane])).digest(CODE_BYTES)


def _samples(values):
    pcm = array("h")
    for value in values:
        sample = value * 32768
        if not -32768 < sample < 32767 or int(sample) != sample:
            raise ValueError("clipped or non-PCM16 physical take")
        pcm.append(int(sample))
    return pcm


def _candidate(engine, output, pilot, edge, start, stop, period, absolute, valid_from, first_required):
    # Both feeds meet at one input. A feedback edge in JACK's graph can
    # deliver one producer one callback later than the independent observer.
    # Common mixer delay is measured from the coded PCM; it is not prescribed.
    begin = valid_from + max(0, edge)
    end = min(len(engine), len(engine) + edge)
    predicted = array("h")
    for j in range(begin, end):
        value = engine[j-edge] + pilot[j]
        if not -32768 < value < 32767:
            return None
        predicted.append(value)
    stream = predicted.tobytes()
    raw = output.tobytes()
    spans = []
    pos = start
    search_step = period
    while pos < stop:
        limit = min(pos+period, stop)
        observed = raw[2*pos:2*limit]
        lag = spans[-1][2] if spans else 0
        offset = pos-lag-begin
        if offset < 0 or not stream.startswith(observed, 2*offset):
            # Only past input can explain a displayed event. The random
            # challenge distinguishes repeated musical bars, even in silence.
            last = min(end, limit, limit+edge) - begin
            found = stream.find(observed, 0, 2*last)
            if found < 0 or found % 2 or stream.find(observed, found+1, 2*last) >= 0:
                if not spans and pos < first_required:
                    pos = min(first_required, pos + search_step)
                    search_step *= 2
                    continue
                return None
            lag = pos - begin - found//2
        if lag < 0 or lag+edge < 0:
            return None
        # At the original WAV group origin the physical samples must give
        # exactly what the scorer would receive without the challenge.
        first = pos
        if not spans:
            # The FIFO may contain samples from before jack_rec started.
            # Once the first full block identifies its delay, verify backwards
            # through every available complete group at that delay.
            first = (max(start, begin + lag) + 3) // 4 * 4
            if first > first_required or not stream.startswith(raw[2*first:2*pos], 2*(first-lag-begin)):
                return None
        if (absolute+first-lag) % 2 or (limit-first) % 4:
            return None
        if not spans or spans[-1][2] != lag:
            spans.append([first, limit, lag])
        else:
            spans[-1][1] = limit
        pos = limit
    return spans


def witness_channel(source, presented, track, nonce, lane, first, stop, *, first_required=None):
    """Authenticate every four-frame scoring group, retaining all actual physical offsets."""
    require(len(source) == len(presented) and track.period % 4 == 0 and
            track.valid_from <= first < stop <= track.last+1,
            "physical witness outside the stable stamped recording")
    start = (first+3)//4*4
    stop = stop//4*4
    first_required = start if first_required is None else first_required // 4 * 4
    require(start <= first_required <= stop - 2 * track.period, "invalid required witness coverage")
    require(stop-start >= 2*track.period, "insufficient witnessed PCM")
    engine, output = _samples(source), _samples(presented)
    table = codebook(nonce, lane)
    pilot = array("b")
    absolute = track.start_frame - track.first
    for i in range(len(engine)):
        frame = absolute + i
        positive = (table[(frame >> 4) & (CODE_BYTES-1)] >> ((frame >> 1) & 7)) & 1
        pilot.append(AMPLITUDE if positive ^ (frame & 1) else -AMPLITUDE)
    matches = []
    for edge in (0, track.period, -track.period):
        spans = _candidate(engine, output, pilot, edge, start, stop, track.period, absolute,
                           track.valid_from, first_required)
        if spans:
            matches.append((edge, spans))
    require(len(matches) == 1, "unverified or ambiguous engine-to-physical transfer")
    edge, spans = matches[0]
    return {"first": spans[0][0], "stop": stop, "probe_delay_frames": spans[0][2],
            "source_delay_frames": spans[0][2]+edge, "engine_minus_probe_frames": edge,
            "spans": spans}

def source_grid(proof, grid, attacks, tails):
    """Follow every original source tag once, in order, across observed delay changes."""
    edge = proof["engine_minus_probe_frames"]
    spans = [(start, stop, lag + edge) for start, stop, lag in proof["spans"]]
    markers = sorted([*attacks, *(start for start, _ in tails), *(end for _, end in tails)])
    shortest_step = min(b[0] - a[1] for a, b in zip(grid, grid[1:]))
    seen = []
    origin = furthest = spans[0][0] - spans[0][2]
    for start, stop, delay in spans:
        first, last = start - delay, stop - delay
        require(abs(first - furthest) < shortest_step, "physical transfer skips or repeats a source step")
        seen.extend(markers[bisect_left(markers, first):bisect_left(markers, last)])
        furthest = max(furthest, last)
    require(seen == markers[bisect_left(markers, origin):bisect_left(markers, furthest)],
            "physical transfer skips, repeats or reorders an original engine tag")
    # Invert the measured transport only for the engine's pitch and tag
    # windows. The physical scorer keeps the original unshifted grid.
    result = []
    for low, high in grid:
        intervals = [(max(low, start) - delay, min(high, stop) - delay)
                     for start, stop, delay in spans if start <= high and low < stop]
        require(intervals, "engine window outside witnessed transfer")
        result.append((min(lo for lo, _ in intervals), max(hi for _, hi in intervals)))
    return result
