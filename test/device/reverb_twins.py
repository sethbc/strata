"""Section 16.2 companion scores of the unit's registered FDN, on its own scsynth in NRT mode."""
from array import array
import hashlib
import math
from pathlib import Path
import re
import shlex

import norns
import wavmeasure

CASES = ("heldSize", "held", "sham", "live", "liveSham", "reverse")
# The score freezes at 2 s and changes size, dark, bright and restored damp at seconds 3 to 6.
STAGES = ("size", "dark", "bright", "back")
BANDS = [(100, 1000), (16000, 20000), (1100, 2000), (11000, 15000)]
RATE = 48000
GRAPH = "strataReverbFDN"
PROOF = "unit-fdn-500-18000-v1"


def measure(samples, rate):
    if rate != RATE or len(samples) < 7 * rate or not all(map(math.isfinite, samples)):
        return {}
    before = samples[:3 * rate]
    if wavmeasure.is_silent(before):
        return {}
    out = {"prehistory": hashlib.sha256(array("f", before).tobytes()).hexdigest()}
    for second, stage in enumerate(STAGES, 3):
        part = samples[int((second + .7) * rate):int((second + .95) * rate)]
        if wavmeasure.is_silent(part):
            continue
        low, high, low_background, high_background = wavmeasure.band_levels(part, rate, BANDS, size=2048)
        out[stage] = {"level_db": wavmeasure.stats(part)["rms_db"], "tilt_db": high - low,
                      "low_over_background_db": low - low_background, "high_over_background_db": high - high_background,
                      "samples": hashlib.sha256(array("f", part).tobytes()).hexdigest()}
    return out


def capture(rig, capture_id):
    """Keep each rendered WAV and score hash. An unavailable companion leaves the marked recordings usable."""
    import section16
    root = norns.home() + "/dust/audio/strata/rig"
    device = rig.device
    folder = None
    filenames = ["scores.scd", GRAPH + ".scsyndef"] + [case + ext for case in CASES for ext in (".osc", ".wav")]
    record = {"kind": PROOF, "capture": capture_id, "unit": rig.host, "commit": rig.this_run().get("commit"), "cases": {}}
    try:
        tree = section16.live_tree(rig)
        record["live_tree"] = tree
        engine_root, reply = tree.get("root"), tree.get("reply")
        counts = section16.scoped_tree(engine_root, reply)
        if counts is None:
            header = re.match(r"/g_queryTree\.reply 0 (\d+)\b", reply or "")
            if header and header[1] != str(engine_root):
                raise ValueError(f"tree root {header[1]} differs from engine root {engine_root}")
            raise ValueError("engine tree unread")
        fdns = counts.get(GRAPH, 0)
        if fdns != 1:
            raise ValueError(f"observed {fdns} live high-tier FDNs in engine root {engine_root}")
        folder = device.ssh("mktemp -d " + shlex.quote(root + "/fdn-twins.XXXXXXXX")).strip()
        if not re.fullmatch(re.escape(root) + r"/fdn-twins\.[A-Za-z0-9]{8}", folder):
            folder = None
            raise ValueError("private score folder unread")
        path = folder + "/scores.scd"
        device.send(str(Path(__file__).with_name("reverb-twins.scd")), path)
        expr = ('{ var e = Crone.engine, n = e.synths[\\reverb], d = SynthDescLib.global.at(n.defName).def; '
                'thisProcess.interpreter.executeFile(%s).value(%s, e, d); '
                '[n.defName, Crone.server.sampleRate.asInteger, Crone.server.options.blockSize, Crone.server.pid].join(" ") }.value' %
                (norns.sc_quote(path), norns.sc_quote(folder)))
        info = device.sc_value(expr, wait=30).split()
        if len(info) != 4 or info[0] != GRAPH or int(info[1]) != RATE or int(info[2]) <= 0 or not info[3].isdigit():
            raise ValueError("the registered FDN or its server configuration was unread")
        binary = "/proc/%d/exe" % int(info[3])
        binary_path = device.ssh("readlink -f " + binary).strip()
        if Path(binary_path).name != "scsynth":
            raise ValueError("running scsynth executable unread")
        work = "cd " + shlex.quote(folder) + " && "
        def keep(name):
            path = rig.evidence_path("16", "rm-fdn-" + name)
            device.fetch(folder + "/" + name, path)
            return path, hashlib.sha256(Path(path).read_bytes()).hexdigest()
        _, definition_hash = keep(GRAPH + ".scsyndef")
        record.update(graph=info[0], rate=RATE, block_size=int(info[2]), definition_sha256=definition_hash,
                      server=device.ssh(binary + " -v").strip(), binary_path=binary_path)
        for case in CASES:
            output = device.ssh(work + binary + " -D 0 -i 0 -o 2 -z %d -m 8192 -N %s.osc _ %s.wav %d WAV float" %
                                (int(info[2]), case, case, RATE))
            if re.search("FAILURE|ERROR|exception", output, re.I):
                raise ValueError("scsynth reported an error rendering " + case)
            _, score_hash = keep(case + ".osc")
            path, wav_hash = keep(case + ".wav")
            rate, channels = wavmeasure.read_wav(path)
            record["cases"][case] = {"score_sha256": score_hash, "wav_sha256": wav_hash,
                                     "channels": [measure(samples, rate) for samples in channels[:2]]}
    except (ValueError, OSError, norns.RigError) as error:
        record["unread"] = str(error)
    finally:
        if folder:
            try:
                device.ssh("cd " + shlex.quote(folder) + " && rm -f -- " + " ".join(filenames) +
                           " && rmdir -- " + shlex.quote(folder))
            except (OSError, norns.RigError) as error:
                record.update(recovery_folder=folder, cleanup_error=str(error))
    return record


def assess(record, physical, side, placed, same_db, damp_db, problems, parts, short):
    """Compare corresponding time windows only when both runs share a measured prefix.
    Size and return use the stock level/tilt bounds. The deliberately reversed turns test the damping sensor."""
    def digest(value):
        return isinstance(value, str) and bool(re.fullmatch("[0-9a-f]{64}", value))

    if (not isinstance(record, dict) or not isinstance(physical, dict) or
            not re.fullmatch("[0-9a-f]{32}", str(physical.get("capture"))) or
            not re.fullmatch("[0-9a-f]{8,40}", str(physical.get("commit"))) or not physical.get("unit") or
            any(record.get(k) != physical.get(k) for k in ("capture", "commit", "unit")) or
            record.get("kind") != PROOF or record.get("graph") != GRAPH or record.get("rate") != RATE or
            type(record.get("block_size")) is not int or record["block_size"] <= 0 or
            not str(record.get("server", "")).startswith("scsynth ") or
            not str(record.get("binary_path", "")).endswith("/scsynth") or not digest(record.get("definition_sha256"))):
        short.append("same-state FDN controls unread")
        return
    cases = {}
    saved = record.get("cases")
    for name, entry in saved.items() if isinstance(saved, dict) else ():
        if not isinstance(entry, dict) or not all(digest(entry.get(k)) for k in ("wav_sha256", "score_sha256")):
            continue
        channels = entry.get("channels")
        if isinstance(channels, list) and len(channels) > side and isinstance(channels[side], dict):
            cases[name] = channels[side]

    def compare(name, reference, stage):
        one, other = cases.get(name) or {}, cases.get(reference) or {}
        prefix = one.get("prehistory")
        if not re.fullmatch("[0-9a-f]{64}", str(prefix)) or prefix != other.get("prehistory"):
            return None
        a, b = one.get(stage) or {}, other.get(stage) or {}
        if not all(isinstance(d, dict) and type(d.get(k)) in (float, int) and math.isfinite(d[k])
                   for d in (a, b) for k in ("level_db", "tilt_db")):
            return None
        # On the unchanged reference each driven band must exceed its adjacent unexcited band.
        for key in ("low_over_background_db", "high_over_background_db"):
            margin = b.get(key)
            if not isinstance(margin, (int, float)) or not math.isfinite(margin) or margin <= 0:
                return None
        return a["level_db"] - b["level_db"], a["tilt_db"] - b["tilt_db"]

    size = compare("heldSize", "sham", "size")
    live = compare("live", "liveSham", "size")
    if all(placed["size"]) and size is not None:
        parts.append("same-state frozen size: level %+.2f, tilt %+.2f dB" % size)
        if max(map(abs, size)) > same_db:
            problems.append("the size turned while frozen changed the matched tail")
    else:
        short.append("same-state frozen size unread")
    if all(placed["size_control"]) and live is not None:
        parts.append("same-state live size control: level %+.2f, tilt %+.2f dB" % live)
        if max(map(abs, live)) <= same_db:
            problems.append("the live size control is blind")
    else:
        short.append("same-state live size control unread")
    base, dark, bright, back, _ = placed["damp"]
    for stage, window, sign in (("dark", dark, -1), ("bright", bright, 1)):
        actual = compare("held", "sham", stage)
        swapped = compare("reverse", "sham", stage)
        if base and window and actual is not None:
            parts.append("same-state damp %s: tilt %+.2f dB" % (stage, actual[1]))
            if sign * actual[1] < damp_db:
                problems.append("damp did not %s the matched frozen tail" % ("darken" if sign < 0 else "brighten"))
        else:
            short.append("same-state damp %s unread" % stage)
        if swapped is None or not window or not base:
            short.append("reversed damp %s control unread" % stage)
        elif -sign * swapped[1] < damp_db:
            problems.append("reversed damp %s control did not resolve the opposite direction" % stage)
    restored = compare("held", "sham", "back")
    if base and back and restored is not None:
        parts.append("same-state restored damp: level %+.2f, tilt %+.2f dB" % restored)
        if max(map(abs, restored)) > same_db:
            problems.append("back at its damp, the matched tail was not as before")
    else:
        short.append("same-state restored damp unread")
