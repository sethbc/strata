#!/usr/bin/env python3
"""Private, finite JACK timing port and local scsynth control observer for section 16.3."""
import ctypes as C
import json
import re
import socket
import struct
import sys
import time
from pathlib import Path


def osc_string(value):
    data = value.encode('ascii') + b'\0'
    return data + b'\0' * (-len(data) % 4)


def read_control(client, node, name):
    address = struct.pack('>i', node) + osc_string(name)
    client.send(osc_string('/s_get') + osc_string(',is') + address)
    reply = client.recv(1024)
    prefix = osc_string('/n_set') + osc_string(',isf') + address
    if len(reply) != len(prefix) + 4 or not reply.startswith(prefix):
        raise ValueError("unexpected scsynth control reply")
    value, = struct.unpack('>f', reply[-4:])
    if value not in (0., 1.):
        raise ValueError("unexpected %s value %s" % (name, value))
    return int(value)


def observe(tag, port, voice, fdn):
    if not re.fullmatch(r'[a-f0-9]{32}', tag) or min(voice, fdn) <= 0 or voice == fdn:
        raise ValueError('invalid take or node identifiers')
    jack = C.CDLL('libjack.so.0')
    ptr, string, uint, integer = C.c_void_p, C.c_char_p, C.c_uint32, C.c_int
    process = C.CFUNCTYPE(integer, uint, ptr)
    xrun = C.CFUNCTYPE(integer, ptr)
    for name, result, args in (
            ('jack_client_open', ptr, [string,integer,ptr]), ('jack_client_close',integer,[ptr]),
            ('jack_port_register',ptr,[ptr,string,string,C.c_ulong,C.c_ulong]),
            ('jack_port_get_buffer',ptr,[ptr,uint]), ('jack_get_sample_rate',uint,[ptr]),
            ('jack_get_buffer_size',uint,[ptr]), ('jack_last_frame_time',uint,[ptr]), ('jack_frame_time',uint,[ptr]),
            ('jack_set_process_callback',integer,[ptr,process,ptr]), ('jack_set_xrun_callback',integer,[ptr,xrun,ptr]),
            ('jack_activate',integer,[ptr])):
        function = getattr(jack,name)
        function.restype, function.argtypes = result,args
    name = 'strata16-' + tag[:16]
    client = jack.jack_client_open(name.encode(),3,None)
    if not client:
        raise RuntimeError('could not open private JACK timing client')
    period = jack.jack_get_buffer_size(client)
    record = dict(id=tag, nodes=[voice, fdn], rate=jack.jack_get_sample_rate(client), period=period,
                  xruns=0, observations={'gate':[], 'frozen':[]})
    ready = False
    try:
        output = jack.jack_port_register(client,b'frames',b'32 bit float mono audio',2,0)
        if not output or period < 21:
            raise RuntimeError('timing output port or JACK period unavailable')
        origin, previous = None, None
        header = struct.pack('=17f', -.75, *(.125 + b/512 for b in bytes.fromhex(tag)))

        @process
        def render(n, unused):
            nonlocal origin, previous
            frame = jack.jack_last_frame_time(client)
            buffer = jack.jack_port_get_buffer(output,n)
            C.memset(buffer,0,4*n)
            if origin is None:
                origin = frame
            counter = (frame - origin) & 0xffffffff
            if n != period or previous is not None and counter != previous + period:
                record['error'] = 'JACK callback discontinuity'
            previous = counter
            if n >= 21:
                frame_bytes = struct.pack('>I',counter)
                C.memmove(buffer,header,len(header))
                C.memmove(buffer + len(header),struct.pack('=4f', *(.125 + b/512 for b in frame_bytes)),16)
            return 0

        @xrun
        def underrun(unused):
            record['xruns'] += 1
            return 0

        if (jack.jack_set_process_callback(client,render,None) or jack.jack_set_xrun_callback(client,underrun,None)
                or jack.jack_activate(client)):
            raise RuntimeError('could not activate private timing client')
        deadline = time.monotonic() + 45
        while origin is None and time.monotonic() < deadline:
            time.sleep(.002)
        if origin is None:
            raise RuntimeError('no JACK process callback')
        print(name + ':frames', flush=True)
        ready = True
        targets = {'gate':voice,'frozen':fdn}
        # Each control gets one connected loopback socket. No request is
        # outstanding twice. An unexpected reply or timeout ends this observer.
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as gate, socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as frozen:
            clients = {'gate':gate,'frozen':frozen}
            for sock in clients.values():
                sock.connect(('127.0.0.1',port))
                sock.settimeout(.08)
            while time.monotonic() < deadline and not Path('stop').exists():
                for control, node in tuple(targets.items()):
                    before = (jack.jack_frame_time(client) - origin) & 0xffffffff
                    value = read_control(clients[control],node,control)
                    after = (jack.jack_frame_time(client) - origin) & 0xffffffff
                    record['observations'][control].append([before,after,value])
                    if control == 'gate' and value == 0:
                        del targets[control]  # the voice frees itself after its envelope
                time.sleep(.008)
    except (OSError, RuntimeError, ValueError) as error:
        record['error'] = str(error)
        # Keep JACK's timing port throughout the musical recording even when the OSC probe fails.
        deadline = time.monotonic() + 45
        while ready and not Path('stop').exists() and time.monotonic() < deadline:
            time.sleep(.05)
    finally:
        jack.jack_client_close(client)
        print(json.dumps(record, separators=(',', ':')), flush=True)


if __name__ == '__main__':
    observe(sys.argv[1], *map(int, sys.argv[2:]))
