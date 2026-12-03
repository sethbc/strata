#!/usr/bin/env python3
"""The device rig's connection to a norns: ssh, rsync and the two REPLs
(Python's standard library only; the REPL client is tools/factory/repl.py's).

The host is given by the caller (test/device/rig.sh: its first argument or
$STRATA_NORNS_HOST); no host is written in this file. The user is
$STRATA_NORNS_USER, else we (user(), below). See
docs/notes/test-harness/device-rig.md (Must not break) for what the rig
may touch on a device.
"""
import os
import re
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tools", "factory"))
import repl  # noqa: E402

HOST_NAME = re.compile(r"[A-Za-z0-9._-]+")
# ssh's own noise about key exchange, never a device's answer
SSH_NOISE = re.compile(r"post-quantum|store now, decrypt later|openssh\.com/pq")
# the rig's folder for recordings and test signals on the device
RIG_AUDIO = "dust/audio/strata/rig"
LUA_PORT, SC_PORT = 5555, 5556


class RigError(Exception):
    pass


def keep_files(rig, entries):
    """Each (folder, name) a step writes, copied to RIG_AUDIO/kept-<name>
    before it changes them (a file that is not there noted as absent, to be
    removed by name after). A kept-<name> copy a killed run left is that
    run's original: put back first, so a new copy never keeps the killed
    run's changes. Returns what put_back_files needs."""
    import shlex
    for folder, name in entries:
        kept, live = shlex.quote("%s/kept-%s" % (RIG_AUDIO, name)), shlex.quote("%s/%s" % (folder, name))
        rig.device.ssh("if [ -f %s ]; then cp -p -- %s %s && rm -f -- %s; fi" % (kept, kept, live, kept))
    present = {}
    for folder, name in entries:
        status, _ = rig.device.ssh("cp -p -- %s %s" % (shlex.quote("%s/%s" % (folder, name)),
                                                       shlex.quote("%s/kept-%s" % (RIG_AUDIO, name))), check=False)
        present[(folder, name)] = status == 0
    return present


def put_back_files(rig, kept, retain_original=False):
    """keep_files' copies put back, and the files that were absent removed by name."""
    import shlex
    for (folder, name), present in kept.items():
        live, copy = shlex.quote("%s/%s" % (folder, name)), shlex.quote("%s/kept-%s" % (RIG_AUDIO, name))
        if present:
            remove = "" if retain_original else " && rm -f -- %s" % copy
            rig.device.ssh("cp -p -- %s %s%s" % (copy, live, remove))
        else:
            rig.device.ssh("rm -f -- %s" % live)


# The user the rig logs in as on the device: $STRATA_NORNS_USER, else
# norns' own user, `we` (every norns image runs matron, sclang and JACK as
# it); its home holds dust/
DEFAULT_USER = "we"
USER_NAME = re.compile(r"[a-z_][a-z0-9_-]*")


def user():
    name = os.environ.get("STRATA_NORNS_USER") or DEFAULT_USER
    if not USER_NAME.fullmatch(name):  # never a trailing newline
        raise RigError("not a user name: %r" % name)
    return name


def home():
    """The device user's home, where dust/ is."""
    return "/home/" + user()


class Device:
    def __init__(self, host):
        if not host or not HOST_NAME.fullmatch(host) or host.startswith("-"):
            raise RigError("not a host name: %r" % host)
        self.host = host
        self.target = user() + "@" + host

    # ------------------------------------------------------------ ssh
    def ssh(self, command, timeout=60, check=True):
        """A command run on the device from we's home: its output (stdout
        and stderr, ssh's key-exchange notes dropped). A failure raises
        unless check is False, when (status, output) is returned."""
        try:
            done = subprocess.run(["ssh", "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", self.target, command],
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
            status = done.returncode
            output = "\n".join(line for line in done.stdout.decode("utf-8", "replace").splitlines()
                               if not SSH_NOISE.search(line))
        except subprocess.TimeoutExpired:
            status, output = 124, "timed out after %d s" % timeout
        if check:
            if status != 0:
                raise RigError("ssh %r failed (%d): %s" % (command[:120], status, output[-400:]))
            return output
        return status, output

    def fetch(self, remote_path, local_path, timeout=300):
        """A file copied from the device (rsync, a read)."""
        done = subprocess.run(["rsync", "-st", "-e", "ssh -o BatchMode=yes", "--", self.target + ":" + remote_path,
                               local_path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        if done.returncode != 0:
            raise RigError("could not fetch %s: %s" % (remote_path, done.stdout.decode("utf-8", "replace")[-300:]))
        return local_path

    def send(self, local_path, remote_path, timeout=300):
        done = subprocess.run(["rsync", "-st", "-e", "ssh -o BatchMode=yes", "--", local_path,
                               self.target + ":" + remote_path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=timeout)
        if done.returncode != 0:
            raise RigError("could not send %s: %s" % (local_path, done.stdout.decode("utf-8", "replace")[-300:]))

    # ------------------------------------------------------------ REPLs
    def repl(self, port, language, text, wait=5.0, until=None):
        """One message to a REPL; every reply within `wait` s (or until a
        whole line starting with `until`) as one text."""
        text += repl.LUA_END if language == "lua" else repl.SC_END
        sock = socket.create_connection((self.host, port), timeout=repl.CONNECT_SECONDS)
        received = ""
        try:
            reader = repl.Buffered(sock, repl.handshake(sock, self.host, port))
            repl.send_frame(sock, repl.OPCODE_TEXT, text.encode("utf-8"))
            deadline = time.monotonic() + wait
            message = b""
            while not (until and repl.has_line(received, until)):
                left = deadline - time.monotonic()
                if left <= 0:
                    break
                reader.settimeout(left)
                try:
                    final, opcode, payload = repl.read_frame(reader)
                except (socket.timeout, EOFError):
                    break
                if opcode == repl.OPCODE_CLOSE:
                    break
                if opcode == repl.OPCODE_PING:
                    repl.send_frame(sock, repl.OPCODE_PONG, payload)
                    continue
                message += payload
                if final:
                    received += message.decode("utf-8", "replace")
                    message = b""
        finally:
            try:
                repl.send_frame(sock, repl.OPCODE_CLOSE, b"")
            except OSError:
                pass
            sock.close()
        return received

    def lua(self, text, wait=5.0, until=None):
        return self.repl(LUA_PORT, "lua", text, wait, until)

    def sc(self, text, wait=5.0, until=None):
        return self.repl(SC_PORT, "sc", text, wait, until)

    def lua_value(self, expression, wait=10.0, mark="rig-value: "):
        """A Lua expression's value as text (tostring), or raises."""
        reply = self.lua('print(%s .. tostring(%s))' % (lua_quote(mark), expression), wait=wait, until=mark)
        return value_after(reply, mark, expression)

    def sc_value(self, expression, wait=10.0, mark="rig-value: "):
        reply = self.sc('postln(%s ++ (%s).asString)' % (sc_quote(mark), expression), wait=wait, until=mark)
        return value_after(reply, mark, expression)

    def lua_file(self, path, wait=20.0, until=None):
        """A Lua file run in matron (tools/factory/repl.py's lines: its first
        value kept as the global strata_file). The reply ends at a line the
        file's last REPL line prints, so a run never waits out `wait`."""
        until = until or "rig-file-done"
        return self.lua(repl.lua_file_lines(path) + '\nprint("%s")' % until, wait=wait, until=until)

    def wait_ready(self, limit=180.0, step=3.0):
        """Wait until both REPLs answer (a restart takes 30-50 s); never a
        fixed sleep. Returns the seconds it took; raises with the last state
        of each (refused: the process is down; not yet: no answer)."""
        start = time.monotonic()
        states = {}
        while time.monotonic() - start < limit:
            for name, port, language, text in (("lua", LUA_PORT, "lua", 'print("rig-ready: lua")'),
                                               ("sc", SC_PORT, "sc", 'postln("rig-ready: sc")')):
                if states.get(name) == "ready":
                    continue
                try:
                    reply = self.repl(port, language, text, wait=3.0, until="rig-ready:")
                    states[name] = "ready" if "rig-ready: " + name in reply else "not yet"
                except ConnectionRefusedError:
                    states[name] = "refused"
                except OSError:
                    states[name] = "not yet"
            if states.get("lua") == "ready" and states.get("sc") == "ready":
                return time.monotonic() - start
            time.sleep(step)
        raise RigError("the REPLs did not both answer within %d s: %s" % (limit, states))


def lua_quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def sc_quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def value_after(reply, mark, what):
    for line in reply.splitlines():
        if line.startswith(mark):
            return line[len(mark):]
    raise RigError("no answer for %s: %r" % (what, reply[-300:]))

