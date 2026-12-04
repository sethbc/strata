"""Device-side peer for the virtual MIDI proof. Only the trial's own ALSA client is modified."""
import argparse
import ctypes as C
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import time


NS = 1_000_000_000
CASES = ("in_off", "in_on", "out_off", "out_on", "w0", "w1", "w7")
READ, WRITE, SUBS_READ, SUBS_WRITE, NO_EXPORT = 1, 2, 32, 64, 128
DUPLEX_CAPS = READ | WRITE | SUBS_READ | SUBS_WRITE
MIDI_APPLICATION = 2 | (1 << 20)
QUEUE_DIRECT, SUBSCRIBERS, UNKNOWN = 253, 254, 253
MAX_CAPTURE = 4096
RIG_ROOT = Path.home() / "dust/audio/strata/rig"


class Address(C.Structure):
    _fields_ = [("client", C.c_ubyte), ("port", C.c_ubyte)]

    def __str__(self):
        return "%d:%d" % (self.client, self.port)


class Event(C.Structure):
    # Fixed, MIDI 1.0 snd_seq_event_t. The codec owns the event's data union.
    _fields_ = [("type", C.c_ubyte), ("flags", C.c_ubyte), ("tag", C.c_ubyte),
                ("queue", C.c_ubyte), ("time", C.c_uint32 * 2), ("source", Address),
                ("dest", Address), ("data", C.c_uint32 * 3)]


def api():
    """Bind the libasound symbols without opening a device."""
    lib = C.CDLL("libasound.so.2")
    ptr, integer, string = C.c_void_p, C.c_int, C.c_char_p
    ptrptr, eventptr = C.POINTER(ptr), C.POINTER(Event)
    def bind(name, result, *args):
        func = getattr(lib, "snd_" + name)
        func.argtypes, func.restype = args, result

    bind("seq_open", integer, ptrptr, string, integer, integer)
    bind("seq_close", integer, ptr)
    bind("seq_client_id", integer, ptr)
    bind("seq_set_client_name", integer, ptr, string)
    bind("seq_create_simple_port", integer, ptr, string, C.c_uint, C.c_uint)
    for direction in ("to", "from"):
        bind("seq_connect_" + direction, integer, ptr, integer, integer, integer)
    for record in ("client_info", "port_info", "query_subscribe"):
        bind("seq_" + record + "_sizeof", C.c_size_t)
        bind("seq_" + record + "_set_client", None, ptr, integer)
    for record in ("port_info", "query_subscribe"):
        bind("seq_" + record + "_set_port", None, ptr, integer)
    for kind in ("client", "port"):
        bind("seq_query_next_" + kind, integer, ptr, ptr)
        bind("seq_" + kind + "_info_get_name", string, ptr)
        bind("seq_" + kind + "_info_get_" + kind, integer, ptr)
    bind("seq_client_info_get_pid", integer, ptr)
    bind("seq_get_any_client_info", integer, ptr, integer, ptr)
    bind("seq_client_info_get_event_lost", integer, ptr)
    bind("seq_port_info_get_capability", C.c_uint, ptr)
    bind("seq_query_subscribe_set_type", None, ptr, integer)
    bind("seq_query_subscribe_set_index", None, ptr, integer)
    bind("seq_query_port_subscribers", integer, ptr, ptr)
    bind("seq_query_subscribe_get_addr", C.POINTER(Address), ptr)
    bind("seq_event_output_direct", integer, ptr, eventptr)
    bind("seq_event_input", integer, ptr, C.POINTER(eventptr))
    bind("midi_event_new", integer, C.c_size_t, ptrptr)
    bind("midi_event_free", None, ptr)
    bind("midi_event_no_status", None, ptr, integer)
    bind("midi_event_reset_encode", None, ptr)
    bind("midi_event_encode", C.c_long, ptr, C.POINTER(C.c_ubyte), C.c_long, eventptr)
    bind("midi_event_decode", C.c_long, ptr, C.POINTER(C.c_ubyte), C.c_long, eventptr)
    bind("strerror", string, integer)
    return lib


def checked(lib, result, action):
    if result < 0:
        raise OSError(-result, "%s: %s" % (action, lib.snd_strerror(result).decode()))
    return result


class Codec:
    def __init__(self, lib):
        self.lib = lib
        self.handle = C.c_void_p()

    def __enter__(self):
        checked(self.lib, self.lib.snd_midi_event_new(1024, C.byref(self.handle)), "create MIDI codec")
        self.lib.snd_midi_event_no_status(self.handle, 1)  # include each message's status byte
        return self

    def __exit__(self, *exc):
        self.lib.snd_midi_event_free(self.handle)

    def encode(self, raw):
        event = Event()
        data = (C.c_ubyte * len(raw))(*raw)
        self.lib.snd_midi_event_reset_encode(self.handle)
        size = self.lib.snd_midi_event_encode(self.handle, data, len(raw), C.byref(event))
        if size != len(raw) or event.type == 255:
            raise ValueError("incomplete MIDI message: %r" % raw)
        return event

    def decode(self, event):
        data = (C.c_ubyte * 1024)()
        size = checked(self.lib, self.lib.snd_midi_event_decode(self.handle, data, len(data), event),
                       "decode captured MIDI")
        if not size:
            raise ValueError("no MIDI bytes for received event %d" % event.contents.type)
        return list(data[:size])


def executable(pid):
    try:
        return os.readlink("/proc/%d/exe" % pid) if pid > 0 else None
    except (FileNotFoundError, PermissionError):
        return None


def choose_target(ports, read_exe=executable, *, norns_home=None):
    # norns-main.service runs ws-wrapper with this child executable. Its
    # matron_main opens the built-in duplex raw MIDI "virtual" backend.
    home = Path.home() if norns_home is None else Path(norns_home)
    if not home.is_absolute() or ".." in home.parts:
        raise ValueError("expected the absolute home of the device user")
    expected_exe = str(home / "norns/build/norns/norns")
    candidates = []
    for port in ports:
        if (port["caps"] & DUPLEX_CAPS) != DUPLEX_CAPS:
            continue
        if "Virtual RawMIDI" not in (port["client_name"], port["port_name"]):
            continue
        exe = read_exe(port["pid"])
        if exe == expected_exe:
            candidates.append(dict(port, exe=exe))
    if len(candidates) != 1:
        raise ValueError("expected one duplex Virtual RawMIDI endpoint owned by %s, found %d" %
                         (expected_exe, len(candidates)))
    return candidates[0]


def address(text):
    if not re.fullmatch(r"(0|[1-9][0-9]{0,2}):(0|[1-9][0-9]{0,2})", text):
        raise ValueError("bad sequencer address")
    client, port = map(int, text.split(":"))
    if max(client, port) >= 253:
        raise ValueError("reserved sequencer address")
    return client, port


class Sequencer:
    def __init__(self, name):
        self.lib = api()
        self.name = name
        self.handle = C.c_void_p()
        self.codec = Codec(self.lib)

    def __enter__(self):
        self.check(self.lib.snd_seq_open(C.byref(self.handle), b"default", 3, 1), "open nonblocking ALSA sequencer")
        try:
            self.check(self.lib.snd_seq_set_client_name(self.handle, self.name.encode()), "set client name")
            self.client = self.check(self.lib.snd_seq_client_id(self.handle), "get client id")
            self.codec.__enter__()
        except BaseException:
            self.lib.snd_seq_close(self.handle)
            raise
        return self

    def __exit__(self, *exc):
        self.codec.__exit__(*exc)
        self.check(self.lib.snd_seq_close(self.handle), "close ALSA client and subscriptions")

    def check(self, result, action):
        return checked(self.lib, result, action)

    def entries(self, kind, info):
        query = getattr(self.lib, "snd_seq_query_next_" + kind)
        while True:
            result = query(self.handle, info)
            if result == -errno.ENOENT:
                return
            self.check(result, "enumerate " + kind)
            yield info

    def inventory(self):
        lib = self.lib
        ci = C.create_string_buffer(lib.snd_seq_client_info_sizeof())
        pi = C.create_string_buffer(lib.snd_seq_port_info_sizeof())
        lib.snd_seq_client_info_set_client(ci, -1)
        for client_info in self.entries("client", ci):
            client = lib.snd_seq_client_info_get_client(client_info)
            lib.snd_seq_port_info_set_client(pi, client)
            lib.snd_seq_port_info_set_port(pi, -1)
            for port_info in self.entries("port", pi):
                yield {"target": "%d:%d" % (client, lib.snd_seq_port_info_get_port(port_info)),
                       "pid": lib.snd_seq_client_info_get_pid(client_info),
                       "client_name": lib.snd_seq_client_info_get_name(client_info).decode(errors="replace"),
                       "port_name": lib.snd_seq_port_info_get_name(port_info).decode(errors="replace"),
                       "caps": lib.snd_seq_port_info_get_capability(port_info)}

    def subscriptions(self, target):
        lib = self.lib
        client, port = address(target)
        sub = C.create_string_buffer(lib.snd_seq_query_subscribe_sizeof())
        lib.snd_seq_query_subscribe_set_client(sub, client)
        lib.snd_seq_query_subscribe_set_port(sub, port)
        links = []
        for direction in (0, 1):  # readers get events from target; writers deliver events to it
            lib.snd_seq_query_subscribe_set_type(sub, direction)
            for index in range(257):
                lib.snd_seq_query_subscribe_set_index(sub, index)
                result = lib.snd_seq_query_port_subscribers(self.handle, sub)
                if result == -errno.ENOENT:
                    break
                self.check(result, "enumerate subscriptions")
                peer = str(lib.snd_seq_query_subscribe_get_addr(sub).contents)
                links.append([target, peer] if direction == 0 else [peer, target])
            else:
                raise ValueError("too many ALSA subscriptions")
        return sorted(links)

    def inspect(self):
        result = choose_target(self.inventory())
        result["subscriptions"] = self.subscriptions(result["target"])
        return result

    def loss_counts(self, target):
        ci = C.create_string_buffer(self.lib.snd_seq_client_info_sizeof())
        result = {}
        for key, client in (("capture", self.client), ("peer", address(target)[0])):
            self.check(self.lib.snd_seq_get_any_client_info(self.handle, client, ci), "read MIDI input losses")
            result[key] = self.lib.snd_seq_client_info_get_event_lost(ci)
        return result

    def ports(self):
        def create(name, flags):
            return self.check(self.lib.snd_seq_create_simple_port(self.handle, name, flags, MIDI_APPLICATION),
                              "create owned MIDI port")
        self.source = create(b"rig source", READ | SUBS_READ | NO_EXPORT)
        self.sink = create(b"rig capture", WRITE | SUBS_WRITE | NO_EXPORT)
        return ("%d:%d" % (self.client, self.source), "%d:%d" % (self.client, self.sink))

    def connect(self, sender, dest):
        client, port = address(sender)
        other, other_port = address(dest)
        if client == self.client and port == self.source:
            self.check(self.lib.snd_seq_connect_to(self.handle, port, other, other_port), "connect rig source")
        elif other == self.client and other_port == self.sink:
            self.check(self.lib.snd_seq_connect_from(self.handle, other_port, client, port), "connect rig capture")
        else:
            raise ValueError("link has no owned endpoint")

    def send(self, raw):
        event = self.codec.encode(raw)
        event.source.port = self.source
        event.dest = Address(SUBSCRIBERS, UNKNOWN)
        event.queue = QUEUE_DIRECT
        self.check(self.lib.snd_seq_event_output_direct(self.handle, C.byref(event)), "send MIDI")

    def receive(self):
        event = C.POINTER(Event)()
        result = self.lib.snd_seq_event_input(self.handle, C.byref(event))
        if result == -errno.EAGAIN:
            return None
        self.check(result, "receive MIDI")
        ev = event.contents
        if ev.source.client == 0 and ev.type in (66, 67):  # ALSA's own subscription notices
            return {}
        return {"source": str(ev.source), "dest": str(ev.dest), "bytes": self.codec.decode(event)}


def fingerprint(nonce):
    if not re.fullmatch("[0-9a-f]{32}", nonce):
        raise ValueError("expected a 32-character lowercase hex trial nonce")
    digest = hashlib.sha256(bytes.fromhex(nonce)).digest()
    key, velocity = 48 + digest[0] % 25, 70 + digest[1] % 40
    out_key, out_velocity = 48 + digest[2] % 25, 70 + digest[3] % 40
    return {"input": [[0x90, key, velocity], [0xe0, digest[4] & 127, 80 + digest[5] % 40], [0x80, key, 0]],
            "output": [[0x91, out_key, out_velocity], [0x81, out_key, 0]]}


def wheel_value(voice, sample):
    return (sample * 37 + voice * 997) % 16384


def schedule(case, nonce):
    if case.startswith("in_"):
        yield from zip((0, NS // 10, NS // 5), fingerprint(nonce)["input"])
    elif case.startswith("w"):
        yield 0, [0x97, 60, 96]
        for i in range(1500):
            at = i * NS // 300
            if i == 3:
                yield at, [0x87, 60, 0]
            for voice in range(1, int(case[1:]) + 1):
                value = wheel_value(voice, i)
                yield at, [0xe0 + voice - 1, value & 127, value >> 7]


def prepare(seq, target, case, nonce):
    if case not in CASES:
        raise ValueError("unknown trial case")
    fingerprint(nonce)
    address(target)
    peer = seq.inspect()
    if peer["target"] != target or peer["subscriptions"]:
        raise ValueError("expected a free, positively identified matron endpoint: %r" % peer)
    source, sink = seq.ports()
    links = []
    if case.startswith("w") or case == "in_on":
        links.append([source, target])
    elif case == "out_on":
        links.append([target, sink])
    for a, b in links:
        seq.connect(a, b)
    observed = seq.inspect()
    if observed != dict(peer, subscriptions=links):
        raise ValueError("target identity or subscriptions changed during setup: %r" % observed)
    return dict(observed, case=case, nonce=nonce, source=source, sink=sink)


def collect(seq, rows, clock):
    # Bounds a turn even if unexpected traffic arrives faster than it can be decoded.
    for _ in range(64):
        row = seq.receive()
        if row is None:
            return
        if row:
            if len(rows) >= MAX_CAPTURE:
                raise ValueError("MIDI capture overflow")
            rows.append(dict(row, ns=clock()))


def exercise(seq, case, nonce, clock=time.monotonic_ns, sleep=time.sleep, captured=None, start_ns=None):
    captured = [] if captured is None else captured
    start = clock() if start_ns is None else start_ns
    sent = []

    def wait(until):
        while True:
            collect(seq, captured, clock)
            left = until - clock()
            if left <= 0:
                return
            sleep(min(left / NS, 0.002))

    for offset, raw in schedule(case, nonce):
        deadline = start + offset
        wait(deadline)
        seq.send(raw)
        sent.append({"deadline_ns": deadline, "ns": clock(), "bytes": raw})
    wait(start + (5 if case.startswith("w") else 3) * NS)
    collect(seq, captured, clock)
    return dict(start_ns=start, end_ns=clock(), sent=sent, captured=captured)


def trial_folder(name, root=RIG_ROOT):
    path, root = Path(name).absolute(), Path(root).absolute()
    if path.resolve() != path or root not in path.parents or not path.is_dir() or path.stat().st_uid != os.getuid():
        raise ValueError("trial needs an owned directory below the rig audio folder, without symlinks")
    if any(os.path.lexists(str(path / filename)) for filename in ("ready.json", "started.json", "transport.json", "go")):
        raise ValueError("trial output directory was already used")
    return path


def publish(path, value):
    partial = path.with_suffix(".part")
    with partial.open("x") as f:
        json.dump(value, f, separators=(",", ":"), allow_nan=False)
    os.link(partial, path)  # publish only if the destination still does not exist
    partial.unlink()


def trial(folder, target, case, nonce):
    def timed_out(signum, frame):
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.alarm(1)  # give the unwind one second even if its failure receipt blocks
        raise TimeoutError("MIDI helper's 14-second lifetime expired")

    previous = signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(14)
    try:
        with Sequencer("strata-rig-" + nonce) as seq:
            meta = prepare(seq, target, case, nonce)
            before = seq.loss_counts(target)
            publish(folder / "ready.json", meta)
            captured = []
            deadline = time.monotonic() + 7
            while not os.path.lexists(str(folder / "go")):
                if time.monotonic() >= deadline:
                    raise TimeoutError("MIDI trial did not receive its go marker")
                collect(seq, captured, time.monotonic_ns)
                time.sleep(0.002)
            marker = (folder / "go").lstat()
            if not stat.S_ISREG(marker.st_mode) or marker.st_uid != os.getuid() or marker.st_size != 0:
                raise ValueError("invalid go marker")
            start = time.monotonic_ns()
            publish(folder / "started.json", dict(case=case, nonce=nonce, target=target, start_ns=start))
            result = exercise(seq, case, nonce, captured=captured, start_ns=start)
            after = seq.loss_counts(target)
            result["loss_before"], result["loss_after"] = before, after
            if before != after:
                raise ValueError("ALSA lost events: %r -> %r" % (before, after))
            if seq.inspect() != {key: meta[key] for key in ("target", "caps", "pid", "exe", "port_name",
                                                             "client_name", "subscriptions")}:
                raise ValueError("virtual MIDI peer identity or subscriptions changed during trial")
        publish(folder / "transport.json", dict(meta, **result, ok=True))
    except Exception as problem:
        if not (folder / "transport.json").exists():
            publish(folder / "transport.json", dict(case=case, nonce=nonce, ok=False, error=str(problem)))
        raise
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("inspect")
    run = actions.add_parser("trial")
    for arg in ("folder", "target", "case", "nonce"):
        run.add_argument(arg)
    args = parser.parse_args()
    if args.action == "inspect":
        with Sequencer("strata-rig-inspect") as seq:
            print(json.dumps(seq.inspect()))
    else:
        trial(trial_folder(args.folder), args.target, args.case, args.nonce)


if __name__ == "__main__":
    main()
