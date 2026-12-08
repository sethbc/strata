#!/usr/bin/env python3
"""The device rig's connection to a norns: ssh, rsync and the two REPLs
(Python's standard library only; the REPL client is tools/factory/repl.py's).

The host is given by the caller (test/device/rig.sh: its first argument or
$STRATA_NORNS_HOST); no host is written in this file. The user is
$STRATA_NORNS_USER, else we (user(), below). See
docs/notes/test-harness/device-rig.md (Must not break) for what the rig
may touch on a device.
"""
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import time
import uuid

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


# the kept folder `device.sh set-aside` names (dust/data/strata-kept-<date>)
KEPT_FOLDER = re.compile(r"strata-kept-\d{4}-\d{2}-\d{2}")


# Why each step that needs the window needs it, as its refusal says it (#2120): what it writes or replaces on the
# device, in Strata's live data folder or its session (sections.WINDOWED, the two steps that check the window
# themselves, and the soak; a test holds the keys to them). A set load's own call gives its reason
WINDOW_SLOT_8 = "loads and clears buffer slot 8 (its buffers.data entry and peaks file with it)"
WINDOW_CUTS = "loads the factory set cuts (its scenes, settings and samples written into Strata's data folder)"
WINDOW_WRITES = {
    "take_save": "records a take into buffer slot 8 and saves it as a new WAV",
    "pitch_44k": "loads its 44.1 and 48 kHz tones into buffer slot 7",
    "long_save": "loads the long file into buffer slot 6 and saves it as a new WAV",
    "save_latency": "loads buffer slots 1 to 4 and saves them as new WAVs",
    "tour_stop": "loads a touring factory set (its scenes, settings and samples written into Strata's data folder)",
    "each_set": "loads each factory set it names (their scenes, settings and samples written into Strata's data "
                "folder)",
    "drops_by_event": "loads, records into or saves buffer slot 8, or loads a factory set, for the events that write",
    "preset_reload": "saves, loads and removes a PSET (97, 98 or 99) with its side files and pset-last.txt, replacing "
                     "the session's patterns, params and scenes",
    "cm3": "loads the long file into buffer slot 1",
    "save_take": "records a 16 s take into buffer slot 8 and saves it as a new WAV",
    "halo": "loads the factory set mirror (its scenes, settings and samples written into Strata's data folder)",
    "load_xruns": "loads the long file into buffer slot 8",
    "socket_trace": "loads the factory set cuts for a cuts trace (its scenes, settings and samples written into "
                    "Strata's data folder)",
    "gated": "loads a factory set for a set load event (its scenes, settings and samples written into Strata's data "
             "folder)",
    "raw_loss": WINDOW_CUTS,
    "unpaced": WINDOW_CUTS,
    "late_load_start": WINDOW_SLOT_8,
    "late_take": "records into and clears buffer slot 8 (its buffers.data entry and peaks file with it)",
    "freeze_hold": WINDOW_SLOT_8,
    "loop_region": WINDOW_SLOT_8,
    "variation": WINDOW_SLOT_8,
    "filter_sends": WINDOW_SLOT_8,
    "load_steps": WINDOW_SLOT_8,
    "load_steps_proof": WINDOW_SLOT_8,
    "load_gaps": WINDOW_SLOT_8,
    "soak_after_reload": "loads the factory set tide (its scenes, settings and samples written into Strata's data "
                         "folder)",
    "soak": "loads its factory set, or loads and saves buffer slot 8",
    "tier": "writes Strata's performance.data (the tier setting), in the window's first-run folder and never the "
            "player's",
    "proof6": "writes Strata's performance.data (the tier setting), in the window's first-run folder and never the "
              "player's",
    "transients_time": "loads the long file into a free buffer slot (its peaks and onsets files, buffers.data and "
                       "samples.data with it)",
    "proof5": "attaches a stand-in grid or arc whose keys change Strata's patterns, params and screen pages",
}
WINDOW_SET_LOAD = "loads a factory set (its scenes, settings and samples written into Strata's data folder)"


def require_window(rig, what, writes=None):
    """The kept folder of the rig's open set-aside window (#1792), or a
    refusal: `what` writes Strata's live data folder or session (`writes`
    says what, by default WINDOW_WRITES' entry for `what`), so it runs only
    while expected.json names the folder `device.sh set-aside` kept and that
    folder and the first-run data folder are both on the device."""
    writes = WINDOW_WRITES[what] if writes is None else writes
    window = (rig.read_json("expected.json", {}) or {}).get("set_aside")
    if not isinstance(window, str) or not KEPT_FOLDER.fullmatch(window):
        raise RigError("%s %s: it runs only inside the rig's set-aside window (open one with `step first_run`; "
                       "`step restore` closes it)" % (what, writes))
    try:
        rig.device.ssh("test -d dust/data/%s && test -d dust/data/strata" % window)
    except RigError as error:
        raise RigError("%s needs the rig's set-aside window, but dust/data/%s or the first-run dust/data/strata "
                       "is not on the device: %s" % (what, window, error)) from error
    return window


# device.sh set-aside's refusal while a kept folder is on the device
KEPT_EXISTS = "a kept folder exists already"


def require_no_window(rig, what):
    """For a step that sets the player's data folder aside itself
    (sections.OPENS_WINDOW): a refusal, read from the device's own listing,
    while a kept folder is there (a set-aside window open), which device.sh
    set-aside would refuse. The step's precondition, not a verdict on the
    device: its caller records none (round 1 of #2120's fix)."""
    kept = open_window(rig)
    if kept:
        raise RigError(no_window_text(what, "dust/data/" + kept))


def no_window_text(what, kept):
    return ("%s sets the player's data folder aside itself, which needs it in place with no kept folder on the "
            "device, but %s is there (a set-aside window is open): close it with `step restore` first (one the rig "
            "did not open: tools/factory/device.sh restore); nothing was set aside and no verdict is recorded"
            % (what, kept))


def confirmed(reply, line, what):
    """`reply`, when it holds the whole line `line` that acknowledges a
    removal or put-back of state outside Strata's session (#1796); a lost,
    late or failed answer, which the REPLs return as text, raises."""
    if not any(text.rstrip("\r").startswith(line) for text in (reply or "").split("\n")):
        raise RigError("%s unconfirmed: no %r line came back (%r); see device-rig.md for removing it by hand"
                       % (what, line, (reply or "")[-200:]))
    return reply


def sc_confirmed(device, text, line, what, wait=5.0):
    """`text` sent to sclang, its acknowledgement `line` required (confirmed)."""
    return confirmed(device.sc(text, wait=wait, until=line), line, what)


def file_transaction(rig, action, **arguments):
    with open(os.path.join(HERE, "kept_file.py"), encoding="utf-8") as handle:
        program = handle.read()
    args = ["python3", "-c", program, RIG_AUDIO, action, json.dumps(arguments)]
    reply = rig.device.ssh(" ".join(shlex.quote(arg) for arg in args))
    try:
        return json.loads(reply)
    except ValueError as error:
        raise RigError("unconfirmed file backup %s: %r" % (action, reply)) from error


class KeptFiles(dict):
    """The confirmed transaction for this file set, usable again after a partial restore."""
    def __init__(self, record):
        super().__init__(((folder, name), present) for folder, name, present in record["files"])
        self.record = record
        self.finished = False
        self.finishing = False

    def original(self, entry):
        index = list(self).index(entry)
        path = RIG_AUDIO + "/kept-files.active/"
        return path + str(index) if self[entry] else path + "manifest.json (absence of " + entry[1] + ")"


def owner_journal(record):
    # The workstation records whether keep_files actually released the workload.
    # If the log of an earlier run is unavailable, automatic recovery cannot
    # distinguish a lost activation reply from an interrupted authorized workload.
    host, folder = record["owner"]
    if host != socket.gethostname() or not re.fullmatch(r"[0-9a-f]{32}", record["token"]):
        raise RigError("backup owner unavailable: inspect the previous run before continuing")
    return Path(folder) / (".kept-files-" + record["token"])


# Each kept folder's name and identity: its filesystem, inode and change time. The name carries only the day, and
# a window reopened the same day keeps the same folder (the player's, set aside again: same name, same inode), but
# every rename sets the change time, so the identity tells two windows of one day apart (#2042). Nothing writes in
# the kept folder while the window is open. The listing ends with find's exit status, so an answer that is not its
# rows and status 0 (an error, a find without -printf, nothing at all) is never read as no window open (round 2)
WINDOW_LISTING = ("if [ -d dust/data ]; then find dust/data -maxdepth 1 -name 'strata-kept-*' "
                  "-printf '%f %D:%i:%C@\\n' 2>&1; echo \"rig-window-listing $?\"; "
                  "else echo 'rig-window-listing 0'; fi")  # no dust/data: no kept folder, so no window
WINDOW_ID = re.compile(r"\d+:\d+:\d+(?:\.\d+)?")
WINDOW_LISTED = re.compile(r"rig-window-listing (\d+)")


def open_window_identity(rig):
    """The set-aside window open on the device, read from the device itself:
    (its kept folder's name, its identity), or (None, None) when the
    player's folder is in place. An answer that does not parse as the
    listing's rows and its exit status 0 is refused, quoted, so no step
    keeps, moves or puts back anything on it. The identity read is logged
    when it changes."""
    answer = rig.device.ssh(WINDOW_LISTING)
    answer = answer if isinstance(answer, str) else ""
    lines = [line.strip() for line in answer.splitlines() if line.strip()]
    listed = WINDOW_LISTED.fullmatch(lines[-1]) if lines else None
    rows = [line.split(" ") for line in lines[:-1]]
    if (listed is None or listed.group(1) != "0"
            or any(len(row) != 2 or not KEPT_FOLDER.fullmatch(row[0]) or not WINDOW_ID.fullmatch(row[1])
                   for row in rows)):
        raise RigError("cannot read the set-aside window from the device: the listing answered %r, not a "
                       "`strata-kept-<day> <device>:<inode>:<change time>` row for each kept folder and its exit "
                       "status 0, so nothing is kept, moved or put back (the listing: %s)"
                       % (answer.strip()[-200:], WINDOW_LISTING))
    if len(rows) > 1:
        raise RigError("cannot tell which data folder is live: the kept folders are %r" % [row[0] for row in rows])
    identity = (rows[0][0], rows[0][1]) if rows else (None, None)
    log = getattr(rig, "log", None)
    if callable(log) and getattr(rig, "window_read", None) != identity:
        try:
            rig.window_read = identity
        except AttributeError:
            pass
        log("the device's set-aside window, as read: %s" % (" ".join(rows[0]) if rows else
                                                             "none open (the player's folder in place)"))
    return identity


def open_window(rig):
    """The open set-aside window's kept folder's name, or None."""
    return open_window_identity(rig)[0]


def live_folder_text(name):
    """What dust/data/strata is while the window `name` is open (#2044)."""
    return ("The live dust/data/strata is the open window's first-run folder, not the player's: the player's files "
            "are set aside in dust/data/%s until `step restore` brings them back" % name)


def window_text(name, identity):
    return "%s (kept folder %s)" % (name, identity) if name else "the player's folder"


def say(rig, text):
    (getattr(rig, "log", None) or print)(text)


# A backup recorded before #1792's windows: which data folder it was kept
# from is unknown, so nothing of it is applied
UNWINDOWED_BACKUP = (
    "an earlier rig's file backup (%s/kept-files.active, token %s) records no set-aside window, so the rig "
    "cannot tell whether it holds the player's files or a first run's, and puts nothing back. By hand: read its "
    "manifest.json (each file, and whether it existed); if it was kept with no window open and dust/data/strata "
    "is the player's folder again, copy each numbered original back over its file (and remove a file the "
    "manifest marks absent); otherwise put nothing back. Then remove kept-files.active and the journal "
    ".kept-files-%s in that run's output folder")


# A backup of the player's own files (kept with no window open) found while
# a window is open: never applied into the first-run folder, never discarded
PLAYER_S_OWN_WAITS = (
    "a backup of the player's own files (token %s, kept with no window open) waits while the set-aside window %s "
    "is open, and every step that keeps files refuses meanwhile. To go on: close the window with `step restore`; "
    "the next step that keeps files outside a window puts them back. By hand instead, once the window is closed: "
    "read %s/kept-files.active/manifest.json, copy each numbered original back over its file in dust/data/strata "
    "(and remove a file the manifest marks absent), then remove kept-files.active and the journal .kept-files-%s "
    "in that run's output folder")


def same_window(record, name, identity):
    """Whether a backup's record names the window (name, identity): none
    then and none now, or the same kept folder's name and identity (#2042:
    a backup kept in a window without its identity is from another)."""
    if "window" not in record or record["window"] != name:
        return False
    return name is None or record.get("window_id") == identity


def kept_here(rig, record):
    """Whether a backup was kept from the data folder live now: the same
    set-aside window, or none then and none now (#1792, #2042)."""
    return same_window(record, *open_window_identity(rig))


def recover_files(rig, previous):
    journal = owner_journal(previous)
    token = previous["token"]
    if "window" not in previous:
        raise RigError(UNWINDOWED_BACKUP % (RIG_AUDIO, token, token))
    # a backup is put back only into the data folder it was kept from (#1792 review): one kept inside a
    # window is never applied once that window has closed, and the player's own wait for theirs to return
    kept_in, now, now_id = previous["window"], *open_window_identity(rig)
    if not same_window(previous, now, now_id):
        if kept_in is None:
            raise RigError(PLAYER_S_OWN_WAITS % (token, now, RIG_AUDIO, token))
        if file_transaction(rig, "discard", token=token) != token:
            raise RigError("discard of a closed window's backup was not confirmed")
        journal.unlink(missing_ok=True)
        if now == kept_in:  # the same day's name, another window: its kept folder set aside again since
            opened = (" and another window of the same name is open (kept folder %s, this backup's %s: the "
                      "player's folder was put back and set aside again since)" % (
                          now_id, previous.get("window_id") or "not recorded"))
        else:
            opened = " and %s is open" % now if now else ""
        # what the live folder is: the player's with no window open, else the open window's first run (#2044)
        check = (live_folder_text(now) if now else
                 "Check that dust/data/strata holds the player's files and that no first-run folder is left")
        say(rig, "a file backup kept inside the set-aside window %s (token %s) was discarded, not put back: "
                 "that window is closed%s. It held the first run's copies; the player's files were set aside "
                 "meanwhile, so nothing of theirs was changed or is changed now. %s" % (kept_in, token, opened, check))
        return
    try:
        phase = journal.read_text()
    except OSError as error:
        raise RigError("backup owner receipt unread at %s; originals left in place" % journal) from error
    section4_phase = re.fullmatch(r"(prepared|started) section4 ([0-9a-f]{32}) ([1-9][0-9]*)", phase)
    if section4_phase:
        import section4
        phase, snapshot, count = section4_phase.groups()
        # a script load since the run cleared matron's snapshot and the params it would put back:
        # the files still come back (#1795)
        if section4.restore_parameters(rig, snapshot, int(count), started=phase == "started", allow_lost=True):
            say(rig, "a killed Section 4 run's parameter restore (snapshot %s) was lost with a script load; its "
                     "kept files are put back over the live ones in the same data folder, replacing whatever they "
                     "now hold: an edit made to them since the kill is overwritten" % snapshot)
    if phase == "prepared":
        if file_transaction(rig, "discard", token=token) != token:
            raise RigError("discard of an unstarted backup was not confirmed")
    elif phase == "started":
        put_back_files(rig, KeptFiles(previous))
    else:
        raise RigError("backup owner receipt is ambiguous at %s" % journal)
    journal.unlink(missing_ok=True)


def file_workload_phase(kept, phase):
    """Publish whether this confirmed group's caller can have changed the live files."""
    journal = owner_journal(kept.record)
    staged = journal.with_suffix(".part")
    staged.write_text(phase)
    os.replace(staged, journal)


def discard_unused_files(rig, kept):
    """The caller never released the file workload. Leave the live paths as they are."""
    if owner_journal(kept.record).read_text() != "prepared":
        file_workload_phase(kept, "prepared")
    recover_files(rig, kept.record)


def keep_files(rig, entries, defer_workload=False):
    """Only a complete manifest whose activation the host confirmed can authorize later restore."""
    entries = list(entries)
    if len(set(entries)) != len(entries):
        raise RigError("a file appears twice in the backup set")
    previous = file_transaction(rig, "inspect")
    if previous is not None:
        recover_files(rig, previous)
    token = uuid.uuid4().hex
    owner = [socket.gethostname(), os.path.abspath(rig.out)]
    window, window_id = open_window_identity(rig)  # the data folder these files are kept from (#2042)
    record = file_transaction(rig, "prepare", token=token, owner=owner, entries=entries, window=window,
                              window_id=window_id)
    if (not isinstance(record, dict) or record.get("token") != token or record.get("owner") != owner
            or "window" not in record or record["window"] != window or record.get("window_id") != window_id
            or not isinstance(record.get("files"), list) or len(record["files"]) != len(entries)
            or any(not isinstance(row, list) or len(row) != 3 or tuple(row[:2]) != entry or type(row[2]) is not bool
                   for row, entry in zip(record["files"], entries))):
        raise RigError("no complete device file backup receipt")
    journal = owner_journal(record)
    journal.write_text("prepared")
    if file_transaction(rig, "activate", token=token) != token:
        raise RigError("file backup activation was not confirmed")
    kept = KeptFiles(record)
    if not defer_workload:
        file_workload_phase(kept, "started")
    return kept


def put_back_files(rig, kept, retain_original=False, entries=None):
    """Restore every requested member; the device remembers each success for the next retry."""
    if kept.finished:
        return
    token = kept.record["token"]
    def finish():
        result = file_transaction(rig, "finish", token=token)
        if result == token:
            kept.finished = True
            owner_journal(kept.record).unlink(missing_ok=True)
        elif result != "outstanding":
            raise RigError("file restoration completion not acknowledged")
        kept.finishing = False

    if kept.finishing:
        finish()  # the last attempt might already have retired the whole manifest
    if not kept.finished:
        # every put-back, whoever asks for it, only into the data folder its files were kept from (#1792
        # round 2): across a window it puts back nothing and deletes nothing, and the backup stays for the
        # next step's recovery (recover_files), which discards or keeps it waiting, logged
        now = open_window_identity(rig)
        if not same_window(kept.record, *now):
            raise RigError("file backup %s was kept from %s, not the data folder live now (%s): nothing put back; "
                           "the next step that keeps files settles it" % (
                               token, window_text(kept.record["window"], kept.record.get("window_id") or "not recorded")
                               if "window" in kept.record else "an unrecorded folder", window_text(*now)))
        indices = [list(kept).index(entry) for entry in entries] if entries is not None else list(range(len(kept)))
        if file_transaction(rig, "restore", token=token, indices=indices, retain=retain_original) != token:
            raise RigError("file restoration not acknowledged")
        if not retain_original:
            kept.finishing = True
            finish()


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
    def repl(self, port, language, text, wait=5.0, until=None, *, exact=False):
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
            while not (until and repl.has_line(received, until, exact=exact)):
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
        data = text.encode("utf-8")
        if len(data) >= 4096 or any(byte in data for byte in (b"\r", b"\n", b"\0")):
            # Matron tries each physical line as an independent expression.
            # Preserve its expression-first semantics for the complete chunk.
            run = 'local f=load("return "..src..";","=rig") or assert(load(src,"=rig")); return f()'
            line = "local src=" + repl.lua_string(data) + "; " + run
            if len(line) < 4096:
                text = line
            else:
                key = "strata_rig_source_" + uuid.uuid4().hex
                lines = repl.lua_parts(data, key)
                # Release temporary storage before compilation or execution can fail.
                lines.append("local parts=" + key + "; " + key + "=nil; local src=table.concat(parts); "
                             + "assert(#src==%d); " % len(data) + run)
                text = "\n".join(lines)
        return self.repl(LUA_PORT, "lua", text, wait, until)

    def sc(self, text, wait=5.0, until=None):
        return self.repl(SC_PORT, "sc", text, wait, until)

    def lua_value(self, expression, wait=10.0, mark=None):
        """A Lua expression's value as text (tostring), or raises."""
        if mark is None:
            mark = "rig-value-" + uuid.uuid4().hex + ": "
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
        # Print on the same line as the final load. A thrown error skips the marker.
        token = uuid.uuid4().hex
        terminal = "rig-file-complete-" + token
        text = repl.lua_file_lines(path, "strata_rig_file_" + token)
        text += "; print(" + repl.lua_string(until.encode()) + '); print("' + terminal + '")'
        if len(text.rsplit("\n", 1)[-1]) >= 4096:
            raise RigError("Lua file completion line exceeds matron's input buffer")
        reply = self.repl(LUA_PORT, "lua", text, wait, terminal, exact=True)
        if not repl.has_line(reply, terminal, exact=True):
            raise RigError("Lua file %s did not finish: %r" % (path, reply[-300:]))
        return reply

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

