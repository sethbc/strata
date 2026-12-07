// test/engine_check/loops.scd
// Loop regions: where a buffer grain starts (slotGrainPos, StrataLoop.sc)
// for a loop (loopStart, loopLength), and that no grain, forward or
// reverse, reads past the slot's valid region.
//
// Two kinds of check. The starts themselves come from a check-only def that
// runs slotGrainPos on its own (no buffer) and reports, over the triggers
// since a reset, the lowest and highest start, the lowest and highest frame
// a grain reads, and how far the start is from 3.1's rule. The reads come
// from a voice on a slot whose frames outside the region under test hold 1
// and inside it 0, so any grain reading outside is heard; reverse grains
// through a check-only def built with slotGrainReader at rate -1, and end
// to end through the real def at reverseProb 1 (the variation area).
{ arg h;
var engine = h.engine, server = h.server;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var readBus = { arg bus; h.readBus(bus) };
var getControl = { arg synth, control; h.getControl(synth, control) };
var measure = { arg probe, bus, seconds = 0.3; h.measure(probe, bus, seconds) };
var writeTestFile = { arg path, sampleRate, frames, values; h.writeTestFile(path, sampleRate, frames, values) };
var sampleRate = server.sampleRate, margin = engine.grainEndMargin;
var posBus, posSynth, starts, inRange, near;
var voice = 0, slot = 2, grainKey = engine.grainKey(0), path = h.tempDir +/+ "loops.wav";
var privateBus, peakBus, probeGroup, peakProbe, loadSlot, playSlot, quietFor, peak;
var reverseSynth, reverseWith, wrapSynth;

// The starts slotGrainPos gives, in frames, over the triggers since
// t_reset: [lowest start, highest start, lowest frame read, highest frame
// read, largest difference from 3.1's start (a fraction of the region),
// triggers]. A forward grain reads from its start up durFrames frames, a
// reverse one (rate < 0) down durFrames frames. The scan's phase restarts
// at 0 with each reset.
SynthDef(\strataCheckLoopStarts, { arg out, t_reset = 0, validFrames = 48000, durFrames = 4800, rate = 1,
    bufPos = 0, bufScan = 0, posSpread = 0, loopStart = 0, loopLength = 1, density = 500;
    var trig = Impulse.ar(density), reset = T2A.ar(t_reset), on = trig > 0;
    var scanPhase = Phasor.ar(reset, bufScan * SampleDur.ir, 0, 1);
    var spreadDraw = TRand.ar(posSpread * -0.5, posSpread * 0.5, trig);
    var pos = engine.slotGrainPos(trig, bufPos, scanPhase, spreadDraw, K2A.ar(rate), K2A.ar(durFrames), validFrames,
        loopStart, loopLength, engine.areaState[\record][\idleHead].index);
    var start = pos * validFrames, reverse = rate < 0;
    var lowest = start - (durFrames * reverse), highest = start + (durFrames * (1 - reverse));
    var old = (bufPos + scanPhase + spreadDraw).wrap(0, 1)
        * ((validFrames - margin - durFrames).max(0) / validFrames.max(1));
    Out.kr(out, A2K.kr([
        RunningMin.ar(Select.ar(on, [DC.ar(1e9), start]), reset),
        RunningMax.ar(Select.ar(on, [DC.ar(-1e9), start]), reset),
        RunningMin.ar(Select.ar(on, [DC.ar(1e9), lowest]), reset),
        RunningMax.ar(Select.ar(on, [DC.ar(-1e9), highest]), reset),
        RunningMax.ar((pos - old).abs * on, reset),
        PulseCount.ar(trig, reset)
    ]));
}).add;

// 3.7's region and scan modes (StrataPositions.sc): slotGrainPos with the
// scan state (slotScanState: the mode, the region in the loop's place while
// regionLength > 0), its phase from slotScanPhase (in loops a second here:
// a speed of 1), beside slotGrainPos without the state. Over the triggers
// since t_reset: [lowest start, highest start, largest difference from the
// stateless start (a fraction of the region), triggers]
SynthDef(\strataCheckRegionStarts, { arg out, t_reset = 0, validFrames = 48000, durFrames = 4800, rate = 1,
    bufPos = 0, bufScan = 0, posSpread = 0, loopStart = 0, loopLength = 1, scanMode = 0, regionStart = 0, regionLength = 0, repitchRegion = 0,
    density = 500;
    var trig = Impulse.ar(density), reset = T2A.ar(t_reset), on = trig > 0, head = engine.areaState[\record][\idleHead].index;
    var state = engine.slotScanState((scanMode: scanMode, regionStart: regionStart, regionLength: regionLength, followRate: 1, repitchRegion: repitchRegion,
        slotGain: 1, t_scanSync: DC.kr(0), scanSyncPhase: DC.kr(0)), loopStart, loopLength);
    var scanPhase = engine.slotScanPhase(bufScan, 0, 0, 0, reset, 1, state);
    var spreadDraw = TRand.ar(posSpread * -0.5, posSpread * 0.5, trig);
    var pos = engine.slotGrainPos(trig, bufPos, scanPhase, spreadDraw, K2A.ar(rate), K2A.ar(durFrames), validFrames,
        loopStart, loopLength, head, state);
    var plain = engine.slotGrainPos(trig, bufPos, scanPhase, spreadDraw, K2A.ar(rate), K2A.ar(durFrames), validFrames,
        loopStart, loopLength, head);
    var start = pos * validFrames;
    Out.kr(out, A2K.kr([
        RunningMin.ar(Select.ar(on, [DC.ar(1e9), start]), reset),
        RunningMax.ar(Select.ar(on, [DC.ar(-1e9), start]), reset),
        RunningMax.ar((pos - plain).abs * on, reset),
        PulseCount.ar(trig, reset)
    ]));
}).add;

// slotGrainPos for grains that differ from the grain before: a ToggleFF on
// the trigger picks [rate, durFrames] for one grain and [rateB, durFramesB]
// for the next (what the variation area's per-grain draws do), over the
// whole region. Over the triggers since t_reset: [lowest frame read,
// highest frame read, triggers]
SynthDef(\strataCheckLoopAlternating, { arg out, t_reset = 0, validFrames = 48000, rate = 1, durFrames = 4800,
    rateB = 1, durFramesB = 4800, bufPos = 0.3, bufScan = 1.3, posSpread = 1, loopStart = 0, loopLength = 1, density = 40;
    var trig = Impulse.ar(density), reset = T2A.ar(t_reset), on = trig > 0;
    var second = ToggleFF.ar(trig);
    var grainRate = Select.ar(second, [K2A.ar(rate), K2A.ar(rateB)]);
    var grainFrames = Select.ar(second, [K2A.ar(durFrames), K2A.ar(durFramesB)]);
    var scanPhase = Phasor.ar(reset, bufScan * SampleDur.ir, 0, 1);
    var spreadDraw = TRand.ar(posSpread * -0.5, posSpread * 0.5, trig);
    var start = engine.slotGrainPos(trig, bufPos, scanPhase, spreadDraw, grainRate, grainFrames, validFrames,
        loopStart, loopLength, engine.areaState[\record][\idleHead].index) * validFrames;
    var reverse = grainRate < 0;
    Out.kr(out, A2K.kr([
        RunningMin.ar(Select.ar(on, [DC.ar(1e9), start - (grainFrames * reverse)]), reset),
        RunningMax.ar(Select.ar(on, [DC.ar(-1e9), start + (grainFrames * (1 - reverse))]), reset),
        PulseCount.ar(trig, reset)
    ]));
}).add;

// Reverse grains from a slot: slotGrainReader (and so slotGrainPos) at rate
// -1, the real buffer reader's start, duration and rate. Stereo, to a
// private bus.
SynthDef(\strataCheckLoopReverse, { arg out, bufnumL, bufnumR, bufFrames = 1, bufPos = 0, bufScan = 0,
    posSpread = 0, loopStart = 0, loopLength = 1, grainSize = 0.2, density = 40;
    var trig = Impulse.ar(density);
    var read = engine.slotGrainReader(bufnumL, bufnumR, bufFrames, 1, bufPos, 1, bufScan, posSpread, 0,
        loopStart, loopLength, 0, 0, 0, engine.areaState[\record][\idleHead].index).value(trig, DC.ar(-1), grainSize, 0);
    Out.ar(out, GrainBuf.ar(2, trig, read[\dur], read[\bufL], read[\rate], read[\pos], 2, 0, -1, engine.maxGrains)
        * read[\level]);
}).add;

// ... and the same grains started by 3.1's rule (the start scaled to the
// forward starts), which a reverse grain near frame 0 reads past: the
// control that shows the check hears a wrap into the rest of the slot
SynthDef(\strataCheckLoopReverseWrap, { arg out, bufnumL, bufFrames = 1, bufPos = 0, grainSize = 0.2, density = 40;
    var trig = Impulse.ar(density);
    var durFrames = grainSize * SampleRate.ir;
    var pos = bufPos.wrap(0, 1) * ((bufFrames - margin - durFrames).max(0) / bufFrames.max(1));
    Out.ar(out, GrainBuf.ar(2, trig, grainSize, bufnumL, -1, pos * (bufFrames / BufFrames.kr(bufnumL)), 2, 0, -1,
        engine.maxGrains));
}).add;
h.awaitSync;

posBus = Bus.control(server, 6);
posSynth = Synth(\strataCheckLoopStarts, [\out, posBus], engine.processGroup, \addAfter);
// The readings for these settings (the others as they were)
starts = { arg settings, seconds = 0.5;
    posSynth.set(*settings); h.awaitSync;
    posSynth.set(\t_reset, 1);
    seconds.wait;
    readBus.(posBus)
};
// Every start in [low, high] frames, with a frame for float rounding
inRange = { arg readings, low, high; (readings[0] >= (low - 1)) and: { readings[1] <= (high + 1) } };
near = { arg value, target, frames = 2; (value - target).abs <= frames };

// grains start inside the region
[1, -1].do({ arg rate;
    var readings = starts.([\validFrames, sampleRate, \durFrames, 0.1 * sampleRate, \rate, rate,
        \bufPos, 0, \bufScan, 0.37, \posSpread, 0.5, \loopStart, 0.25, \loopLength, 0.25], 1);
    check.((readings[5] > 100) and: { inRange.(readings, 0.25 * sampleRate, 0.5 * sampleRate) }
        and: { readings[0] < (0.27 * sampleRate) } and: { readings[1] > (0.48 * sampleRate) },
        "loops: grains start inside the region (start 0.25, length 0.25, rate %; starts % to % of % frames)"
            .format(rate, readings[0], readings[1], sampleRate));
});

// bufPos, scan and spread wrap inside the loop
[1, -1].do({ arg rate;
    var still, moving;
    still = starts.([\validFrames, sampleRate, \durFrames, 0.1 * sampleRate, \rate, rate,
        \bufPos, 0.9, \bufScan, 0, \posSpread, 0, \loopStart, 0.25, \loopLength, 0.25]);
    moving = starts.([\bufPos, 0.9, \bufScan, -1.7, \posSpread, 1], 1);
    check.(near.(still[0], 0.475 * sampleRate) and: { near.(still[1], 0.475 * sampleRate) }
        and: { inRange.(moving, 0.25 * sampleRate, 0.5 * sampleRate) }
        and: { moving[0] < (0.26 * sampleRate) } and: { moving[1] > (0.49 * sampleRate) },
        "loops: bufPos, scan and spread wrap inside the loop (rate %; bufPos 0.9 starts at % to %, scanned % to %)"
            .format(rate, still[0], still[1], moving[0], moving[1]));
});

// bufPos 1 alone starts at the loop's last start, not its first (a wrap
// maps exactly 1 to 0): the whole region's (forward, where a grain ends at
// the region's end; reverse, the region's end) and a 0.25/0.25 loop's
[1, -1].do({ arg rate;
    var durFrames = 0.1 * sampleRate, whole, looped;
    var last = if (rate > 0) { sampleRate - margin - durFrames } { sampleRate - margin };
    whole = starts.([\validFrames, sampleRate, \durFrames, durFrames, \rate, rate, \bufPos, 1, \bufScan, 0, \posSpread, 0,
        \loopStart, 0, \loopLength, 1]);
    looped = starts.([\loopStart, 0.25, \loopLength, 0.25]);
    check.(near.(whole[0], last) and: { near.(whole[1], last) } and: { near.(looped[0], 0.5 * sampleRate) }
        and: { near.(looped[1], 0.5 * sampleRate) },
        "loops: bufPos 1 alone starts at the loop's last start (rate %; the whole region: % to %, its last start %; loop 0.25/0.25: % to %)"
            .format(rate, whole[0], whole[1], last, looped[0], looped[1]));
});

// a grain may play past the loop end but never past the valid region:
// a loop in the middle gets full-length grains, past its end (or, reverse,
// its start); one at the region's end starts them where they still fit
[[0.4, 0.1, 0.2], [0.9, 0.1, 0.2], [0.75, 0.25, 0.5]].do({ arg loop;
    [1, -1].do({ arg rate;
        var durFrames = loop[2] * sampleRate;
        var readings = starts.([\validFrames, sampleRate, \durFrames, durFrames, \rate, rate,
            \bufPos, 0.5, \bufScan, 1.3, \posSpread, 1, \loopStart, loop[0], \loopLength, loop[1]], 1);
        var inRegion = (readings[2] >= -0.01) and: { readings[3] <= (sampleRate - margin + 0.01) };
        var pastLoop = if (rate > 0) { readings[3] > ((loop[0] + loop[1]) * sampleRate) } { readings[2] < (loop[0] * sampleRate) };
        var fits = (loop[0] + loop[1]) * sampleRate <= (sampleRate - margin - durFrames);
        check.(inRegion and: { fits.not or: { pastLoop and: { inRange.(readings, loop[0] * sampleRate,
                (loop[0] + loop[1]) * sampleRate) } } },
            "loops: a grain may play past the loop end but never past the valid region (loop %/%, grain % s, rate %; reads % to % of %)"
                .format(loop[0], loop[1], loop[2], rate, readings[2], readings[3], sampleRate));
    });
});

// a loop shorter than a grain never reads past the valid region: a loop of
// 0.001 at either end of a 0.25 s region with 0.2 s grains, and a 0.05 s
// region (shorter than the grain: slotGrainReader caps the grain at the
// region less the margin)
[[0.25, 0.2], [0.05, 0.05 - (margin / sampleRate)]].do({ arg region;
    var validFrames = (region[0] * sampleRate).round, durFrames = (region[1] * sampleRate).round;
    [[0.999, 0.001], [0, 0.001], [0.5, 0.001]].do({ arg loop;
        [1, -1].do({ arg rate;
            var readings = starts.([\validFrames, validFrames, \durFrames, durFrames, \rate, rate,
                \bufPos, 0.3, \bufScan, 2.1, \posSpread, 1, \loopStart, loop[0], \loopLength, loop[1]]);
            check.((readings[5] > 50) and: { readings[2] >= -0.01 } and: { readings[3] <= (validFrames - margin + 0.01) },
                "loops: a loop shorter than a grain never reads past the valid region (% s region, loop %/%, rate %; reads % to % of %)"
                    .format(region[0], loop[0], loop[1], rate, readings[2], readings[3], validFrames));
        });
    });
});

// loopStart 0 and loopLength 1 give 3.1's positions
[0, 0.1, 0.5, 1 - (margin / sampleRate)].do({ arg grainSeconds;
    var readings = starts.([\validFrames, sampleRate, \durFrames, (grainSeconds * sampleRate).round, \rate, 1,
        \bufPos, 0.2, \bufScan, 0.8, \posSpread, 1, \loopStart, 0, \loopLength, 1], 0.5);
    check.((readings[5] > 100) and: { readings[4] < 1e-5 },
        "loops: loopStart 0 and loopLength 1 give 3.1's positions (grain % s; largest difference %)"
            .format(grainSeconds.round(0.001), readings[4]));
});
// a grain whose direction or length differs from the grain before's starts
// inside its own range: its bounds are those of its own trigger's sample
// (a control-rate Clip would read them once per block, the grain before's)
[[1, 9600, -1, 9600], [1, 2400, 1, 19200], [0.5, 4800, 2, 19200]].do({ arg grainCase;
    var bus = Bus.control(server, 3), synth, readings;
    synth = Synth(\strataCheckLoopAlternating, [\out, bus, \validFrames, sampleRate, \rate, grainCase[0],
        \durFrames, grainCase[1], \rateB, grainCase[2], \durFramesB, grainCase[3]], engine.processGroup, \addAfter);
    h.awaitSync;
    synth.set(\t_reset, 1);
    1.0.wait;
    readings = readBus.(bus);
    synth.free; h.awaitSync; bus.free;
    check.((readings[2] > 30) and: { readings[0] >= -0.01 } and: { readings[1] <= (sampleRate - margin + 0.01) },
        "loops: a grain whose direction or length differs from the grain before's starts inside its own range (rate %, % frames then rate %, % frames; reads % to % of %)"
            .format(grainCase[0], grainCase[1], grainCase[2], grainCase[3], readings[0], readings[1], sampleRate));
});
// ... so no control-rate Clip in a grain SynthDef reads an audio-rate bound
h.grainDefs.do({ arg name;
    var late = SynthDescLib.global.at(name).def.children.select({ arg ugen;
        ugen.isKindOf(Clip) and: { ugen.rate != \audio } and: { ugen.inputs.any({ arg input; input.rate == \audio }) }
    });
    check.(late.isEmpty, "loops: no control-rate Clip in % reads an audio-rate bound (got % with input rates %)".format(
        name, late.size, late.collect({ arg ugen; ugen.inputs.collect(_.rate) })));
});
check.([\loopStart, \loopLength].every({ arg name; h.controlFeedsAUGen(\strataGrainBuf, name) }),
    "loops: loopStart and loopLength reach a UGen in strataGrainBuf");
check.([[\loopStart, 0], [\loopLength, 1]].every({ arg pair;
        SynthDescLib.global.at(\strataGrainBuf).controls.detect({ arg each; each.name == pair[0] }).defaultValue == pair[1] }),
    "loops: strataGrainBuf's loop defaults are the whole region");
posSynth.free; h.awaitSync; posBus.free;

// 3.7: a note's region takes the loop's place while regionLength > 0, in
// every scan mode, and regionLength 0 leaves the loop's starts as they were
{
    var bus = Bus.control(server, 4), synth = Synth(\strataCheckRegionStarts, [\out, bus], engine.processGroup, \addAfter);
    var regionStarts = { arg settings, seconds = 0.5;
        synth.set(*settings); h.awaitSync;
        synth.set(\t_reset, 1);
        seconds.wait;
        readBus.(bus)
    };
    var inside = List.new, plain = List.new;
    h.awaitSync;
    [0, 1, 2].do({ arg mode;
        [1, -1].do({ arg rate;
            var readings = regionStarts.([\validFrames, sampleRate, \durFrames, 0.1 * sampleRate, \rate, rate, \bufPos, 0.2,
                \bufScan, 0.37, \posSpread, 0.5, \loopStart, 0, \loopLength, 1, \scanMode, mode,
                \regionStart, 0.5, \regionLength, 0.25], 1);
            inside.add([mode, rate, readings]);
        });
    });
    check.(inside.every({ arg each; (each[2][3] > 100) and: { inRange.(each[2], 0.5 * sampleRate, 0.75 * sampleRate) } }),
        "loops: a region replaces the loop for its note (region 0.5/0.25, loop 0/1: [mode, rate, lowest and highest start of %] %)"
            .format(sampleRate, inside.collect({ arg each; [each[0], each[1], each[2][0], each[2][1]] })));
    // A pitched slice at the file edge advances through safe frames at its
    // requested speed. Only starts that would run out of audio hit the guard.
    [[0.875, 0.5, 1, 90000], [0.875, 0.99, 1, 95276],
        [0, 0.5, -1, 6000], [0, 0.01, -1, 720]].do({ arg row;
        var readings = regionStarts.([\validFrames, 96000, \durFrames, 720, \rate, row[2],
            \bufPos, row[1], \bufScan, 0, \posSpread, 0, \scanMode, 2,
            \regionStart, row[0], \regionLength, 0.125, \repitchRegion, 1], 0.05);
        check.(near.(readings[0], row[3], 0.1) and: { near.(readings[1], row[3], 0.1) },
            "loops: file-edge slice at % and position % starts at frame % (got % to %)"
                .format(row[0], row[1], row[3], readings[0], readings[1]));
    });
    {
        var legacy = regionStarts.([\validFrames, 96000, \durFrames, 720, \rate, 1,
            \bufPos, 0.5, \bufScan, 0, \posSpread, 0, \scanMode, 2,
            \regionStart, 0.875, \regionLength, 0.125, \repitchRegion, 0], 0.05);
        check.(near.(legacy[0], 89638, 0.1) and: { near.(legacy[1], 89638, 0.1) },
            "loops: an ordinary or Stretch slice keeps its file-edge grain placement");
    }.value;
    [[0, 1, 0.2, 0.8], [0.3, 0.4, 0.9, -1.7]].do({ arg loop;
        [1, -1].do({ arg rate;
            plain.add(regionStarts.([\validFrames, sampleRate, \durFrames, 0.05 * sampleRate, \rate, rate, \bufPos, loop[2],
                \bufScan, loop[3], \posSpread, 1, \loopStart, loop[0], \loopLength, loop[1], \scanMode, 0,
                \regionStart, 0.6, \regionLength, 0, \repitchRegion, 1]));
        });
    });
    check.(plain.every({ arg readings; (readings[3] > 100) and: { readings[2] < 1e-6 } }),
        "loops: regionLength 0 gives the loop's starts (largest difference from slotGrainPos without the controls: %)"
            .format(plain.collect(_[2])));
    synth.free; h.awaitSync; bus.free;
}.value;

// Reads from a slot. The slot holds 0 in [low, high) of its valid region
// and 1 everywhere else, past the region too (loadBuffer zeroes the rest;
// the 1s are set by hand), so a grain is heard exactly when it reads
// outside [low, high)
privateBus = Bus.audio(server, 2);
peakBus = Bus.control(server, 1);
probeGroup = Group.after(engine.processGroup);
peakProbe = Synth(\strataCheckPeak, [\in, privateBus, \out, peakBus], probeGroup);
loadSlot = { arg seconds, low = 0, high = 1;
    var validFrames;
    writeTestFile.(path, sampleRate, (seconds * sampleRate).round.asInteger, [0, 0]);
    // the slot's frames are 0 from the command until the load's peaks file is
    // in place (applyLoad): wait for that, never for a time. A count read too
    // early is 0, and the fills below would then cover the region too (#706)
    command.(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
    validFrames = engine.bufferFrames[slot];
    [engine.buffersL[slot], engine.buffersR[slot]].do({ arg buffer;
        var first = (low * validFrames).round.asInteger, last = (high * validFrames).round.asInteger;
        if (first > 0) { buffer.fill(0, first, 1) };
        buffer.fill(last, buffer.numFrames - last, 1);
    });
    h.awaitSync;
    validFrames
};
// voice 0 on the slot, its grains to the private bus
command.(\setGrainSource, voice, slot + 1);
command.(\voiceOn, voice, 200.0, 0.5, 0.0, 0.2, 40.0, 1.0);
h.awaitSync;
engine.synths[grainKey].set(\out, privateBus.index);
playSlot = { arg settings;
    settings.pairsDo({ arg name, value; command.(\setGrainParam, voice, name, value) });
    h.awaitSync;
    0.3.wait;  // the grains started before have ended
    measure.(peakProbe, peakBus, 0.6)[0]
};
quietFor = { arg level; level.notNil and: { level < 0.001 } };

check.(getControl.(engine.synths[grainKey], \loopStart) == 0 and: { getControl.(engine.synths[grainKey], \loopLength) == 1 },
    "loops: a buffer voice's grain synth starts with the whole region");
// grains start inside the region, with the real def: 1 before the loop
loadSlot.(1, 0.25);
peak = playSlot.([\posSpread, 1, \bufScan, 0.5, \bufPos, 0, \loopStart, 0, \loopLength, 1]);
check.(peak > 0.05, "loops: the whole region is heard before the loop is set (peak %)".format(peak));
peak = playSlot.([\loopStart, 0.25, \loopLength, 0.25]);
check.(quietFor.(peak), "loops: grains start inside the region (strataGrainBuf, loop 0.25/0.25; peak %)".format(peak));
check.(getControl.(engine.synths[grainKey], \loopStart).equalWithPrecision(0.25),
    "loops: setGrainParam sets the loop on a buffer voice's grain synth");
// the loop survives a source switch (a new grain synth starts with it)
command.(\setGrainSource, voice, slot + 2); h.awaitSync;
check.(getControl.(engine.synths[grainKey], \loopStart).equalWithPrecision(0.25)
    and: { getControl.(engine.synths[grainKey], \loopLength).equalWithPrecision(0.25) },
    "loops: a voice's loop reaches the grain synth a source switch starts");
command.(\setGrainSource, voice, slot + 1); h.awaitSync;
engine.synths[grainKey].set(\out, privateBus.index);

// a loop at the region's end, or shorter than a grain, with the real def:
// silence in the region, 1 past it, at rate 1 and 2
[[0.5, 0.9, 0.1, 1], [0.25, 0.999, 0.001, 1], [0.25, 0.999, 0.001, 2], [0.05, 0.999, 0.001, 1], [0.05, 0, 0.001, 1]].do({ arg grainCase;
    loadSlot.(grainCase[0]);
    peak = playSlot.([\loopStart, grainCase[1], \loopLength, grainCase[2], \bufRate, grainCase[3], \bufPos, 0.7,
        \bufScan, 0.9, \posSpread, 1]);
    check.(quietFor.(peak),
        "loops: a loop shorter than a grain never reads past the valid region (strataGrainBuf, % s region, loop %/%, 0.2 s grains at rate %; peak %)"
            .format(grainCase[0], grainCase[1], grainCase[2], grainCase[3], peak));
});
// every grain reverse (the variation area's reverseProb 1), with the real
// def: a loop shorter than the slot, near its end or its start, never reads
// the zeroed tail (1 past the region, where a reverse read before frame 0
// would wrap to)
[[0.5, 0.999, 0.001], [0.5, 0.8, 0.1], [0.5, 0, 0.05], [0.25, 0, 0.001], [0.05, 0.5, 0.1]].do({ arg grainCase;
    loadSlot.(grainCase[0]);
    peak = playSlot.([\reverseProb, 1, \loopStart, grainCase[1], \loopLength, grainCase[2], \bufRate, 1, \bufPos, 0.7,
        \bufScan, 0.9, \posSpread, 1]);
    check.(quietFor.(peak),
        "loops: reverseProb 1 in a short loop never reads the zeroed tail (strataGrainBuf, % s region, loop %/%, 0.2 s grains; peak %)"
            .format(grainCase[0], grainCase[1], grainCase[2], peak));
});
// ... and those reverse grains play: over a region of 1s they are heard
[engine.buffersL[slot], engine.buffersR[slot]].do({ arg buffer; buffer.fill(0, buffer.numFrames, 1) });
h.awaitSync;
peak = playSlot.([\loopStart, 0.8, \loopLength, 0.1]);
check.(peak > 0.05, "loops: the reverseProb 1 grains play (peak %)".format(peak));
// grains with per-grain draws (the variation area's: reverse at 50%, size
// jitter, pitch jitter), each unlike the grain before, with the real def:
// a 1 s region with 1 past it is silent, and the same grains over a slot
// of 1s are heard
loadSlot.(1);
[[\reverseProb, 0.5], [\sizeJitter, 1.0], [\pitchJitter, 12.0]].do({ arg draw;
    peak = playSlot.([\reverseProb, 0, \sizeJitter, 0, \pitchJitter, 0, \loopStart, 0, \loopLength, 1, \bufRate, 1,
        \bufPos, 0.7, \bufScan, 0.9, \posSpread, 1] ++ draw);
    check.(quietFor.(peak), "loops: grains with per-grain draws never read past the valid region (strataGrainBuf, % %, 0.2 s grains; peak %)"
        .format(draw[0], draw[1], peak));
});
[engine.buffersL[slot], engine.buffersR[slot]].do({ arg buffer; buffer.fill(0, buffer.numFrames, 1) });
h.awaitSync;
peak = playSlot.([]);
check.(peak > 0.05, "loops: the grains with per-grain draws play (peak %)".format(peak));
// 3.7: a note's region with the real def, in each scan mode (0 wrap, 1
// bounce, 2 one shot, held still so its grains keep sounding), at rates 1
// and 2 and reverse (reverseProb 1). Each case's slot holds 1 outside the
// span under test: a region a grain fits in (0.5/0.25 of a 1 s slot) is
// heard outside it on the side its grains read (before it forward, after it
// reverse); one at an end (0/0.001, 0.999/0.001) or shorter than a grain (a
// 0.05 s slot) starts its grains where they fit, so its span is the valid
// region. [slot seconds, region start, region length, low and high forward,
// low and high reverse]
{
    var heard = List.new, played = List.new;
    var regions = [[1, 0, 0.001, 0, 1, 0, 1], [1, 0.999, 0.001, 0, 1, 0, 1], [1, 0.5, 0.25, 0.5, 1, 0, 0.75],
        [0.05, 0.25, 0.5, 0, 1, 0, 1]];
    regions.do({ arg region;
        [[1, 0], [2, 0], [1, 1]].do({ arg rate;
            loadSlot.(region[0], *(if (rate[1] == 1) { region.copyRange(5, 6) } { region.copyRange(3, 4) }));
            [0, 1, 2].do({ arg mode;
                peak = playSlot.([\reverseProb, rate[1], \sizeJitter, 0, \pitchJitter, 0, \loopStart, 0, \loopLength, 1,
                    \bufRate, rate[0], \bufPos, 0.7, \bufScan, if (mode == 2) { 0 } { 0.9 }, \posSpread, 1, \scanMode, mode,
                    \regionStart, region[1], \regionLength, region[2]]);
                if (quietFor.(peak).not) { heard.add([region.copyRange(0, 2), rate, mode, peak]) };
            });
        });
    });
    check.(heard.isEmpty,
        "loops: no grain of a region reads outside it or the valid region, in each scan mode, forward and reverse (heard: %)"
            .format(heard.asArray));
    // ... and those grains play: the middle region over a slot of 1s
    loadSlot.(1);
    [engine.buffersL[slot], engine.buffersR[slot]].do({ arg buffer; buffer.fill(0, buffer.numFrames, 1) });
    h.awaitSync;
    [0, 1, 2].do({ arg mode;
        played.add(playSlot.([\reverseProb, 0, \bufRate, 1, \scanMode, mode, \bufScan, if (mode == 2) { 0 } { 0.9 },
            \regionStart, 0.5, \regionLength, 0.25]));
    });
    check.(played.every({ arg each; each > 0.05 }), "loops: a region's grains play in each scan mode (peaks %)".format(played.asArray));
}.value;
[[\reverseProb, 0], [\sizeJitter, 0], [\pitchJitter, 0], [\loopStart, 0], [\loopLength, 1], [\bufRate, 1], [\bufPos, 0],
    [\bufScan, 0], [\posSpread, 0.5], [\scanMode, 0], [\regionStart, 0], [\regionLength, 0]].do({ arg pair;
    command.(\setGrainParam, voice, *pair)
});
engine.synths[grainKey].set(\out, engine.voicePathBus(voice, engine.grainSource[voice]).index);
check.(getControl.(engine.synths[grainKey], \out) == engine.voicePathBus(voice, engine.grainSource[voice]).index,
    "loops: the grain synth's out is restored to its own path");
command.(\voiceOff, voice);
command.(\setGrainSource, voice, 0);
h.awaitSync;

// reverse grains in a slot never read the zeroed tail: 1 past the region,
// at the loops where a reverse grain is closest to frame 0
reverseWith = { arg defName, settings;
    var synth = Synth(defName, [\out, privateBus, \bufnumL, engine.buffersL[slot], \bufnumR, engine.buffersR[slot],
        \bufFrames, engine.bufferFrames[slot]] ++ settings, engine.processGroup);
    var level;
    h.awaitSync;
    0.3.wait;
    level = measure.(peakProbe, peakBus, 0.6)[0];
    synth.free; h.awaitSync;
    level
};
// An explicit positive phase correction should move a normal slot grain into
// the sounding half. The same reader without an owned map stays on silence.
loadSlot.(1, 0, 0.5);
{
    var phaseMap = Buffer.alloc(server, 1025, 1);
    var settings = [\bufPos, 0.1, \bufScan, 0, \scanMode, 2, \regionLength, 1,
        \grainSize, 0.02, \grainDensity, 100, \posSpread, 0, \panSpread, 0];
    var ordinary, shifted, audible;
    h.awaitSync;
    phaseMap.fill(0, phaseMap.numFrames, 0.55);
    h.awaitSync;
    ordinary = reverseWith.(\strataGrainBuf, settings);
    audible = reverseWith.(\strataGrainBuf, settings ++ [\bufPos, 0.7]);
    shifted = reverseWith.(\strataGrainBuf, settings ++ [\stretchPhaseMap, phaseMap.bufnum]);
    check.(quietFor.(ordinary) and: { audible > 0.05 } and: { shifted > 0.05 },
        "loops: the owned Stretch phase map moves grain starts, the neutral default keeps them (neutral %, shifted %, positive %)"
        .format(ordinary, shifted, audible));
    // The one-shot level reads the original scan, never the corrected sum
    // (#1834). Over a slot of 1s only the level can silence a grain: a held
    // note at exactly 1 sounds with a map that would push it past 1, and a
    // note past its end (0.9 at a scan of 0.4, past 1 after 0.25 s) is
    // silent with a map that would pull it back inside
    {
        var backMap = Buffer.alloc(server, 1025, 1), levels;
        h.awaitSync;
        backMap.fill(0, backMap.numFrames, -0.55);
        [engine.buffersL[slot], engine.buffersR[slot]].do({ arg buffer; buffer.fill(0, buffer.numFrames, 1) });
        h.awaitSync;
        levels = [[1, 0], [0.9, 0.4]].collect({ arg note, index;
            var held = settings ++ [\bufPos, note[0], \bufScan, note[1]];
            [reverseWith.(\strataGrainBuf, held),
                reverseWith.(\strataGrainBuf, held ++ [\stretchPhaseMap, [phaseMap, backMap][index].bufnum])]
        });
        check.(levels[0].every({ arg level; level > 0.05 }) and: { levels[1].every(quietFor) },
            "loops: a bound phase map leaves the one-shot level on the original scan: a held note at exactly 1 sounds and one past its end is silent, with and without a map ([neutral, map] at 1 %, past the end %)"
            .format(levels[0], levels[1]));
        backMap.free;
    }.value;
    phaseMap.free;
    h.awaitSync;
}.value;
loadSlot.(0.25);
peak = reverseWith.(\strataCheckLoopReverseWrap, [\bufPos, 0]);
check.(peak > 0.05, "loops: the check hears a reverse grain that crosses frame 0 (3.1's start; peak %)".format(peak));
[[0, 0.001], [0, 1], [0.5, 0.25], [0.999, 0.001]].do({ arg loop;
    peak = reverseWith.(\strataCheckLoopReverse, [\loopStart, loop[0], \loopLength, loop[1], \bufPos, 0,
        \bufScan, 1.1, \posSpread, 1]);
    check.(quietFor.(peak), "loops: reverse grains in a slot never read the zeroed tail (loop %/%, 0.2 s grains; peak %)"
        .format(loop[0], loop[1], peak));
});
// ... and they do play: the same grains over a region of 1s are heard
[engine.buffersL[slot], engine.buffersR[slot]].do({ arg buffer; buffer.fill(0, buffer.numFrames, 1) });
h.awaitSync;
peak = reverseWith.(\strataCheckLoopReverse, [\loopStart, 0, \loopLength, 0.001]);
check.(peak > 0.05, "loops: the reverse check's grains play (peak %)".format(peak));

peakProbe.free; probeGroup.free;
command.(\clearBuffer, slot);
h.awaitSync;
privateBus.free; peakBus.free;
File.delete(path);
h.stopAllVoices;
// The Stretch playback checks set every control a prepared note needs and
// give voice 1 its controls back (#1847): run them after voice 1's window
// skew and follow rate are left off their defaults, as an earlier check could
{
    var savedStretch = engine.grainControls[1].copy, left;
    command.(\setGrainParam, 1, \windowSkew, 0.3);
    command.(\setGrainParam, 1, \followRate, 2);
    (h.testDir +/+ "engine_check/helpers/stretch-playback.scd").load.value(h);
    left = [engine.grainControls[1][\windowSkew], engine.grainControls[1][\followRate]];
    check.(left == [0.3, 2], "loops: the Stretch playback checks give voice 1 its controls back (window skew and follow rate %)".format(left));
    engine.grainControls[1] = savedStretch;
}.value;
}
