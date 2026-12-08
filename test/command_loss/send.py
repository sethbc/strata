"""#1391's sender (docs/notes/test-harness/command-loss.md): replays a
captured Lua command stream at sclang's port as matron would (one datagram
a command, the calls captured at one stub time back to back, later ones at
their spacing), with in-band markers, and reads the kernel's drop counter
for sclang's socket.

usage: python3 -I send.py <dir> <pre.tsv> <burst.tsv> [--label L] [--settle S]
  It sends pre.tsv paced (the state before the burst), then
  /loss/zero, the burst, S seconds of settling (8), /loss/read, and prints
  one line "== L: sent, received, lost, drops", the read, and, when
  <burst>-lua.txt is there (capture.lua's), one line "voices: ..." comparing
  each voice's source and running state in the engine with Lua's; a voice
  Lua holds that the read leaves out, or a read that never came back, is
  reported, never "as Lua holds them" (#2047). Each
  loadBuffer loads <dir>/audio/<the file's name> (run.sh copies cuts' audio
  there)."""
import os, socket, struct, sys, time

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

# what main() prints for a read that never came back
NO_READ = "(no read)"

def compare_voices(text, lua_path):
    """The engine's per-voice source and running state (the read's voice
    lines) against what Lua holds (capture.lua's <burst>-lua.txt), with each
    running voice's synths: a synth-source voice has a voice synth and a
    grain synth, any other source a grain synth only. Every voice Lua holds
    needs a line in the read (#2047): a read that never came back, or lists
    no voice, is "voices: not read (...)", and a voice it leaves out is
    "voice <n> missing from the read", never "as Lua holds them"."""
    if not os.path.exists(lua_path):
        return None
    lua = {}
    for line in open(lua_path):
        f = line.split()
        lua[int(f[1])] = (f[3], f[5] == "1")
    wrong, seen = [], set()
    for line in text.splitlines():
        f = line.split()
        if len(f) < 12 or f[0] != "voice":
            continue
        voice, source, running = int(f[1]), f[3], f[5] == "true"
        seen.add(voice)
        voice_synth, grain_synth = f[7] == "true", f[9] == "true"
        want_source, want_running = lua.get(voice, ("none", False))
        if want_source != "none" and source != str(int(float(want_source))):
            wrong.append("voice %d source %s, Lua's %s" % (voice + 1, source, want_source))
        if running != want_running:
            wrong.append("voice %d running %s, Lua's %s" % (voice + 1, running, want_running))
        if want_running and (not grain_synth or voice_synth != (source == "0")):
            wrong.append("voice %d synths: voice %s grain %s on source %s" % (voice + 1, voice_synth, grain_synth, source))
    if not seen:
        return "voices: not read (%s)" % ("no read came back" if text == NO_READ else "the read lists no voice")
    for voice in sorted(lua):
        if voice not in seen:
            wrong.append("voice %d missing from the read" % (voice + 1))
    return "voices: as Lua holds them" if not wrong else "voices: " + "; ".join(wrong)

def option(name, default):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default

def main():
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
    text = open(path).read() if os.path.exists(path) else NO_READ
    received = 0
    for line in text.splitlines():
        if line.startswith("count lua "): received = int(line.split()[2])
    print("== %s: sent %d, received %d, lost %d, drops %s" % (label, sent, received, sent - received,
                                                            None if before is None else after - before))
    print(text)
    voices = compare_voices(text, burst[:-len(".tsv")] + "-lua.txt" if burst.endswith(".tsv") else burst + "-lua.txt")
    if voices:
        print(voices)

main()
