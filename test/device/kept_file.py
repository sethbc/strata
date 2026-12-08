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


def directory_name(value):
    return (isinstance(value, str) and bool(value) and "\0" not in value
            and value not in (".", "..") and ".." not in Path(value).parts
            and os.path.normpath(value) == value)


def validate_record(record):
    if not isinstance(record, dict) or not isinstance(record.get("token"), str) or not re.fullmatch(
            r"[0-9a-f]{32}", record["token"]):
        raise ValueError("invalid transaction token")
    owner = record.get("owner")
    if (not isinstance(owner, list) or len(owner) != 2 or not isinstance(owner[0], str)
            or not re.fullmatch(r"[A-Za-z0-9_.-]+", owner[0])
            or not directory_name(owner[1]) or not os.path.isabs(owner[1])):
        raise ValueError("invalid owner hostname or evidence directory")
    window = record.get("window")
    if window is not None and not (isinstance(window, str) and re.fullmatch(r"strata-kept-\d{4}-\d{2}-\d{2}", window)):
        raise ValueError("invalid set-aside window")
    # the window's kept folder's filesystem, inode and change time (#2042), only with a window
    window_id = record.get("window_id")
    if window_id is not None and not (window is not None and isinstance(window_id, str)
                                      and re.fullmatch(r"\d+:\d+:\d+(?:\.\d+)?", window_id)):
        raise ValueError("invalid set-aside window identity")
    files = record.get("files")
    if not isinstance(files, list):
        raise ValueError("invalid file list")
    seen = set()
    for row in files:
        if not isinstance(row, list) or len(row) != 3:
            raise ValueError("invalid transaction member")
        folder, name, present = row
        if (not directory_name(folder) or not directory_name(name) or Path(name).name != name
                or type(present) is not bool or (folder, name) in seen):
            raise ValueError("invalid or duplicate transaction member")
        seen.add((folder, name))


def read_record(path):
    if not regular(path):
        raise OSError("missing transaction record at %s" % path)
    try:
        record = json.loads(path.read_text())
        validate_record(record)
    except (ValueError, TypeError) as error:
        raise OSError("invalid transaction record at %s: %s" % (path, error)) from error
    return record


def manifest(folder):
    return read_record(folder / "manifest.json")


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


def transaction_files(folder, token=None):
    if not stat.S_ISDIR(folder.lstat().st_mode):
        raise OSError("expected a transaction directory at %s" % folder)
    entries = {path.name: path for path in folder.iterdir()}
    if not entries:
        return []
    for path in entries.values():
        regular(path)
    authority = entries.get("plan.json") or entries.get("manifest.json")
    if authority is None:
        raise OSError("missing cleanup authority; inspect %s" % folder)
    record = read_record(authority)
    files = record["files"]
    if token is not None and record["token"] != token:
        raise OSError("transaction token mismatch at %s" % authority)
    completed = "manifest.json" in entries
    if completed and authority.name == "plan.json" and not authority.samefile(entries["manifest.json"]):
        raise OSError("manifest does not match its preparation plan: %s" % folder)
    owned = {authority.name}
    for i, (_, _, present) in enumerate(files):
        if present:
            owned.add(str(i))
        if completed:
            owned.update(("intent-%d.json" % i, "intent-%d.part" % i, "done-%d" % i))
    if completed:
        owned.add("manifest.json")
    unexpected = entries.keys() - owned
    if unexpected:
        raise OSError("unexpected transaction entries in %s: %s" % (folder, sorted(unexpected)))
    # Keep the authority until all receipts it describes have been removed.
    return sorted(entries.values(), key=lambda path: (path == authority, path.name == "manifest.json", path.name))


def clear_retired(root, token=None):
    retired = root / "kept-files.retired"
    if os.path.lexists(retired):
        for path in transaction_files(retired, token):
            path.unlink()
        retired.rmdir()


def discard(root, folder):
    transaction_files(folder)  # refuse unexpected data before moving or unlinking anything
    clear_retired(root)
    folder.rename(root / "kept-files.retired")
    clear_retired(root)


def command(root, action, args):
    active = root / "kept-files.active"
    pending = root / "kept-files.pending"
    if action == "inspect":
        return manifest(active) if active.exists() else None
    token = args["token"]
    if action == "prepare":
        if active.exists():
            raise OSError("an earlier backup still needs recovery")
        clear_retired(root)
        if pending.exists():
            discard(root, pending)  # no caller had permission to begin this workload
        pending.mkdir()
        try:
            files = []
            for folder, name in args["entries"]:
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
                files.append([folder, name, exists])
            record = {"token": token, "owner": args["owner"], "files": files}
            if "window" in args:  # the data folder these were kept from (None: the player's own)
                record["window"] = args["window"]
            if "window_id" in args:  # that window's kept folder's identity (#2042; None: no window)
                record["window_id"] = args["window_id"]
            # An interrupted copy is confined to the unpublished group. Its
            # exact indexed name is already in the cleanup plan. Only the
            # final hard link makes this group eligible for activation.
            validate_record(record)
            plan = pending / "plan.json"
            plan.write_text(json.dumps(record))
            for index, (folder, name, exists) in enumerate(files):
                if exists:
                    shutil.copy2(Path(folder, name), pending / str(index))
            os.link(plan, pending / "manifest.json")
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
        clear_retired(root, token)  # a kill may have interrupted the final unlinks
        return token
    record = manifest(active)
    if record["token"] != token:
        raise OSError("refusing to change another backup transaction")
    files = record["files"]
    if action == "restore":
        restore(active, record, args["indices"], args["retain"])
    elif action == "finish":
        transaction_files(active, token)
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
