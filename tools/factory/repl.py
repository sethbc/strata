#!/usr/bin/env python3
"""tools/factory/repl.py: one message to a norns' REPL, the reply printed.

    repl.py <host> <port> lua|sc [--wait <seconds>] (--text=<text> | --file=<path>)

The factory device helper's client (tools/factory/device.sh run; see
docs/notes/tools/factory-device.md). A norns serves matron's REPL on port
5555 and sclang's on 5556, each a WebSocket offering the subprotocol
bus.sp.nanomsg.org, whose text messages go to the process's standard input
and whose output comes back as text messages. This client makes the
handshake, sends one text frame and prints every text frame that comes
back within --wait seconds (2 by default), or until a whole line (its
newline come) starting with --until's text has come (exit 3 when it never
does). A refused connection (nothing listens on the port: the service is
down or not yet up) exits 4 with one line. Python's standard library only.

matron reads a line at a time (4096 bytes at most) and runs each line that
parses alone, as maiden's REPL does: Lua text is sent with a newline after
it, and a Lua file as lines that each parse alone and together load the
file's chunk and run it once, its first value kept in the global
strata_file. sclang runs what it was sent at an ESC byte, as maiden sends
it.
"""

import argparse
import base64
import hashlib
import os
import socket
import struct
import sys
import time

SUBPROTOCOL = "bus.sp.nanomsg.org"
ACCEPT_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
CONNECT_SECONDS = 10
# A file's bytes per line: each byte is at most four once escaped, so a
# line stays under matron's 4096-byte line buffer
FILE_CHUNK_BYTES = 900
LUA_END, SC_END = "\n", "\x1b"
OPCODE_TEXT, OPCODE_CLOSE, OPCODE_PING, OPCODE_PONG = 0x1, 0x8, 0x9, 0xA
UNTIL_MISSED = 3  # the exit status when --until's line never came
REFUSED = 4  # the exit status when the connection was refused


def lua_string(data):
    """A Lua string literal on one line holding these bytes, in ASCII."""
    out = ['"']
    for byte in data:
        if byte == 0x5C:
            out.append("\\\\")
        elif byte == 0x22:
            out.append('\\"')
        elif 0x20 <= byte < 0x7F:
            out.append(chr(byte))
        else:
            out.append("\\%03d" % byte)
    out.append('"')
    return "".join(out)


def lua_parts(data, key):
    """Copy source bytes into a Lua table using independently executable lines."""
    lines = [key + " = {}"]
    for start in range(0, len(data), FILE_CHUNK_BYTES):
        part = lua_string(data[start:start + FILE_CHUNK_BYTES])
        lines.append("%s[%d] = %s" % (key, start // FILE_CHUNK_BYTES + 1, part))
    return lines


def lua_file_lines(path, key="strata_file_parts"):
    """A Lua file as lines that each parse alone: its text in parts, then
    the chunk loaded and run once, its first value kept as strata_file."""
    with open(path, "rb") as handle:
        data = handle.read()
    lines = lua_parts(data, key)
    name = lua_string(("@" + os.path.basename(path)).encode())
    lines.append("local parts=" + key + "; " + key + "=nil; strata_file=assert(load(table.concat(parts), "
                 + name + "))()")
    return "\n".join(lines)


def has_line(received, start, *, exact=False):
    """Whether received holds a whole line (its newline come) starting with
    start: a frame can end inside a line, whose rest comes in the next."""
    lines = received.split("\n")[:-1]
    if exact:
        return any(line.rstrip("\r") == start for line in lines)
    return any(line.startswith(start) for line in lines)


def read_exactly(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


def handshake(sock, host, port):
    key = base64.b64encode(os.urandom(16)).decode()
    request = ("GET / HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: %s\r\n\r\n"
               % (host, port, key, SUBPROTOCOL))
    sock.sendall(request.encode())
    response = b""
    while b"\r\n\r\n" not in response:
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("the REPL closed the connection during the handshake")
        response += chunk
    head, rest = response.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    if len(lines[0].split()) < 2 or lines[0].split()[1] != "101":
        raise ConnectionError("the REPL refused the handshake: " + lines[0])
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            headers[name.strip().lower()] = value.strip()
    expected = base64.b64encode(hashlib.sha1((key + ACCEPT_GUID).encode()).digest()).decode()
    if headers.get("sec-websocket-accept") != expected:
        raise ConnectionError("the REPL's handshake answer does not match")
    return rest


def send_frame(sock, opcode, payload):
    """One final frame, masked as a client's must be."""
    header = bytes([0x80 | opcode])
    length = len(payload)
    if length < 126:
        header += bytes([0x80 | length])
    elif length < 65536:
        header += bytes([0x80 | 126]) + struct.pack(">H", length)
    else:
        header += bytes([0x80 | 127]) + struct.pack(">Q", length)
    mask = os.urandom(4)
    sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))


def read_frame(sock):
    """(final, opcode, payload) of the next frame from the server."""
    first, second = read_exactly(sock, 2)
    length = second & 0x7F
    if length == 126:
        length = struct.unpack(">H", read_exactly(sock, 2))[0]
    elif length == 127:
        length = struct.unpack(">Q", read_exactly(sock, 8))[0]
    mask = read_exactly(sock, 4) if second & 0x80 else None
    payload = read_exactly(sock, length)
    if mask:
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return bool(first & 0x80), first & 0x0F, payload


class Buffered:
    """A socket whose first bytes came with the handshake's answer."""

    def __init__(self, sock, pending):
        self.sock, self.pending = sock, pending

    def recv(self, count):
        if self.pending:
            data, self.pending = self.pending[:count], self.pending[count:]
            return data
        return self.sock.recv(count)

    def settimeout(self, seconds):
        self.sock.settimeout(seconds)


def main():
    parser = argparse.ArgumentParser(description="One message to a norns REPL, the reply printed.")
    parser.add_argument("host")
    parser.add_argument("port", type=int)
    parser.add_argument("language", choices=["lua", "sc"])
    parser.add_argument("--wait", type=float, default=2.0, help="seconds to print the replies for")
    parser.add_argument("--until", help="stop at the first whole reply line starting with this text; exit 3 without one")
    what = parser.add_mutually_exclusive_group(required=True)
    what.add_argument("--text")
    what.add_argument("--file")
    args = parser.parse_args()

    if args.file is not None:
        if args.language == "lua":
            text = lua_file_lines(args.file)
        else:
            with open(args.file, encoding="utf-8") as handle:
                text = handle.read()
    else:
        text = args.text
    text += LUA_END if args.language == "lua" else SC_END

    try:
        sock = socket.create_connection((args.host, args.port), timeout=CONNECT_SECONDS)
    except ConnectionRefusedError:
        sys.stderr.write("repl.py: %s:%d refused the connection\n" % (args.host, args.port))
        return REFUSED
    try:
        reader = Buffered(sock, handshake(sock, args.host, args.port))
        send_frame(sock, OPCODE_TEXT, text.encode("utf-8"))
        deadline = time.monotonic() + args.wait
        message = b""
        received = ""
        while not (args.until and has_line(received, args.until)):
            left = deadline - time.monotonic()
            if left <= 0:
                break
            reader.settimeout(left)
            try:
                final, opcode, payload = read_frame(reader)
            except (socket.timeout, EOFError):
                break
            if opcode == OPCODE_CLOSE:
                break
            if opcode == OPCODE_PING:
                send_frame(sock, OPCODE_PONG, payload)
                continue
            if opcode == OPCODE_PONG:
                continue
            message += payload
            if final:
                text = message.decode("utf-8", "replace")
                received += text
                sys.stdout.write(text)
                sys.stdout.flush()
                message = b""
    finally:
        try:
            send_frame(sock, OPCODE_CLOSE, b"")
        except OSError:
            pass
        sock.close()
    if args.until and not has_line(received, args.until):
        return UNTIL_MISSED
    return 0


if __name__ == "__main__":
    sys.exit(main())
