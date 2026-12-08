// test/engine_check/memory.scd
// Real-time memory: the grain UGens' fixed sizes, what each grain synth
// takes of the pool, and the worst cases (spaced switches, a burst, fast
// recalls, every voice on three buffer slots, the worst cases with one
// recording, eight recordings) on norns' 8192 KB pool: 3 MB left on standard,
// 3.5 MB on high (3 MB on both tiers with eight recordings running), and the
// three pool cases (1280 KB). Since 3.8 every case runs with every voice on
// the costliest voice def, and one limit holds every voice def.
//
// Everything is measured with allocation probes, as on SuperCollider 3.13
// (norns' and CI's version, which has no /rtMemoryStatus):
// - the floors: 256 KB DelayN probes (\strataCheckMemProbe) that must all
//   allocate (a failing one would print "alloc failed", which fails the run);
// - the figures: a flood of small graph probes (\strataCheckPoolProbe, about
//   16 KB of controls each) sent in one bundle with /error -1. A probe whose
//   graph does not fit is simply not created (its /s_new fails quietly, with
//   no UGen to print anything), so the number that did, times a probe's
//   size, is the pool's free memory to within one probe. A probe's size is
//   calibrated against four DelayN probes (1 MB) on the running server.
//   Two 64 KB DelayN probes (\strataCheckReserveProbe) are allocated just
//   before each flood and freed just after it (in its bundle), so the server never runs with a full pool: replies
//   (/c_getn, /n_info) and anything an engine synth allocates meanwhile find
//   room (the high run's spectral writers take their PV_MagFreeze
//   magnitudes lazily, about 8 KB each, at their first frame, about 43 ms
//   in, which can fall after the flood: the freed reserve holds it).
//   They count as free. (256 KB each until 2d: with 2b and 2d the high
//   worst case left about 145-165 KB beside sixteen probes (4240-4260 -
//   4096 KB), and about 30-50 KB after the spectral writers' lazy
//   allocations: too little for two 256 KB reserves. 3.3's floor of
//   fourteen probes leaves 512 KB more.)
// Compare one run's figures with another's by their probe counts, which
// each line gives (the 256 KB probes and the small probes that fit), never
// by the KB: a KB figure is the small probes times a probe's calibrated
// size, and the calibration's whole count moves it (61 or 62 fewer small
// probes beside 1 MB read a probe as 16.85 or 16.58 KB, which moved the
// worst cases' figures by 10 to 30 KB with the same pool use). The same
// use is the same counts, the small probes within one
{ arg h;
var engine = h.engine, server = h.server;
var check = { arg condition, message; h.check(condition, message) };
var awaitReply = { arg condition, timeout = 5; h.awaitReply(condition, timeout) };
var grainDefs = h.grainDefs;
var pool = h.poolProbes({ engine.processGroup }, \strataCheckReserveProbe);
var floodCount = pool[\floodCount], floodStart = pool[\floodStart], floodResult = pool[\floodResult];
var floodFit = pool[\floodFit], sizeOf = pool[\sizeOf];
// 3.4's modulation nodes and 3.7's envelope nodes at each probe of the
// worst cases, both tiers: [tier, case, [engine LFO nodes, scatter nodes,
// offset nodes, envelope nodes]]
var modulationRunning = List.new;
// 3.5's pool cases' figures, both tiers: [tier, case, free KB, small
// probes]
var poolFigures = List.new;
// 3.8's voice-source cases (package 1d), both tiers: [tier, case, free KB,
// small probes, strataGrainRing at the probes, spectral copy writers]
var voiceSourceFigures = List.new;

// A zero reading is a valid full pool only after the packet arrived.
var checkFloodReceipt = {
    var bus = Bus.control(server, floodCount + 1), group, failure;
    h.syncCommands("lost flood fixture setup", {
        group = Group.tail(engine.processGroup);
        bus.setAll(0);
    });
    try { floodResult.([bus, group]) } { arg error; failure = error.errorString };
    check.(failure.notNil and: { failure.contains("missing receipt") },
        "memory: a lost allocation flood cannot be measured as zero free probes (#1355)");
};
// A plain tree reply for the same group can arrive while the flood is
// outstanding. Without its first-child marker it cannot certify this floor.
var checkUnmarkedCensus = {
    var group = Group.tail(engine.processGroup), marker = server.nextNodeID, failure;
    h.awaitSync;
    try {
        h.synthNames(group, "unmarked flood fixture", nil, { arg query; server.sendMsg(*query) }, marker);
    } { arg error; failure = error.errorString };
    h.freeCheckedGroup(group, "unmarked flood fixture cleanup");
    check.(failure.notNil and: { failure.contains("unmarked flood fixture: no /g_queryTree.reply") },
        "memory: a tree reply missing the flood's own marker cannot certify the workload (#1562)");
};
// A tree reply itself needs pool memory. Measure the same stationary
// graph both ways, near a small-probe boundary (#1622).
var checkCensusHeadroom = {
    var group = Group.tail(engine.processGroup), bus = Bus.control(server, 1);
    var plain, marked, again, flood, probeIDs;
    h.syncCommands("stationary census workload", {
        162.do({ Synth(\strataCheckTick, [\out, bus.index], group) });
    });
    protect {
        plain = floodResult.(floodStart.value);
        flood = floodStart.(engine.context.xg);
        marked = floodResult.(flood);
        again = floodResult.(floodStart.value);
        probeIDs = flood[2].select({ arg def; def == \strataCheckPoolProbe }).keys;
        check.((probeIDs.size == marked) and: { probeIDs.every(_ < 0) },
            "memory: the server census saw all % allocated small probes with anonymous IDs (#1637)".format(marked));
        check.((plain == marked) and: { plain == again } and: { flood[2].values.count(_ == \strataCheckTick) == 162 },
            "memory: the allocation census takes no small probe from a stationary workload (plain %, census %, plain %)"
                .format(plain, marked, again));
    } {
        h.freeCheckedGroup(group, "stationary census workload cleanup");
        bus.free;
    };
};
var reserveKB = 2 * 65;   // the two 64 KB DelayN probes around each flood
var calibrationCount, probeKB, idleFreeKB, idleProbes;

// maxGrains (one grain table per GrainBuf, from the pool) covers the
// largest overlap Lua can ask for: grain size 0.5 s x density 100 x master
// density 2 (a GrainBuf runs at most maxGrains - 1 grains). Every grain
// UGen uses it, never a size from a control.
var checkGrainMemorySizes = {
    var maxGrains = engine.tryPerform(\maxGrains);
    check.(maxGrains.isNumber and: { (maxGrains - 1) >= (0.5 * 100 * 2) } and: { maxGrains < 512 },
        "maxGrains covers the largest grain overlap Lua sends (100) and is below GrainBuf's default 512 (got %)".format(maxGrains));
    grainDefs.do({ arg name;
        var ugens = SynthDescLib.global.at(name).def.children;
        var grainTables = ugens.select({ arg ugen; ugen.isKindOf(GrainIn) or: { ugen.isKindOf(GrainBuf) } })
            .collect({ arg ugen; ugen.inputs.last });
        check.(grainTables.notEmpty and: { grainTables.every({ arg each; each == maxGrains }) },
            "%'s grain UGens use maxGrains (got %)".format(name, grainTables));
    });
};

// A missing /s_new for a persistent graph leaves the client with its ID
// but no synth on the server. Delay cleanup and check the actual cohort.
var checkMissingMeasuredNode = {
    var group = Group.tail(engine.processGroup), bus = Bus.control(server, 1), missing, failure;
    try {
        sizeOf.({ arg index;
            if (index == 0) { Synth(\strataCheckTick, [\out, bus.index], group) } {
                missing = Synth.basicNew(\strataCheckTick, server); missing.group = group; missing
            }
        }, 2);
    } { arg error; failure = error.errorString };
    check.(failure.notNil and: { failure.contains("missing") } and: { failure.contains(missing.nodeID.asString) }
        and: { h.synthNames(group, "missing node fixture cleanup").isEmpty },
        "memory: an uncreated measured node is identified before the size is reported (#1402; %)".format(failure));
    h.freeCheckedGroup(group, "missing measured node fixture cleanup");
    bus.free;
};

// The stage's limit: 42 KB from 3.4 (40 in 3.3), 42.5 since 4.0's #1835
// (the dry level's baseline and fade flag: 41.29 KB on 3.13 and 3.14.1,
// from 40.87), about three of its 0.42 KB steps over the reading, the
// worst cases' floors re-measured with it (docs/notes/engine/memory.md)
var stageLimitKB = 42.5;

// What one grain synth of each def takes of the pool: the small probes
// that fit with and without twenty of them (playing grains, to a private
// bus), so the figure is within a probe / 20 (under 1 KB)
var checkGrainSynthSizes = {
    var privateBus = Bus.audio(server, 2), group = Group.after(engine.processGroup), count = 20;
    var ring = engine.ringBuffersFor(0, 0), sizes, sizes32, stageKB, stages = 40;
    var argsFor = (
        strataGrainRing: [\bufL, ring[0], \bufR, ring[1], \phaseBus, ring[2]],
        strataGrainBuf: [\bufnumL, engine.buffersL[0], \bufnumR, engine.buffersR[0]]
    );
    sizes = grainDefs.collect({ arg name;
        sizeOf.({ Synth(name, [\out, privateBus, \mirrorOut, privateBus, \grainSize, 0.5, \grainDensity, 200]
            ++ argsFor[name], group) }, count)
    });
    // ... and check-only copies of 3.2's defs, measured the same way, for
    // the record only: 3.3's saving against them is spent (3.4 and 3.5 added
    // to both defs, and 3.5's buffer def is within a KB of 3.2's), so no
    // line asserts a margin under them (docs/notes/engine/memory.md)
    sizes32 = [h.def32[\grainRing], h.def32[\grainBuf]].collect({ arg name, index;
        sizeOf.({ Synth(name, [\out, privateBus, \mirrorOut, privateBus, \grainSize, 0.5, \grainDensity, 200]
            ++ argsFor[grainDefs[index]] ++ engine.mixBusControls.asKeyValuePairs, group) }, count)
    });
    // (94 KB since 3.8's 1c: its largest measure, \strataGrainBuf's 91.8 KB
    // on 3.13, plus 2 KB, rounded up, at most 97 (plan Global Constraints);
    // 88 KB was 3.3's to 3.7's, design 3.3 Question 1)
    check.(sizes.every({ arg size; (size > 0) and: { size < 94 } }),
        "memory: each grain synth takes under 94 KB of the pool (% KB, by allocation probes; 3.2's copies, with their filter and sends: % KB)".format(
            [grainDefs, sizes.round(0.1)].flop.collect({ arg pair; "% %".format(*pair) }).join(", "),
            sizes32.round(0.1)));
    // the stage's size (design 3.3 §0c.6): under its limit, 42 KB from 3.4
    // (3.3 kept 40) to 4.0's #1835. 3.4's cutoff and amp offsets, step gate and mute take it past
    // 40 KB, and every floor still holds with them
    // (docs/notes/engine/memory.md). Forty stages are measured, so a reading
    // moves in steps of one small probe (16.9 KB) over forty, about 0.42 KB,
    // half the grain defs' 0.85 KB (the readings, alone and in a full run, are
    // in the notes; the limit, stageLimitKB, above)
    stageKB = if (SynthDescLib.global.at(\strataVoiceMix).isNil) { 0 } {
        sizeOf.({ Synth(\strataVoiceMix, [\synthIn, privateBus, \otherIn, privateBus, \out, privateBus,
            \mirrorOut, privateBus, \tapOut, privateBus, \delaySendOut, privateBus.index, \reverbSendOut, privateBus.index,
            \modBus1, engine.silentBus, \modBus2, engine.silentBus, \modBus3, engine.silentBus], group) }, stages)
    };
    check.((stageKB > 0) and: { stageKB < stageLimitKB }, "memory: a voice's mix stage takes under % KB of the pool (% KB, % stages measured: steps of % KB)".format(
        stageLimitKB, stageKB.round(0.01), stages, (probeKB / stages).round(0.01)));
    group.free; privateBus.free;
};

// What one \strataRecord takes of the pool (a loop recording, with its
// pre-roll), and the head guard's size: the small probes that fit with and
// without a batch of identical nodes. The guard is measured against a
// check-only graph with the same inputs that returns the frame as it came
// (slotHeadGuard is what \strataGrainBuf adds: StrataLoop.sc).
var checkRecordSizes = {
    var privateBus = Bus.audio(server, 2), controlBus = Bus.control(server, 40), group = Group.after(engine.processGroup), recordKB, guardKB, plainKB;
    // A 16.9 KB probe over 20 nodes is a 0.84 KB step, wider than the
    // guard's margin under 8 KB. Over 256 nodes a step is under 0.07 KB.
    var guardCount = 256, slotFrames = engine.buffersL[0].numFrames;
    // every input of the guard a signal, as in \strataGrainBuf (constants
    // would fold its arithmetic away), in both graphs
    SynthDef(\strataCheckGuardSize, { arg frame = 1000, lowest = 0, highest = 1e7, rate = 1, durFrames = 2000, recHead;
        Out.kr(controlBus.index, A2K.kr(engine.slotHeadGuard(K2A.ar(frame), K2A.ar(lowest), K2A.ar(highest), K2A.ar(rate),
            K2A.ar(durFrames), recHead)));
    }).add;
    SynthDef(\strataCheckGuardPlain, { arg frame = 1000, lowest = 0, highest = 1e7, rate = 1, durFrames = 2000, recHead;
        Out.kr(controlBus.index, A2K.kr(K2A.ar(frame) + (K2A.ar(lowest) + K2A.ar(highest) + K2A.ar(rate) + K2A.ar(durFrames) * 0)));
    }).add;
    h.awaitSync;
    recordKB = sizeOf.({ arg index;
        Synth(\strataRecord, [\in, privateBus, \bufnumL, engine.buffersL[0].bufnum, \bufnumR, engine.buffersR[0].bufnum,
            \level, 0, \feedback, 1, \loop, 1, \frames, slotFrames, \peakFrames, slotFrames, \peakBuf, engine.slotPeakBuffer(0).bufnum,
            \framesOut, controlBus.index + 20 + index, \headOut, controlBus.index + index, \replyID, 99], group)
    });
    guardKB = sizeOf.({ arg index; Synth(\strataCheckGuardSize, [\recHead, engine.areaState[\record][\idleHead].index], group) }, guardCount);
    plainKB = sizeOf.({ arg index; Synth(\strataCheckGuardPlain, [\recHead, engine.areaState[\record][\idleHead].index], group) }, guardCount);
    check.((recordKB > 0) and: { recordKB <= 24 },
        "memory: a record synth takes at most 24 KB (% KB of the pool, by allocation probes)".format(recordKB.round(0.1)));
    check.(((guardKB - plainKB) > 0) and: { (guardKB - plainKB) <= 8 },
        "memory: the head guard takes at most 8 KB per buffer grain synth (% KB: % KB against % KB without it, % nodes of each, steps of % KB)".format(
            (guardKB - plainKB).round(0.01), guardKB.round(0.01), plainKB.round(0.01), guardCount, (probeKB / guardCount).round(0.001)));
    group.free; privateBus.free; controlBus.free;
};

// What one output ring writer (3.8, package 1d: \strataOutRingWrite, seven
// run in every case) takes of the pool, as the record synth is measured:
// the small probes that fit with and without twenty of them
var outRingWriterKB;
var checkOutRingWriterSize = {
    var privateBus = Bus.audio(server, 2), phaseBuses = Bus.control(server, 20), group = Group.after(engine.processGroup);
    var ring = engine.outRingFor(0);
    outRingWriterKB = sizeOf.({ arg index;
        Synth(\strataOutRingWrite, [\in, privateBus, \bufL, ring[0], \bufR, ring[1], \phaseOut, phaseBuses.index + index], group)
    });
    check.((outRingWriterKB > 0) and: { outRingWriterKB <= 8 },
        "memory: an output ring writer takes at most 8 KB (% KB of the pool, by allocation probes)".format(outRingWriterKB.round(0.1)));
    group.free; privateBus.free; phaseBuses.free;
};

// What each node of 3.4's modulation area takes of the pool (design §3.6):
// the eight engine LFO defs, scatter and the offset node, twenty of each
// writing a private control bus, each under its kind's limit (#615):
// 2.5-2.9 KB, about three of the probes' 0.85 KB steps, over the kind's
// largest reading (10.1, 42.1 and 11.0 KB; one def can read a step higher
// from one run to the next), so a def that grows by more than about two
// steps fails here, where only the worst cases' floors guarded it before
// (docs/notes/engine/memory.md). An engine LFO is under 13 KB since 4.0's
// #2052 (a shape change's carry: s&h, smooth and drunk 10.1 KB, from 8.4;
// 11 KB from #1836's move crossfade, which took them from 6.7; 9 KB
// before), the worst cases' floors re-measured with it. 3.7's envelope
// node (\strataEnvelope, the envelopes area's) is measured beside them,
// under 13 KB
var modulationLimitsKB = (lfo: 13, strataScatter: 45, strataFastOffsets: 13.5, strataEnvelope: 13);
var checkModulationSizes = {
    var group = Group.after(engine.processGroup), controlBus = Bus.control(server, 40);
    var shapes = [\Sine, \Tri, \Square, \Up, \Down, \Sah, \Smooth, \Drunk];
    var defNames = shapes.collect({ arg name; ("strataFastLfo" ++ name).asSymbol }) ++ [\strataScatter, \strataFastOffsets, \strataEnvelope];
    var limitOf = { arg name; modulationLimitsKB[name] ? modulationLimitsKB[\lfo] };
    var missing = defNames.select({ arg name; SynthDescLib.global.at(name).isNil });
    var sizes = if (missing.notEmpty) { [] } {
        defNames.collect({ arg name;
            sizeOf.({ arg index;
                // an envelope node's level and leave on this check's own
                // bus, never the engine's routes' level bus
                Synth(name, [\out, controlBus.index + (if (name == \strataFastOffsets or: { name == \strataScatter }) { 0 } { index }),
                    \rate, 10, \depth, 0.5, \loop, 1]
                    ++ (if (name == \strataEnvelope) { [\level, controlBus.index + 20 + index, \leave, controlBus.index + 20 + index] } { [] }), group)
            })
        })
    };
    var ugens = (defNames ++ grainDefs ++ [\strataVoiceMix]).collect({ arg name;
        SynthDescLib.global.at(name) !? { arg desc; "% %".format(name, desc.def.children.size) } });
    check.(missing.isEmpty and: { sizes.size == defNames.size }
        and: { [defNames, sizes].flop.every({ arg pair; (pair[1] > 0) and: { pair[1] < limitOf.(pair[0]) } }) },
        "memory: the modulation area's nodes take % of the pool, each under its kind's limit (an engine LFO % KB, scatter % KB, the offset node % KB; by allocation probes; missing defs %; UGens: %)".format(
            [defNames, sizes.round(0.1)].flop.collect({ arg pair; "% % KB".format(*pair) }).join(", "),
            modulationLimitsKB[\lfo], modulationLimitsKB[\strataScatter], modulationLimitsKB[\strataFastOffsets], missing, ugens.join(", ")));
    check.((sizes.size == defNames.size) and: { sizes.last > 0 } and: { sizes.last < modulationLimitsKB[\strataEnvelope] },
        "memory: an envelope node takes under % KB of the pool (strataEnvelope % KB, by allocation probes)".format(
            modulationLimitsKB[\strataEnvelope], sizes.last !? { arg size; size.round(0.1) }));
    group.free; controlBus.free;
};

// What each voice SynthDef and \strataMod take of the pool (design 3.5
// §0.2, the measurement 3.5's note pool is sized from): twenty of each,
// playing to a private bus with every crossmod slot on the silent bus, each
// line its own (Karplus's two Pluck lines are taken in its constructor).
// Since 3.8 (design §1, ruling 13) one limit holds every voice def,
// voiceDefLimitKB: any voice may be any type, so every worst case runs with
// every voice on the costliest def (castVoices), and a def over the limit is
// made smaller, never excused. \strataMod's is 3.5's 5.9 KB plus 4
// (docs/notes/engine/memory.md). The sizes are kept in voiceDefSizes and
// the largest names costliestVoiceDef
var voiceDefLimitKB = 52, modDefLimitKB = 9.9;
var voiceDefSizes = (), costliestVoiceDef;
var checkVoiceSynthSizes = {
    var privateBus = Bus.audio(server, 2), controlBus = Bus.control(server, 1), group = Group.after(engine.processGroup);
    var silent = engine.silentBus.index;
    var defNames = h.voiceDefs ++ [\strataMod];
    defNames.do({ arg name;
        var desc = SynthDescLib.global.at(name), size, limit = if (name == \strataMod) { modDefLimitKB } { voiceDefLimitKB };
        size = if (desc.isNil) { 0 } {
            sizeOf.({
                if (name == \strataMod) {
                    Synth(name, [\in, privateBus, \out, controlBus.index], group)
                } {
                    Synth(name, [\out, privateBus, \modBus1, silent, \modBus2, silent, \modBus3, silent], group)
                }
            })
        };
        check.((size > 0) and: { size <= limit },
            // (the backslash goes in as an argument: in the format string
            // "\%" would escape the placeholder)
            "memory: % takes % KB of the pool (at most % KB; % UGens; by allocation probes)".format(
                "\\" ++ name, size.round(0.1), limit, desc !? { desc.def.children.size }));
        if (name != \strataMod) { voiceDefSizes[name] = size };
    });
    costliestVoiceDef = h.voiceDefs.maxItem({ arg name; voiceDefSizes[name] });
    check.(costliestVoiceDef.notNil and: { voiceDefSizes[costliestVoiceDef] > 0 },
        "memory: the costliest voice def is % (% KB), on every voice in every worst case".format(
            "\\" ++ costliestVoiceDef, voiceDefSizes[costliestVoiceDef] !? { arg size; size.round(0.1) }));
    group.free; privateBus.free; controlBus.free;
};

// What one \strataDelay, \strataReverb and \strataReverbFDN take of the
// pool (3.8: the delay's line and shimmer's rings are buffers, ordinary
// RAM, so only the graphs are left): twenty nodes of each reverb and
// delayCount delays (below) on private buses,
// on one set of check buffers of the engine's sizes (a line, two rings and
// 3.9's sixteen FDN line buffers: every node passes them, since a bufnum
// left out is buffer 0). The limits are 2a's, with both shimmer loops
// (3.8 design §7.4): the delay 30 KB (1b's 20 before shimmer), FreeVerb2
// 130 KB (125 until 2a's fix round 2: two probe steps of room was too thin
// for a CI gate); the FDN 110 KB, 3.9's (#819: its lines in buffers and
// its freeze, 103.6 KB measured, and about 6 KB of room; 235 KB, 229 KB
// measured, while its lines were DelayL's own memory)
var delayDefLimitKB = 30, reverbDefLimitKB = 130, fdnDefLimitKB = 110;
// The delay is measured over delayCount nodes, not twenty (#1294): the
// Clear corrections took it to 29.5 KB over twenty, where one 16.9 KB probe
// is a 0.84 KB step and one step more (30.3) failed the check with the code
// unchanged. Over 128 a step is about 0.13 KB: the reading was 28.8 KB on
// 3.14.1 and 3.13, and #1310's shortest close took it to 29.5, about four
// steps under 30, so the limit stays (it would rise if a reading came
// within two); a line requires at least two. 128 nodes take about 3.8 MB of
// the pool's 7.5 MB free at idle (the head guard's 256 would not fit)
var delayCount = 128;
var checkDelaySize = {
    var privateBus = Bus.audio(server, 2), group = Group.after(engine.processGroup), line, rings, lines, sizes;
    line = 2.collect({ Buffer.alloc(server, engine.delayLineFrames, 1) });
    rings = 2.collect({ Buffer.alloc(server, engine.shimmerRingFrames, 1) });
    lines = engine.newReverbLines;
    h.awaitSync;
    sizes = [\strataDelay, \strataReverb, \strataReverbFDN].collect({ arg name;
        sizeOf.({ Synth(name, [\in, privateBus, \delayIn, privateBus, \out, privateBus, \bufL, line[0], \bufR, line[1],
            \shiftL, rings[0], \shiftR, rings[1], \lineBuf, lines[0], \mix, 1], group) },
            if (name == \strataDelay) { delayCount } { 20 })
    });
    [\strataDelay, \strataReverb, \strataReverbFDN].do({ arg name, index;
        var limit = [delayDefLimitKB, reverbDefLimitKB, fdnDefLimitKB][index];
        check.((sizes[index] > 0) and: { sizes[index] <= limit },
            "memory: % takes % KB of the pool (at most % KB, by allocation probes)".format("\\" ++ name, sizes[index].round(0.1),
                limit));
    });
    check.((delayDefLimitKB - sizes[0]) >= (2 * probeKB / delayCount),
        "memory: \\strataDelay's limit is at least two of its measurement's steps above its reading (% KB of % KB, % nodes, steps of % KB)".format(
            sizes[0].round(0.01), delayDefLimitKB, delayCount, (probeKB / delayCount).round(0.001)));
    group.free; h.awaitSync; (line ++ rings ++ lines).do(_.free); privateBus.free;
};

// Every voice of an engine on one voice def (3.8, ruling 13: the worst
// cases run with every voice on the costliest), and nil puts each voice
// back on its own type: one setVoiceType per voice (the type whose def it
// is, target.voiceTypeDefs.indexOf), after every voice is stopped, so each
// voice's next start plays it. A voice synth still playing or releasing in
// voiceGroup is reported (none should be: h.stopAllVoices waits for them)
var castVoices = { arg target, defName;
    var stray, type = defName !? { target.voiceTypeDefs.indexOf(defName) };
    h.stopAllVoices(target);
    stray = h.synthNames(target.voiceGroup).select({ arg name; h.voiceDefs.includes(name) });
    check.(stray.isEmpty and: { defName.isNil or: { type.notNil } },
        "memory: no voice synth plays or releases when the % tier's voices are cast % (left: %)".format(
        target.tier, if (defName.isNil) { "back" } { "to \\" ++ defName }, stray));
    target.numVoices.do({ arg voice; h.commandTo(target, \setVoiceType, voice, type ? voice) });
};

// A scenario that errors while the groups are paused still leaves them
// running (#218): guardedHold pauses them, throws inside a guarded body
// (caught here), and a Sweep in processGroup must then advance
var checkGuardResumes = {
    var bus = Bus.control(server, 1), groups = [engine.voiceGroup, engine.processGroup], tick, first, second, caught = false;
    try {
        guardedHold.value(groups, List.new, {
            server.sendBundle(nil, *groups.collect({ arg group; ['/n_run', group.nodeID, 0] }));
            h.awaitSync;
            Error("memory check: a deliberate error while the groups are paused").throw
        })
    } { caught = true };
    {
        tick = Synth(\strataCheckTick, [\out, bus.index], engine.processGroup, \addToTail);
        h.awaitSync; 0.05.wait; first = h.readBus(bus)[0]; 0.1.wait; second = h.readBus(bus)[0];
    }.protect({ if (tick.notNil) { tick.free }; bus.free });
    check.(caught and: { second > (first + 0.05) },
        "memory: a scenario that errors while the groups are paused leaves them running (caught %, the clock read % then %)".format(caught, first, second));
};

// The worst cases (inside the check routine), on an engine (h.engine or
// the high one): every voice at the largest grain size and density Lua
// sends, switched synth -> buffer -> input -> synth. Spaced: each switch
// processed before the next (0.2 s apart, well past switchCutTime, as E3
// detents arrive), then stopped and started; at the last switch each voice
// holds its live synths, the input grain synth releasing and the buffer
// grain synth in its kill fade. Burst: the three switches at once on every
// voice (a chord of grid scene buttons, or PMAP-mapped source params),
// where each switch frees the synths the previous one left in their kill
// fade, so the voice holds no more. Recalls: scenes A = on/synth, B =
// off/input, C = on/buffer recalled A -> B -> A -> C at once (#46), each
// voice's source sent before its stop or start (the order Lua used before
// #46, the worst one): B builds an input grain synth and releases it, A's
// voiceOn hands it to fadingSynths, and the voice still holds no more than
// its live synths, one fading and one cutting set. Synth -> buffer ->
// synth (#502): the second switch cuts the first one's fading set, a ring
// grain synth and a voice synth per voice, beside the new voice synth
// (two voice synths per voice for the cut). Each time, on norns'
// 8192 KB pool (memSize, set before boot), probeCount 256 KB probes (twelve
// on standard: 3 MB, 3.5's second note per voice plus 1 MB; fourteen on
// high: 3.5 MB; see docs/notes/engine/memory.md) are sent right after the
// last command, inside the 50 ms kill fade, then the flood of small probes
// (what is left beyond them) and the node tree, in that order: the cutting
// synths must still be there (so the probes meet the real peak) and every
// 256 KB probe must allocate. run_engine_check.sh also fails on any "alloc
// failed". The cut synths are held in their fade while the probes run
// (#209: holdVoices and probeHeadroom), so the measurement never depends
// on how fast sclang gets from the last command to the probes. engage
// (optional) runs right after each scenario's last command, before the
// probes (the high run's spectral freeze). The all-buffer worst case:
// every voice switched between three slots 0.2 s apart, so it holds a
// live, a fading and a cutting
// \strataGrainBuf (21 in all, the largest grain def). Eight recordings: the
// spaced mixed case with every slot recording an input take, twelve probes
// on both tiers (recordingFits gathers each tier's answer for one check).
// Returns the free KB at each peak.
var rateFilePath = h.tempDir +/+ "memory-rate.wav";
var recordingFits = List.new;
// Runs body; however it ends (an error included), the groups the scenario
// paused run again and the holds and the cut synths they paused are freed
// and run (#218), so a failed scenario never leaves the engine paused for
// the areas that follow. holdPairs: the [hold, cut synth] node pairs made so
// far (errors off in the bundle: a synth that finished its fade is gone)
var releaseHolds = { arg groups, pairs;
    var ids = pairs.collect(_.first).as(IdentitySet);
    var liveHolds = {
        var live = IdentitySet.new(ids.size);
        if (ids.notEmpty) {
            h.synthNames(RootNode(server), "inspect cut holds", { arg id; if (ids.includes(id)) { live.add(id) } });
        };
        live
    };
    // After a lost receipt, the guard may be cleaning up a release
    // that actually ran. Free only the holds that still exist. A cut
    // synth may already have finished its fade; scope /error to its resume.
    h.checkedBundle("cut-hold release", groups.collect({ arg group; ['/n_run', group.nodeID, 1] })
        ++ liveHolds.value.asArray.collect({ arg id; ['/n_free', id] })
        ++ [['/error', -1]] ++ pairs.collect({ arg pair; ['/n_run', pair[1], 1] }) ++ [['/error', -2]]);
    if (liveHolds.value.notEmpty) { Error("cut-hold release left a hold on the server").throw };
    pairs.clear;
};
var guardedHold = { arg groups, holdPairs, body;
    body.protect({ arg cause;
        try { releaseHolds.(groups, holdPairs) } { arg cleanup;
            if (cause.notNil) { Error("%; cleanup: %".format(cause.errorString, cleanup.errorString)).throw };
            cleanup.throw;
        };
    });
};
var checkLostHoldRelease = {
    [false, true].do({ arg exceptional;
        var group = Group.tail(engine.processGroup), bus = Bus.control(server, 1), tick, hold, pairs;
        var failure, dropped, retained, before, after;
        tick = Synth(\strataCheckTick, [\out, bus.index], group);
        hold = Synth(\strataCheckCutHold, [\node, tick.nodeID], RootNode(server), \addToTail);
        pairs = List[[hold.nodeID, tick.nodeID]];
        h.awaitSync; 0.05.wait;
        dropped = h.dropPacket({ arg msgs;
            msgs.any({ arg msg; (msg[0] == '/n_free') and: { msg[1] == hold.nodeID } })
        }, {
            try {
                if (exceptional) { guardedHold.([group], pairs, { Error("deliberate scenario failure").throw }) }
                { releaseHolds.([group], pairs) };
            } { arg error; failure = error.errorString };
        });
        retained = pairs.size == 1;
        if (pairs.isEmpty) { pairs.add([hold.nodeID, tick.nodeID]) };
        releaseHolds.([group], pairs);
        0.05.wait; before = h.readBus(bus)[0]; 0.1.wait; after = h.readBus(bus)[0];
        check.(dropped and: { retained } and: { failure.notNil } and: { failure.contains("cut-hold") }
            and: { exceptional.not or: { failure.contains("deliberate scenario failure") } }
            and: { pairs.isEmpty } and: { after > (before + 0.05) },
            "memory: a lost cut-hold release keeps its IDs until cleanup resumes the paused synth (#1513; exception %, pending IDs retained %)"
                .format(exceptional, retained));
        h.freeCheckedGroup(group, "cut-hold fixture cleanup");
        bus.free;
    });
};
var checkMemoryWorstCase = { arg target, probeCount, floorLabel, engage;
    var command = { arg name ... args; h.commandTo(target, name, *args) };
    var startVoice = { arg voice; command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.5, 200.0, 1.0) };
    var startAll = { target.numVoices.do(startVoice) };
    var switchAll = { arg sourceOf; target.numVoices.do({ arg voice; command.(\setGrainSource, voice, sourceOf.(voice)) }) };
    var sourceSteps = [{ arg voice; voice + 1 }, { target.numBuffers + 1 }, { 0 }];
    var slotOf = { arg voice, step; ((voice + step) % target.numBuffers) + 1 };
    var probeBus = Bus.control(server, probeCount), figures = List.new;
    var recordingProbes = 12, recordingsStarted, recordingIDs;
    // six engine LFOs on six voices (smooth and drunk, the shapes with the
    // most UGens, at 20 Hz) and scatter on every voice and destination,
    // running through every scenario (3.4: design §3.6, §13), and 3.7's
    // sixteen envelope routes (numEnvRoutes, every one looping, so each
    // node runs its whole graph)
    var startModulation = {
        6.do({ arg lfo; command.(\setFastLfo, lfo, lfo, lfo % 5, [7, 6][lfo % 2], 20.0, 0.5, 0.0) });
        command.(\setScatter, 1.0, 1.0, 31, 127);
        target.numEnvRoutes.do({ arg route;
            command.(\setFastEnv, route, route % 7, route % 7, route % 5, 0.5, 0.01, 0.05, 0.5, 0.05, -4.0, 1) });
    };
    var stopModulation = {
        6.do({ arg lfo; command.(\stopFastLfo, lfo) });
        command.(\setScatter, 0.0, 1.0, 31, 127);
        target.numEnvRoutes.do({ arg route; command.(\stopFastEnv, route) });
    };
    var modulationNodes = {
        var names = target.areaState[\modulation][\fastModGroup] !? { arg group; h.synthNames(group) } ? [];
        [names.count({ arg name; name.asString.beginsWith("strataFastLfo") }), names.count(_ == \strataScatter),
            names.count(_ == \strataFastOffsets), names.count(_ == \strataEnvelope)]
    };
    // the eight recordings, one per source kind: input, pre-master,
    // post-master, voices 1-5 (recordBuffer's source: 0, 1, 2, 3-7)
    var recordingSources = [0, 1, 2, 3, 4, 5, 6, 7];
    // a slot a voice reads, at the server rate, so its recording is playable
    // (the head guard runs in that voice's grain synths); a loop recording
    // of the pre-master bus
    var recordSlot = 0, recordingID;
    var startRecording = {
        var started;
        command.(\recordBuffer, recordSlot, 8.0, 1.0, 0, 1, 0, 1, 0);
        started = h.waitFor({ target.recordSynths[recordSlot].notNil and: { target.recordSynths[recordSlot].isPlaying } }, 3);
        recordingID = if (started) { target.recordSynths[recordSlot].nodeID };
        check.(started, "memory: % slot % starts its pre-master loop recording before the floor".format(target.tier, recordSlot));
    };
    var stopRecording = { command.(\stopRecord, recordSlot); h.waitFor({ target.recordSynths[recordSlot].isNil }, 3) };
    // Just after the recording's peaks refresh (every peakRefreshSeconds),
    // so the last switch and the probes fall between two refreshes: a margin
    // kept from when the rename was a subprocess whose start held sclang
    // past a 50 ms cut; since #210 it goes through the waveform area's
    // long-lived mover and a refresh holds sclang under 1 ms
    var afterPeakRefresh = {
        var counters = target.areaState[\record][\peakWrites], count = counters[\refreshes];
        h.waitFor({ counters[\refreshes] > count }, 1);
        0.1.wait; h.awaitSync;
    };
    // Holding the cut synths (#209). On a loaded machine sclang can take
    // longer than the 50 ms kill fade to get from a scenario's last command
    // to the probes, and the cut synths would be gone before the probes met
    // them. So the commands that make the last cutting set run with the
    // engine's voice and grain synths paused (holdVoices: voiceGroup and
    // processGroup get /n_run 0 before them, so no fade advances however long
    // sclang takes). probeHeadroom then, in one bundle, lets the groups run
    // again and starts one \strataCheckCutHold per cutting synth, which
    // pauses that synth cutHoldSeconds later, on the server's clock: by then
    // every synth has run its first blocks (where a GrainBuf or a DelayN
    // takes its memory), and each cut synth stays in its fade, holding its
    // memory, until the probes are done; then it runs on and frees itself.
    // Only the check's own messages pause anything: the engine and its 50 ms
    // fade are unchanged.
    // 3.5's pool cases: [voice, slot] for counts of extra notes per voice (slots 1 up)
    var poolNotes = { arg counts; counts.collect({ arg count, voice; (1 .. count).collect({ arg slot; [voice, slot] }) }).flatten };
    var playPoolNote = { arg voice, slot;
        command.(\noteExpression, voice, slot, 1.0, 1.0, 0.0, 0.0, 0.0);
        command.(\noteOn, voice, slot, 60.0 + slot, 110.0 * (1 + (slot / 8)), 1.0, 1.0);
    };
    // [live, cutting] extra notes across every voice, and the live notes of
    // the costliest voice def across every voice
    var poolHeld = {
        var slots = target.areaState[\notes][\slots].collect({ arg each; each.copyToEnd(1) }).flatten;
        [slots.count({ arg record; record[\state] == \live }), slots.count({ arg record; record[\cutting].notNil })]
    };
    var poolCostliest = {
        target.areaState[\notes][\slots].collect({ arg each; each.copyToEnd(1) }).flatten.count({ arg record;
            (record[\state] == \live) and: { record[\synth] !? { arg synth; synth.defName.asSymbol == costliestVoiceDef } ? false } })
    };
    var costliestName = "\\" ++ costliestVoiceDef;
    var poolSpread = [2, 2, 2, 1, 1, 7, 1];
    var engineGroups = [target.voiceGroup, target.processGroup];
    var cutHoldSeconds = 0.01, voicesHeld = false;
    var pendingHolds = List.new((target.numVoices * 2) + target.notePoolMax);   // [hold, cut synth] node pairs probeHeadroom made and has not yet released
    var holdVoices = {
        server.sendBundle(nil, *engineGroups.collect({ arg group; ['/n_run', group.nodeID, 0] }));
        voicesHeld = true;
    };
    // scenario: names the case in the check line ("worst case", "all-buffer
    // worst case"); count: the probes (probeCount unless given); report: a
    // function of (all allocated, free KB, small probes, 256 KB probes)
    // instead of the floor's own check;
    // cutBound: the cutting set's size this scenario makes (numVoices, one
    // grain synth per voice, unless given); workload: a mixed floor's claim
    // (mixedRoles, below), checked in the census by node ID; spectral: the
    // spectral writers it engages on high (none unless given), counted in
    // the census (#1839)
    // the notes area's cutting synths (3.5: an extra note's synth in its kill
    // fade), every voice's
    var noteCutting = {
        (target.areaState[\notes] !? { arg state; state[\slots] } ? []).collect({ arg slots;
            slots.copyToEnd(1).collect({ arg record; record[\cutting] }).reject(_.isNil)
        }).flatten
    };
    // Freeze the identities while the last switch is held. Each voice must
    // contribute exactly one grain synth in each role, even if its fading
    // synth ends as soon as the measurement is over.
    var bufferRoles = {
        var singleID = { arg nodes; if (nodes.size == 1) { nodes.asArray.first.nodeID } };
        target.numVoices.collect({ arg voice;
            [target.synths[target.grainKey(voice)] !? (_.nodeID),
                singleID.(target.fadingSynths[voice]), singleID.(target.cuttingSynths[voice])]
        })
    };
    // What a mixed floor holds (#1839), frozen while its last switch is
    // held, as bufferRoles: each voice's [live, fading, cutting] nodes. A
    // scenario's workload claims, for each role, [voice synths, grain
    // synths] a voice; the census at the flood must hold every one by ID
    var kindOf = { arg node;
        var name = node.defName.asSymbol;
        case { h.voiceDefs.includes(name) } { 0 } { grainDefs.includes(name) } { 1 } { 2 }
    };
    var mixedRoles = {
        target.numVoices.collect({ arg voice;
            [[target.synths[target.voiceKey(voice)], target.synths[target.grainKey(voice)]].reject(_.isNil),
                target.fadingSynths[voice].asArray, target.cuttingSynths[voice].asArray]
        })
    };
    // [voice synths, grain synths, others] in each role of each voice
    var roleCounts = { arg roles;
        roles.collect({ arg each; each.collect({ arg nodes; 3.collect({ arg kind; nodes.count({ arg node; kindOf.(node) == kind }) }) }) })
    };
    // the spectral writers the engine holds (#1839): the voices' ring
    // writers and the copy writers of strataRingWriteSpectral
    var spectralWriters = {
        (target.numVoices.collect({ arg voice; target.ringWriterFor(voice) })
            ++ target.copyWriterKeys.collect({ arg key; target.synths[key] })).reject(_.isNil)
            .select({ arg node; node.defName.asSymbol == \strataRingWriteSpectral })
    };
    // each floor's spectral writers: [scenario, label, expected, the
    // engine's, the census's, the engine's in the census], checked once a
    // tier
    var spectralCensus = List.new;
    // the floors probeHeadroom made this tier: each must add its census line
    var floorsMade = 0;
    // spaced, burst and the recording cases: a live voice and grain synth,
    // the input grain synth releasing and the buffer one cutting
    var spacedWorkload = [[1, 1], [0, 1], [0, 1]];
    var probeHeadroom = { arg label, scenario = "worst case", count, report, cutBound, allBuffer = false, expectedRecorderIDs, workload, spectral = 0;
        var cutting = target.numVoices.collect({ arg voice; target.cuttingSynths[voice].asArray.collect(_.nodeID) }).flatten
            ++ noteCutting.value.collect(_.nodeID);
        var holds = cutting.collect({ server.nextNodeID }), resumedAt, wasHeld = voicesHeld;
        var probes, flood, infos = IdentitySet.new, watcher, present, values, freeKB, fits, smallProbes;
        var roles = if (allBuffer) { bufferRoles.value }, workloadOK = true;
        var claimed = workload !? { mixedRoles.value }, writers = spectralWriters.value;
        floorsMade = floorsMade + 1;
        count = count ? probeCount;
        scenario = scenario ? "worst case";
        cutBound = cutBound ? target.numVoices;
        server.sendBundle(nil, *(engineGroups.collect({ arg group; ['/n_run', group.nodeID, 1] })
            ++ [cutting, holds].flop.collect({ arg pair;
                ['/s_new', \strataCheckCutHold, pair[1], 1, 0, \node, pair[0], \seconds, cutHoldSeconds]
            })));
        resumedAt = Main.elapsedTime;
        voicesHeld = false;
        pendingHolds.addAll([holds, cutting].flop);
        h.syncCommands("floor probes started", {
            probeBus.setAll(0);
            probes = count.collect({ arg index;
                Synth(\strataCheckMemProbe, [\out, probeBus.index + index], target.processGroup, \addToTail)
            });
        });
        // every floor's flood takes the census (#1562, #1839)
        flood = floodStart.(target.context.xg);
        // which cutting synths still exist, asked once the flood is in and
        // at least two fades after the groups ran again, so a cut synth the
        // holds missed (or one the engine freed early) is gone by then:
        // /n_query answers /n_info for each one there and (errors off)
        // nothing for one gone
        ((resumedAt + (2 * target.switchCutTime)) - Main.elapsedTime).max(0).wait;
        watcher = OSCFunc({ arg msg; infos.add(msg[1]) }, '/n_info', server.addr);
        server.sendBundle(nil, ['/error', -1], *cutting.collect({ arg id; ['/n_query', id] }));
        smallProbes = floodResult.(flood);
        freeKB = (count * 256) + (smallProbes * probeKB) + reserveKB;
        watcher.free;
        present = cutting.count({ arg id; infos.includes(id) });
        if (allBuffer) {
            var grains = flood[2].select({ arg def; def == \strataGrainBuf }).keys;
            var expected = roles.flatten.reject(_.isNil).as(Set);
            workloadOK = (expected.size == (3 * target.numVoices)) and: { grains == expected };
            check.(workloadOK, "memory: % % holds 21 strataGrainBuf at the flood, one live, fading and cutting per voice%"
                .format(target.tier, scenario, if (workloadOK) { "" } {
                    " (IDs by voice [live, fading, cutting] %, server grains %)".format(roles, grains.asArray.sort)
                }));
        };
        if (expectedRecorderIDs.notNil) {
            var recorders = flood[2].select({ arg def; def == \strataRecord }).keys;
            var expected = expectedRecorderIDs.reject(_.isNil).as(Set);
            var recordingOK = (expected.size == expectedRecorderIDs.size) and: { recorders == expected };
            check.(recordingOK, "memory: % % holds the intended strataRecord IDs at the flood (slot order %, server recorders %)"
                .format(target.tier, scenario, expectedRecorderIDs, recorders.asArray.sort));
            workloadOK = workloadOK and: { recordingOK };
        };
        if (workload.notNil) {
            var counts = roleCounts.(claimed), wanted = workload.collect({ arg each; each ++ [0] });
            var nodes = claimed.flatten(2);
            var missing = nodes.reject({ arg node; flood[2][node.nodeID] == node.defName.asSymbol }).collect(_.nodeID);
            var mixedOK = counts.every({ arg each; each == wanted })
                and: { nodes.collect(_.nodeID).as(IdentitySet).size == nodes.size } and: { missing.isEmpty };
            check.(mixedOK, "memory: the % % holds its claimed synths at the flood, by node ID (%: each voice's live, fading and cutting [voice synths, grain synths] %; %)"
                .format(target.tier, scenario, label, workload, if (mixedOK) { "% nodes".format(nodes.size) } {
                    "by voice %, missing from the census %".format(counts.collect({ arg each; each.collect(_.keep(2)) }), missing.sort)
                }));
            workloadOK = workloadOK and: { mixedOK };
        };
        {
            var expected = if (target.tier == \high) { spectral } { 0 };
            var onServer = flood[2].values.count(_ == \strataRingWriteSpectral);
            var named = writers.count({ arg node; flood[2][node.nodeID] == \strataRingWriteSpectral });
            spectralCensus.add([scenario, label, expected, writers.size, onServer, named]);
            workloadOK = workloadOK and: { (onServer == expected) and: { named == expected } and: { writers.size == expected } };
        }.value;
        values = h.readBus(probeBus).keep(count);
        fits = workloadOK and: { values.size == count } and: { values.every({ arg value; value > 0.5 }) };
        figures.add(freeKB.round(1));
        modulationRunning.add([target.tier, label, modulationNodes.value]);
        check.(wasHeld and: { cutting.size > 0 } and: { present == cutting.size },
            "memory: the cutting synths are still there when the probes start, held in their fade (%: % of %%)".format(
                label, present, cutting.size, if (wasHeld) { "" } { ", but the scenario never held the voices" }));
        // the bound (#218) is each scenario's, not the engine's invariant: a
        // legal cutting set is up to a grain and a voice synth per voice (a
        // switch back to the synth cuts both: the synth -> buffer -> synth
        // case, #502, whose bound is 2 x numVoices and which must reach it),
        // and the other cases' last switch cuts one grain synth per voice
        // (seven, measured in every scenario), so a second cutting set kept
        // past a switch makes more. Whoever hits it: check whether the
        // scenario change legitimately cuts a voice synth too before
        // loosening it
        check.((cutting.size <= cutBound) and: { (cutBound == target.numVoices) or: { cutting.size == cutBound } },
            "memory: the cutting set is the scenario's (one grain synth per voice, or a grain and a voice synth per voice for synth -> buffer -> synth; check that a scenario change does not legitimately cut a voice synth too before loosening this) (%: % cutting synths for % voices, bound %)".format(
                label, cutting.size, target.numVoices, cutBound));
        if (report.notNil) { report.value(fits, freeKB, smallProbes, count) } {
            check.(fits, "memory: % free at the % %: % (about % KB free, % 256 KB probes and % small probes (idle %), the engine using about % KB more than idle)".format(
                floorLabel, target.tier, scenario, label, freeKB.round(10), count, smallProbes, idleProbes, (idleFreeKB - freeKB).round(10)));
        };
        // the holds go and the cut synths finish their fade (errors off: one
        // the check found gone has been reported already)
        releaseHolds.(engineGroups, pendingHolds);
        h.syncCommands("floor probes freed", { probes.do(_.free) });
        2.5.wait; h.awaitSync;
    };
    // every voice on the costliest voice def through every scenario (3.8,
    // ruling 13), put back however the scenarios end
    castVoices.(target, costliestVoiceDef);
    // every scenario runs guarded: an error in one still resumes the groups and frees the holds (#218)
    { guardedHold.value(engineGroups, pendingHolds, {
        probeBus.setAll(0); h.awaitSync;
        startModulation.value;
        h.awaitSync; 0.1.wait;
        startAll.value;
        h.awaitSync; 0.2.wait;
        sourceSteps.do({ arg sourceOf, step;
            if (step > 0) { 0.2.wait; h.awaitSync };
            // the last switch makes the cutting set the probes must meet
            if (step == (sourceSteps.size - 1)) { holdVoices.value };
            switchAll.(sourceOf);
        });
        target.numVoices.do({ arg voice; command.(\voiceOff, voice) });
        startAll.value;
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, switched 0.2 s apart and restarted", workload: spacedWorkload, spectral: target.numVoices);
        holdVoices.value;
        sourceSteps.do({ arg sourceOf; switchAll.(sourceOf) });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, each switched three times at once", workload: spacedWorkload, spectral: target.numVoices);
        holdVoices.value;
        target.numVoices.do({ arg voice; command.(\setGrainSource, voice, target.numBuffers + 1); command.(\voiceOff, voice) });
        target.numVoices.do({ arg voice; command.(\setGrainSource, voice, 0); startVoice.(voice) });
        target.numVoices.do({ arg voice; command.(\setGrainSource, voice, voice + 1) });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, recalled A -> B -> A -> C at once (on/synth, off/input, on/synth, on/buffer)",
            workload: [[0, 1], [1, 1], [0, 1]]);
        h.stopAllVoices(target);
        // synth -> buffer -> synth (#502): the second switch cuts the first
        // one's fading set, the old ring grain synth and the old voice
        // synth, beside the new voice synth: each voice holds two voice
        // synths for the cut (14 in all) and three grain synths
        startAll.value;
        h.awaitSync; 0.2.wait;
        switchAll.({ arg voice; voice + 1 });
        0.2.wait; h.awaitSync;
        holdVoices.value;
        switchAll.({ 0 });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, switched synth -> buffer -> synth 0.2 s apart", "worst case", nil, nil,
            2 * target.numVoices, workload: [[1, 1], [0, 1], [1, 1]], spectral: target.numVoices);
        h.stopAllVoices(target);
        // all-buffer: 21 \strataGrainBuf, reading slots that hold audio
        target.numBuffers.do({ arg slot; command.(\loadBuffer, slot, h.stereoPath, 0) });
        h.waitFor({ target.bufferFrames.every({ arg frames; frames > 0 }) }, 3);
        target.numVoices.do({ arg voice; command.(\setGrainSource, voice, slotOf.(voice, 0)) });
        startAll.value;
        h.awaitSync; 0.2.wait;
        2.do({ arg step;
            // the hold is only for step > 0: the first switch's cut synths are
            // gone in the 0.2 s before the second, so only the second switch
            // makes the cutting set the probes must meet (the scenarios above
            // hold at their last of three switches, `step == size - 1`)
            if (step > 0) { 0.2.wait; h.awaitSync; holdVoices.value };
            target.numVoices.do({ arg voice; command.(\setGrainSource, voice, slotOf.(voice, step + 1)) });
        });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, each switched between three slots 0.2 s apart", "all-buffer worst case", allBuffer: true);
        h.stopAllVoices(target);
        // the same two worst cases with one recording running
        command.(\clearBuffer, recordSlot); h.awaitSync;
        command.(\loadBuffer, recordSlot, rateFilePath, 0);
        h.waitFor({ target.bufferFrames[recordSlot] == (server.sampleRate.round.asInteger) }, 3);
        startRecording.value;
        startAll.value;
        h.awaitSync; 0.2.wait;
        sourceSteps.do({ arg sourceOf, step;
            if (step > 0) { 0.2.wait; h.awaitSync };
            // the last switch makes the cutting set the probes must meet
            if (step == (sourceSteps.size - 1)) { afterPeakRefresh.value; holdVoices.value };
            switchAll.(sourceOf);
        });
        target.numVoices.do({ arg voice; command.(\voiceOff, voice) });
        startAll.value;
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, switched 0.2 s apart and restarted, one recording", "worst case with a recording", expectedRecorderIDs: [recordingID],
            workload: spacedWorkload, spectral: target.numVoices);
        stopRecording.value;
        h.stopAllVoices(target);
        command.(\clearBuffer, recordSlot); h.awaitSync;
        command.(\loadBuffer, recordSlot, rateFilePath, 0);
        h.waitFor({ target.bufferFrames[recordSlot] == (server.sampleRate.round.asInteger) }, 3);
        startRecording.value;
        target.numVoices.do({ arg voice; command.(\setGrainSource, voice, slotOf.(voice, 0)) });
        startAll.value;
        h.awaitSync; 0.2.wait;
        2.do({ arg step;
            if (step > 0) { 0.2.wait; h.awaitSync; afterPeakRefresh.value; holdVoices.value };
            target.numVoices.do({ arg voice; command.(\setGrainSource, voice, slotOf.(voice, step + 1)) });
        });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, each switched between three slots 0.2 s apart, one recording", "all-buffer worst case with a recording", allBuffer: true, expectedRecorderIDs: [recordingID]);
        stopRecording.value;
        h.stopAllVoices(target);
        command.(\clearBuffer, recordSlot); h.awaitSync;
        // eight recordings at the mixed worst case (spaced, as the first
        // scenario), one per source kind
        target.numBuffers.do({ arg slot; command.(\recordBuffer, slot, 8.0, 1.0, 0, recordingSources[slot], 0, 0, 0) });
        recordingsStarted = h.waitFor({ target.recordSynths.every({ arg synth; synth.notNil and: { synth.isPlaying } }) }, 3);
        recordingIDs = recordingSources.size.collect({ arg slot; target.recordSynths[slot] !? (_.nodeID) });
        startAll.value;
        h.awaitSync; 0.2.wait;
        sourceSteps.do({ arg sourceOf, step;
            if (step > 0) { 0.2.wait; h.awaitSync };
            // the last switch makes the cutting set the probes must meet
            if (step == (sourceSteps.size - 1)) { holdVoices.value };
            switchAll.(sourceOf);
        });
        target.numVoices.do({ arg voice; command.(\voiceOff, voice) });
        startAll.value;
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, switched 0.2 s apart and restarted, eight slots recording", "eight-recording worst case", recordingProbes,
            { arg fits, freeKB, smallProbes;
                recordingFits.add([target.tier, fits and: { recordingsStarted }, freeKB.round(10), recordingProbes, smallProbes]);
            }, expectedRecorderIDs: recordingIDs, workload: spacedWorkload, spectral: target.numVoices);
        target.numBuffers.do({ arg slot; command.(\clearBuffer, slot) });
        h.stopAllVoices(target);
        // 3.5's pool cases, the pool full (16 extra notes). The all-buffer
        // worst case with every pool slot live and cutting: each note
        // started, released and started again (the noteOn on its releasing
        // slot cuts the tail), all inside the hold of the last switch, so
        // each slot holds a live and a cutting \strataGrainBuf beside the
        // voices' 21 (the notes 3, 3, 2, 2, 2, 2 and 2 a voice)
        command.(\setNotePool, target.notePoolMax);
        target.numBuffers.do({ arg slot; command.(\loadBuffer, slot, h.stereoPath, 0) });
        h.waitFor({ target.bufferFrames.every({ arg frames; frames > 0 }) }, 3);
        target.numVoices.do({ arg voice; command.(\setGrainSource, voice, slotOf.(voice, 0)) });
        startAll.value;
        h.awaitSync; 0.2.wait;
        2.do({ arg step;
            if (step > 0) { 0.2.wait; h.awaitSync; holdVoices.value };
            target.numVoices.do({ arg voice; command.(\setGrainSource, voice, slotOf.(voice, step + 1)) });
        });
        poolNotes.([3, 3, 2, 2, 2, 2, 2]).do({ arg pair; playPoolNote.(*pair) });
        poolNotes.([3, 3, 2, 2, 2, 2, 2]).do({ arg pair; command.(\noteOff, pair[0], pair[1], 0) });
        poolNotes.([3, 3, 2, 2, 2, 2, 2]).do({ arg pair; playPoolNote.(*pair) });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, each switched between three slots 0.2 s apart, sixteen buffer notes live and cutting",
            "all-buffer worst case with the pool full", 5, { arg fits, freeKB, smallProbes;
                var held = poolHeld.value, names = h.synthNames(target.context.xg);
                var bufs = names.count(_ == \strataGrainBuf);
                poolFigures.add([target.tier, "all-buffer, every pool slot live and cutting", freeKB.round(1), smallProbes]);
                check.(fits and: { held == [16, 16] },
                    "memory: the all-buffer worst case with the pool full, every pool slot live and cutting, leaves 1280 KB (% tier: about % KB free, five 256 KB probes and % small probes; live and cutting notes %)".format(
                        target.tier, freeKB.round(10), smallProbes, held));
                // on the server at the probe: the voices' 21 (live, fading,
                // cutting) and the pool's 16 live and 16 cutting
                check.(bufs == 53,
                    "memory: the all-buffer case with the pool full holds 53 strataGrainBuf at the probes, 21 the voices' and 32 the pool's (% tier: %)".format(
                        target.tier, bufs));
            }, target.numVoices + target.notePoolMax);
        h.stopAllVoices(target);
        target.numBuffers.do({ arg slot; command.(\clearBuffer, slot) });
        h.awaitSync;
        // synth -> buffer -> synth with the pool full of voice-synth notes,
        // every one of the costliest def (every voice is): the first switch
        // cuts them and restarts them as buffer notes, the second (held)
        // cuts those and restarts them as voice synths, so at the probes the
        // pool holds sixteen live voice synth notes and sixteen cutting
        // buffer notes, beside the voices' own synths of the existing case
        // (a ring grain synth and a voice synth cutting per voice)
        startAll.value;
        // (a freeze an earlier case engaged is lifted first, as Lua's start
        // sends each voice's freeze: these voices' notes are voice synths)
        target.numVoices.do({ arg voice; command.(\setGrainParam, voice, \freeze, 0.0) });
        poolNotes.(poolSpread).do({ arg pair; playPoolNote.(*pair) });
        h.awaitSync; 0.2.wait;
        switchAll.({ arg voice; voice + 1 });
        0.2.wait; h.awaitSync;
        holdVoices.value;
        switchAll.({ 0 });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, switched synth -> buffer -> synth 0.2 s apart, sixteen voice synth notes of the costliest def (%)".format(costliestName),
            "worst case with the pool full", 5, { arg fits, freeKB, smallProbes;
                var held = poolHeld.value, costliest = poolCostliest.value, names = h.synthNames(target.context.xg);
                var counts = [names.count(_ == \strataGrainBuf), names.count(_ == \strataGrainRing),
                    names.count({ arg name; h.voiceDefs.includes(name) }), names.count(_ == costliestVoiceDef)];
                poolFigures.add([target.tier, "synth -> buffer -> synth, sixteen voice synth notes", freeKB.round(1), smallProbes]);
                check.(fits and: { held == [16, 16] } and: { costliest == 16 },
                    "memory: synth -> buffer -> synth with the pool full of voice-synth notes of the costliest def (%) leaves 1280 KB (% tier: about % KB free, five 256 KB probes and % small probes; live and cutting notes %, notes of the costliest def %)".format(
                        costliestName, target.tier, freeKB.round(10), smallProbes, held, costliest));
                // on the server at the probe: the voices' own (a ring grain
                // synth live and one cutting, the buffer grain synth fading, a
                // voice synth live and one cutting, each voice) and the pool's
                // 16 cutting buffer notes and 16 live voice synth notes, every
                // voice synth of the costliest def
                check.(counts == [23, 14, 30, 30],
                    "memory: synth -> buffer -> synth with the pool full holds its synths at the probes: 23 strataGrainBuf (7 fading, 16 cutting notes), 14 strataGrainRing, 30 voice synths (14 the voices', 16 notes), 30 of the costliest def (% tier: %)".format(
                        target.tier, counts));
            }, (2 * target.numVoices) + target.notePoolMax, spectral: target.numVoices);
        h.stopAllVoices(target);
        // The third pool case (3.8, ruling 14): the second case's steps up
        // to its last switch, then inside the hold each of the sixteen notes
        // released and played again (a noteOn on a releasing slot cuts its
        // tail and frees the buffer note cutting there), so each slot holds
        // a live and a cutting voice synth of the costliest def: what a type
        // switch under a full held chord leaves, as an upper bound (a real
        // switch cuts the old def)
        startAll.value;
        target.numVoices.do({ arg voice; command.(\setGrainParam, voice, \freeze, 0.0) });
        poolNotes.(poolSpread).do({ arg pair; playPoolNote.(*pair) });
        h.awaitSync; 0.2.wait;
        switchAll.({ arg voice; voice + 1 });
        0.2.wait; h.awaitSync;
        holdVoices.value;
        switchAll.({ 0 });
        poolNotes.(poolSpread).do({ arg pair; command.(\noteOff, pair[0], pair[1], 0) });
        poolNotes.(poolSpread).do({ arg pair; playPoolNote.(*pair) });
        engage.value(command);
        probeHeadroom.("seven voices at grain size 0.5, switched synth -> buffer -> synth 0.2 s apart, sixteen voice synth notes of the costliest def (%) live and cutting".format(costliestName),
            "worst case with the pool full", 5, { arg fits, freeKB, smallProbes;
                var held = poolHeld.value, costliest = poolCostliest.value, names = h.synthNames(target.context.xg);
                var counts = [names.count(_ == \strataGrainBuf), names.count(_ == \strataGrainRing),
                    names.count({ arg name; h.voiceDefs.includes(name) }), names.count(_ == costliestVoiceDef)];
                poolFigures.add([target.tier, "synth -> buffer -> synth, every pool slot's voice synth live and cutting", freeKB.round(1), smallProbes]);
                check.(fits and: { held == [16, 16] } and: { costliest == 16 },
                    "memory: synth -> buffer -> synth with every pool slot's voice synth live and cutting (a type switch under a full held chord) leaves 1280 KB (% tier: about % KB free, five 256 KB probes and % small probes; live and cutting notes %, live notes of the costliest def (%) %)".format(
                        target.tier, freeKB.round(10), smallProbes, held, costliestName, costliest));
                // on the server at the probe: the voices' buffer grain synths
                // fading (7), their ring grain synths live and cutting (14),
                // and 46 voice synths, every one of the costliest def: the
                // voices' 7 live and 7 cutting, the pool's 16 live and 16
                // cutting
                check.(counts == [7, 14, 46, 46],
                    "memory: the third pool case holds its synths at the probes: 7 strataGrainBuf (fading), 14 strataGrainRing, 46 voice synths (14 the voices', 32 notes), 46 of the costliest def (% tier: %)".format(
                        target.tier, counts));
            }, (2 * target.numVoices) + target.notePoolMax, spectral: target.numVoices);
        h.stopAllVoices(target);
        // 3.8 (package 1d): voices that grain each other. Source
        // voiceSourceFirst + j reads voice j's output ring; each voice
        // reads another's (ringOf, never its own). V2: every voice switched
        // between three other voices' rings 0.2 s apart, 21
        // \strataGrainRing at the probes; on high the freeze is spectral on
        // every voice, so each reader runs a copy writer of its read
        // voice's tap (seven spectral writers no other case runs beside
        // ring readers), waited for before the probes. V4: V2 with the pool
        // full, sixteen ring notes live and cutting (53 \strataGrainRing).
        // The design's prototype read V2 at 4118-4135 KB and V4 at
        // 1882-1899 on high (docs/design/3.8-facts/engine-grain.md)
        {
            var ringOf = { arg voice, step; target.voiceSourceFirst + ((voice + step + 1) % target.numVoices) };
            var copyWriters = { target.copyWriterKeys.count({ arg key; target.synths[key].notNil }) };
            var engageRings = {
                engage.value(command);
                if (target.tier == \high) { h.waitFor({ copyWriters.value == target.numVoices }, 1) };
            };
            var report = { arg label, rings, floorText;
                { arg fits, freeKB, smallProbes, floorProbes;
                    var names = h.synthNames(target.context.xg), counts;
                    counts = [names.count(_ == \strataGrainRing), names.count(_ == \strataRingWriteSpectral)];
                    voiceSourceFigures.add([target.tier, label, freeKB.round(1), smallProbes] ++ counts);
                    check.(fits and: { counts[0] == rings } and: { counts[1] == if (target.tier == \high) { target.numVoices } { 0 } },
                        "memory: % leaves % (% tier: about % KB free, % 256 KB probes and % small probes; % strataGrainRing, % spectral copy writers)".format(
                            label, floorText, target.tier, freeKB.round(10), floorProbes, smallProbes, counts[0], counts[1]));
                }
            };
            target.numVoices.do({ arg voice; command.(\setGrainParam, voice, \freeze, 0.0) });
            h.awaitSync; 0.6.wait;
            target.numVoices.do({ arg voice; command.(\setGrainSource, voice, ringOf.(voice, 0)) });
            startAll.value;
            h.awaitSync; 0.2.wait;
            2.do({ arg step;
                if (step > 0) { 0.2.wait; h.awaitSync; holdVoices.value };
                target.numVoices.do({ arg voice; command.(\setGrainSource, voice, ringOf.(voice, step + 1)) });
            });
            engageRings.value;
            probeHeadroom.("V2 every voice switched between three other voices' rings 0.2 s apart", "all-ring worst case", nil,
                report.("V2, every voice switched between three other voices' rings", 3 * target.numVoices, floorLabel), spectral: target.numVoices);
            h.stopAllVoices(target);
            target.numVoices.do({ arg voice; command.(\setGrainParam, voice, \freeze, 0.0) });
            h.awaitSync; 0.6.wait;
            target.numVoices.do({ arg voice; command.(\setGrainSource, voice, ringOf.(voice, 0)) });
            startAll.value;
            h.awaitSync; 0.2.wait;
            2.do({ arg step;
                if (step > 0) { 0.2.wait; h.awaitSync; holdVoices.value };
                target.numVoices.do({ arg voice; command.(\setGrainSource, voice, ringOf.(voice, step + 1)) });
            });
            poolNotes.([3, 3, 2, 2, 2, 2, 2]).do({ arg pair; playPoolNote.(*pair) });
            poolNotes.([3, 3, 2, 2, 2, 2, 2]).do({ arg pair; command.(\noteOff, pair[0], pair[1], 0) });
            poolNotes.([3, 3, 2, 2, 2, 2, 2]).do({ arg pair; playPoolNote.(*pair) });
            engageRings.value;
            probeHeadroom.("V4 all-ring with sixteen ring notes live and cutting", "all-ring worst case with the pool full", 5,
                report.("V4, V2 with sixteen ring notes live and cutting", (3 * target.numVoices) + (2 * target.notePoolMax), "1280 KB"),
                target.numVoices + target.notePoolMax, spectral: target.numVoices);
            h.stopAllVoices(target);
            target.numVoices.do({ arg voice; command.(\setGrainParam, voice, \freeze, 0.0) });
            target.numVoices.do({ arg voice; command.(\setGrainSource, voice, 0) });
            h.awaitSync;
        }.value;
        command.(\setNotePool, 0);
        stopModulation.value;
        h.awaitSync; 0.6.wait;
        probeBus.free;
    }) }.protect({ castVoices.(target, nil) });
    // every floor's spectral writers at its flood, on the server (#1839):
    // on high each scenario that ends on a synth or voice source engages one
    // a voice; the standard tier has none
    check.((floorsMade > 0) and: { spectralCensus.size == floorsMade }
        and: { spectralCensus.every({ arg each; each[2 ..].every(_ == each[2]) }) },
        "memory: the % tier's floors hold the spectral writers they engage, by node ID in the census at the flood (% of % floors made; [expected, the engine's, on the server, the engine's on the server] by floor: %)".format(
            target.tier, spectralCensus.size, floorsMade, spectralCensus.collect({ arg each; each[2 ..] })));
    figures
};

// The high run (needs the performance setting): the default engine is
// replaced by a high one (one engine alone in the pool), the worst cases
// run with fourteen probes (3.5 MB) and spectral freeze engaged on every voice
// (a spectral writer per voice reading a ring: the first two scenarios end
// on the synth source; the recalls and the all-buffer case end on the
// slots, where spectral holds),
// and the default engine comes back for the areas that follow.
// PV_MagFreeze takes its few KB once its first frame is analyzed (about
// 43 ms in): perhaps after the probes have allocated, while they are held,
// so an allocation that did not fit would fail the run ("alloc failed").
var spectralFreezeAll = { arg command;
    engine.numVoices.do({ arg voice;
        command.(\setGrainParam, voice, \freezeMode, 1.0);
        command.(\setGrainParam, voice, \freeze, 1.0);
    });
};
// What one spectral writer (\strataRingWriteSpectral, the high tier's alone:
// seven run in the high mixed cases ending on the synth source, and in V2
// and V4 as copy writers) takes of the pool, its PV_MagFreeze's late
// allocation included (made once its first frame is analyzed, after 2048
// samples: the measure settles 0.2 s), as the record synth is measured:
// twenty writing check rings, from one check pair of FFT buffers (#1843).
// The limit is its largest reading plus about 2 KB, rounded up (85.9 KB
// on 3.14.1 and on 3.13)
var spectralWriterLimitKB = 88;
var checkSpectralWriterSize = { arg target;
    var privateBus = Bus.audio(server, 2), phaseBus = Bus.control(server, 1), group = Group.after(target.processGroup);
    var ring = 2.collect({ Buffer.alloc(server, server.sampleRate.asInteger, 1) });
    var fft = 2.collect({ Buffer.alloc(server, target.spectralFrames, 1) }), size;
    h.awaitSync;
    size = if (SynthDescLib.global.at(\strataRingWriteSpectral).isNil) { 0 } {
        sizeOf.({ Synth(\strataRingWriteSpectral, [\in, privateBus, \bufL, ring[0], \bufR, ring[1], \phaseOut, phaseBus,
            \fftL, fft[0], \fftR, fft[1]], group) }, 20, 0.2)
    };
    check.((size > 0) and: { size <= spectralWriterLimitKB },
        "memory: \\strataRingWriteSpectral takes % KB of the pool, its late PV_MagFreeze allocation included (at most % KB; % UGens; by allocation probes)".format(
            size.round(0.1), spectralWriterLimitKB, SynthDescLib.global.at(\strataRingWriteSpectral) !? { arg desc; desc.def.children.size }));
    group.free; h.awaitSync; (ring ++ fft).do(_.free); privateBus.free; phaseBus.free;
};
var checkHighWorstCase = {
    var root = h.tempDir +/+ "memory-high/", high;
    var write = { arg path, text; File.use(path, "w", { arg file; file.write(text) }) };
    File.mkdir(root);
    write.(root +/+ "performance.data", "performance high\nbuffer_seconds 60\n");
    write.(root +/+ "model", "Raspberry Pi 4 Model B Rev 1.4");
    write.(root +/+ "meminfo", "MemTotal:        8000000 kB\nMemFree:         6000000 kB\nMemAvailable:    7000000 kB\n");
    high = h.replaceEngine((settingsDir: root, modelPath: root +/+ "model", meminfoPath: root +/+ "meminfo"));
    engine = high;   // the floods go into its processGroup
    check.(high.tier == \high, "memory: the high engine runs tier high (got %, % s slots, % s history)".format(
        high.tier, high.bufferSeconds, high.historySeconds));
    checkSpectralWriterSize.(high);
    // (each floor's spectral writers are counted in its census: #1839)
    checkMemoryWorstCase.(high, 14, "3.5 MB", spectralFreezeAll);
    engine = h.replaceEngine(nil);
    check.(engine.tier == \standard, "memory: the default engine is back for the areas that follow");
};

// The check's hold on a cut synth (#209): pauses node `node` once it has run
// `seconds` (Pause acts when its gate changes, here from 1 to 0)
SynthDef(\strataCheckCutHold, { arg node = -1, seconds = 0.01;
    Pause.kr(Sweep.kr(0, 1) < seconds, node);
}).add;
// A clock in the groups: its output advances only while they run
SynthDef(\strataCheckTick, { arg out; Out.kr(out, Sweep.kr(0, 1)) }).add;
// The flood's reserve: a 64 KB DelayN (16384 floats)
SynthDef(\strataCheckReserveProbe, { arg out; Out.kr(out, A2K.kr(DelayN.ar(DC.ar(1), 0.25, 0.01))) }).add;
h.awaitSync;

h.writeTestFile(rateFilePath, server.sampleRate.round.asInteger, server.sampleRate.round.asInteger, [0.3, 0.3]);
checkFloodReceipt.value;
checkUnmarkedCensus.value;
checkCensusHeadroom.value;
#probeKB, calibrationCount = pool[\calibrate].value;
checkMissingMeasuredNode.value;
idleProbes = floodFit.value;
idleFreeKB = (idleProbes * probeKB) + reserveKB;
checkGrainMemorySizes.value;
checkGrainSynthSizes.value;
checkRecordSizes.value;
checkOutRingWriterSize.value;
checkModulationSizes.value;
checkVoiceSynthSizes.value;
checkDelaySize.value;
check.(engine.tier == \standard and: { probeKB > 4 } and: { probeKB < 64 },
    "memory: the default engine runs tier standard (idle, about % KB of the pool free, % small probes; a small probe % KB, % fewer beside 1 MB)".format(
        idleFreeKB.round(10), idleProbes, probeKB.round(0.1), calibrationCount));
checkGuardResumes.value;
checkLostHoldRelease.value;
checkMemoryWorstCase.(engine, 12, "3 MB");
checkHighWorstCase.value;
// (13 probes a tier since 3.8's 1d: its V2 and V4)
check.((modulationRunning.size == 26) and: { modulationRunning.every({ arg each; each[2] == [6, 1, 1, 16] }) },
    "memory: six engine LFOs, scatter on every voice and destination and sixteen envelope routes run through every worst case on both tiers (% probes; cases without them: %)".format(
        modulationRunning.size, modulationRunning.reject({ arg each; each[2] == [6, 1, 1, 16] }).collect({ arg each; [each[0], each[2]] })));
check.((recordingFits.size == 2) and: { recordingFits.every({ arg each; each[1] }) },
    "memory: 3 MB free on both tiers with eight recordings running (%)".format(
        recordingFits.collect({ arg each; "% about % KB free (% 256 KB probes and % small probes)".format(each[0], each[2], each[3], each[4]) }).join(", ")));
("memory: the pool cases leave (KB free, small probes beside five 256 KB probes): %".format(poolFigures.collect({ arg each; "% %: % (%)".format(*each) }).join("; "))).postln;
("memory: the voice-source cases leave (KB free, small probes, strataGrainRing, spectral copy writers): %".format(
    voiceSourceFigures.collect({ arg each; "% %: % (%, %, %)".format(*each) }).join("; "))).postln;
check.(voiceSourceFigures.size == 4, "memory: the voice-source cases V2 and V4 ran on both tiers (% figures)".format(voiceSourceFigures.size));
h.stopAllVoices;
}
