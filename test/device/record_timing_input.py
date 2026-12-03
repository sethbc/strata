#!/usr/bin/env python3
"""Play a finite stereo PCM file into crone's input through two private JACK
ports. The timing step starts this standalone process on the device."""
import ctypes as C
import socket
import sys
import time
import wave
from array import array
from pathlib import Path


def play(path, name, directory):
    with wave.open(str(path), "rb") as wav:
        rate, count = wav.getframerate(), wav.getnframes()
        if (rate, wav.getnchannels(), wav.getsampwidth()) != (48000, 2, 2) or count != 2 * rate:
            raise ValueError("expected a two-second stereo PCM16 drum source")
        frames = array("h", wav.readframes(count))
    if sys.byteorder != "little":
        frames.byteswap()
    audio = [array("f", (sample / 32768 for sample in frames[ch::2])) for ch in range(2)]
    jack = C.CDLL("libjack.so.0")
    pointer, string, integer, unsigned = C.c_void_p, C.c_char_p, C.c_int, C.c_uint32
    callback = C.CFUNCTYPE(integer, unsigned, pointer)
    xrun_callback = C.CFUNCTYPE(integer, pointer)
    for function, result, args in (
            ("jack_client_open", pointer, [string, integer, C.POINTER(integer)]),
            ("jack_get_sample_rate", unsigned, [pointer]),
            ("jack_port_register", pointer, [pointer, string, string, C.c_ulong, C.c_ulong]),
            ("jack_port_get_buffer", pointer, [pointer, unsigned]),
            ("jack_set_process_callback", integer, [pointer, callback, pointer]),
            ("jack_set_xrun_callback", integer, [pointer, xrun_callback, pointer]),
            ("jack_activate", integer, [pointer]), ("jack_connect", integer, [pointer, string, string]),
            ("jack_client_close", integer, [pointer])):
        f = getattr(jack, function)
        f.restype, f.argtypes = result, args
    client = jack.jack_client_open(name.encode(), 3, None)  # NoStartServer | UseExactName
    if not client:
        raise RuntimeError("cannot open private JACK client")
    try:
        ports = [jack.jack_port_register(client, ch, b"32 bit float mono audio", 2, 0) for ch in (b"L", b"R")]
        if not all(ports) or jack.jack_get_sample_rate(client) != rate:
            raise RuntimeError("stereo JACK ports or source sample rate unavailable")
        position, xruns = None, 0

        @xrun_callback
        def underrun(unused):
            nonlocal xruns
            if position is not None and position < count:
                xruns += 1
            return 0

        @callback
        def render(n, unused):
            nonlocal position
            available = min(n, count - position) if position is not None else 0
            for port, samples in zip(ports, audio):
                out = jack.jack_port_get_buffer(port, n)
                C.memset(out, 0, n * samples.itemsize)
                if available:
                    C.memmove(out, samples.buffer_info()[0] + position * samples.itemsize, available * samples.itemsize)
            if position is not None:
                position += available
            return 0

        if (jack.jack_set_process_callback(client, render, None)
                or jack.jack_set_xrun_callback(client, underrun, None) or jack.jack_activate(client)):
            raise RuntimeError("cannot activate JACK input generator")
        for side, target in (("L", "crone:input_1"), ("R", "crone:input_2")):
            if jack.jack_connect(client, (name + ":" + side).encode(), target.encode()):
                raise RuntimeError("cannot connect " + target)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as trigger:
            trigger.bind(("127.0.0.1", 0))
            trigger.settimeout(.05)
            print(trigger.getsockname()[1], flush=True)
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                if (directory / "cancel").exists():
                    return
                if position == count:
                    print("rig-input-xruns", xruns, file=sys.stderr, flush=True)
                    return
                if position is None:
                    try:
                        message = trigger.recv(512)
                    except socket.timeout:
                        continue
                    if message.startswith(b"/rig/8/play\0"):
                        position = 0
                else:
                    time.sleep(.01)
            raise RuntimeError("timed out waiting for playback")
    finally:
        jack.jack_client_close(client)


if __name__ == "__main__":
    play(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
