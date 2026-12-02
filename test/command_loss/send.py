"""#1391's sender (docs/notes/test-harness/command-loss.md): replays a
captured Lua command stream at sclang's port as matron would (one datagram
a command, the calls captured at one stub time back to back, later ones at
their spacing), with in-band markers, and reads the kernel's drop counter
for sclang's socket.

usage: python3 -I send.py <dir> <pre.tsv> <burst.tsv> [--label L] [--settle S]
       python3 -I send.py --audio <dir>
  The first sends pre.tsv paced (the state before the burst), then
  /loss/zero, the burst, S seconds of settling (8), /loss/read, and prints
  one line "== L: sent, received, lost, drops" and the read. The second
  writes the three WAVs the factory sets tide and cuts name (noise, 48 kHz
  stereo 16-bit: beat 5 s, phrase 8 s, air 16 s) into <dir>."""
import os, random, socket, struct, sys, time, wave

def pad(b):
    return b + b"\0" * (4 - len(b) % 4)

def osc(path, fmt, args):
    tags, data = ",", b""
    for code, value in zip(fmt, args):
        if code == "i":
            tags += "i"; data += struct.pack(">i", int(float(value)))
        elif code == "f":
            tags += "f"; data += struct.pack(">f", float(value))
        else:
            tags += "s"; data += pad(value.encode())
    return pad(path.encode()) + pad(tags.encode()) + data

def read_tsv(path, audio):
    calls = []
    for line in open(path):
        parts = line.rstrip("\n").split("\t")
        t, name, fmt, args = float(parts[0]), parts[1], parts[2], parts[3:]
        if name == "loadBuffer":
            args[1] = os.path.join(audio, os.path.basename(args[1]))
        calls.append((t, name, fmt, args))
    return calls

def drops(port):
    hexport = ":%04X" % port
    for line in open("/proc/net/udp"):
        fields = line.split()
        if len(fields) > 4 and fields[1].endswith(hexport):
            return int(fields[-1])
    return None

def write_audio(folder):
    os.makedirs(folder, exist_ok=True)
    noise = random.Random(1391)
    for name, seconds in (("beat.wav", 5), ("phrase.wav", 8), ("air.wav", 16)):
        frames = 48000 * seconds
        with wave.open(os.path.join(folder, name), "wb") as out:
            out.setnchannels(2); out.setsampwidth(2); out.setframerate(48000)
            out.writeframes(b"".join(struct.pack("<hh", noise.randint(-8000, 8000), noise.randint(-8000, 8000))
                                     for _ in range(frames)))

def option(name, default):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default

def main():
    if sys.argv[1] == "--audio":
        write_audio(sys.argv[2]); return
    folder, pre, burst = sys.argv[1], sys.argv[2], sys.argv[3]
    label, settle = option("--label", os.path.basename(burst)), float(option("--settle", "8"))
    audio = os.path.join(folder, "audio")
    port = int(open(os.path.join(folder, "ready.txt")).read().strip())
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    to = ("127.0.0.1", port)
    def send(path, fmt="", args=()):
        sock.sendto(osc(path, fmt, args), to)
    for index, (t, name, fmt, args) in enumerate(read_tsv(pre, audio)):  # 20 commands each 20 ms
        send("/command/" + name, fmt, args)
        if index % 20 == 19: time.sleep(0.02)
    time.sleep(4)
    before = drops(port)
    reads_before = len([f for f in os.listdir(folder) if f.startswith("read-")])
    send("/loss/zero")
    calls = read_tsv(burst, audio)
    began, t0, sent = time.monotonic(), calls[0][0], 0
    for t, name, fmt, args in calls:
        due = began + (t - t0)
        now = time.monotonic()
        if due > now: time.sleep(due - now)
        send("/command/" + name, fmt, args)
        sent += 1
    time.sleep(settle)
    send("/loss/read")
    path = os.path.join(folder, "read-%d.txt" % (reads_before + 1))
    for _ in range(100):
        if os.path.exists(path): break
        time.sleep(0.1)
    time.sleep(0.2)
    after = drops(port)
    text = open(path).read() if os.path.exists(path) else "(no read)"
    received = 0
    for line in text.splitlines():
        if line.startswith("count lua "): received = int(line.split()[2])
    print("== %s: sent %d, received %d, lost %d, drops %s" % (label, sent, received, sent - received,
                                                            None if before is None else after - before))
    print(text)

main()
