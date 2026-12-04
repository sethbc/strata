"""Known source file and recorded-slice measurements for issue 6, section 12.2."""

import hashlib
import math
from pathlib import Path
import struct
import wave

RATE = 48000
PITCHES = (336, 400, 480, 576, 672, 800, 960, 1152)
ATTACK_HZ, TAIL_HZ = 2550, 3310
SLICE_FRAMES = RATE // 4


def digest(path):
    with open(path, "rb") as source:
        sha = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            sha.update(block)
        return sha.hexdigest()


def write_source(path):
    """A 120 BPM bar of eight individually pitched eighth notes. The two tags mark its head and tail."""
    path = Path(path)
    with path.open("xb") as handle, wave.open(handle, "wb") as wav:
        wav.setparams((2, 2, RATE, 0, "NONE", "not compressed"))
        for pitch in PITCHES:
            raw = bytearray()
            for i in range(SLICE_FRAMES):
                fraction = i / SLICE_FRAMES
                phase = math.tau * i / RATE
                ramp = min(1.0, i / 96, (SLICE_FRAMES - 1 - i) / 96)

                def tag(hz, start, end):
                    envelope = max(0.0, min(1.0, (fraction - start) * 100, (end - fraction) * 100))
                    return 0.22 * envelope * math.sin(phase * hz)

                tags = tag(ATTACK_HZ, 0, 0.22) + tag(TAIL_HZ, 0.72, 0.98)
                left = 0.36 * math.sin(phase * pitch) + tags
                right = 0.36 * math.sin(phase * pitch + 0.23) + tags
                raw.extend(struct.pack("<hh", round(32767 * ramp * left), round(32767 * ramp * right)))
            wav.writeframes(raw)
    return dict(
        sha256=digest(path),
        rate=RATE,
        frames=SLICE_FRAMES * 8,
        channels=2,
        pitches=list(PITCHES),
        attack_hz=ATTACK_HZ,
        tail_hz=TAIL_HZ,
    )


def _tag_runs(signal, rate, target):
    """Locate sustained high-frequency tags with a sliding Hann-window quadrature detector."""
    length, hop = round(rate * 0.008), max(1, round(rate * 0.003))
    window = [0.5 - 0.5 * math.cos(math.tau * k / (length - 1)) for k in range(length)]
    gain = sum(window)
    cosine = [w * math.cos(math.tau * target * k / rate) for k, w in enumerate(window)]
    sine = [w * math.sin(math.tau * target * k / rate) for k, w in enumerate(window)]
    runs = []
    for start in range(0, len(signal) - length + 1, hop):
        block = signal[start : start + length]
        real = sum(x * y for x, y in zip(block, cosine))
        imag = sum(x * y for x, y in zip(block, sine))
        level = 2 * (real * real + imag * imag) / (gain * gain)
        power = sum(x * x for x in block) / length
        if level < 1e-7 or level < 0.075 * power:
            continue
        center = start + length // 2
        if runs and center - runs[-1][1] <= 0.012 * rate:
            runs[-1][1] = center
        else:
            runs.append([center, center])
    return [(a, b) for a, b in runs if b - a >= 0.009 * rate]


def _pitch(signal, start, stop, rate):
    """Dominant spectral peak in the middle of a slice; parabolic interpolation in log power."""
    import wavmeasure

    count = stop - start
    if count < 32:
        return None
    size = 1 << (min(count, 1024).bit_length() - 1)
    offset = start + (count - size) // 2
    power = wavmeasure.power_spectrum(signal, offset, size)
    low, high = max(1, round(170 * size / rate)), min(len(power) - 2, round(1500 * size / rate))
    index = max(range(low, high + 1), key=power.__getitem__)
    if power[index] < 1e-10:
        return None
    a, b, c = (math.log(max(x, 1e-20)) for x in power[index - 1 : index + 2])
    denominator = a - 2 * b + c
    delta = max(-0.5, min(0.5, 0.5 * (a - c) / denominator)) if denominator else 0
    return (index + delta) * rate / size


def _absolute_bound(interval, limit):
    if interval[0] > limit or interval[1] < -limit:
        return "FAILED"
    if interval[0] < -limit or interval[1] > limit:
        return "NOT YET"
    return "PASSED"


def channel_tags(samples, rate, mode):
    """Detect the original attack and tail tags, with frame indices on the uncut PCM."""
    # A contiguous mean before subsampling retains the source's tag frequencies.
    stride = rate // 12000
    signal = (
        samples
        if stride == 1
        else [sum(samples[i : i + stride]) / stride for i in range(0, len(samples) - stride + 1, stride)]
    )
    local_rate = rate / stride
    ratio = 0.75 if mode == "repitch" else 1.0
    attacks = [start * stride for start, _ in _tag_runs(signal, local_rate, ATTACK_HZ * ratio)]
    tails = [(start * stride, end * stride) for start, end in _tag_runs(signal, local_rate, TAIL_HZ * ratio)]
    return signal, attacks, tails


def score_channel(samples, rate, grid, *, mode, bpm, observations=None, presentation_timing=True):
    """Score a launch-anchored grid in device sample frames, including its final boundary."""
    problems, pending, steps = [], [], []
    result = dict(verdict="NOT YET", problems=problems, pending=pending, steps=steps)
    if (mode, bpm) not in (("stretch", 90), ("stretch", 120), ("stretch", 160), ("repitch", 90)):
        pending.append("unrecognized trial")
        return result
    if (
        rate not in (12000, 48000)
        or len(grid) < 2
        or any(
            len(pair) != 2 or not all(math.isfinite(x) for x in pair) or pair[0] > pair[1] for pair in grid
        )
        or any(a[1] >= b[0] for a, b in zip(grid, grid[1:]))
        or grid[0][0] < 0
        or grid[-1][1] >= len(samples)
    ):
        pending.append("incomplete score or timing bounds")
        return result
    stride = rate // 12000
    local_rate = rate / stride
    ratio = 0.75 if mode == "repitch" else 1.0
    signal, attacks, tails = observations if observations is not None else channel_tags(samples, rate, mode)
    edges = [sum(bound) / 2 for bound in grid]
    for i, (begin, end) in enumerate(zip(edges, edges[1:])):
        duration = end - begin
        found = [at for at in attacks if begin - 0.30 * duration <= at < begin + 0.70 * duration]
        if i == len(edges) - 2:
            # There is no next scored row to count a late reattack. The following
            # note can legitimately start within its timing allowance at the boundary.
            for at in attacks:
                if begin + 0.70 * duration <= at < grid[-1][0] - 0.004 * rate:
                    if at + 0.004 * rate < grid[-1][0] - 0.025 * rate:
                        found.append(at)
                    else:
                        pending.append(f"step {i + 1}: attack overlaps the following note's boundary")
        tail = [(a, b) for a, b in tails if begin + 0.35 * duration <= a < end + 0.08 * duration]
        pitch = _pitch(
            signal,
            round((begin + 0.34 * duration) / stride),
            round((begin + 0.66 * duration) / stride),
            local_rate,
        )
        entry = dict(
            slice=i % 8 + 1,
            attack_frames=found,
            tail_frames=tail,
            onset_error_ms=None,
            dominant_hz=pitch,
            tail_end_fraction=(tail[-1][1] - begin) / duration if tail else None,
        )
        steps.append(entry)
        if (grid[i][1] - grid[i][0]) * 1000 / rate > 10 or (
            grid[i + 1][1] - grid[i + 1][0]
        ) * 1000 / rate > 10:
            pending.append(f"step {i + 1}: clock uncertainty exceeds 10 ms")
            continue
        if len(found) != 1:
            problems.append(f"step {i + 1}: {len(found)} attack markers")
        elif presentation_timing:
            # The short spectral window bounds the tag onset to its half-width.
            lo = 1000 * (found[0] - grid[i][1]) / rate - 4
            hi = 1000 * (found[0] - grid[i][0]) / rate + 4
            entry["onset_error_ms"] = [lo, hi]
            status = _absolute_bound((lo, hi), 25)
            if status != "PASSED":
                (problems if status == "FAILED" else pending).append(
                    f"step {i + 1}: onset {lo:.1f}..{hi:.1f} ms"
                )
        if len(tail) != 1 or not 0.88 <= entry["tail_end_fraction"] <= 1.15:
            problems.append(f"step {i + 1}: missing, shortened or repeated tail")
        if pitch is None or abs(pitch / (PITCHES[i % 8] * ratio) - 1) > 0.05:
            problems.append(f"step {i + 1}: wrong or absent slice pitch")
    first, last = steps[0]["onset_error_ms"], steps[-1]["onset_error_ms"]
    if first and last:
        drift = [last[0] - first[1], last[1] - first[0]]
        result["drift_ms"] = drift
        status = _absolute_bound(drift, 20)
        if status != "PASSED":
            (problems if status == "FAILED" else pending).append(f"drift {drift[0]:.1f}..{drift[1]:.1f} ms")
    result["verdict"] = "FAILED" if problems else "NOT YET" if pending else "PASSED"
    return result


def score_grid(reference, timeline, launch, bpm, channel, *, frame_bounds=None):
    """The witnessed launch selects one LinkHut downbeat; subsequent captured quarters determine the eighths."""
    frame_bounds = frame_bounds or timeline.device_frame_bounds
    target, actual = launch["target"], launch["actual"]
    if (
        type(target) is not int
        or target % 4
        or not math.isfinite(actual)
        or abs(actual - target) * 60 / bpm > 0.025
    ):
        raise ValueError("sequencer did not start at the armed Link bar")
    low, high = launch["host_us"]
    if not math.isfinite(low) or not math.isfinite(high) or not 0 <= high - low <= 200000:
        raise ValueError("unbounded launch receipt")
    clicks = reference["click_frames"]
    choices = []
    for index in reference["accents"]:
        left, right = timeline.host_presentation(clicks[index])
        if left <= high + 25000 and low - 25000 <= right:
            choices.append(index)
    if len(choices) != 1:
        raise ValueError("launch receipt does not identify one recorded downbeat")
    first = choices[0]
    if first < 4 or len(clicks) <= first + bpm + 1:
        raise ValueError("missing full scored minute or surrounding clock handles")
    out = []
    for i in range(2 * bpm + 1):
        index = first + i // 2
        low, high = timeline.host_presentation(clicks[index])
        if i % 2:
            a, b = timeline.host_presentation(clicks[index + 1])
            low, high = (low + a) / 2, (high + b) / 2
        out.append(frame_bounds((low, high), channel=channel))
    return out


def measure_renders(folder):
    """Apply the same channel judge to NRT controls, using the predeclared render score as clock."""
    import json
    import re
    import wavmeasure

    manifest = json.loads((folder / "render.json").read_text())
    result = dict(source_sha256=manifest["source_sha256"], arms={})
    for name, data in manifest["arms"].items():
        if not re.fullmatch(r"(stretch|repitch)-(90|120|160)(-[a-z-]+)?", name):
            raise ValueError("unexpected render name")
        path = folder / (name + ".wav")
        if digest(path) != data["wav_sha256"]:
            raise ValueError("render WAV hash changed")
        rate, channels = wavmeasure.read_wav(str(path))
        if rate != data["sample_rate"] or len(channels) != 2:
            raise ValueError("unexpected render rate or channel count")
        grid = [
            [data["downbeat_frame"] + round(i * rate * 30 / data["bpm"])] * 2
            for i in range(data["bars"] * 8 + 1)
        ]
        result["arms"][name] = [
            score_channel(c, rate, grid, mode=data["mode"], bpm=data["bpm"]) for c in channels
        ]
    return result


if __name__ == "__main__":
    import argparse
    import json

    parser = argparse.ArgumentParser(
        description="Measure production sliced renders on their original score grid"
    )
    parser.add_argument("render_folder", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    result = measure_renders(args.render_folder)
    with args.output.open("x") as handle:
        json.dump(result, handle, indent=1)
