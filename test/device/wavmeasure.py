#!/usr/bin/env python3
"""The device rig's ears: measures of a WAV recorded from a norns' output
(Python's standard library only).

    python3 test/device/wavmeasure.py <file.wav> [--json]

What an ear judges, and what stands for it here (each is shown failing on
a broken signal in test/device/tests.py; the list and its limits are in
docs/notes/test-harness/device-rig.md):

- level: peak, RMS and DC (stats), and levels by band (band_levels);
- silence (is_silent) and dropouts: a run of 5 ms windows below a floor
  with sound on both sides, relative to the passage's level when asked
  (dropouts), and exact-zero runs of 32 samples or more (zero_runs: a
  JACK period is 128);
- clicks: a second difference far above its neighborhood's, the floor
  lowered in quiet material (clicks);
- clipping and the limiter's work: runs of samples at the limiter's 0.95
  ceiling (flat_tops);
- a dead channel (silent where the other sounds) fails `clean`;
- a hold that holds: the spectrum of each second against the first
  (spectral_drift);
- a tail that rings or is cut (tail).
"""
import argparse
import bisect
import cmath
import json
import math
import struct
import sys
from array import array

FLOOR_DB = -150.0
JACK_PCM16_FORMAT = "stock jack_rec 16-bit PCM with a 16-byte fmt chunk"


def db(value):
    """Decibels of an amplitude ratio, FLOOR_DB for zero."""
    return 20 * math.log10(value) if value > 0 else FLOOR_DB


def power_db(value):
    return 10 * math.log10(value) if value > 0 else FLOOR_DB


# ---------------------------------------------------------------- files

def read_wav(path, byte_window=None, *, require_complete=False, complete_seconds=None, expected_channels=None,
             measurement_seconds=None):
    """(rate, [channel samples as floats in -1..1]) of a PCM (16, 24, 32
    bit) or float (32 bit) WAV, plain or extensible. A byte_window reads
    only whole frames between two observed file sizes during capture. For a
    transfer with a missing reply, require_complete checks the full RIFF and
    PCM frame boundaries. complete_seconds requires an exact duration. A
    measurement_seconds window accepts a whole WAV covering that interval
    up to the enclosing whole second that jack_rec was asked to record."""
    with open(path, "rb") as handle:
        return decode_wav(handle.read(), str(path), byte_window,
                          require_complete=require_complete, complete_seconds=complete_seconds,
                          expected_channels=expected_channels, measurement_seconds=measurement_seconds)


def decode_wav(data, path, byte_window=None, *, require_complete=False, complete_seconds=None,
               expected_channels=None, measurement_seconds=None, jack_pcm16=False):
    """Decode one captured byte string, also used to verify an archived recorder digest."""
    if data[0:4] != b"RIFF" or data[8:12] != b"WAVE":
        raise ValueError("not a WAV file: " + path)
    require_complete = require_complete or jack_pcm16 or any(
        x is not None for x in (complete_seconds, expected_channels, measurement_seconds))
    if require_complete and int.from_bytes(data[4:8], "little") + 8 != len(data):
        raise ValueError("incomplete RIFF file: " + path)
    position, fmt, frames = 12, None, None
    while position + 8 <= len(data):
        name, size = data[position:position + 4], struct.unpack("<I", data[position + 4:position + 8])[0]
        body = data[position + 8:position + 8 + size]
        if name == b"fmt ":
            if require_complete and fmt is not None:
                raise ValueError("duplicate WAV format chunk in " + path)
            tag, channels, rate, byte_rate, alignment = struct.unpack("<HHIIH", body[:14])
            bits = struct.unpack("<H", body[14:16])[0]
            if jack_pcm16 and (size != 16 or tag != 1 or bits != 16):
                raise ValueError("expected " + JACK_PCM16_FORMAT + " in " + path)
            if tag == 0xFFFE:
                tag = struct.unpack("<H", body[24:26])[0]
            fmt = (tag, channels, rate, bits, byte_rate, alignment)
        elif name == b"data":
            if require_complete and (fmt is None or frames is not None):
                raise ValueError("expected one WAV data chunk following its format in " + path)
            frames = body
            data_offset = position + 8
        position += 8 + size + (size & 1)
    if fmt is None or frames is None:
        raise ValueError("no fmt or data chunk in " + path)
    tag, channels, rate, bits, byte_rate, alignment = fmt
    if require_complete:
        stride = channels * (bits // 8)
        if (position != len(data) or rate <= 0 or channels <= 0 or bits not in (16, 24, 32)
                or not frames or len(frames) % stride or alignment != stride or byte_rate != rate * stride):
            raise ValueError("incomplete PCM frames in " + path)
        if expected_channels is not None and channels != expected_channels:
            raise ValueError("unexpected channel count in " + path)
        if complete_seconds is not None and len(frames) != round(complete_seconds * rate) * stride:
            raise ValueError("incomplete recorded frame interval in " + path)
        if measurement_seconds is not None:
            needed = round(measurement_seconds * rate) * stride
            if not needed <= len(frames) <= math.ceil(measurement_seconds) * rate * stride:
                raise ValueError("incomplete recorded measurement interval in " + path)
            frames = frames[:needed]
    if byte_window is not None:
        start, stop = byte_window
        if not data_offset < start < stop <= data_offset + len(frames):
            raise ValueError("live byte window outside the WAV data in " + path)
        stride = channels * (bits // 8)
        first = (start - data_offset + stride - 1) // stride
        end = (stop - data_offset) // stride
        frames = frames[first * stride:end * stride]
    if tag == 3 and bits == 32:
        values = array("f")
        values.frombytes(frames[:len(frames) - len(frames) % 4])
        scale = 1.0
    elif tag == 1 and bits == 16:
        values = array("h")
        values.frombytes(frames[:len(frames) - len(frames) % 2])
        scale = 1.0 / 32768
    elif tag == 1 and bits == 32:
        values = array("i")
        values.frombytes(frames[:len(frames) - len(frames) % 4])
        scale = 1.0 / 2147483648
    elif tag == 1 and bits == 24:
        count = len(frames) // 3
        values = array("i", (int.from_bytes(frames[3 * i:3 * i + 3], "little", signed=True) for i in range(count)))
        scale = 1.0 / 8388608
    else:
        raise ValueError("unsupported WAV format %d, %d bits: %s" % (tag, bits, path))
    if sys.byteorder != "little" and values.itemsize > 1 and bits != 24:
        values.byteswap()
    out = []
    for channel in range(channels):
        out.append([v * scale for v in values[channel::channels]])
    return rate, out


def write_wav(path, rate, channels, bits=16):
    """A PCM WAV of 16, 24 or 32 bits from channels of floats in -1..1."""
    count = len(channels[0])
    peak = (1 << (bits - 1)) - 1
    frames = bytearray()
    width = bits // 8
    for n in range(count):
        for channel in channels:
            value = int(round(max(-1.0, min(1.0, channel[n])) * peak))
            frames += value.to_bytes(width, "little", signed=True)
    header = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(frames), b"WAVE", b"fmt ", 16, 1, len(channels),
                         rate, rate * len(channels) * width, len(channels) * width, bits, b"data", len(frames))
    with open(path, "wb") as handle:
        handle.write(header + bytes(frames))


# ---------------------------------------------------------------- levels

def stats(samples):
    """Peak, RMS (and both in dB) and DC of a channel."""
    count = len(samples) or 1
    total = sum(samples)
    power = sum(x * x for x in samples)
    peak = max((abs(x) for x in samples), default=0.0)
    rms = math.sqrt(power / count)
    return {"peak": peak, "peak_db": db(peak), "rms": rms, "rms_db": db(rms), "dc": total / count}


def silent_levels(rms_db, peak_db, floor_db=-60.0):
    return rms_db < floor_db and peak_db < floor_db + 10


def is_silent(samples, floor_db=-60.0):
    """Whether a channel reads silent: its RMS under the floor and its peak
    under the floor plus 10 dB (a muted voice; the input's own noise passes)."""
    measured = stats(samples)
    return silent_levels(measured["rms_db"], measured["peak_db"], floor_db)


def fft(values):
    """An iterative radix-2 FFT of a list of complex values (a power of 2)."""
    count = len(values)
    out = list(values)
    j = 0
    for i in range(1, count):
        bit = count >> 1
        while j & bit:
            j ^= bit
            bit >>= 1
        j |= bit
        if i < j:
            out[i], out[j] = out[j], out[i]
    size = 2
    while size <= count:
        step = cmath.exp(-2j * math.pi / size)
        half = size // 2
        for start in range(0, count, size):
            w = 1 + 0j
            for k in range(half):
                a, b = out[start + k], out[start + k + half] * w
                out[start + k], out[start + k + half] = a + b, a - b
                w *= step
        size *= 2
    return out


def power_spectrum(samples, start, size=4096):
    """The Hann-windowed power of each bin 0..size/2 from samples[start:]."""
    frame = samples[start:start + size]
    if len(frame) < size:
        frame = list(frame) + [0.0] * (size - len(frame))
    window = [0.5 - 0.5 * math.cos(2 * math.pi * n / (size - 1)) for n in range(size)]
    spectrum = fft([x * w for x, w in zip(frame, window)])
    return [abs(c) ** 2 for c in spectrum[:size // 2 + 1]]


def spectrum_offsets(start, end, size, frames):
    """The sample offsets of the FFT frames used in an averaged spectrum."""
    span = max(0, end - start - size)
    count = max(1, min(frames, span // size + 1))
    return [start + span * i // max(1, count - 1) for i in range(count)]


def spectrum_frame_levels(samples, size, frames):
    """AC RMS in each FFT frame, weighted by the same Hann window as the spectrum."""
    weights = [(0.5 - 0.5 * math.cos(2 * math.pi * n / (size - 1))) ** 2 for n in range(size)]
    gain = sum(weights)
    levels = []
    for offset in spectrum_offsets(0, len(samples), size, frames):
        frame = samples[offset:offset + size]
        mean = sum(frame) / len(frame) if frame else 0.0
        power = sum(w * (x - mean) ** 2 for x, w in zip(frame, weights)) / gain
        levels.append(power_db(power))
    return levels


def averaged_spectrum(samples, rate, start=0, end=None, size=4096, frames=8):
    """The power spectrum averaged over up to `frames` frames between
    start and end (samples)."""
    offsets = spectrum_offsets(start, len(samples) if end is None else end, size, frames)
    total = [0.0] * (size // 2 + 1)
    for offset in offsets:
        for bin_index, value in enumerate(power_spectrum(samples, offset, size)):
            total[bin_index] += value / len(offsets)
    return total


def bands_of(spectrum, rate, bands, size=4096):
    out = []
    for low, high in bands:
        first, last = int(low * size / rate), int(high * size / rate)
        out.append(power_db(sum(spectrum[max(1, first):min(len(spectrum), last + 1)])))
    return out


def band_levels(samples, rate, bands, size=4096, frames=8):
    """The level (dB, relative) of each (low, high) band in Hz."""
    return bands_of(averaged_spectrum(samples, rate, size=size, frames=frames), rate, bands, size)


def dominant_frequency(samples, rate, size=16384, frames=4):
    """The frequency (Hz) of the loudest bin of the averaged spectrum,
    refined by the parabola through it and its neighbors."""
    spectrum = averaged_spectrum(samples, rate, size=size, frames=frames)
    peak = max(range(2, len(spectrum) - 1), key=lambda i: spectrum[i])
    a, b, c = (power_db(spectrum[peak + k]) for k in (-1, 0, 1))
    denominator = a - 2 * b + c
    offset = 0.5 * (a - c) / denominator if denominator else 0.0
    return (peak + offset) * rate / size


def frame_peaks(samples, rate, size=1024, hop_ms=5.0, floor_db=-60.0):
    """(t, Hz, level dB) of each hop_ms frame of `size` samples at or above
    floor_db: its loudest bin, refined by the parabola through its
    neighbors (a frame track: grains' pitch and direction)."""
    hop = max(1, int(rate * hop_ms / 1000))
    window = [0.5 - 0.5 * math.cos(2 * math.pi * n / (size - 1)) for n in range(size)]
    out = []
    for start in range(0, len(samples) - size + 1, hop):
        frame = samples[start:start + size]
        level = db(math.sqrt(sum(x * x for x in frame) / size))
        if level < floor_db:
            continue
        spectrum = [abs(c) ** 2 for c in fft([x * w for x, w in zip(frame, window)])[:size // 2 + 1]]
        peak = max(range(2, len(spectrum) - 1), key=lambda i: spectrum[i])
        a, b, c = (power_db(spectrum[peak + k]) for k in (-1, 0, 1))
        denominator = a - 2 * b + c
        offset = 0.5 * (a - c) / denominator if denominator else 0.0
        out.append((start / rate, (peak + offset) * rate / size, level))
    return out


def rising_fraction(peaks, hop_ms=5.0, octave_limit=1.0):
    """Of the steps between neighboring frames (one hop apart) that move by
    less than octave_limit octaves, the fraction that rise (a forward
    upward chirp reads near 1, a reversed one near 0); 0.5 with none."""
    rises = falls = 0
    for (t1, f1, _), (t2, f2, _) in zip(peaks, peaks[1:]):
        if abs(t2 - t1 - hop_ms / 1000) > hop_ms / 2000 or f1 <= 0 or f2 <= 0:
            continue
        step = math.log2(f2 / f1)
        if 0 < abs(step) < octave_limit:
            rises, falls = rises + (step > 0), falls + (step < 0)
    return rises / (rises + falls) if rises + falls else 0.5


def grain_onsets(peaks, hop_ms=5.0, settle=2):
    """(t, Hz) where each separate grain begins (a frame_peaks frame after
    an unvoiced one: a gap of more than a hop), with the frequency of the
    frame `settle` hops later (the first frame holds only the grain's first
    samples): what each grain begins with. A frame at the file's very
    start is no onset; a grain shorter than settle hops is skipped."""
    hop = hop_ms / 1000
    out, previous = [], None
    for index, (t, f, _) in enumerate(peaks):
        if (previous is None and t > hop / 2) or (previous is not None and t - previous > 1.5 * hop):
            later = peaks[index + settle] if index + settle < len(peaks) else None
            if later and abs(later[0] - t - settle * hop) < hop / 2:
                out.append((t, later[1]))
        previous = t
    return out


HARMONIC_TOLERANCE = 0.03  # a frequency within 3 % of a whole multiple of the lowest is read as that harmonic


def harmonic_ratio(freqs, tolerance=HARMONIC_TOLERANCE):
    """The largest over the smallest of freqs once each that lies within
    `tolerance` of a whole multiple (2 or more) of the lowest is divided by
    it: a rich tone whose loudest partial is its second or third reads as
    its pitch, a pitch that moves still moves; 0 with none."""
    if not freqs:
        return 0.0
    lowest = min(freqs)
    folded = []
    for f in freqs:
        k = round(f / lowest)
        folded.append(f / k if k >= 2 and abs(f / (k * lowest) - 1) <= tolerance else f)
    return max(folded) / min(folded)


def semitones_of(peaks):
    return [12 * math.log2(f / 440.0) for _, f, _ in peaks if f > 0]


def pitch_spread(peaks):
    """The standard deviation (semitones) of the frames' pitches."""
    values = semitones_of(peaks)
    if len(values) < 2:
        return 0.0
    mean = sum(values) / len(values)
    return math.sqrt(sum((v - mean) ** 2 for v in values) / len(values))


def in_scale_fraction(peaks, root, degrees, tolerance_cents=35.0):
    """The fraction of frames whose pitch class (root 0 = C) lies within
    tolerance_cents of one of the scale's degrees (semitones above root)."""
    values = semitones_of(peaks)
    if not values:
        return 0.0
    inside = 0
    for value in values:
        degree = (value + 9 - root) % 12
        distance = min(min(abs(degree - d), 12 - abs(degree - d)) for d in degrees)
        inside += distance * 100 <= tolerance_cents
    return inside / len(values)


def tail_frames_audible(levels):
    """Sound in distinct FFT frames in both halves of the sampled tail."""
    mid = len(levels) // 2
    return mid > 0 and max(levels[:mid]) >= MEASURABLE_DB and max(levels[mid:]) >= MEASURABLE_DB


def tail_ringing(samples, rate, size=8192, frames=8, low=200.0, high=8000.0, reach=40, evidence=None):
    """A tail's narrowest peak: the largest amount (dB) by which a bin of
    the averaged spectrum between low and high Hz stands over the median of
    the `reach` bins either side (a metallic mode stands out; a dense
    reverb's tail does not). A quiet tail or less than one FFT frame
    has no ringing measurement."""
    levels = spectrum_frame_levels(samples, size, frames)
    if evidence is not None:
        evidence["frame_db"] = levels
    if len(samples) < size or not tail_frames_audible(levels):
        return None
    spectrum = [power_db(v) for v in averaged_spectrum(samples, rate, size=size, frames=frames)]
    first, last = max(reach, int(low * size / rate)), min(len(spectrum) - reach - 1, int(high * size / rate))
    worst = 0.0
    for index in range(first, last + 1):
        around = sorted(spectrum[index - reach:index] + spectrum[index + 1:index + reach + 1])
        worst = max(worst, spectrum[index] - around[len(around) // 2])
    return worst


def series_levels(samples, rate, f1, f2, partials=8, width=0.02, size=16384):
    """The power (dB) in the partials of f1 that are not near a partial of
    f2 (f1_db), and the other way (f2_db), each band +/- width: which of
    two pitches a rich tone holds, whatever its loudest partial."""
    spectrum = averaged_spectrum(samples, rate, size=size, frames=4)

    def own(f, other):
        mine = [k * f for k in range(1, partials + 1)]
        theirs = [k * other for k in range(1, 2 * partials + 1)]
        return [p for p in mine if all(abs(p / q - 1) > 2 * width for q in theirs) and p < rate / 2]

    def level(freqs):
        return power_db(sum(sum(spectrum[max(1, int(f * (1 - width) * size / rate)):int(f * (1 + width) * size / rate) + 1])
                            for f in freqs))

    return {"f1_db": round(level(own(f1, f2)), 2), "f2_db": round(level(own(f2, f1)), 2)}


def am_line(samples, rate, window_ms=10.0, hop_ms=2.0, low=15.0, high=80.0, step_hz=0.25):
    """The strongest periodic amplitude modulation between low and high Hz
    (a buzz or a flutter): (its depth in dB relative to the mean level, its
    rate in Hz), from the RMS envelope (window_ms windows every hop_ms),
    Hann-windowed and read every step_hz (no bin falls between)."""
    size, hop = max(1, int(rate * window_ms / 1000)), max(1, int(rate * hop_ms / 1000))
    envelope = [math.sqrt(sum(x * x for x in samples[i:i + size]) / size)
                for i in range(0, len(samples) - size + 1, hop)]
    count = len(envelope)
    mean = sum(envelope) / count if count else 0.0
    if count < 16 or mean <= 0:
        return FLOOR_DB, 0.0
    env_rate = rate / hop
    window = [0.5 - 0.5 * math.cos(2 * math.pi * n / (count - 1)) for n in range(count)]
    weighted = [(e - mean) * w for e, w in zip(envelope, window)]
    gain = sum(window)
    best, best_hz = 0.0, low
    hz = low
    while hz <= high:
        omega = 2 * math.pi * hz / env_rate
        value = abs(sum(v * cmath.exp(-1j * omega * n) for n, v in enumerate(weighted))) * 2 / gain
        if value > best:
            best, best_hz = value, hz
        hz += step_hz
    return db(best / mean), best_hz


def am_prominence(samples, rate, window_ms=10.0, hop_ms=2.0, low=15.0, high=80.0, step_hz=0.25, reach_hz=5.0,
                  guard_hz=1.0):
    """How far (dB) the strongest line of the amplitude modulation between
    low and high Hz stands over the median of the modulation spectrum
    within reach_hz of it (beyond guard_hz), and its rate: a buzz is a
    line; a level that wanders has no line, however strong (am_line reads
    the band's maximum, which a wandering level puts at the band's low
    edge). (0.0, 0.0) with no envelope."""
    size, hop = max(1, int(rate * window_ms / 1000)), max(1, int(rate * hop_ms / 1000))
    envelope = [math.sqrt(sum(x * x for x in samples[i:i + size]) / size)
                for i in range(0, len(samples) - size + 1, hop)]
    count = len(envelope)
    mean = sum(envelope) / count if count else 0.0
    if count < 16 or mean <= 0:
        return 0.0, 0.0
    env_rate = rate / hop
    window = [0.5 - 0.5 * math.cos(2 * math.pi * n / (count - 1)) for n in range(count)]
    weighted = [(e - mean) * w for e, w in zip(envelope, window)]
    steps = int(round((high - low + 2 * reach_hz) / step_hz))
    spectrum = []
    for k in range(steps + 1):
        hz = low - reach_hz + k * step_hz
        omega = 2 * math.pi * hz / env_rate
        spectrum.append((hz, abs(sum(v * cmath.exp(-1j * omega * n) for n, v in enumerate(weighted))) + 1e-12))
    best, best_hz = 0.0, 0.0
    for hz, value in spectrum:
        if hz < low - 1e-9 or hz > high + 1e-9:
            continue
        around = sorted(v for h, v in spectrum if guard_hz < abs(h - hz) <= reach_hz)
        stands = db(value / around[len(around) // 2])
        if stands > best:
            best, best_hz = stands, hz
    return best, best_hz


THIRD_OCTAVES =[(50 * 2 ** (i / 3), 50 * 2 ** ((i + 1) / 3)) for i in range(25)]  # 50 Hz to 16 kHz


# ---------------------------------------------------------------- faults

def window_levels(samples, rate, window_ms=5.0):
    """The RMS level (dB) of each window_ms window."""
    size = max(1, int(rate * window_ms / 1000))
    levels = []
    for start in range(0, len(samples) - size + 1, size):
        frame = samples[start:start + size]
        levels.append(db(math.sqrt(sum(x * x for x in frame) / size)))
    return levels, size


def onset(samples, rate, level_db=-40.0, window_ms=50.0):
    """The start (s) of the first window_ms window whose RMS is over
    level_db, or None when none is."""
    levels, size = window_levels(samples, rate, window_ms)
    for index, level in enumerate(levels):
        if level > level_db:
            return index * size / rate
    return None


def onset_window(samples, rate, window_ms, level_db=-40.0):
    """A sound's level from its onset (the first 5 ms window over
    level_db) for window_ms: its RMS and peak (dB), or None with no onset
    (#1350: a pluck's first few hundred ms against a sustained voice's)."""
    start = onset(samples, rate, level_db, window_ms=5.0)
    if start is None:
        return None
    frame = samples[int(start * rate):int(start * rate) + int(rate * window_ms / 1000)]
    return {"onset_s": round(start, 4), "rms_db": round(passage_db(frame), 2),
            "peak_db": round(db(max(abs(x) for x in frame)), 2)}


def loudest_window(samples, rate, window_ms, hop_ms=10.0):
    """The loudest window_ms of a passage, stepped hop_ms: its start (s),
    RMS and peak (dB); None for digital silence. #1350: a pluck's first few
    hundred ms (the loudest window of a decaying pluck starts at it) against
    a sustained voice's level, whatever either's level."""
    size, hop = int(rate * window_ms / 1000), max(1, int(rate * hop_ms / 1000))
    if len(samples) < size or size < 1:
        return None
    sums = [0.0]
    for x in samples:
        sums.append(sums[-1] + x * x)
    best = max(range(0, len(samples) - size + 1, hop), key=lambda i: sums[i + size] - sums[i])
    if sums[best + size] - sums[best] <= 0.0:
        return None
    frame = samples[best:best + size]
    return {"start_s": round(best / rate, 4), "rms_db": round(passage_db(frame), 2),
            "peak_db": round(db(max(abs(x) for x in frame)), 2)}


def loudest_windows(samples, rate, window_ms, count, apart_s, floor_db=40.0, hop_ms=10.0):
    """Up to `count` loudest windows of window_ms, each starting at least
    apart_s from the others and within floor_db of the loudest, in time
    order (#1350: one per pluck, the plucks `apart_s` or more apart)."""
    size, hop = int(rate * window_ms / 1000), max(1, int(rate * hop_ms / 1000))
    if len(samples) < size or size < 1:
        return []
    sums = [0.0]
    for x in samples:
        sums.append(sums[-1] + x * x)
    energies = sorted(((sums[i + size] - sums[i], i) for i in range(0, len(samples) - size + 1, hop)), reverse=True)
    picked, apart = [], int(apart_s * rate)
    for energy, start in energies:
        if len(picked) == count or energy <= 0.0 or (picked and energy < picked[0][0] * 10 ** (-floor_db / 10.0)):
            break
        if all(abs(start - other) >= apart for _, other in picked):
            picked.append((energy, start))
    out = []
    for _, start in sorted(picked, key=lambda pair: pair[1]):
        frame = samples[start:start + size]
        out.append({"start_s": round(start / rate, 4), "rms_db": round(passage_db(frame), 2),
                    "peak_db": round(db(max(abs(x) for x in frame)), 2)})
    return out


# A passage quieter than this has too little sound around a gap to tell a
# dropout from the material's own quiet: its dropouts are not measurable
MEASURABLE_DB = -60.0


def passage_db(samples):
    return db(math.sqrt(sum(x * x for x in samples) / max(1, len(samples))))


# dropouts(relative=True): the context and the floor under the passage's own level
RELATIVE_CONTEXT_DB, RELATIVE_FLOOR_DB = 10.0, 30.0


def dropouts(samples, rate, window_ms=5.0, floor_db=-60.0, context_db=-30.0, reach=2, relative=False):
    """Gaps inside sound: (start s, length s) of each run of windows under
    floor_db whose loudest window within `reach` windows before and after
    is above context_db (a fade to silence, or a natural decay through the
    levels between, is none). relative: both levels from the passage's own
    RMS (the context 10 dB under it, the floor 30 dB under it), so a gap in
    quiet material (a still scene at -33 dB) is found too."""
    if relative:
        level = passage_db(samples)
        context_db, floor_db = level - RELATIVE_CONTEXT_DB, level - RELATIVE_FLOOR_DB
    levels, size = window_levels(samples, rate, window_ms)
    found, index = [], 0
    while index < len(levels):
        if levels[index] >= floor_db:
            index += 1
            continue
        end = index
        while end < len(levels) and levels[end] < floor_db:
            end += 1
        before = levels[max(0, index - reach):index]
        after = levels[end:end + reach]
        if before and after and max(before) > context_db and max(after) > context_db:
            found.append((index * size / rate, (end - index) * size / rate))
        index = end
    return found


ZERO_RUN_NEIGHBOR = 0.001  # -60 dB: a 16-bit file's fade from silence holds zero runs among single steps (3e-5)


def zero_runs(samples, rate, min_samples=32, reach_ms=10.0, neighbor=ZERO_RUN_NEIGHBOR):
    """Runs of at least min_samples exact zeros inside sound (a sample of
    at least `neighbor` within reach_ms on both sides): a dropped JACK
    period (128 frames, 2.7 ms) reads as one, under any 5 ms window's
    notice. Leading and trailing silence are none, and so is a fade from
    silence quantized to 16 bits. (start s, length s) of each."""
    found, count, n = [], len(samples), 0
    reach = int(rate * reach_ms / 1000)
    while n < count:
        if samples[n] != 0.0:
            n += 1
            continue
        end = n
        while end < count and samples[end] == 0.0:
            end += 1
        if end - n >= min_samples:
            before = any(abs(x) >= neighbor for x in samples[max(0, n - reach):n])
            after = any(abs(x) >= neighbor for x in samples[end:end + reach])
            if before and after:
                found.append((n / rate, (end - n) / rate))
        n = end
    return found


# A click's least size, by default a share of the passage's RMS between two
# bounds: a small step in a still scene is found as a large one in a loud one
CLICK_MIN_FLOOR, CLICK_MAX_FLOOR, CLICK_RMS_SHARE = 0.002, 0.01, 5.0


def clicks(samples, rate, ratio=12.0, minimum=None, window_ms=10.0, merge_ms=5.0):
    """Clicks: (time s, size) where the second difference is more than
    `ratio` times its mean magnitude over the window around it and above
    `minimum` (a tone's slope, even at 3 kHz, or noise's never is). The
    minimum defaults to a fifth of the passage's RMS, between 0.002 and
    0.01: a small step in a still scene is found as a large one in a loud
    one."""
    count = len(samples)
    if count < 3:
        return []
    if minimum is None:
        rms = math.sqrt(sum(x * x for x in samples) / count)
        minimum = max(CLICK_MIN_FLOOR, min(CLICK_MAX_FLOOR, rms / CLICK_RMS_SHARE))
    second = [0.0, 0.0] + [abs(samples[n] - 2 * samples[n - 1] + samples[n - 2]) for n in range(2, count)]
    half = max(1, int(rate * window_ms / 2000))
    prefix = [0.0]
    for value in second:
        prefix.append(prefix[-1] + value)
    found, last = [], -10 ** 9
    merge = int(rate * merge_ms / 1000)
    for n in range(2, count):
        value = second[n]
        if value <= minimum:
            continue
        low, high = max(2, n - half), min(count, n + half)
        mean = (prefix[high] - prefix[low]) / (high - low)
        if value > ratio * mean:
            if n - last > merge:
                found.append((n / rate, value))
            last = n
    return found


LIMITER_CEILING = 0.95  # \strataMaster's Limiter.ar(sig, 0.95) (StrataEffects.sc)


def flat_tops(samples, level=LIMITER_CEILING * 0.995, min_run=3):
    """Runs of at least min_run samples at or above level: clipping, or a
    limiter holding a ceiling. The count and the longest run."""
    runs, longest, current = 0, 0, 0
    for x in samples:
        if abs(x) >= level:
            current += 1
        else:
            if current >= min_run:
                runs += 1
                longest = max(longest, current)
            current = 0
    if current >= min_run:
        runs += 1
        longest = max(longest, current)
    return {"runs": runs, "longest": longest}


def spectral_drift(samples, rate, window_s=1.0, size=4096, bands=THIRD_OCTAVES, span_db=40.0):
    """A hold's steadiness: each window's third-octave spectrum against the
    first's. level_change_db is the last window's level less the first's;
    level_range_db the spread of the windows' levels; max_band_db the
    largest change of a band (within span_db of either spectrum's
    loudest) once the level change is taken out (the sound's color)."""
    step = int(window_s * rate)
    spectra = []
    for start in range(0, len(samples) - step + 1, step):
        spectrum = averaged_spectrum(samples, rate, start, start + step, size, frames=2)
        spectra.append(bands_of(spectrum, rate, bands, size))
    if len(spectra) < 2:
        return {"windows": len(spectra), "level_change_db": 0.0, "level_range_db": 0.0, "max_band_db": 0.0}

    def total(levels):
        return power_db(sum(10 ** (v / 10) for v in levels if v > FLOOR_DB))

    first = spectra[0]
    totals = [total(levels) for levels in spectra]
    worst = 0.0
    for levels, level in zip(spectra[1:], totals[1:]):
        shift = level - totals[0]
        loud = max(max(first), max(levels))
        for a, b in zip(first, levels):
            if max(a, b) >= loud - span_db:
                worst = max(worst, abs((b - a) - shift))
    return {"windows": len(spectra), "level_change_db": totals[-1] - totals[0],
            "level_range_db": max(totals) - min(totals), "max_band_db": worst}


def tail(samples, rate, end_s, window_ms=10.0, reference_ms=100.0):
    """What follows the end of a sound at end_s: the seconds until the
    level is 40 dB under the level of the reference_ms before it (or to
    the end of the file), and whether it fell 40 dB within the first 20 ms
    (a cut, not a tail)."""
    end = int(end_s * rate)
    reference = samples[max(0, end - int(rate * reference_ms / 1000)):end]
    level = db(math.sqrt(sum(x * x for x in reference) / max(1, len(reference))))
    levels, size = window_levels(samples[end:], rate, window_ms)
    reached = None
    for index, value in enumerate(levels):
        if value < level - 40:
            reached = index
            break
    seconds = (reached if reached is not None else len(levels)) * size / rate
    # Only the first 40 dB belong to the decay. A late cut can have exactly
    # the same time to -40 as a natural tail but lose most of it in one hop.
    previous, drop = level, 0.0
    for value in levels[:None if reached is None else reached + 1]:
        value = max(value, level - 40)
        drop = max(drop, previous - value)
        previous = value
    after = {"seconds": 0.0, "peak_db": None,
             "trace": {"reference_dbfs": level, "step_s": size / rate, "levels_dbfs": levels}}
    if reached is not None:
        remaining = levels[reached:]
        after.update(seconds=len(remaining) * size / rate, peak_db=max(remaining) - level)
    return {"reference_db": level, "seconds_to_minus_40_db": seconds, "reached": reached is not None,
            "after_crossing": after,
            "max_drop_db": drop,
            "cut": reached is not None and reached * size / rate <= 0.02}


TILT_LOW, TILT_HIGH = (100.0, 1000.0), (1000.0, 8000.0)  # a span's tilt: the high band's level less the low's
SPAN_FRAMES = 11  # a span's spectrum averaged over this many frames spread across it (a frozen reverb's modes beat)
BAND_SPAN_DB = 30.0  # band_change_db reads the third-octave bands within this of either span's loudest


def span_figures(samples, rate, start_s, end_s, extra=None, size=4096):
    """One span's level (dB RMS), tilt (dB, TILT_HIGH less TILT_LOW: the
    sound's brightness) and third-octave band levels; `extra`: one more
    (low, high) band, its level (bands_of's dB) as `extra_db`."""
    start, end = int(start_s * rate), min(len(samples), int(end_s * rate))
    part = samples[start:end]
    level = db(math.sqrt(sum(x * x for x in part) / max(1, len(part))))
    spectrum = averaged_spectrum(samples, rate, start, end, size, frames=SPAN_FRAMES)
    bands = [TILT_LOW, TILT_HIGH] + ([tuple(extra)] if extra else [])
    levels = bands_of(spectrum, rate, bands, size)
    out = {"level_db": level, "tilt_db": levels[1] - levels[0],
           "bands_db": bands_of(spectrum, rate, THIRD_OCTAVES, size)}
    if extra:
        out["extra_db"] = levels[2]
    return out


def band_change_db(first, second, span_db=BAND_SPAN_DB, keep_level=False):
    """The largest change of a third-octave band between two span_figures
    (within span_db of either's loudest), the level change taken out
    unless keep_level."""
    shift = 0.0 if keep_level else second["level_db"] - first["level_db"]
    loud = max(max(first["bands_db"]), max(second["bands_db"]))
    changes = [abs((b - a) - shift) for a, b in zip(first["bands_db"], second["bands_db"]) if max(a, b) >= loud - span_db]
    return max(changes) if changes else 0.0


def slope_per_minute(values, step_s):
    """The least-squares slope of values taken every step_s, in units a minute."""
    n = len(values)
    if n < 2:
        return 0.0
    mean_t, mean_v = (n - 1) / 2.0, sum(values) / n
    num = sum((i - mean_t) * (v - mean_v) for i, v in enumerate(values))
    den = sum((i - mean_t) ** 2 for i in range(n))
    return num / den / step_s * 60.0


def hold_trend(samples, rate, window_s=2.0):
    """A hold's trend: each window's level and tilt (span_figures) and
    their least-squares slopes a minute (fading; brightening or dulling)
    and ranges."""
    step = int(window_s * rate)
    figures = [span_figures(samples, rate, i / rate, (i + step) / rate)
               for i in range(0, len(samples) - step + 1, step)]
    levels, tilts = [f["level_db"] for f in figures], [f["tilt_db"] for f in figures]
    if not figures:
        return {"windows": 0, "seconds": 0.0}
    return {"windows": len(figures), "seconds": len(figures) * window_s,
            "level_per_min": slope_per_minute(levels, window_s), "tilt_per_min": slope_per_minute(tilts, window_s),
            "level_range_db": max(levels) - min(levels), "tilt_range_db": max(tilts) - min(tilts)}


FALL_DB = 3.0  # a release's fall: the level stays this far under the held level from there on
FALL_WINDOW_MS = 50.0


def fall_start(samples, rate, fall_db=FALL_DB, window_ms=FALL_WINDOW_MS):
    """Where a held sound's last fall begins (s): the first window from
    which every later one is fall_db under the median level of the
    windows before it; None when the file ends without such a fall."""
    levels, size = window_levels(samples, rate, window_ms)
    # Compare the rest of the take to the level *before each candidate*.
    # A later quiet gap must not become the baseline for a later resurgence.
    highest = levels.copy()
    for i in range(len(highest) - 2, -1, -1):
        highest[i] = max(highest[i], highest[i + 1])
    prior = []
    for i in range(len(levels) - 1):
        if i >= 2 and highest[i] < prior[len(prior) // 2] - fall_db:
            return i * size / rate
        bisect.insort(prior, levels[i])
    return None


RISE_DB = 10.0  # a band's rise: it stays this far over its median before from there on
RISE_WINDOW_MS = 100.0


def band_rise_fft_size(window_samples):
    return 1 << max(10, (window_samples - 1).bit_length())


def band_rise(samples, rate, band, rise_db=RISE_DB, window_ms=RISE_WINDOW_MS):
    """Where a band (low, high Hz) rises and stays risen (s): the first
    window from which every later one stands rise_db over the median of
    the windows before; None without such a rise."""
    size = int(rate * window_ms / 1000)
    fft_size = band_rise_fft_size(size)
    levels = [bands_of(power_spectrum(samples, start, fft_size), rate, [band], fft_size)[0]
              for start in range(0, len(samples) - size + 1, size)]
    for index in range(1, len(levels)):
        before = sorted(levels[:index])
        median = before[len(before) // 2]
        if all(level >= median + rise_db for level in levels[index:]):
            return index * size / rate if index < len(levels) - 1 else None
    return None


LATE_PORT_FRAMES = 256  # jack_rec can join a port a period (128 frames) or two after the first


def lead_zeros(samples, limit=LATE_PORT_FRAMES):
    """The exact zeros a channel opens with, when followed by sound within
    `limit` frames: jack_rec's late port, whose step into sound is not a
    click (analyze leaves out a click within 10 ms of it). 0 otherwise,
    and for fewer than 32 (a signal can start on a zero)."""
    for n, x in enumerate(samples[:limit + 1]):
        if x != 0.0:
            return n if n >= 32 else 0
    return 0


def analyze(channels, rate, ceiling=LIMITER_CEILING * 0.995):
    """A recording's summary: each channel's levels, bands, clicks,
    dropouts (relative to the passage; not measurable in one quieter than
    MEASURABLE_DB), runs of exact zeros and flat tops (the limiter's
    ceiling), and whether it is clean: none of those, no DC, and no dead
    channel beside a sounding one. `problems` names each."""
    summary = {"rate": rate, "seconds": len(channels[0]) / rate if channels else 0, "channels": []}
    problems = []
    for index, samples in enumerate(channels):
        measured = stats(samples)
        measurable = passage_db(samples) > MEASURABLE_DB
        lead = lead_zeros(samples)
        entry = {
            "lead_zeros": lead,
            "peak_db": round(measured["peak_db"], 2), "rms_db": round(measured["rms_db"], 2),
            "dc": round(measured["dc"], 6), "silent": is_silent(samples),
            "bands_db": [round(v, 1) for v in band_levels(samples, rate, [(20, 200), (200, 2000), (2000, 8000),
                                                                           (8000, 20000)])],
            "clicks": [(round(t, 4), round(v, 4)) for t, v in clicks(samples, rate)
                       if not lead or t * rate > lead + rate * 0.01],
            "dropouts": [(round(t, 4), round(d, 4)) for t, d in dropouts(samples, rate, relative=True)]
            if measurable else [],
            "dropouts_measurable": measurable,
            "zero_runs": [(round(t, 4), round(d, 5)) for t, d in zero_runs(samples, rate)],
            "flat_tops": flat_tops(samples, ceiling),
        }
        for key, name in (("clicks", "clicks"), ("dropouts", "dropouts"), ("zero_runs", "zero runs")):
            if entry[key]:
                problems.append("channel %d: %s" % (index + 1, name))
        if entry["flat_tops"]["runs"]:
            problems.append("channel %d: flat tops" % (index + 1))
        if abs(entry["dc"]) > 0.01:
            problems.append("channel %d: dc" % (index + 1))
        summary["channels"].append(entry)
    silent = [entry["silent"] for entry in summary["channels"]]
    if any(silent) and not all(silent):
        problems.append("dead channel")
    summary["problems"] = problems
    summary["clean"] = not problems
    return summary


def main():
    parser = argparse.ArgumentParser(description="Measure a WAV as an ear would judge it.")
    parser.add_argument("path")
    parser.add_argument("--start", type=float, default=0.0, help="seconds to skip")
    parser.add_argument("--length", type=float, default=None, help="seconds to measure")
    args = parser.parse_args()
    rate, channels = read_wav(args.path)
    first = int(args.start * rate)
    last = None if args.length is None else first + int(args.length * rate)
    channels = [c[first:last] for c in channels]
    print(json.dumps(analyze(channels, rate), indent=1))


if __name__ == "__main__":
    main()
