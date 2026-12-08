"""Section 12.2: the actual sliced Strata output and the separate, recorded LinkHut metronome."""

from collections import Counter
from contextlib import contextmanager
from functools import partial
import math
import os
import time
from pathlib import Path
import re

import link_peer
import sliced_audio
import sliced_presentation as presentation
from section8_timing import board
from sliced_recorders import TAKE_SECONDS, recordings, recover_owned_recorders

ARMS = (("stretch", 90), ("stretch", 120), ("stretch", 160), ("repitch", 90))
SOURCE_SHA256 = "0f20b83b4f2431fac42893e42ba05b736b07e87e9883201ee99ffe1d6ff3fe4c"


def verified_path(folder, receipt):
    name = receipt["name"]
    if not isinstance(name, str) or not re.fullmatch(r"[a-zA-Z0-9_-]+\.wav", name):
        raise ValueError("unexpected WAV name")
    path = folder / name
    if (
        path.is_symlink()
        or not path.is_file()
        or type(receipt.get("size")) is not int
        or path.stat().st_size != receipt["size"]
        or sliced_audio.digest(path) != receipt["sha256"]
    ):
        raise ValueError(f"missing or changed {name}")
    return path


def finite_bpm(value):
    return type(value) in (int, float) and math.isfinite(value)


def bpm_matches(value, expected):
    return finite_bpm(value) and abs(value - expected) < 0.01


def peer_coverage(monitor, bpm, interval):
    rows = monitor.get("rows") or []
    if (
        not rows
        or monitor.get("overflow")
        or monitor.get("mismatches") != 0
        or monitor.get("samples", 0) < len(rows)
        or monitor.get("max_gap_s", math.inf) > link_peer.MAX_REPORT_GAP
        or not monitor["began_s"] <= interval[0] < interval[1] <= monitor["ended_s"]
        or interval[1] - interval[0] < 60
    ):
        return False
    before = monitor["began_s"]
    for row in rows:
        at = row["host_s"]
        if (
            not 0 <= at - before <= link_peer.MAX_REPORT_GAP
            or row.get("enabled") is not True
            or row.get("playing") is not True
            or row.get("peers") != 1
            or row.get("quantum") != 4
            or not bpm_matches(row["bpm"], bpm)
        ):
            return False
        before = at
    return 0 <= monitor["ended_s"] - before <= link_peer.MAX_REPORT_GAP


def combine_arms(results):
    """A measured failure survives an absent companion. Each repitched slice must sound lower."""
    by_arm = {}
    for row in results:
        if row["channels"]:
            by_arm.setdefault((row["mode"], row["bpm"]), []).append(row["channels"])
    problems = [
        f"{r['mode']} {r['bpm']}: {r.get('detail', 'audio fault')}"
        + (f" (take {r['id']})" if "id" in r else "")
        for r in results
        if r["verdict"] == "FAILED"
    ]
    complete = (
        len(by_arm) == len(results)
        and set(by_arm) == set(ARMS)
        and all(
            r["verdict"] == "PASSED"
            and len(r["channels"]) == 2
            and all(len(ch["steps"]) == 2 * r["bpm"] for ch in r["channels"])
            for r in results
        )
    )
    stretch = by_arm.get(("stretch", 90), [])
    repitch = by_arm.get(("repitch", 90), [])
    paired_channels = zip(stretch[0], repitch[0]) if len(stretch) == len(repitch) == 1 else ()
    ratios = []
    for channel, (left, right) in enumerate(paired_channels, 1):
        if len(left["steps"]) != 180 or len(right["steps"]) != 180:
            continue
        failures = []
        for i, (reference, pitched) in enumerate(zip(left["steps"], right["steps"])):
            hz, lower = reference["dominant_hz"], pitched["dominant_hz"]
            if reference["slice"] != i % 8 + 1 or pitched["slice"] != i % 8 + 1 or not hz or not lower:
                continue
            ratio = lower / hz
            ratios.append(ratio)
            if not 0.72 <= ratio <= 0.78:
                failures.append((i + 1, ratio))
        if failures:
            first, value = failures[0]
            problems.append(
                f"90 BPM repitch/90 stretch ratio outside 0.72–0.78 on {len(failures)} steps "
                f"in channel {channel}, first at step {first} ({value:.3f})"
            )
    if problems:
        return "FAILED", "; ".join(problems)
    if not complete or len(ratios) != 360:
        return (
            "NOT YET",
            "four separately qualified one-minute physical takes and their paired pitches required",
        )
    return "PASSED", (
        f"stretch at 90/120/160 and repitch at 90: all 920 eighths in each channel; "
        f"pitch ratios {min(ratios):.3f} to {max(ratios):.3f}"
    )


def qualified_setup(data):
    import link_clock

    try:

        def peer(row, bpm):
            return (
                row["enabled"] is True
                and row["peers"] == 1
                and row["quantum"] == 4
                and bpm_matches(row["bpm"], bpm)
            )

        detached = data["detached"]
        bpm = detached["device"]["bpm"]
        outbound, inbound = data["device_to_peer"], data["peer_to_device"]
        old = data["original_clock_params"]
        return bool(
            data["mode"] == "sliced"
            and re.fullmatch(r"[0-9a-f]{32}", data["capture"])
            and re.fullmatch(r"[0-9a-f]{64}", data["hardware"])
            and re.fullmatch(r"[0-9a-f]{64}", data["binary_sha256"])
            and board(data["model"]) in ("pi4", "cm3")
            and not data.get("synthetic")
            and re.fullmatch(r"[0-9a-f]{7,40}", data["commit"])
            and not data.get("engine_broken")
            and data["initial"]["source"] == "internal"
            and data["initial"]["peers"] == 0
            and data["alone"]["enabled"] is True
            and data["alone"]["peers"] == 0
            and detached["device"]["source"] == "link"
            and detached["device"]["peers"] == 0
            and detached["peer"]["enabled"] is False
            and detached["peer"]["peers"] == 0
            and 101 - 0.01 <= bpm <= 116 + 0.01
            and finite_bpm(detached["peer"]["bpm"])
            and abs(detached["peer"]["bpm"] - bpm) > 1
            and link_clock.matched(outbound["device"], bpm)
            and peer(outbound["peer"], bpm)
            and link_clock.matched(inbound["device"], bpm + 1)
            and peer(inbound["peer"], bpm + 1)
            and isinstance(old, dict) and set(old) == set(link_clock.CLOCK)
            and data["fixture_restoration"]["capture_id"] == data["capture"]
        )
    except (AttributeError, KeyError, TypeError, ValueError, OverflowError):
        return False


def cleanup_problems(data):
    problems = []
    left = data.get("left")
    try:
        disconnected = (left["device"]["peers"] == left["peer"]["peers"] == 0
                        and left["peer"]["enabled"] is False)
    except (KeyError, TypeError):
        disconnected = False
    if not disconnected:
        problems.append("Link disconnect unverified")
    if data.get("restored") is not True or data.get("final_clock_params") != data.get("original_clock_params"):
        problems.append("clock restoration unverified")
    restore = data.get("fixture_restoration")
    for field in ("instrument", "files", "verified"):
        if not isinstance(restore, dict) or restore.get(field) is not True:
            problems.append(f"fixture restoration {field} unconfirmed")
    if "error" in data:
        problems.append(f"run error: {data['error']}")
    diagnostics = data.get("cleanup_errors", [])
    if isinstance(diagnostics, list):
        problems.extend(f"cleanup error: {detail}" for detail in diagnostics)
    else:
        problems.append("unreadable cleanup diagnostics")
    return problems


def launch_bounds(target, rows):
    before = None
    for row in rows:
        if row["target_beat"] != target or not row.get("trial_id"):
            raise ValueError("launch observation belongs to a different target")
        low, high = row["host_us"]
        if (
            not all(map(math.isfinite, (low, high)))
            or low > high
            or (before and (low < before["host_us"][1] or row["trial_id"] != before["trial_id"]))
        ):
            raise ValueError("out-of-order launch observations")
        if row["launched"] is True:
            if before is None:
                break
            return dict(target=target, actual=row["wake_beat"], host_us=[before["host_us"][0], high])
        if row["launched"] is not False:
            break
        before = row
    raise ValueError("start transition was not bracketed")


def observed_minute(rows, interval):
    if not rows:
        return False
    start, end = interval
    previous = start
    launch = None
    previous_jack = -math.inf
    for row in rows:
        time_s = row["host_s"]
        low, high = row["host_us"]
        if not previous <= time_s <= end or not previous_jack <= low <= high:
            return False
        if row["launched"] is True and launch is None:
            launch = time_s
        previous, previous_jack = time_s, high
    return launch is not None and previous - launch >= 60


@contextmanager
def observe_errors(errors, stage):
    """Remember the error before an enclosing recorder or cleanup context can replace it."""
    try:
        yield
    except BaseException as exc:
        if not any(exc is seen for _, seen in errors):
            errors.append((stage, exc))
        raise


def later_errors(errors):
    return [f"{stage}: {str(exc) or type(exc).__name__}" for stage, exc in errors[1:]]


def run(rig, run_clock):
    import uuid
    from sliced_link_fixture import Fixture, recover
    import norns

    ident = uuid.uuid4().hex
    folder = "12/sliced-link/" + ident
    import link_clock

    import sliced_clock_owner

    clock_owner = sliced_clock_owner.ClockOwner(rig, Path(rig.out) / "sliced-link" / ident, ident)
    recovery = dict(recover_recorders=recover_owned_recorders, recover_clock=sliced_clock_owner.recover)
    recover(rig, **recovery)
    link_clock.link_binary("sliced")
    fixture = Fixture(rig, ident, **recovery)
    errors = []

    try:
        with observe_errors(errors, "fixture"), fixture:

            def capture(peer, out, folder, context):
                path = Path(rig.evidence_path(folder, "source.wav", run=context))
                info = sliced_audio.write_source(path)
                out["source"] = dict(info, name=path.name, size=path.stat().st_size)
                out["source_load"] = fixture.load(path, info["sha256"])
                out["takes"] = []
                peer.key(" ", playing=True, peers=1)
                try:
                    with observe_errors(errors, "slice acquisition"):
                        for mode, bpm in ARMS:
                            take = dict(mode=mode, bpm=bpm, id=uuid.uuid4().hex)
                            out["takes"].append(take)

                            def save(phase):
                                rig.save_json(folder, f"{take['id']}-{phase}", take, run=context)

                            save("selected")
                            capture_arm(rig, peer, fixture, take, folder, context, save, clock_owner)
                finally:
                    with observe_errors(errors, "stop Link transport"):
                        peer.key(" ", playing=False, peers=1)

            with observe_errors(errors, "Link clock"):
                run_clock(rig, "sliced", run_id=ident, capture=capture, clock_owner=clock_owner,
                          observe=partial(observe_errors, errors))
    except BaseException as exc:
        if errors[0][1] is not exc:
            raise errors[0][1] from exc
        raise
    finally:
        final = rig.read_json(folder + "/capture.json", {}) or dict(
            rig.this_run(), capture=ident, mode="sliced"
        )
        final["fixture_restoration"] = fixture.restoration
        if rig.engine_broken and not final.get("engine_broken"):
            final["engine_broken"] = list(rig.engine_broken)  # a break seen during the capture (#1806)
        if errors:
            primary = errors[0][1]
            final["error"] = str(primary) or type(primary).__name__
            if len(errors) > 1:
                final["cleanup_errors"] = later_errors(errors)
        record_path = rig.save_json(
            folder,
            "final",
            final,
            run={
                k: final.get(k) for k in ("commit", "date", "capture", "hardware", "model", "engine_broken")
            },
        )
        judgment(rig, record_path)
    if not final["fixture_restoration"].get("verified"):
        raise norns.RigError("sliced Link fixture restoration remains unverified")
    return 0


def capture_arm(rig, peer, fixture, take, folder, context, save, clock_owner):
    import link_clock
    from sliced_link_time import TimingPair

    bpm, mode = take["bpm"], take["mode"]
    take["observations"] = []
    prepared = False
    errors = []
    primary = None
    try:
        link_clock.device_tempo(rig, bpm, clock_owner)
        take["device_clock_before"] = link_clock.await_device(rig, bpm)
        take["peer_before"] = peer.wait(enabled=True, peers=1, bpm=bpm, quantum=4, playing=True)
        prepared = True
        take["before"] = fixture.prepare(mode, bpm)
        save("before")
        with TimingPair(rig, take["id"]) as pair:
            try:
                with observe_errors(errors, "monitored slice"):
                    with peer.monitor(
                        capture_rows=True, enabled=True, peers=1, bpm=bpm, quantum=4, playing=True
                    ) as monitor:
                        take["peer_monitor"] = monitor
                        with recordings(rig, folder, context, pair, take, save), observe_errors(errors, "recorded slice"):
                            time.sleep(2)
                            take["target"] = fixture.arm()
                            save("armed")
                            deadline = time.monotonic() + 13
                            launched = None
                            while time.monotonic() < deadline:
                                start = pair.host_now()
                                row = fixture.observe()
                                row["host_us"] = [start, pair.host_now()]
                                row["host_s"] = time.monotonic()
                                take["observations"].append(row)
                                if row.get("launched") and launched is None:
                                    launch = launch_bounds(take["target"], take["observations"])
                                    take["launch"] = launch
                                    launched = row["host_s"]
                                    deadline = launched + 61.5
                                    save("launched")
                                time.sleep(0.25 if launched is not None else 0.025)
                            if launched is None:
                                raise ValueError("armed sequencer did not start during the observation")
                            take["stopped"] = fixture.stop()
                            prepared = False
                            save("stopped")
            finally:
                with observe_errors(errors, "finish slice timing"):
                    take["timing"] = pair.finish()
        take["device_clock_after"] = link_clock.await_device(rig, bpm)
        take["peer_after"] = peer.wait(enabled=True, peers=1, bpm=bpm, quantum=4, playing=True)
    except BaseException as exc:
        primary = errors[0][1] if errors else exc
        take["error"] = str(primary) or type(primary).__name__
        if primary is not exc:
            if not any(exc is seen for _, seen in errors):
                errors.append(("finish arm", exc))
            take["cleanup_errors"] = later_errors(errors)
            raise primary from exc
        if not isinstance(exc, Exception):
            raise
    finally:
        if prepared:
            try:
                take["stopped"] = fixture.stop()
            except BaseException as exc:
                take["stop_error"] = str(exc) or type(exc).__name__
                # Keep an interrupted arm attached to its own unsuccessful stop.
                save("incomplete")
                if primary is not None:
                    raise primary from exc
                raise
        save("complete" if not take.get("error") else "incomplete")


def owned_source(capture, source, loaded, take):
    try:
        before = take["before"]
        return (
            source["sha256"] == loaded["sha256"] == before["sha256"] == SOURCE_SHA256
            and loaded["frames"] == 96000
            and loaded["path"] == before["path"]
            and Path(loaded["path"]).name == f"sliced-link-{capture}.wav"
            and before["capture_id"] == capture
        )
    except (KeyError, TypeError, ValueError):
        return False


def scoring_span(track, grid, rate, bpm):
    block = track.period
    first = ((track.valid_from + 2 * block - 1) // block) * block
    stop = (track.last + 1 - block) // block * block
    margin = rate * 30 / bpm
    if not first + margin < grid[0][0] < grid[-1][1] < stop - margin:
        raise ValueError("scored minute lacks surrounding witnessed frames")
    first_required = int(grid[0][0] - margin) // block * block
    return first, stop, max(first, first_required)


def physical_channel(source, output, rate, grid, track, nonce, lane, mode, bpm, *, physical_error=None):
    # The full engine recording supplies an independent upper bound, even
    # when a change of physical route makes step-by-step attribution impossible.
    try:
        first, stop, first_required = scoring_span(track, grid, rate, bpm)
    except ValueError as exc:
        return dict(verdict="NOT YET", physical_verdict="NOT YET", steps=[], problems=[], pending=[str(exc)])
    if min(source) <= -1 or max(source) >= 32767 / 32768:
        reason = "clipped engine recording"
        return dict(verdict="NOT YET", physical_verdict="NOT YET", steps=[], pending=[reason], problems=[],
                    engine_acoustics=dict(steps=[], problems=[], pending=[reason]))
    observed = sliced_audio.channel_tags(source, rate, mode)
    _, attacks, tails = observed
    source_row = {"attack_frames": attacks, "tail_frames": tails, "problems": [], "steps": []}
    expected = len(grid) - 1
    for kind, count in (("attacks", len(attacks)), ("tails", len(tails))):
        if count < expected:
            source_row["problems"].append(f"entire engine recording contains {count} {kind} for {expected} steps")
    try:
        if physical_error is not None:
            raise ValueError(physical_error)
        proof = presentation.witness_channel(source, output, track, nonce, lane, first, stop,
                                             first_required=first_required)
        first = proof["first"]
        source_windows = presentation.source_grid(proof, grid, attacks, tails)
        acoustics = sliced_audio.score_channel(source, rate, source_windows, mode=mode, bpm=bpm,
                                               observations=observed, presentation_timing=False)
        source_row.update(steps=acoustics["steps"], pending=acoustics["pending"])
        source_row["problems"].extend(acoustics["problems"])
        row = sliced_audio.score_channel(output, rate, grid, mode=mode, bpm=bpm)
        masked = [0.] * first + output[first:stop] + [0.] * (len(output) - stop)
        if sliced_audio.score_channel(masked, rate, grid, mode=mode, bpm=bpm) != row:
            raise ValueError("unwitnessed boundary can affect the physical score")
        row["physical_transfer"] = proof
    except ValueError as exc:
        row = dict(verdict="NOT YET", steps=[], problems=[], pending=[str(exc)])
    row["physical_verdict"] = row["verdict"]
    row["engine_acoustics"] = source_row
    row["problems"].extend("engine: " + detail for detail in source_row["problems"])
    row["pending"].extend("engine: " + detail for detail in source_row.get("pending", []))
    row["verdict"] = "FAILED" if row["problems"] else "NOT YET" if row["pending"] else "PASSED"
    return row


def measure_channels(channels, rate, reference, timeline, launch, bpm, mode, *, engine=None, nonce=None):
    measured = []
    for index, channel in enumerate(channels):
        try:
            if engine is None:
                grid = sliced_audio.score_grid(reference, timeline, launch, bpm, index)
                row = sliced_audio.score_channel(channel, rate, grid, mode=mode, bpm=bpm)
            else:
                source_error = getattr(timeline, "engine_errors", (None, None))[index]
                if source_error is not None:
                    raise ValueError(source_error)
                track = timeline.tracks["device"]
                physical_error = getattr(timeline, "physical_errors", (None, None))[index]
                if physical_error is None:
                    try:
                        grid = sliced_audio.score_grid(reference, timeline, launch, bpm, index)
                        scoring_span(track, grid, rate, bpm)
                    except (ValueError, KeyError, IndexError, TypeError) as exc:
                        physical_error = str(exc)
                if physical_error is not None:
                    grid = sliced_audio.score_grid(reference, timeline, launch, bpm, index,
                                                   frame_bounds=timeline.engine_frame_bounds)
                    scoring_span(track, grid, rate, bpm)
                row = physical_channel(engine[index], channel, rate, grid, track, nonce, index, mode, bpm,
                                       physical_error=physical_error)
        except (ValueError, KeyError, IndexError, TypeError, OSError) as exc:
            row = dict(verdict="NOT YET", steps=[], problems=[], pending=[str(exc)])
        measured.append(row)
    return measured


def read_take_wav(folder, receipt, expected_channels, *, pcm16=False):
    import struct
    import wavmeasure

    path = verified_path(folder, receipt)
    try:
        if pcm16:
            rate, channels = wavmeasure.decode_wav(path.read_bytes(), str(path), jack_pcm16=True,
                                                   complete_seconds=TAKE_SECONDS, expected_channels=expected_channels)
        else:
            rate, channels = wavmeasure.read_wav(str(path))
    except (struct.error, ValueError, OverflowError) as exc:
        raise ValueError(f"incomplete or malformed {path.name}: {exc}") from exc
    if (
        rate != sliced_audio.RATE
        or len(channels) != expected_channels
        or any(len(c) != rate * TAKE_SECONDS for c in channels)
    ):
        raise ValueError("incomplete recording rate, duration or channels")
    return channels


def measure_arm(folder, take, source=None, loaded=None):
    import link_clock
    from rig import ENGINE_OUT
    from sliced_link_fixture import qualification
    from sliced_link_time import Timeline

    result = dict(mode=None, bpm=None, verdict="NOT YET", channels=[])
    try:
        mode, bpm, ident = take["mode"], take["bpm"], take["id"]
        result.update(mode=mode, bpm=bpm)
        if not owned_source(folder.name, source, loaded, take):
            raise ValueError("source load or owning instrument capture differs")
        if (
            not re.fullmatch(r"[0-9a-f]{32}", ident)
            or (mode, bpm) not in ARMS
            or take.get("error")
            or take.get("stop_error")
            or take.get("recorder_errors") != []
            or take["timing"]["capture_id"] != ident
        ):
            raise ValueError(take.get("error") or "incomplete or mismatched arm/clock record")
        if not all(link_clock.matched(take["device_clock_" + when], bpm) for when in ("before", "after")):
            raise ValueError("unqualified norns Link clock")
        for when in ("before", "after"):
            peer = take["peer_" + when]
            if (
                peer.get("enabled") is not True
                or peer.get("playing") is not True
                or peer.get("quantum") != 4
                or peer.get("peers") != 1
                or not bpm_matches(peer["bpm"], bpm)
            ):
                raise ValueError("unqualified LinkHut clock")
        if not peer_coverage(take["peer_monitor"], bpm, take["recorded_interval"]):
            raise ValueError("incomplete independent LinkHut interval")
        if not observed_minute(take["observations"], take["recorded_interval"]):
            raise ValueError("instrument observations do not span the recorded minute")
        qualified, detail = qualification(take["before"], take["observations"], take["stopped"], bpm, mode)
        if not qualified:
            raise ValueError("unqualified Strata state: " + str(detail))
        launch = launch_bounds(take["target"], take["observations"])
        if take.get("launch") != launch:
            raise ValueError("saved launch differs from its observed transition")
        ports = take["ports"]
        physical = take["timing"]["schema"] == 2
        if physical and take["timing"]["endpoints"]["device"]["transport"][0] != "ssh":
            raise ValueError("device playback requires the norns endpoint")
        device_ports = [*ENGINE_OUT, *presentation.OUTPUT] if physical else ENGINE_OUT
        if (
            len(ports["host"]) != 2
            or ports["host"][0] != "LinkHut:out_1"
            or len(ports["device"]) != len(device_ports) + 1
            or (not physical and ports["device"][:-1] != device_ports)
        ):
            raise ValueError("recorded source ports do not match the metronome and Strata")
        for side in ("host", "device"):
            if ports[side][-1] != take["timing"]["endpoints"][side]["name"] + ":stamp":
                raise ValueError("recorded auxiliary port belongs to another endpoint")
        audio = {}
        for side in ("host", "device"):
            file = take["files"][side]
            if file["name"] != f"{side}-{ident}.wav":
                raise ValueError("WAV belongs to another arm")
            if physical:
                audio[side] = read_take_wav(folder, file, len(ports[side]), pcm16=True)
            else:
                audio[side] = read_take_wav(folder, file, len(ports[side]))
        rate = sliced_audio.RATE
        timing_options = {"retain_engine": True, "device_ports": ports["device"]} if physical else {}
        timeline = Timeline(take["timing"], audio["host"][-1], audio["device"][-1], rate=rate, **timing_options)
        ref = link_peer.reference(audio["host"][0], rate, bpm, 4)
        result["reference"] = ref
        if physical:
            result["channels"] = measure_channels(audio["device"][2:4], rate, ref, timeline, launch, bpm, mode,
                                                  engine=audio["device"][:2],
                                                  nonce=take["timing"]["endpoints"]["device"]["nonce"])
        else:
            result["channels"] = measure_channels(audio["device"][:2], rate, ref, timeline, launch, bpm, mode)
        states = [r["verdict"] for r in result["channels"]]
        result["verdict"] = "FAILED" if "FAILED" in states else "NOT YET" if "NOT YET" in states else "PASSED"
        if physical:
            faults = [f"{side}: {detail}" for kind in ("problems", "pending")
                      for side, row in zip(("left", "right"), result["channels"]) for detail in row[kind]]
        else:
            faults = [problem for r in result["channels"] for problem in (*r["problems"], *r["pending"])]
        result["detail"] = "; ".join(faults[:5]) if faults else "both recorded channels qualified"
    except (AttributeError, ValueError, KeyError, IndexError, TypeError, OSError, OverflowError) as error:
        result["detail"] = str(error)
    return result


def measure_takes(folder, takes, source, loaded):
    if not isinstance(takes, list):
        raise ValueError("missing list of sliced takes")
    ids = [t.get("id") if isinstance(t, dict) else None for t in takes]
    counts = Counter(ident for ident in ids if isinstance(ident, str))
    arms = []
    for take, ident in zip(takes, ids):
        arm = (take.get("mode"), take.get("bpm")) if isinstance(take, dict) else (None, None)
        if arm not in ARMS:
            arm = (None, None)
        if not isinstance(ident, str) or not re.fullmatch(r"[0-9a-f]{32}", ident):
            reason = "missing or invalid take identity"
        elif counts[ident] > 1:
            reason = "duplicate take identity"
        elif arm == (None, None):
            reason = "unknown sliced arm"
        else:
            result = measure_arm(folder, take, source, loaded)
            result["id"] = ident
            arms.append(result)
            continue
        arms.append(dict(mode=arm[0], bpm=arm[1], verdict="NOT YET", detail=reason, channels=[]))
    return arms


def recorded_break(broken):
    """A broken engine as the run records it (rig.engine_broken: what, evidence)."""
    return isinstance(broken, (list, tuple)) and len(broken) == 2 and all(isinstance(part, str) for part in broken)


def evaluate(folder, data, provenance):
    capture = folder.name
    if (
        not isinstance(data, dict)
        or data.get("capture") != capture
        or not isinstance(provenance, dict)
        or any(provenance.get(k) != data.get(k) for k in ("commit", "date", "capture", "hardware", "model"))
    ):
        return "NOT YET", "capture or run identity missing", []
    broken = data.get("engine_broken")
    if broken:
        # a capture that saw the engine break fails, live and on a rejudge alike (#1806, as #1612 and #1674)
        if recorded_break(broken):
            verdict, what, arms = "FAILED", "engine broken during the capture: %s (%s)" % tuple(broken), []
        else:
            verdict, what, arms = "NOT YET", "the capture's engine probe record is unreadable", []
        problems = cleanup_problems(data)
        return verdict, what + ("; " + "; ".join(problems) if problems else ""), arms
    try:
        if not qualified_setup(data):
            raise ValueError("Link challenge, device or fixture identity missing")
        source = data["source"]
        if source["name"] != "source.wav" or source["sha256"] != SOURCE_SHA256:
            raise ValueError("unrecognized sliced source")
        verified_path(folder, source)
        arms = measure_takes(folder, data.get("takes"), source, data.get("source_load"))
        verdict, what = combine_arms(arms)
        if verdict == "NOT YET":
            what += ". " + "; ".join(
                f"{r['mode']} {r['bpm']}: {r.get('detail', 'unqualified')}"
                for r in arms
                if r["verdict"] != "PASSED"
            )
    except (KeyError, ValueError, TypeError, OSError) as exc:
        verdict, what, arms = "NOT YET", str(exc), []
    problems = cleanup_problems(data)
    if problems:
        if verdict == "PASSED":
            verdict, what = "NOT YET", "recordings qualified; run incomplete"
        what += ". " + "; ".join(problems)
    return verdict, what, arms


# a run's date as the rig writes it (rig.this_run: local time to the minute)
RUN_DATE = re.compile(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$")


def file_time(path):
    """A file's modification time written as a run's date, or None when it cannot be read."""
    try:
        return time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(path)))
    except (OSError, ValueError, OverflowError):
        return None


def unrecorded_dates(path, data):
    """What dates a final.json runs.json has no entry for (#2031): its own
    `date` when it is written as a run's date, and its file's time; each a
    (name, date) pair. Neither is vouched for by runs.json, so the file is
    older than a capture only when every date it has is before that run's."""
    dates = []
    own = data.get("date") if isinstance(data, dict) else None
    if isinstance(own, str) and RUN_DATE.match(own):
        dates.append(("its own date", own))
    written = file_time(path)
    if written is not None:
        dates.append(("its file's time", written))
    return dates


def judgment(rig, live_path=None):
    """Recompute one complete capture at a time; retain an identified fault on the same build.
    After a live capture (`live_path`), 12.2 replaces a hand override only
    when it is judged on that capture (#1800)."""
    if live_path is not None:
        import rejudge
        rig = rejudge.KeepOverrides(rig, "step link_clock",
                                    measured=Path(os.path.relpath(live_path, rig.out)).as_posix())
    root = Path(rig.out)
    runs = rig.read_json("runs.json", {})
    records, dated = [], {}
    for path in sorted(root.glob("12/sliced-link/*/final.json")):
        relative = path.relative_to(root).as_posix()
        try:
            data = rig.read_json(relative, {})
            if not isinstance(data, dict):
                raise ValueError("expected a capture object")
        except (OSError, ValueError, RecursionError) as exc:
            data = {}
            verdict, what, arms = "NOT YET", f"unreadable sliced capture: {exc}", []
        else:
            verdict, what, arms = evaluate(path.parent, data, runs.get(relative))
        origin = runs.get(relative)

        def identified(keys):
            return data if (
                isinstance(origin, dict)
                and data.get("capture") == path.parent.name
                and all(isinstance(data.get(k), str) and data[k] == origin.get(k) for k in keys)
            ) else {}
        # the run's identity (a stub final, written when the run ended before capture.json, has no more),
        # then the board's on top of it
        run = identified(("capture", "commit", "date"))
        if (not run and data.get("capture") is None and isinstance(origin, dict)
                and origin.get("capture") == path.parent.name
                and all(isinstance(origin.get(k), str) for k in ("commit", "date"))):
            # a final.json unreadable, empty or without its capture (a plain write cut short): its run, as
            # runs.json recorded it, dates it and keeps its broken engine (#2031)
            run = origin
        header = identified(("capture", "commit", "date", "hardware", "model"))
        receipt = dict(
            path=relative,
            capture=run.get("capture"),
            board=board(header.get("model")),
            date=run.get("date", ""),
            commit=run.get("commit"),
            hardware=header.get("hardware"),
            verdict=verdict,
            what=what,
            # the run's own probe, recorded in its final.json whatever its header (#2031)
            engine_broken=list(run["engine_broken"]) if recorded_break(run.get("engine_broken")) else None,
            # no entry in runs.json: its run can be neither dated nor identified (#2031)
            unrecorded=not isinstance(origin, dict),
        )
        records.append(receipt)
        if receipt["unrecorded"]:
            dated[relative] = unrecorded_dates(path, data)
        if live_path is not None and Path(live_path) == path:
            rig.save_json(
                relative.rsplit("/", 1)[0],
                "audio-measurements",
                dict(receipt, arms=arms),
                run=runs.get(relative),
            )
    if not records:
        return
    pi4 = [r for r in records if r["board"] == "pi4"]
    if not pi4:
        last = max(records, key=lambda r: (r["date"], r["path"]))
        rig.verdict(
            "12.2",
            "NOT YET",
            "Pi 4 shield capture required for 4.0; " + last["what"],
            last["path"],
            judged_from=[last["path"]],
            capture_ids=[last["capture"]] if last["capture"] else [],
        )
        return
    # The newest Pi 4 build's captures alone (#1806): an older build's pass never stands in for its
    # NOT YET. Within the build a failure wins, then the newest measured capture, then the newest.
    def newest(rows):
        return max(rows, key=lambda r: (r["date"], r["path"]))
    latest = newest(pi4)
    # A run's capture without the board's identity (the stub final of a run that ended before capture.json)
    # cannot be told from a Pi 4 run's: one not older than every Pi 4 capture is the run's own evidence, and
    # 12.2 rests on it, FAILED or NOT YET, never on an older build's capture (#2031)
    unboarded = [r for r in records if r["board"] is None and r["capture"] and r["date"] >= latest["date"]]
    if unboarded:
        chosen = newest([r for r in unboarded if r["verdict"] == "FAILED" or r["engine_broken"]] or unboarded)
        verdict = "FAILED" if chosen["verdict"] == "FAILED" or chosen["engine_broken"] else "NOT YET"
        what = ("the newest capture has no board identity, so 12.2 rests on it, never on an older Pi 4 "
                "capture (rerun `step link_clock sliced`): " + chosen["what"])
        if chosen["verdict"] != "FAILED" and chosen["engine_broken"]:
            what += "; its run recorded the engine broken: %s (%s)" % tuple(chosen["engine_broken"])
    else:
        build = [r for r in pi4 if r["commit"] == latest["commit"] and r["hardware"] == latest["hardware"]]
        failed = [r for r in build if r["verdict"] == "FAILED"]
        measured = [r for r in build if r["verdict"] != "NOT YET"]
        chosen = newest(failed or measured or build)
        verdict, what = chosen["verdict"], chosen["what"]
    # A final.json runs.json has no entry for is dated by its own date and its file's time (unrecorded_dates):
    # older than the chosen capture's run by every date it has, it is an earlier run's and is only named. Not
    # shown older (a date in the run's minute or after, or no date at all), it may be a later run's evidence: it
    # never lets a pass stand (NOT YET, naming it and how to clear it), and never hides a failure (#2031)
    def shown_older(row):
        dates = dated.get(row["path"]) or []
        return bool(dates) and bool(chosen["date"]) and all(date < chosen["date"] for _, date in dates)

    def dates_text(row):
        return ", ".join("%s %s" % pair for pair in dated.get(row["path"]) or []) or "nothing dates it"
    others = sorted((r for r in records if r["unrecorded"] and r["path"] != chosen["path"]),
                    key=lambda r: r["path"])
    older = [r for r in others if shown_older(r)]
    unrecorded = [r["path"] for r in others if not shown_older(r)]
    for row in older:
        what += "; %s has no entry in runs.json and is older than the chosen capture's run (%s) by %s: not judged" % (
            row["path"], chosen["date"], dates_text(row))
    if not unrecorded or verdict in ("FAILED", "NOT YET"):
        unrecorded = []
    else:
        verdict = "NOT YET"
        what = ("%s %s no entry in runs.json and %s not shown older than the chosen capture (run %s): %s. It may "
                "be a later run's evidence, so 12.2 does not rest on the chosen capture while it stands. If it is "
                "this rig's run, restore its entry in runs.json; if not, move it out of 12/sliced-link/; then "
                "`rig.sh rejudge 12.2`. The chosen capture read: %s" % (
                    ", ".join(unrecorded), "has" if len(unrecorded) == 1 else "have",
                    "is" if len(unrecorded) == 1 else "are", chosen["date"] or "undated",
                    "; ".join("%s: %s" % (r["path"], dates_text(r)) for r in others if r["path"] in unrecorded),
                    what))
    rig.verdict(
        "12.2",
        verdict,
        what,
        chosen["path"],
        judged_from=[chosen["path"]] + unrecorded,
        capture_ids=[chosen["capture"]],
        # the chosen capture's own probe, recorded in its final.json, live and on a rejudge
        kept={"engine_broken": chosen["engine_broken"], "probe_on_pass": True},
    )
