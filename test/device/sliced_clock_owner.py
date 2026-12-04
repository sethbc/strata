"""Recover only the clock settings changed by this sliced Link capture."""

import json
import math
import os
from pathlib import Path
import re
from tempfile import NamedTemporaryFile

from rig import new_evidence

KEYS = ("clock_source", "clock_tempo", "link_quantum", "link_start_stop_sync")
READ = "{" + ",".join(k + '=params:get("' + k + '")' for k in KEYS) + "}"


def number(value):
    # Lua 5.3 Number params preserve integer vs floating-point input. The
    # instrument snapshot distinguishes 70 from 70.0 even when the tempo agrees.
    if isinstance(value, str):
        value = json.loads(value)
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError("invalid clock setting")
    return value


def values(row):
    if set(row) != set(KEYS):
        raise ValueError("incomplete clock settings")
    return {k: number(row[k]) for k in KEYS}


def same(a, b):
    return all(abs(a[k] - b[k]) < (0.01 if k == "clock_tempo" else 1e-8) for k in KEYS)


def read(rig):
    return values(json.loads(rig.device.lua_value("rig.encode_json(" + READ + ")")))


def clock_marker(rig, token, remove=False):
    from sliced_link_fixture import OWNER, remote_program

    if not re.fullmatch(r"[a-f0-9]{32}", token):
        raise ValueError("unknown clock capture")
    answer = remote_program(
        rig.device,
        """
from pathlib import Path
import json, os, sys
owner=Path(sys.argv[1])
token=sys.argv[2]
if owner.is_symlink() or json.loads(owner.read_text())["token"]!=token:
    raise ValueError("foreign clock owner")
marker=owner.with_name("sliced-clock-"+token+".restored")
if marker.is_symlink() or (marker.exists() and not marker.samefile(owner)):
    raise ValueError("foreign clock acknowledgment")
present=marker.exists()
if present and sys.argv[3]=="remove":
    marker.unlink()
    parent=os.open(str(owner.parent),os.O_RDONLY); os.fsync(parent); os.close(parent)
print("restored" if present else "absent")
""",
        OWNER,
        token,
        "remove" if remove else "read",
    ).strip()
    if answer not in ("restored", "absent"):
        raise ValueError("unreadable clock acknowledgment")
    return answer == "restored"


def acknowledgment(token, original):
    import norns
    import shlex
    from sliced_link_fixture import OWNER

    if not re.fullmatch(r"[a-f0-9]{32}", token):
        raise ValueError("unknown clock capture")
    owner = Path(norns.home()) / OWNER
    marker = owner.with_name("sliced-clock-" + token + ".restored")
    command = (
        "ln -- "
        + shlex.quote(str(owner))
        + " "
        + shlex.quote(str(marker))
        + " && sync -f "
        + shlex.quote(str(marker))
    )
    checks = " and ".join(
        f'math.abs(params:get("{k}")-({v!r})) < {0.01 if k == "clock_tempo" else 1e-8}'
        for k, v in values(original).items()
    )
    return (
        " if "
        + checks
        + " then local ok=os.execute("
        + norns.lua_quote(command)
        + "); assert(ok==true or ok==0) end;"
    )


def conditional_change(rig, allowed, updates, ack_token=None, ack_state=None):
    # The comparison and writes run in one non-yielding matron callback.
    allowed = [values(v) for v in allowed]
    updates = {k: number(v) for k, v in updates.items()}
    if not set(updates).issubset(KEYS):
        raise ValueError("unexpected clock update")
    matches = []
    for state in allowed:
        matches.append(
            "("
            + " and ".join(
                f'math.abs(params:get("{key}")-({v!r})) < {0.01 if key == "clock_tempo" else 1e-8}'
                for key, v in state.items()
            )
            + ")"
        )
    ack = acknowledgment(ack_token, ack_state or updates) if ack_token is not None else ""
    commands = []
    for key, v in updates.items():
        commands.append(f'params:set("{key}",{v!r});')
        if ack_state is not None:
            # norns Number:set skips numerically equal values. Preserve the
            # original Lua subtype silently when a Link update changed it.
            kind, field = (1, "value") if key in ("clock_tempo", "link_quantum") else (2, "selected")
            commands.append(
                f'if math.type and params:get("{key}")=={v!r} and '
                f'math.type(params:get("{key}"))~=math.type({v!r}) then '
                f'local p=params:lookup_param("{key}"); assert(p.id=="{key}" and p.t=={kind} '
                f"and p.{field}=={v!r}); p.{field}={v!r} end;"
            )
    updates = " ".join(commands) + ack
    expression = (
        "(function() if "
        + " or ".join(matches)
        + " then "
        + updates
        + " end return rig.encode_json("
        + READ
        + ") end)()"
    )
    return values(json.loads(rig.device.lua_value(expression)))


def snapshot(path, data):
    """Persist before the matron mutation. Every update has a separate evidence filename."""
    if path.exists():
        raise ValueError("clock checkpoint already exists")
    path = new_evidence(path)
    with NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as handle:
        json.dump(data, handle)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(handle.name, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


class ClockOwner:
    def __init__(self, rig, directory, token):
        if not re.fullmatch("[0-9a-f]{32}", token) or directory.name != token:
            raise ValueError("unknown clock owner")
        self.rig, self.directory, self.token = rig, directory, token
        self.original = None
        self.allowed = []
        self.number = 0

    def begin(self, original):
        current = read(self.rig)
        self.original = values(original)
        if not same(current, self.original):
            raise ValueError("different clock before Link setup")
        self.allowed = [self.original]

    def allow(self, updates, extra_tempos=()):
        current = read(self.rig)
        if self.original is None or not any(same(current, v) for v in self.allowed):
            raise ValueError("different clock before the requested change")
        if any(k not in KEYS for k in updates):
            raise ValueError("unexpected clock field")
        allowed = [current]
        for key, value in updates.items():
            allowed.append(values(dict(allowed[-1], **{key: value})))
        final = allowed[-1]
        for tempo in extra_tempos:
            allowed.append(values(dict(final, clock_tempo=tempo)))
        self.number += 1
        snapshot(
            self.directory / f"clock-change-{self.number:03d}.json",
            dict(owner=self.token, number=self.number, original=self.original, allowed=allowed),
        )
        self.allowed = allowed
        return current

    def change(self, updates, extra_tempos=()):
        updates = {k: self.original[k] if number(v) == self.original[k] else v for k, v in updates.items()}
        original = self.allow(updates, extra_tempos)
        current = conditional_change(self.rig, [original], updates)
        wanted = values(dict(original, **updates))
        allowed = [wanted] + [dict(wanted, clock_tempo=v) for v in extra_tempos]
        if not any(same(current, v) for v in allowed):
            raise ValueError("different clock during the requested change")


def recover(rig, directory, token):
    receipt = directory / "clock-restored.json"
    if receipt.exists():
        if json.loads(receipt.read_text())["owner"] != token:
            raise ValueError("different clock recovery receipt")
        clock_marker(rig, token, remove=True)
        return
    changes = sorted(directory.glob("clock-change-*.json"))
    if not changes:
        return
    row = json.loads(changes[-1].read_text())
    if row["owner"] != token or directory.name != token or row["number"] != len(changes):
        raise ValueError("incomplete clock ownership history")
    original = values(row["original"])
    # Each callback can set its field and then throw in that field's action.
    # The durable intent admits just its two endpoint states on a retry.
    if not clock_marker(rig, token):
        phases = sorted(directory.glob("clock-rollback-*.json"))
        completed = len(phases)
        if completed > len(KEYS):
            raise ValueError("unexpected clock rollback history")
        actual = read(rig)
        if completed:
            current = json.loads(phases[-1].read_text())
            if (
                current["owner"] != token
                or current["number"] != completed
                or current["key"] != KEYS[completed - 1]
            ):
                raise ValueError("different clock rollback owner")
            allowed = [values(current["before"]), values(current["after"])]
        else:
            allowed = [values(v) for v in row["allowed"]] + [original]
        if not any(same(actual, v) for v in allowed):
            raise ValueError("different clock retained during sliced capture recovery")
        for index in range(max(0, completed - 1), len(KEYS)):
            key = KEYS[index]
            if index + 1 > completed:
                after = dict(actual, **{key: original[key]})
                snapshot(
                    directory / f"clock-rollback-{index + 1:02d}.json",
                    dict(owner=token, number=index + 1, key=key, before=actual, after=after),
                )
            else:
                after = values(current["after"])
            ack = token if index == len(KEYS) - 1 else None
            actual = conditional_change(
                rig, [actual], {key: original[key]}, ack_token=ack, ack_state=original
            )
            if not same(actual, after):
                raise ValueError("different clock retained or original unavailable")
        if not clock_marker(rig, token):
            raise ValueError("missing device clock acknowledgment")
    snapshot(receipt, dict(owner=token, restored=original))
    clock_marker(rig, token, remove=True)
