"""Sent over ssh by norns.keep_files to preserve one device file across a rig workload."""
import os
from pathlib import Path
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


def publish(target, source=None):
    # Neither a short copy nor a lost connection can publish a partial original.
    fd, temporary = tempfile.mkstemp(prefix=".strata-rig-copy-", suffix=".part", dir=target.parent)
    os.close(fd)
    try:
        if source is None:
            Path(temporary).write_bytes(b"absent\n")
        else:
            shutil.copy2(source, temporary)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def preserve(action, live, copy, retain):
    absent = copy.with_name(copy.name + ".absent")
    has_copy, has_marker = regular(copy), regular(absent)
    if has_marker and (has_copy or absent.read_bytes() != b"absent\n"):
        raise OSError("ambiguous original at %s" % copy)

    exists = regular(live)
    if action == "keep" and not (has_copy or has_marker):
        if exists:
            publish(copy, live)
        else:
            publish(absent)
        return "present" if exists else "absent"

    # A previous interrupted run's original stays in place throughout recovery.
    # A put-back also checks the host's receipt against what the device kept.
    original = "present" if has_copy else "absent"
    if not (has_copy or has_marker) or action not in ("keep", original):
        raise OSError("missing or conflicting receipt for %s" % live)
    if has_copy:
        publish(live, copy)
    elif exists:
        live.unlink()
    if action != "keep" and not retain:
        (copy if has_copy else absent).unlink()
    return original


if __name__ == "__main__":
    action, live, copy, retain = sys.argv[1:]
    print(preserve(action, Path(live), Path(copy), retain == "retain"))
