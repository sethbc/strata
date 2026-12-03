"""Run over ssh. The rig lock serializes these file backup transactions on a device."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile


def regular(path):
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(mode):
        raise OSError("expected a regular file at %s" % path)
    return True


def publish(target, source):
    # A short copy never publishes even a partial original.
    fd, temporary = tempfile.mkstemp(prefix=".strata-rig-copy-", suffix=".part", dir=target.parent)
    os.close(fd)
    try:
        shutil.copy2(source, temporary)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def manifest(folder):
    return json.loads((folder / "manifest.json").read_text())


def signature(path):
    if not regular(path):
        return None
    info = path.stat()
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return [digest.hexdigest(), stat.S_IMODE(info.st_mode), info.st_mtime_ns]


def restore_paths(active, token, index, live):
    return (active / ("intent-%d.json" % index),
            live.parent / (".strata-rig-restore-%s-%d" % (token, index)))


def restore_one(active, token, index, live, present, retain):
    original = active / str(index)
    done = active / ("done-%d" % index)
    intent, temporary = restore_paths(active, token, index, live)
    if regular(done):
        return

    if not regular(intent):
        before = signature(live)
        if present:
            publish(temporary, original)
            operation = "replace"
        else:
            if regular(temporary):
                raise OSError("unclaimed restore temporary at %s" % temporary)
            operation = "remove" if before is not None else "none"
        plan = {"before": before, "operation": operation, "retain": retain}
        staged = intent.with_suffix(".part")
        staged.write_text(json.dumps(plan))
        os.replace(staged, intent)
    else:
        plan = json.loads(intent.read_text())

    # For a replace, consuming the prepared file proves the rename happened.
    # For a removal, the displaced file proves it. The proof survives a lost
    # done marker: a retry cannot undo a subsequent user edit.
    operation = plan["operation"]
    pending = ((operation == "replace" and regular(temporary))
               or (operation == "remove" and not regular(temporary)))
    if pending:
        if signature(live) != plan["before"]:
            raise OSError("live file changed after restore preparation: %s" % live)
        if operation == "replace":
            os.replace(temporary, live)
        else:
            os.replace(live, temporary)
    elif plan["retain"] and not retain and signature(live) != (signature(original) if present else None):
        raise OSError("file changed after an uncertain cleanup; inspect the retained original: %s" % live)

    if not retain:
        done.touch(exist_ok=False)


def restore(active, record, requested, retain):
    failures = []
    for index, (folder, name, present) in enumerate(record["files"]):
        if index not in requested:
            continue
        live = Path(folder, name)
        try:
            restore_one(active, record["token"], index, live, present, retain)
        except OSError as error:
            failures.append("%s: %s" % (live, error))
    if failures:
        raise OSError("; ".join(failures))


TRANSACTION_FILE = re.compile(
    r"manifest\.json|[0-9]+|done-[0-9]+|intent-[0-9]+\.(?:json|part)|"
    r"\.strata-rig-copy-[a-z0-9_]{8}\.part"
)


def transaction_files(folder):
    if not stat.S_ISDIR(folder.lstat().st_mode):
        raise OSError("expected a transaction directory at %s" % folder)
    entries = list(folder.iterdir())
    for entry in entries:
        if not TRANSACTION_FILE.fullmatch(entry.name) or not regular(entry):
            raise OSError("unexpected transaction entry: %s" % entry)
    return entries


def discard(root, folder):
    # Retire atomically, then unlink only the flat files this helper creates.
    entries = transaction_files(folder)
    retired = root / "kept-files.retired"
    if os.path.lexists(retired):
        for entry in transaction_files(retired):
            entry.unlink()
        retired.rmdir()
    folder.rename(retired)
    for entry in entries:
        (retired / entry.name).unlink()
    retired.rmdir()


def command(root, action, args):
    active = root / "kept-files.active"
    pending = root / "kept-files.pending"
    if action == "inspect":
        return manifest(active) if active.exists() else None
    token = args["token"]
    if action == "prepare":
        if active.exists():
            raise OSError("an earlier backup still needs recovery")
        if pending.exists():
            discard(root, pending)  # no caller had permission to begin this workload
        pending.mkdir()
        try:
            files = []
            for index, (folder, name) in enumerate(args["entries"]):
                live, legacy = Path(folder, name), root / ("kept-" + name)
                if regular(root / ("kept-" + name + ".absent")):
                    raise OSError("old uncommitted absence receipt needs inspection: %s" % live)
                exists = regular(live)
                if regular(legacy):
                    # Older norns.keep_files used kept-<name> without a complete
                    # manifest. A divergent copy cannot prove a workload ran.
                    if signature(legacy) != signature(live):
                        raise OSError("divergent legacy original; inspect both %s and %s" % (legacy, live))
                    legacy.unlink()
                if exists:
                    publish(pending / str(index), live)
                files.append([folder, name, exists])
            record = {"token": token, "owner": args["owner"], "files": files}
            (pending / "manifest.json").write_text(json.dumps(record))
            return record
        except BaseException:
            discard(root, pending)
            raise
    if action == "activate":
        if manifest(pending)["token"] != token or active.exists():
            raise OSError("backup changed before activation")
        pending.rename(active)
        return token
    if not active.exists() and action == "finish":
        return token  # the acknowledgement of an already completed finish was lost
    record = manifest(active)
    if record["token"] != token:
        raise OSError("refusing to change another backup transaction")
    files = record["files"]
    if action == "restore":
        restore(active, record, args["indices"], args["retain"])
    elif action == "finish":
        if not all(regular(active / ("done-%d" % i)) for i in range(len(files))):
            return "outstanding"
        for i, (folder, name, _) in enumerate(files):
            intent, temporary = restore_paths(active, token, i, Path(folder, name))
            if json.loads(intent.read_text())["operation"] == "remove" and regular(temporary):
                temporary.unlink()
        discard(root, active)
    elif action == "discard":
        discard(root, active)  # owner confirmed it never released the workload
    else:
        raise ValueError("unknown action " + action)
    return token


if __name__ == "__main__":
    print(json.dumps(command(Path(sys.argv[1]), sys.argv[2], json.loads(sys.argv[3]))))
