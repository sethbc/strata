"""Bounded JACK capture and restartable transfer of the two original §12.2 WAVs."""

from contextlib import contextmanager
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid


TAKE_SECONDS = 78
TOKEN = re.compile(r"[0-9a-f]{32}")
SIDES = ("device", "host")


def _sync_directory(directory):
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _publish_json(path, data):
    """Publish once. An interrupted attempt or concurrent recovery cannot replace a receipt."""
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as temp:
        try:
            json.dump(data, temp, sort_keys=True)
            temp.flush()
            os.fsync(temp.fileno())
            try:
                os.link(temp.name, path)
            except FileExistsError:
                if _read_json(path) != data:
                    raise ValueError(f"conflicting recorder receipt {path.name}")
            _sync_directory(path.parent)
        finally:
            os.unlink(temp.name)


def _read_json(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"unexpected recorder receipt {path.name}")
    return json.loads(path.read_bytes())


def _fingerprint(handle):
    digest = hashlib.sha256()
    size = 0
    while block := handle.read(128 * 1024):
        digest.update(block)
        size += len(block)
    return {"size": size, "sha256": digest.hexdigest()}


def _lock(handle, operation, seconds):
    until = time.monotonic() + seconds
    while True:
        try:
            fcntl.flock(handle, operation | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            if time.monotonic() >= until:
                raise TimeoutError("owned recorder is still busy")
            time.sleep(0.1)


def _record(wav, seconds, ports):
    if not 1 <= seconds <= 90 or not 1 <= len(ports) <= 5:
        raise ValueError("unexpected duration or port count")
    poll = select.poll()
    poll.register(sys.stdin.fileno(), select.POLLIN | select.POLLHUP | select.POLLERR)
    args = ["jack_rec", "-b", "16", "-d", str(seconds), "-f", f"/proc/self/fd/{wav.fileno()}", *ports]
    parent = os.getpid()
    prctl = ctypes.CDLL(None, use_errno=True).prctl

    def stop_on_parent_death():
        # This helper runs alone on Linux. Cover death both before and after prctl.
        if prctl(1, signal.SIGINT, 0, 0, 0) != 0 or os.getppid() != parent:
            os._exit(1)

    with subprocess.Popen(args, pass_fds=(wav.fileno(),), stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, preexec_fn=stop_on_parent_death,
                          env=dict(os.environ, JACK_NO_START_SERVER="1")) as process:
        until = time.monotonic() + seconds + 8
        heartbeat = time.monotonic()
        interrupted = False
        try:
            while process.poll() is None:
                disconnected = False
                if poll.poll(100):
                    if os.read(sys.stdin.fileno(), 128):
                        heartbeat = time.monotonic()
                    else:
                        disconnected = True
                if disconnected or time.monotonic() >= min(until, heartbeat + 5):
                    interrupted = True
                    process.send_signal(signal.SIGINT)
                    break
            process.wait(timeout=3)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=3)
            os.fsync(wav.fileno())
        return int(interrupted or process.returncode != 0)


def _endpoint(operation, key, *args):
    """Self-contained endpoint code, also sent to the device over the recorder's SSH session."""
    if not re.fullmatch(r"[0-9a-f]{32}-[0-9a-f]{32}-(host|device)-[0-9a-f]{32}", key):
        raise ValueError("unknown recorder identity")
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    folder = state / "strata" / "sliced-recorders"
    path = folder / (key + ".wav")
    if operation == "record":
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600)
        with os.fdopen(fd, "r+b") as wav:
            fcntl.flock(wav, fcntl.LOCK_EX)
            _sync_directory(folder)
            return _record(wav, int(args[0]), args[1:])
    if operation not in ("inspect", "fetch", "release"):
        raise ValueError("unknown recorder operation")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        if operation == "inspect":
            print("null")
            return 0
        if operation == "release":
            return 0
        raise
    with os.fdopen(fd, "rb") as wav:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("unexpected recorder spool")
        _lock(wav, fcntl.LOCK_EX, TAKE_SECONDS + 15)
        if operation == "fetch":
            shutil.copyfileobj(wav, sys.stdout.buffer, 128 * 1024)
            sys.stdout.buffer.flush()
        else:
            fingerprint = _fingerprint(wav)
            if operation == "inspect":
                print(json.dumps(fingerprint))
            else:
                if fingerprint != {"size": int(args[0]), "sha256": args[1]}:
                    raise ValueError("recorder spool changed before release")
                if not os.path.samestat(os.fstat(fd), path.lstat()):
                    raise ValueError("recorder spool replaced before release")
                path.unlink()
                _sync_directory(folder)
    return 0


def _command(rig, side, *args):
    if side == "host":
        return [sys.executable, "-B", __file__, *args]
    remote = shlex.join(["python3", "-B", "-c", Path(__file__).read_text(), *args])
    return ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=3", rig.device.target, remote]


def _scope(destination, side):
    parts = destination.parent.parts
    capture = destination.parent.name
    if (side not in SIDES or len(parts) < 3 or parts[-3:-1] != ("12", "sliced-link") or
            not TOKEN.fullmatch(capture) or destination.parent.resolve() != destination.parent.absolute()):
        raise ValueError("unexpected recorder capture folder")
    match = re.fullmatch(side + r"-([0-9a-f]{32})\.wav", destination.name)
    if not match:
        raise ValueError("unexpected recorder take name")
    return capture, match[1]


def _target(rig, side):
    return rig.device.target if side == "device" else socket.gethostname()


def start_recorder(rig, side, ports, destination):
    """Durably register the spool before starting its writer. Stdin leases the acquisition."""
    capture, take = _scope(destination, side)
    owner = {"capture": capture, "take": take, "side": side, "target": _target(rig, side),
             "nonce": uuid.uuid4().hex}
    key = "-".join((capture, take, side, owner["nonce"]))
    if os.path.lexists(destination):
        raise FileExistsError(destination)
    with destination.with_suffix(".log").open("xb") as log:
        # A recovery waits for this child's SSH/local launcher even after collector death.
        fcntl.flock(log, fcntl.LOCK_EX)
        _publish_json(destination.with_suffix(".owner.json"), owner)
        process = subprocess.Popen(_command(rig, side, "record", key, str(TAKE_SECONDS), *ports),
                                   stdin=subprocess.PIPE, stdout=log, stderr=log, bufsize=0)

    def keep_alive():
        while process.poll() is None:
            try:
                process.stdin.write(b".")
            except (ValueError, OSError):
                return
            time.sleep(1)

    threading.Thread(target=keep_alive, daemon=True).start()
    return process


def _file(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"unexpected archived recorder WAV {path.name}")
    with path.open("rb") as handle:
        return dict(name=path.name, **_fingerprint(handle))


def _settle(rig, side, wav):
    capture, take = _scope(wav, side)
    owner = _read_json(wav.with_suffix(".owner.json"))
    nonce = owner.get("nonce")
    if (not isinstance(nonce, str) or not TOKEN.fullmatch(nonce) or
            owner != dict(capture=capture, take=take, side=side, target=_target(rig, side), nonce=nonce)):
        raise ValueError("recorder registration does not match original capture and endpoint")
    key = "-".join((capture, take, side, nonce))
    log = wav.with_suffix(".log")
    if log.is_symlink() or not log.is_file():
        raise ValueError("recorder registration lacks its launcher log")
    with log.open("rb") as lease:
        # Serialize acquisition, concurrent recovery and final release of this one spool.
        _lock(lease, fcntl.LOCK_EX, TAKE_SECONDS + 30)

        def run(operation, *args, output=subprocess.PIPE):
            command = _command(rig, side, operation, key, *args)
            result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=output,
                                    stderr=subprocess.PIPE, timeout=TAKE_SECONDS + 30)
            if result.returncode:
                raise RuntimeError(f"{side} {operation} exited {result.returncode}: "
                                   + result.stderr.decode(errors="replace")[-250:])
            return result.stdout

        partial = wav.with_suffix("." + nonce + ".part")
        # If the collector died during fetch, the old SSH child can only finish
        # writing the unlinked inode. Its replacement gets a new one.
        if os.path.lexists(partial):
            if partial.is_symlink() or not partial.is_file():
                raise ValueError("unexpected recorder transfer partial")
            partial.unlink()
        verified = wav.with_suffix(".verified.json")
        released = wav.with_suffix(".released.json")
        archived = _file(wav) if os.path.lexists(wav) else None
        if os.path.lexists(released):
            if archived is None or _read_json(released) != dict(owner=owner, file=archived):
                raise ValueError("previously released recorder WAV changed")
            return archived
        source = json.loads(run("inspect"))
        if source is None:
            if archived is None and not os.path.lexists(verified):
                return None  # The endpoint confirms this registered writer never produced a spool.
            if archived is None or _read_json(verified) != dict(owner=owner, file=archived):
                raise ValueError("owned recorder spool missing before verified archival")
        else:
            if (not isinstance(source, dict) or set(source) != {"size", "sha256"} or
                    type(source["size"]) is not int or source["size"] < 0 or
                    not re.fullmatch(r"[0-9a-f]{64}", source["sha256"])):
                raise ValueError("invalid endpoint fingerprint")
            expected = dict(name=wav.name, **source)
            if archived is None:
                with partial.open("x+b") as temp:
                    try:
                        run("fetch", output=temp)
                        temp.seek(0)
                        if _fingerprint(temp) != source:
                            raise ValueError("transferred WAV differs from endpoint size or SHA-256")
                        os.fsync(temp.fileno())
                        os.link(partial, wav)
                        _sync_directory(wav.parent)
                    finally:
                        partial.unlink()
                archived = _file(wav)
            if archived != expected:
                raise ValueError("archived recorder WAV differs from original spool")
            _publish_json(verified, dict(owner=owner, file=archived))
            run("release", str(source["size"]), source["sha256"])
        _publish_json(released, dict(owner=owner, file=archived))
        return archived


def recover_owned_recorders(rig, original_dir, capture_id):
    """Revisit both registered endpoints under the original archive, even after a failed finish."""
    original = Path(original_dir)
    if (not TOKEN.fullmatch(capture_id) or original.parts[-2:] != ("sliced-link", capture_id)
            or original.resolve() != original.absolute()):
        raise ValueError("unknown original recorder owner")
    folder = original.parent.parent / "12" / "sliced-link" / capture_id
    if folder.resolve() != folder.absolute():
        raise ValueError("unexpected recorder archive link")
    takes = set()
    for owner in folder.glob("*.owner.json"):
        match = re.fullmatch(r"(host|device)-([0-9a-f]{32})\.owner\.json", owner.name)
        if not match:
            raise ValueError("unexpected recorder owner filename")
        takes.add(match[2])
    for selected in folder.glob("*-selected.json"):
        take = selected.name.removesuffix("-selected.json")
        if not TOKEN.fullmatch(take) or _read_json(selected)["id"] != take:
            raise ValueError("unexpected recorder registration")
        takes.add(take)
    failures = []
    for take in sorted(takes):
        files, errors = {}, []
        for side in SIDES:
            wav = folder / f"{side}-{take}.wav"
            try:
                if os.path.lexists(wav.with_suffix(".owner.json")):
                    entry = _settle(rig, side, wav)
                else:
                    if any(os.path.lexists(wav.with_suffix(ext)) for ext in (".verified.json", ".released.json")):
                        raise ValueError("missing original recorder registration")
                    entry = _file(wav) if os.path.lexists(wav) else None
                if entry:
                    files[side] = entry
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
                errors.append(f"{side}: {exc}")
        if errors:
            failures.extend(errors)
            continue
        finished = folder / (take + "-recorders-finished.json")
        if finished.exists() and _read_json(finished).get("files") == files:
            continue
        _publish_json(folder / (take + "-orphaned-recorders.json"),
                      dict(capture=capture_id, id=take, files=files, complete=False))
    if failures:
        raise RuntimeError("; ".join(failures))


@contextmanager
def recordings(rig, folder, context, pair, take, save):
    """Capture both endpoint WAVs and journal independent transfer outcomes."""
    from sliced_presentation import ENGINE, OUTPUT

    ident = take["id"]
    capture = Path(folder).name
    if (not TOKEN.fullmatch(ident) or not TOKEN.fullmatch(capture) or
            Path(folder).parts != ("12", "sliced-link", capture) or context.get("capture", capture) != capture):
        raise ValueError("unexpected recorder capture or take")
    files, errors = {}, []
    take.update(files=files, recorder_errors=errors,
                ports=dict(host=["LinkHut:out_1", pair.host_port], device=[*ENGINE, *OUTPUT, pair.device_port]))
    start = time.monotonic()
    processes, paths = {}, {}
    save("recorder-ports")
    try:
        for side in SIDES:
            name = f"{side}-{ident}.wav"
            if os.path.lexists(Path(rig.out, folder, name)):
                raise FileExistsError(name)
            paths[side] = Path(rig.evidence_path(folder, name, run=context))
            processes[side] = start_recorder(rig, side, take["ports"][side], paths[side])
        yield
    except BaseException:
        for process in processes.values():
            process.stdin.close()
        raise
    finally:
        for side, process in processes.items():
            try:
                if process.wait(timeout=max(1, start + TAKE_SECONDS + 30 - time.monotonic())):
                    errors.append(f"{side} jack_rec exited unsuccessfully")
            except subprocess.TimeoutExpired:
                process.stdin.close()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
                errors.append(f"{side} jack_rec timed out")
            finally:
                process.stdin.close()
        take["recorded_interval"] = [start, time.monotonic()]
        for side, path in paths.items():
            try:
                entry = _settle(rig, side, path)
                if entry is None:
                    raise ValueError("owned recorder produced no spool")
                files[side] = entry
                save(side + "-wav")
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
                errors.append(f"{side} recorder: {exc}")
        save("recorders-finished")
    if errors:
        raise RuntimeError("; ".join(errors))


if __name__ == "__main__":
    sys.exit(_endpoint(*sys.argv[1:]))
