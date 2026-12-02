// test/engine_check/freeze.scd
// Freeze: each source holds (a synth voice's ring, an input voice's copy,
// a buffer's scan) and unfreeze resumes; the input copy, in the voice's
// copy ring, its fade and its ring changes; the input grain synth as a
// reader of the copy; a source switch unfreezes; the voice's own ring
// never holds an input copy, so a synth-source grain synth never plays one
// (#494, #495); an unfreeze's re-point and freeze 0 in one bundle; spectral
// writers on a high engine (one writer per ring) and spectral on standard
// holding; free with a copy pending and the high tier's FFT buffers
// (#503).
//
// Most reads use a timecode, as the rings area does: a check synth writes
// the seconds since it started (left) and 1 (right) into voice 1's bus and
// the input bus (each switchable), and the same seconds to a private bus. A
// grain synth with a rectangular envelope then reads left/right as the time
// its audio was written.
{ arg h;
var engine = h.engine, server = h.server;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var getControl = { arg synth, control; h.getControl(synth, control) };
var rings = engine.areaState[\rings], state = engine.areaState[\freeze];
var sampleRate = server.sampleRate, margin = engine.ringReadMargin;
// how much later than the clock was read a command may take effect: the
// server runs commands once per hardware period (1024 frames under the
// check's dummy JACK, 21 ms), and the read and the command each take a trip
var periodSlack = 0.06;
var probeGroup, quietBus, nowBus, clockBus, readOut, rectEnv, timecode, started;
var timeReads, startTimecodeVoice, now, phaseMoves, grainOf, fadingRingReader, voiceRing, inputRing, copyRing;
var readings, frozenAt, live, fading, ok, savedFadeWait = engine.bufferFadeWait;
var rampPath, rampFile, other, otherCommand, writerNodes, root, write, high, toggles, readyContext, holdingBack;
var old, readsCopy, restartGrain, startInput, attempt, precondition;
var tone, meters, peaksOver, sentDuring, inOneBundle, ringPeak, writerBefore, kept, fails, failWatcher, standard;
var gapLimitSeconds = 0.05, block = server.options.blockSize, headStepFrames = server.options.blockSize;
// the least a hold's 0.3 s pause keeps its head still at once (s): the
// pause less the commands' slack on either side
var holdStillSeconds = 0.3 - (2 * 0.06);
var steps, stepBus, stepProbe, gapBus, gapProbe, copyHead, copiedAt, writerNow, writers, holdHead, headResponders;

// A grain synth's reads while seconds pass: [largest lookback, smallest
// lookback, largest read, smallest read, seconds with a grain]. Reads only
// while the right channel (1 in the ring) is above 0.05.
SynthDef(\strataCheckFreezeRead, { arg in, now, out, t_reset = 0;
    var sig = In.ar(in, 2), reset = T2A.ar(t_reset);
    var on = sig[1] > 0.05;
    var read = sig[0] / sig[1].max(0.001);
    var lookback = In.ar(now, 1) - read;
    Out.kr(out, A2K.kr([
        RunningMax.ar(Select.ar(on, [DC.ar(-1000), lookback]), reset),
        RunningMin.ar(Select.ar(on, [DC.ar(1000), lookback]), reset),
        RunningMax.ar(Select.ar(on, [DC.ar(-1000), read]), reset),
        RunningMin.ar(Select.ar(on, [DC.ar(1000), read]), reset),
        Sweep.ar(reset, on)
    ]));
}).add;
// Measure consecutive grain starts on the server. A probe may begin in the
// middle of a grain: the second onset is the baseline, the third the first
// step. Read the timecode 1 ms into each grain, past its first sample.
SynthDef(\strataCheckFreezeScan, { arg in, out, ringSeconds, seconds;
    var sig = In.ar(in, 2), on = sig[1] > 0.05;
    var hit = DelayN.ar((on - Delay1.ar(on)) > 0, 0.001, 0.001);
    var read = Latch.ar(sig[0] / sig[1].max(0.001), hit);
    var time = Latch.ar(Sweep.ar(0, 1), hit);
    var grains = PulseCount.ar(hit), first = grains >= 2, step = hit * (grains > 2);
    var delta = read - Delay1.ar(read), dt = time - Delay1.ar(time);
    var seam = delta > (ringSeconds * 0.5), jumps = PulseCount.ar(step * seam);
    // A backward step spans ringSeconds * dt seconds of recorded audio.
    // At a seam the timecode jumps forward by one ring in that step.
    var error = (delta - (seam * ringSeconds) + (dt * ringSeconds)).abs;
    var elapsed = time - Latch.ar(time, first);
    var distance = Latch.ar(read, first) - read + (jumps * ringSeconds);
    Out.kr(out, A2K.kr([grains - 2, elapsed, jumps, distance,
        RunningMax.ar(step * error), RunningMax.ar(step * dt)]));
    Line.kr(0, 0, seconds, doneAction: 2);
}).add;
// The longest silence (s) since t_reset: a stretch where both channels'
// samples together stay under 1e-4 (a tone's zero crossings last
// microseconds)
SynthDef(\strataCheckFreezeGap, { arg in, out, t_reset = 0;
    var sig = In.ar(in, 2), silent = sig.abs.sum < 1e-4;
    Out.kr(out, A2K.kr(RunningMax.ar(Sweep.ar(1 - silent, silent), T2A.ar(t_reset))));
}).add;
// A phase bus's step from one block to the next (frames, wrapped at the
// ring's), since t_reset: [the smallest, the largest, how many runs of
// steps were neither 0 nor block, the longest stretch of 0 steps (s): how
// long the head stood still at once]
SynthDef(\strataCheckFreezeHeadStep, { arg in, out, frames = 1, block = 64, t_reset = 0;
    var head = In.kr(in), step = (head - Delay1.kr(head)).wrap(0, frames);
    var other = ((step - block).abs > 0.5) * (step > 0.5), still = step < 0.5;
    Out.kr(out, [RunningMin.kr(step, t_reset), RunningMax.kr(step, t_reset), PulseCount.kr(other, t_reset),
        RunningMax.kr(Sweep.kr(1 - still, still), t_reset)]);
}).add;
// The timecode: into out (voice 1's bus, while voiceOn > 0) and out2 (the
// input bus, while inputOn > 0); the time to now (audio) and nowKr
SynthDef(\strataCheckFreezeTimecode, { arg out, out2, now, nowKr, voiceOn = 1, inputOn = 1;
    var time = Sweep.ar(0, 1), sig = [time, DC.ar(1)];
    Out.ar(out, sig * voiceOn);
    Out.ar(out2, sig * inputOn);
    Out.ar(now, time);
    Out.kr(nowKr, A2K.kr(time));
}).add;
h.awaitSync;

probeGroup = Group.after(engine.processGroup);
quietBus = Bus.audio(server, 2);    // where redirected voice synths play
nowBus = Bus.audio(server, 1);
clockBus = Bus.control(server, 1);
readOut = Bus.audio(server, 2);     // where a measured grain synth plays
rectEnv = Buffer.loadCollection(server, Array.fill(1024, 1.0));
h.awaitSync;

voiceRing = { arg voice; engine.ringBuffersFor(voice, 0) };
copyRing = { arg voice; engine.copyRingFor(voice) };
inputRing = engine.ringBuffersFor(0, engine.inputSource);
grainOf = { arg voice; engine.synths[engine.grainKey(voice)] };
now = { h.readBusValue(clockBus) };
// whether a phase bus moves over 0.2 s
phaseMoves = { arg bus; var first = h.readBusValue(bus); 0.2.wait; h.readBusValue(bus) != first };

// A voice's grain synth to readOut, then its reads while action runs and
// seconds pass
timeReads = { arg voice, seconds, action;
    var bus = Bus.control(server, 5), probe, values, synth = grainOf.(voice);
    synth.set(\out, readOut.index);
    probe = Synth(\strataCheckFreezeRead, [\in, readOut, \now, nowBus, \out, bus], probeGroup);
    h.awaitSync; 0.05.wait;
    probe.set(\t_reset, 1); h.awaitSync;
    action.value;
    seconds.wait;
    values = h.readBus(bus);
    probe.free; bus.free;
    synth.set(\out, engine.voicePathBus(voice, engine.grainSource[voice]).index);
    check.(getControl.(synth, \out) == engine.voicePathBus(voice, engine.grainSource[voice]).index,
        "freeze: a grain synth's out is restored to its own path (voice %)".format(voice));
    values
};
// Start a voice for the timecode reads: its voice synth (if any) played
// elsewhere, its grains through the rectangular envelope, no pan wander
// or position spread
startTimecodeVoice = { arg voice, source, size, density, pitch;
    command.(\setGrainSource, voice, source);
    command.(\voiceOn, voice, 100.0, 0.2, 0.0, size, density, pitch);
    h.awaitSync;
    engine.synths[engine.voiceKey(voice)] !? { arg synth; synth.set(\out, quietBus.index) };
    [\posSpread, \panSpread].do({ arg control; command.(\setGrainParam, voice, control, 0.0) });
    grainOf.(voice).set(\envBuf, rectEnv.bufnum);
    h.awaitSync;
};
// The voice's fading strataGrainRing (a switch's), or nil
fadingRingReader = { arg voice;
    engine.fadingSynths[voice].detect({ arg synth; synth.isPlaying and: { synth.defName.asSymbol == \strataGrainRing } })
};
// Whether an input voice's grain synth reads its frozen copy: the copy
// ring at history 0, frozen, counted among the copy's readers
readsCopy = { arg voice, synth;
    var entry = state[\inputReaders][synth];
    (getControl.(synth, \bufL) == copyRing.(voice)[0].bufnum) and: { getControl.(synth, \phaseBus) == copyRing.(voice)[2].index }
        and: { getControl.(synth, \history) == 0 } and: { getControl.(synth, \freeze) == 1 }
        and: { entry.notNil } and: { entry[\until].isNil }
};
// Free a voice's live grain synth on the server behind sclang's back (a
// release that ended just as a gate came, as lifecycle.scd provokes it):
// whether the engine started another
restartGrain = { arg voice;
    var freed = grainOf.(voice), restarted;
    server.sendMsg(\n_free, freed.nodeID);
    restarted = h.waitFor({ grainOf.(voice).notNil and: { grainOf.(voice) !== freed } }, 0.3);
    h.awaitSync;
    restarted
};
// voiceOn for a voice whose source is already set
startInput = { arg voice; command.(\voiceOn, voice, 100.0, 0.2, 0.0, 0.1, 10.0, 1.0) };
// Two peak meters on an engine: one on a voice's synth path just before
// its stage (what its synth-source grain synths write, which carries no
// voice level), one on the main bus after processGroup (every stage's dry
// output). peaksOver resets both, waits, and reads [synth path, main bus]
meters = { arg target, voice;
    var buses = 2.collect({ Bus.control(server, 1) });
    (synthPath: Synth(\strataCheckPeak, [\in, target.voicePathBus(voice, 0), \out, buses[0]],
        target.synths[target.voiceMixKey(voice)], \addBefore),
     main: Synth(\strataCheckPeak, [\in, target.mainBus, \out, buses[1]], target.processGroup, \addAfter),
     buses: buses)
};
peaksOver = { arg meter, seconds;
    meter[\synthPath].set(\t_reset, 1); meter[\main].set(\t_reset, 1);
    seconds.wait;
    [h.readBusValue(meter[\buses][0]), h.readBusValue(meter[\buses][1])]
};
// The largest sample of a mono buffer (a whole ring)
ringPeak = { arg buffer;
    var condition = Condition(false), values;
    buffer.loadToFloatArray(action: { arg array; values = array; condition.test = true; condition.signal });
    h.awaitReply(condition, 10);
    (values ? [1]).abs.maxItem
};
// What the engine sends while function runs (function must not yield):
// one entry per packet, the messages of a bundle kept together.
// (Server.addr_ reads addr and isLocal; Server.sendMsg, listSendMsg,
// sendBundle and listSendBundle all go through sendMsg and sendBundle, as
// in structure.scd. Server.makeBundle asks hasBundle, copies hostname and
// socket into a BundleNetAddr and sends what it gathered through
// sendClumpedBundles.)
sentDuring = { arg function;
    var sent = List.new, realAddr = server.addr;
    protect {
        server.addr = (
            addr: realAddr.addr, port: realAddr.port, isLocal: realAddr.isLocal, hostname: realAddr.hostname,
            socket: realAddr.socket, hasBundle: false,
            sendMsg: { arg self ... msg; sent.add([msg]); realAddr.sendMsg(*msg) },
            sendBundle: { arg self, time ... msgs; sent.add(msgs); realAddr.sendBundle(time, *msgs) },
            sendClumpedBundles: { arg self, time ... msgs; sent.add(msgs); realAddr.sendClumpedBundles(time, *msgs) }
        );
        function.value;
    } { server.addr = realAddr };
    sent
};
// Whether one packet sets both a node's ring (bufL) and its freeze control
// to value: an unfreeze's two changes land in one block (#535's reader
// holds the freeze flag for the block, so a split would start a block of
// grains on the input ring at the frozen read point)
inOneBundle = { arg packets, nodeID, value;
    var sets = { arg msg; ["15", "/n_set", "n_set"].includesEqual(msg[0].asString) and: { msg[1] == nodeID } };
    // where a control's name is in an n_set: [15, node, name, value, ...]
    var nameAt = { arg msg, name;
        msg.detectIndex({ arg item, index; (index >= 2) and: { index.even } and: { item.asString == name.asString } }) };
    packets.any({ arg packet;
        packet.any({ arg msg; sets.(msg) and: { nameAt.(msg, \bufL).notNil } })
            and: { packet.any({ arg msg; var at; sets.(msg) and: { (at = nameAt.(msg, \freeze)).notNil } and: { msg[at + 1] == value } }) }
    })
};

timecode = Synth(\strataCheckFreezeTimecode, [\out, engine.granBuses[0], \out2, engine.inputBus,
    \now, nowBus, \nowKr, clockBus], engine.voiceGroup, \addToHead);
started = Main.elapsedTime;

// ---- The area ----
check.([\frozen, \mode].every({ arg key; state[key].size == engine.numVoices })
    and: { state[\frozen].every(_.not) },
    "freeze: areaState[\\freeze] keeps \\frozen and \\mode per voice, nothing frozen");
check.(h.grainDefs.every({ arg name; h.controlFeedsAUGen(name, \freeze) }),
    "freeze: the freeze controls feed a UGen (freeze in both grain SynthDefs: the scan, the frozen ring's read point)");
check.([engine.scanRate(0.5, 0), engine.scanRate(0.5, 1)] == [0.5, 0],
    "freeze: scanRate is bufScan x (1 - freeze)");

// ---- The voice's own ring never holds an input copy (#494, #495) ----
// A 440 Hz tone at 0.5 on the input (the timecode's input off meanwhile)
// and voice 4 (engine 3) with no pan wander or position spread; meters on
// its synth path (what its synth-source grain synths write: no voice
// level) and on the main bus
timecode.set(\inputOn, 0);
tone = Synth(\strataCheckSine, [\out, engine.inputBus, \freq, 440], engine.voiceGroup, \addToHead);
standard = meters.(engine, 3);
// #494: the voice on its synth for a ring length and more, its voice synth
// playing elsewhere (so its ring holds silence), then switched to the
// input and frozen at once (a scene recall's order). The synth-source
// grain synth the switch leaves releasing reads the voice's own ring,
// which the copy never reaches: the synth path stays silent and the main
// bus never rises above the frozen voice's own level
startTimecodeVoice.(3, 0, 0.1, 10.0, 1.0);
(engine.ringSeconds + 0.4).wait;
command.(\setGrainSource, 3, engine.inputSource);
command.(\setGrainParam, 3, \freeze, 1.0);
readings = peaksOver.(standard, 2.4);
// the switch's releasing grain synth has ended by now (grainRelease 2 s):
// the frozen voice alone
kept = peaksOver.(standard, 0.6);
check.(state[\copied][3] and: { readings[0] < 1e-4 } and: { kept[1] > 0.02 } and: { readings[1] <= (kept[1] * 1.1) },
    "freeze: a fading synth-source grain synth never plays an input copy (synth path peak % over 2.4 s; main bus peak %, the frozen voice alone %)".format(
        readings[0].round(0.0001), readings[1].round(0.0001), kept[1].round(0.0001)));
command.(\setGrainParam, 3, \freeze, 0.0);
command.(\voiceOff, 3);
// #495: a frozen input voice at amp 0 switched to its synth. The new
// synth-source grain synth reads the voice's own ring, which holds only
// what the voice bus carried (silence: the voice was on the input, then
// its voice synth at amp 0), never the copy. At pitch 1 and at pitch 2 (a
// longer lookback), then for a voice stopped while frozen, moved to its
// synth and started again with no freeze resent (its writer never paused).
// Position spread at its default (0.5), so a grain starts up to 0.25 s
// back
command.(\setGrainParam, 3, \posSpread, 0.5);
[1.0, 2.0].do({ arg pitch;
    command.(\voiceOn, 3, 100.0, 0.0, 0.0, 0.1, 10.0, pitch);
    command.(\setGrainParam, 3, \freeze, 1.0);
    ok = h.waitFor({ state[\copied][3] }, 0.5);
    0.3.wait;
    command.(\setGrainSource, 3, 0);
    readings = peaksOver.(standard, 1.0);
    check.(ok and: { readings[0] < 1e-4 },
        "freeze: a frozen input voice switched to its synth keeps its synth path silent (pitch %: copied %, synth path peak % over the first second)".format(
            pitch, ok, readings[0].round(0.0001)));
    command.(\voiceOff, 3);
    command.(\setGrainSource, 3, engine.inputSource);
});
command.(\voiceOn, 3, 100.0, 0.0, 0.0, 0.1, 10.0, 1.0);
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 0.5);
0.3.wait;
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);
command.(\voiceOn, 3, 100.0, 0.0, 0.0, 0.1, 10.0, 1.0);
readings = peaksOver.(standard, 1.0);
check.(ok and: { state[\frozen][3] } and: { readings[0] < 1e-4 },
    "freeze: a voice stopped while frozen on the input and started on its synth keeps its synth path silent (copied %, still frozen on the input %, synth path peak % over the first second)".format(
        ok, state[\frozen][3], readings[0].round(0.0001)));
command.(\setGrainParam, 3, \freeze, 0.0);
command.(\voiceOff, 3);
h.awaitSync;
tone.free;
[\synthPath, \main].do({ arg key; standard[key].free });
standard[\buses].do(_.free);
timecode.set(\inputOn, 1);

// ---- A synth voice: its ring held ----
// voice 1 on the timecode, its ring full of it (4 s and more)
startTimecodeVoice.(0, 0, 0.1, 10.0, 1.0);
(engine.ringSeconds + 0.3 - (Main.elapsedTime - started)).max(0).wait;
frozenAt = now.value;
command.(\setGrainParam, 0, \freeze, 1.0);
h.awaitSync;
ok = phaseMoves.(rings[\phaseBuses][0]).not;
timecode.set(\voiceOn, 0);          // the voice's bus falls silent
0.3.wait;
readings = timeReads.(0, 1.0);
check.(ok and: { state[\frozen][0] } and: { state[\mode][0] == \hold } and: { readings[4] > 0.8 }
    and: { readings[2] <= (frozenAt + periodSlack) } and: { readings[3] >= (frozenAt - 1.0) }
    and: { (readings[2] - readings[3]) < 0.15 },
    "freeze: a frozen synth voice keeps sounding after its voice synth falls silent (writer paused %, % s of grains, reads % to % s, frozen at % s)".format(
        ok, readings[4].round(0.01), readings[3].round(0.001), readings[2].round(0.001), frozenAt.round(0.001)));
// At bufScan 1 the read point travels one ring per second. The probe hears
// the actual 50 ms grains at 10 Hz and retains its measurements until read.
{
    var synth = grainOf.(0), group = Group.head(probeGroup), bus = Bus.control(server, 6);
    var seconds = 3.35, ring = engine.ringSeconds, count, elapsed, jumps, distance, worstError, longestGap, expected;
    synth.set(\out, readOut.index);
    command.(\setGrainParam, 0, \grainSize, 0.05);
    command.(\setGrainParam, 0, \bufScan, 1.0);
    #count, elapsed, jumps, distance, worstError, longestGap = h.measureWindows(seconds, 1, group, { [bus] }, { arg onEnd;
        onEnd.value(Synth(\strataCheckFreezeScan, [\in, readOut, \out, bus, \ringSeconds, ring, \seconds, seconds], group));
    }, { bus.free })[0];
    command.(\setGrainParam, 0, \bufScan, 0.0);
    command.(\setGrainParam, 0, \grainSize, 0.1);
    synth.set(\out, engine.voicePathBus(0, engine.grainSource[0]).index);
    check.(getControl.(synth, \out) == engine.voicePathBus(0, engine.grainSource[0]).index,
        "freeze: the grain synth's out is restored to its own path (voice 0)");
    expected = elapsed * ring; // bufScan 1 is one ring per server second
    check.((count >= 30) and: { elapsed >= 3 } and: { longestGap < 0.11 }
        and: { jumps.inclusivelyBetween(elapsed.floor, elapsed.ceil) }
        and: { (distance - expected).abs < 0.04 } and: { worstError < 0.015 },
        "freeze: bufScan moves the read point back through a frozen ring and passes the seam once per 4 s of travel (% steps in % server seconds, % seam jumps, % s of travel, expected %, worst step error % s, longest grain interval % s)".format(
            count.asInteger, elapsed.round(0.001), jumps.asInteger, distance.round(0.001), expected.round(0.001),
            worstError.round(0.001), longestGap.round(0.001)));
}.value;
// unfreeze: the writer resumes and the grains read just behind the head again
timecode.set(\voiceOn, 1);
command.(\setGrainParam, 0, \freeze, 0.0);
h.awaitSync; 0.3.wait;
ok = phaseMoves.(rings[\phaseBuses][0]);
readings = timeReads.(0, 0.5);
check.(ok and: { state[\frozen][0].not } and: { readings[4] > 0.3 } and: { readings[1] >= (margin - 0.0005) }
    and: { readings[0] < 0.02 },
    "freeze: unfreeze resumes the live ring (writer moving %, lookback % to % s)".format(
        ok, readings[1].round(0.0001), readings[0].round(0.0001)));

// ---- Spectral asked for on the standard tier holds ----
command.(\setGrainParam, 0, \freezeMode, 1.0);
command.(\setGrainParam, 0, \freeze, 1.0);
h.awaitSync;
writerNodes = h.synthTree(engine.voiceGroup).select({ arg node;
    [\strataRingWrite, \strataRingWriteSpectral].includes(node.def) });
ok = phaseMoves.(rings[\phaseBuses][0]).not;
check.((engine.tier == \standard) and: { state[\mode][0] == \hold } and: { ok }
    and: { writerNodes.every({ arg node; node.def == \strataRingWrite }) }
    and: { writerNodes.size == (engine.numVoices + 1) },
    "freeze: spectral on standard acts as hold (mode %, writer paused %, writers %)".format(
        state[\mode][0], ok, writerNodes.collect(_.def)));
command.(\setGrainParam, 0, \freeze, 0.0);
command.(\setGrainParam, 0, \freezeMode, 0.0);

// ---- A source switch unfreezes ----
command.(\setGrainParam, 0, \freeze, 1.0);
command.(\setGrainSource, 0, 2);
h.awaitSync;
check.(state[\frozen][0].not and: { engine.grainControls[0][\freeze] == 0 } and: { phaseMoves.(rings[\phaseBuses][0]) }
    and: { getControl.(grainOf.(0), \freeze) == 0 },
    "freeze: a source switch unfreezes (the writer runs, the new grain synth starts at freeze 0)");
command.(\voiceOff, 0);
command.(\setGrainSource, 0, 0);

// ---- An input voice: the 4 s at its read point, copied into its copy ring ----
// voice 4 on the input ring at history 2; no reader of its copy ring, so
// the copy runs at once. Its own ring holds what its bus carried: silence
// (it was silent all through the checks above; an input voice's stage
// writes its mirror later in the block than the writer reads)
startTimecodeVoice.(3, engine.inputSource, 0.1, 10.0, 1.0);
command.(\setGrainParam, 3, \history, 2.0);
0.5.wait;
live = grainOf.(3);
writerBefore = engine.ringWriterFor(3);
frozenAt = now.value;
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 0.3);
h.awaitSync;
check.(ok and: { getControl.(live, \bufL) == copyRing.(3)[0].bufnum } and: { getControl.(live, \history) == 0 }
    and: { getControl.(live, \phaseBus) == copyRing.(3)[2].index },
    "freeze: with no reader of its copy ring an input voice's copy runs at once and its grain synth reads it at history 0");
// the copy never touches the voice's own ring or its writer: the writer
// is the node it was, a strataRingWrite of the voice bus, running, and
// the ring still holds silence (no sample of the timecode, whose right
// channel is 1)
writerNodes = h.synthTree(engine.voiceGroup).select({ arg node; node.id == writerBefore.nodeID });
readings = [engine.ringWriterFor(3) === writerBefore, writerNodes.size == 1
    and: { writerNodes[0].def == \strataRingWrite } and: { writerNodes[0].controls[\in] == engine.granBuses[3].index },
    phaseMoves.(rings[\phaseBuses][3]), ringPeak.(rings[\voiceR][3]), ringPeak.(copyRing.(3)[1])];
check.(readings[0] and: { readings[1] } and: { readings[2] } and: { readings[3] < 1e-6 } and: { readings[4] > 0.9 }
    and: { getControl.(live, \bufL) == copyRing.(3)[0].bufnum },
    "freeze: an input freeze leaves the voice's ring and its writer alone (the same writer %, of the voice bus %, running %; voice ring peak %, copy ring peak %)".format(
        *readings.collect({ arg value; if (value.isNumber) { value.round(0.0001) } { value } })));
timecode.set(\inputOn, 0);          // the input falls silent
0.3.wait;
readings = timeReads.(3, 1.0);
check.((readings[4] > 0.8) and: { readings[2] <= (frozenAt - 2.0 + 0.05) } and: { readings[3] >= (frozenAt - 2.0 - 0.75) }
    and: { (readings[2] - readings[3]) < 0.15 },
    "freeze: input hold keeps the audio at the read point (history 2 s holds the tone from 2 s back: reads % to % s, frozen at % s)".format(
        readings[3].round(0.001), readings[2].round(0.001), frozenAt.round(0.001)));
// history is 0 inside the copy: a change is kept for the unfreeze
command.(\setGrainParam, 3, \history, 3.0); h.awaitSync;
check.((getControl.(live, \history) == 0) and: { engine.grainControls[3][\history] == 3 },
    "freeze: history stays 0 inside the frozen copy (and is kept)");
command.(\setGrainParam, 3, \history, 2.0);
// the live grain synth reads the copy ring while frozen, and for 0.5 s
// after it is set back to the input ring. The unfreeze sets it back and
// sends its freeze 0 in one bundle, so both land in one block
timecode.set(\inputOn, 1);
ok = engine.copyRingReaders(3).includes(live);
kept = sentDuring.({ command.(\setGrainParam, 3, \freeze, 0.0) });
h.awaitSync;
check.(inOneBundle.(kept, live.nodeID, 0),
    "freeze: an unfreeze sends the grain synth's re-point to the input ring and its freeze 0 in one bundle (packets sent: %)".format(kept));
0.2.wait;
readings = [engine.copyRingReaders(3).includes(live), getControl.(live, \bufL) == inputRing[0].bufnum,
    getControl.(live, \history)];
0.5.wait;
check.(ok and: { readings[0] } and: { readings[1] } and: { readings[2] == 2 }
    and: { engine.copyRingReaders(3).includes(live).not } and: { engine.ringReaders[live] == 3 },
    "freeze: the live input grain synth is a reader of the copy ring while frozen and for 0.5 s after unfreeze (frozen %, 0.2 s after %, back on the input ring %, history %)".format(
        ok, readings[0], readings[1], readings[2]));

// ---- A frozen input voice's grain synth reads the copy, however it starts ----
// (no freeze resend after voiceOn: what a grain synth reads is the engine's
// own answer, not Lua's)
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 0.3);
h.awaitSync;
// re-gated inside its release: the same node
command.(\voiceOff, 3);
startInput.(3); h.awaitSync;
check.(ok and: { grainOf.(3) === live } and: { getControl.(live, \history) == 0 }
    and: { getControl.(live, \bufL) == copyRing.(3)[0].bufnum },
    "freeze: a re-gated grain synth of a frozen input voice keeps reading the copy at history 0 (history %)".format(
        getControl.(live, \history)));
// a new grain synth once the old one has freed
command.(\voiceOff, 3);
ok = h.waitFor({ live.isPlaying.not }, engine.grainRelease + 1);
startInput.(3); h.awaitSync;
live = grainOf.(3);
check.(ok and: { readsCopy.(3, live) },
    "freeze: a frozen input voice's new grain synth reads the copy (bufL is the copy ring's %)".format(
        getControl.(live, \bufL) == copyRing.(3)[0].bufnum));
// restarted by a late gate (its release ended as the gate came)
old = live;
ok = restartGrain.(3);
live = grainOf.(3);
check.(ok and: { live !== old } and: { readsCopy.(3, live) },
    "freeze: a grain synth restarted by a late gate on a frozen input voice reads the copy (bufL is the copy ring's %)".format(
        getControl.(live, \bufL) == copyRing.(3)[0].bufnum));
// an unfreeze reaches the restarted reader
command.(\setGrainParam, 3, \freeze, 0.0); h.awaitSync;
check.((getControl.(live, \bufL) == inputRing[0].bufnum) and: { getControl.(live, \history) == 2 },
    "freeze: an unfreeze reaches a restarted reader (back on the input ring at history %)".format(getControl.(live, \history)));
0.6.wait;   // past freezeLeaveSeconds: the next freeze finds no reader

// ---- The fade before a copy ----
// Only an input grain synth reads a copy ring (a releasing synth-source
// grain synth reads its voice's own ring), so a copy waits only for a
// reader of the copy: a refreeze within freezeLeaveSeconds of an unfreeze,
// whose live grain synth's grains may still read the old copy. With
// bufferFadeWait 1 s, so the readings inside the wait have about 0.9 s to
// spare (#506)
engine.bufferFadeWait = 1.0;
// a refreeze inside that window: the live synth fades, the copy waits
command.(\setGrainParam, 3, \freeze, 1.0);
h.waitFor({ state[\copied][3] }, 0.3);
0.2.wait;
command.(\setGrainParam, 3, \freeze, 0.0);
0.1.wait;
command.(\setGrainParam, 3, \freeze, 1.0); h.awaitSync;
0.05.wait;
readings = [getControl.(live, \ringLevel), getControl.(live, \bufL) == inputRing[0].bufnum];
0.15.wait;
readings = readings ++ [getControl.(live, \bufL) == inputRing[0].bufnum];
ok = h.waitFor({ state[\copied][3] }, 2);
h.awaitSync;
check.(ok and: { readings[0] == 0 } and: { readings[1] } and: { readings[2] } and: { getControl.(live, \bufL) == copyRing.(3)[0].bufnum }
    and: { getControl.(live, \ringLevel) == 1 },
    "freeze: a refreeze inside that window fades before copying (ringLevel %, input ring at 0.05 s % and 0.2 s %, then the copy at ringLevel 1)".format(
        readings[0], readings[1], readings[2]));
command.(\setGrainParam, 3, \freeze, 0.0);

// a switch from the synth to the input leaves the synth-source grain synth
// releasing, a reader of the voice's own ring and none of the copy ring:
// a freeze then lands at once (no wait, though bufferFadeWait is 1 s) and
// never fades it. (First past freezeLeaveSeconds: the input grain synth
// just set back, releasing after the voiceOff, no longer counts as a
// reader of the copy)
0.6.wait;
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);
startTimecodeVoice.(3, 0, 0.1, 10.0, 1.0);
0.3.wait;
command.(\setGrainSource, 3, engine.inputSource); h.awaitSync;
fading = fadingRingReader.(3);
live = grainOf.(3);
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 0.3);
h.awaitSync;
readings = [ok, fading.notNil and: { getControl.(fading, \ringLevel) == 1 }, getControl.(live, \bufL) == copyRing.(3)[0].bufnum,
    state[\faded][3].isEmpty];
check.(readings.every({ arg value; value == true }),
    "freeze: a switch from the synth to the input leaves no reader of the copy ring: the copy lands at once and the releasing synth-source grain synth keeps ringLevel 1 (copied within 0.3 s, ringLevel 1, on the copy, nothing faded: %)".format(
        readings));
command.(\setGrainParam, 3, \freeze, 0.0);

// an unfreeze inside the copy's wait wins: no copy, the reader back at
// ringLevel 1. The wait is a refreeze's (above); the copy ring's right
// channel is zeroed first (the timecode's right channel is 1)
0.6.wait;   // past freezeLeaveSeconds: the first freeze finds no reader
command.(\setGrainParam, 3, \freeze, 1.0);
h.waitFor({ state[\copied][3] }, 0.3);
command.(\setGrainParam, 3, \freeze, 0.0);
copyRing.(3)[1].zero; h.awaitSync;
command.(\setGrainParam, 3, \freeze, 1.0); h.awaitSync;
0.1.wait;
readings = [state[\faded][3].notEmpty, state[\copied][3].not];
command.(\setGrainParam, 3, \freeze, 0.0); h.awaitSync;
1.2.wait;
readings = readings ++ [0, 0.25, 0.5, 0.75, 0.999].collect({ arg fraction;
    h.bufferSample(copyRing.(3)[1], (fraction * (copyRing.(3)[1].numFrames - 1)).asInteger) });
check.((getControl.(live, \bufL) == inputRing[0].bufnum) and: { state[\copied][3].not } and: { readings[0] } and: { readings[1] }
    and: { readings.drop(2).every({ arg value; value != 1 }) } and: { getControl.(live, \ringLevel) == 1 },
    "freeze: an unfreeze inside the copy's wait wins (waiting % %; no copy: the copy ring reads %; the reader back at ringLevel 1)".format(
        readings[0], readings[1], readings.drop(2).round(0.001)));
// a grain synth restarted inside the copy's wait reads the input ring at
// the voice's history, then the copy once it is in
command.(\setGrainParam, 3, \freeze, 1.0);
h.waitFor({ state[\copied][3] }, 2);
command.(\setGrainParam, 3, \freeze, 0.0);
command.(\setGrainParam, 3, \freeze, 1.0); h.awaitSync;
0.05.wait;
ok = restartGrain.(3);
live = grainOf.(3);
readings = [state[\faded][3].notEmpty, state[\copied][3].not, getControl.(live, \bufL) == inputRing[0].bufnum, getControl.(live, \history)];
h.waitFor({ state[\copied][3] }, 2);
h.awaitSync;
check.(ok and: { readings[0] } and: { readings[1] } and: { readings[2] } and: { readings[3] == 2 }
    and: { getControl.(live, \bufL) == copyRing.(3)[0].bufnum } and: { getControl.(live, \history) == 0 },
    "freeze: a restart inside a copy's wait reads the input ring, then the copy (waiting %, not copied %, input ring %, history %)".format(
        readings[0], readings[1], readings[2], readings[3]));
command.(\setGrainParam, 3, \freeze, 0.0);
// a voiceOff inside the copy's wait: the copy lands while the voice is
// stopped (no live grain synth to point at it), and a voiceOn inside the
// release re-gates the same grain synth onto the copy, with no freeze
// resend; the unfreeze sets it back
command.(\setGrainParam, 3, \freeze, 1.0);
h.waitFor({ state[\copied][3] }, 2);
command.(\setGrainParam, 3, \freeze, 0.0);
old = grainOf.(3);
command.(\setGrainParam, 3, \freeze, 1.0); h.awaitSync;
// the case needs the voiceOff inside the copy's wait: on a slow machine the
// copy can land before it, so the unfreeze and refreeze are redone (up to
// three tries, #569) when the copy is already in; the refreeze must follow
// the unfreeze at once, as the readers it fades are the copy's, which leave
// after freezeLeaveSeconds. The redo leaves out the server.sync between the
// unfreeze and the refreeze on purpose: the sync follows the refreeze.
attempt = 1;
while { (state[\faded][3].isEmpty or: { state[\copied][3] }) and: { attempt < 3 } } {
    command.(\setGrainParam, 3, \freeze, 0.0);
    command.(\setGrainParam, 3, \freeze, 1.0); h.awaitSync;
    attempt = attempt + 1;
};
precondition = state[\faded][3].notEmpty and: { state[\copied][3].not };
command.(\voiceOff, 3); h.awaitSync;
readings = [state[\faded][3].notEmpty, state[\copied][3].not];
ok = h.waitFor({ state[\copied][3] }, 2);
startInput.(3); h.awaitSync;
live = grainOf.(3);
readings = readings ++ [ok, live === old, getControl.(live, \bufL) == copyRing.(3)[0].bufnum,
    getControl.(live, \history) == 0,
    state[\inputReaders][live].notNil and: { state[\inputReaders][live][\until].isNil }];
command.(\setGrainParam, 3, \freeze, 0.0); h.awaitSync;
readings = readings ++ [getControl.(live, \bufL) == inputRing[0].bufnum, getControl.(live, \history) == 2];
check.(readings.every({ arg value; value == true }),
    "freeze: a grain synth re-gated onto a copy that landed while its voice was stopped is set back by the unfreeze (waiting, not copied, copied, same node, on the copy, history 0, a reader, back on the input ring, history 2: %%)".format(
        readings, if (precondition) { "" } { "; the copy had landed or no reader faded before the voiceOff in all 3 tries, so the case was not set up" }));
engine.bufferFadeWait = savedFadeWait;
command.(\setGrainParam, 3, \history, 0.0);
// a frozen input voice switched to its synth: unfrozen, its writer reads the voice bus again
command.(\setGrainParam, 3, \freeze, 1.0);
h.waitFor({ state[\copied][3] }, 0.3);
command.(\setGrainSource, 3, 0); h.awaitSync;
writerNodes = h.synthTree(engine.voiceGroup).select({ arg node; node.id == engine.synths[engine.ringWriterKeys[3]].nodeID });
check.(state[\frozen][3].not and: { writerNodes.size == 1 } and: { writerNodes[0].controls[\in] == engine.granBuses[3].index }
    and: { phaseMoves.(rings[\phaseBuses][3]) },
    "freeze: a source switch unfreezes an input voice (its writer reads its voice bus and runs)");
command.(\voiceOff, 3);
// a source changed while a frozen input voice was stopped: the grain synth
// voiceOn starts reads the new source and is no reader of the copy
command.(\setGrainSource, 3, engine.inputSource);
startInput.(3);
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 2);
old = grainOf.(3);
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 1);
ok = ok and: { h.waitFor({ old.isPlaying.not }, engine.grainRelease + 1) };
startInput.(3); h.awaitSync;
live = grainOf.(3);
check.(ok and: { live.defName.asSymbol == \strataGrainBuf } and: { state[\inputReaders][live].isNil },
    "freeze: a source changed while a frozen input voice was stopped starts on the new source (%)".format(live.defName));
command.(\setGrainParam, 3, \freeze, 0.0);
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);
// the source changed to the synth while a frozen input voice was stopped: the
// new synth-source grain synth is never counted a reader of the input copy
// (it would read the live input after the unfreeze), once the old grain synth
// has freed and once inside its release
command.(\setGrainSource, 3, engine.inputSource);
startInput.(3);
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 2);
old = grainOf.(3);
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);
ok = ok and: { h.waitFor({ old.isPlaying.not }, engine.grainRelease + 1) };
startInput.(3); h.awaitSync;
live = grainOf.(3);
readings = [ok, live.defName.asSymbol == \strataGrainRing, state[\inputReaders][live].isNil,
    getControl.(live, \bufL) == voiceRing.(3)[0].bufnum, getControl.(live, \history) == 0,
    state[\frozen][3], phaseMoves.(rings[\phaseBuses][3])];
command.(\setGrainParam, 3, \freeze, 0.0); h.awaitSync;
readings = readings ++ [getControl.(live, \bufL) == voiceRing.(3)[0].bufnum, state[\frozen][3].not,
    phaseMoves.(rings[\phaseBuses][3])];
check.(readings.every({ arg value; value == true }),
    "freeze: a synth source started after the old grain synth freed is no reader of the input copy (freed, ring def, no reader, own ring, history 0, still frozen on the input, its writer running: an input freeze never pauses it; after freeze 0: own ring, unfrozen, writer runs: %)".format(readings));
command.(\voiceOff, 3);
command.(\setGrainSource, 3, engine.inputSource);
startInput.(3);
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 2);
old = grainOf.(3);
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);
startInput.(3); h.awaitSync;
live = grainOf.(3);
readings = [ok, live !== old, live.defName.asSymbol == \strataGrainRing, state[\inputReaders][live].isNil,
    getControl.(live, \bufL) == voiceRing.(3)[0].bufnum];
command.(\setGrainParam, 3, \freeze, 0.0); h.awaitSync;
readings = readings ++ [getControl.(live, \bufL) == voiceRing.(3)[0].bufnum,
    old.isPlaying.not or: { getControl.(old, \bufL) == inputRing[0].bufnum }];
check.(readings.every({ arg value; value == true }),
    "freeze: a synth source started inside the old grain synth's release is no reader of the input copy (copied, new node, ring def, no reader, own ring; after freeze 0: own ring, the old one set back: %)".format(readings));
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);
// inputReaders forgets a reader that frees: a frozen input voice stopped
// and started three times (Lua resending freeze after each voiceOn) counts
// only its live grain synth
command.(\setGrainSource, 3, engine.inputSource);
startInput.(3);
command.(\setGrainParam, 3, \freeze, 1.0);
ok = h.waitFor({ state[\copied][3] }, 2);
3.do({
    old = grainOf.(3);
    command.(\voiceOff, 3);
    ok = ok and: { h.waitFor({ old.isPlaying.not }, engine.grainRelease + 1) };
    startInput.(3);
    command.(\setGrainParam, 3, \freeze, 1.0);
});
h.awaitSync;
check.(ok and: { state[\inputReaders].size == 1 } and: { state[\inputReaders].keys.asArray[0] === grainOf.(3) },
    "freeze: inputReaders forgets a reader that frees (% entries, % of them freed)".format(
        state[\inputReaders].size, state[\inputReaders].keys.count({ arg synth; synth.isPlaying.not })));
command.(\setGrainParam, 3, \freeze, 0.0);
command.(\voiceOff, 3);
command.(\setGrainSource, 3, 0);

// ---- A buffer voice: the scan stops, spread still moves ----
// slot 6 holds a 1 s ramp (left 0 -> 1, right 1), so a grain's read is its
// position in the slot
rampPath = h.tempDir +/+ "freeze-ramp.wav";
rampFile = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16").numChannels_(2).sampleRate_(sampleRate.asInteger);
rampFile.openWrite(rampPath);
rampFile.writeData(h.stereoOf(h.rampSignal(sampleRate.asInteger) / sampleRate, h.repeating(sampleRate.asInteger, [1.0])));
rampFile.close;
command.(\loadBuffer, 5, rampPath, 0);
h.waitFor({ engine.bufferFrames[5] > 0 }, 3);
startTimecodeVoice.(1, 6, 0.05, 20.0, 1.0);
command.(\setGrainParam, 1, \bufScan, 0.5);
0.3.wait;
readings = [timeReads.(1, 0.5)];
command.(\setGrainParam, 1, \freeze, 1.0);
0.2.wait;
readings = readings ++ [timeReads.(1, 0.5)];
command.(\setGrainParam, 1, \posSpread, 0.5);
0.2.wait;
readings = readings ++ [timeReads.(1, 0.5)];
readings = readings.collect({ arg reads; reads[2] - reads[3] });
check.((readings[0] > 0.2) and: { readings[1] < 0.08 } and: { readings[2] > 0.2 },
    "freeze: buffer hold stops the scan while spread still moves (read spans scanning, frozen, frozen with spread: %)".format(
        readings.round(0.001)));
command.(\setGrainParam, 1, \freeze, 0.0);
command.(\setGrainParam, 1, \bufScan, 0.0);
command.(\voiceOff, 1);
command.(\setGrainSource, 1, 0);

timecode.free;
h.stopAllVoices;
engine.numVoices.do({ arg voice; command.(\setGrainParam, voice, \freeze, 0.0); command.(\setGrainParam, voice, \freezeMode, 0.0) });
h.awaitSync;

// ---- A ring head read that times out frees its responder (#1014) ----
// The server's reply to a head read of the input ring's phase bus is held
// in sclang (holdHead, outrings.scd's method, #998): the filter that
// stands in for the default OSC dispatcher keeps the first /c_set of that
// bus and lets it go only when the hold ends, so the read gives up at its
// timeout whatever the machine's speed (the check's 0.1 s through
// headReadSeconds_, put back after). Counted before the hold ends (the
// held reply would free a responder still waiting for it): no /c_set
// responder of that bus is left registered, and no timer of the read
holdHead = { arg index, body;
    var dispatcher = OSCFunc.defaultDispatcher, held, filter, keeper;
    // a responder of its own keeps the dispatcher registered while the
    // filter stands in for it (one left with none unregisters itself)
    keeper = OSCFunc({}, '/strataCheckHoldHead', server.addr);
    filter = { arg msg, time, addr, recvPort;
        if (held.isNil and: { msg[0] == '/c_set' } and: { msg[1] == index } and: { addr == server.addr }) {
            held = [msg, time, addr, recvPort]
        } { dispatcher.value(msg, time, addr, recvPort) }
    };
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect { body.value } {
        thisProcess.replaceOSCRecvFunc(filter, dispatcher);
        held !? { dispatcher.value(*held) };
        keeper.free;
    };
};
headResponders = { arg index;
    AbstractResponderFunc.allFuncProxies.values.flat.count({ arg each;
        each.isKindOf(OSCFunc) and: { each.path == '/c_set' } and: { each.argTemplate == [index] } })
};
readings = [headResponders.(inputRing[2].index)];
engine.tryPerform(\headReadSeconds_, 0.1);
holdHead.(inputRing[2].index, {
    var readAt = Main.elapsedTime;
    readings = readings ++ [engine.areaCall(\ringHeadFrame, inputRing[2])];
    readAt = Main.elapsedTime - readAt;
    readings = readings ++ [headResponders.(inputRing[2].index), state[\headTimers] !? { arg timers; timers.size }, readAt];
});
engine.tryPerform(\headReadSeconds_, nil);
h.awaitSync;
readings = readings ++ [headResponders.(inputRing[2].index), engine.tryPerform(\headReadSeconds)];
// (the read gave up at the check's timeout: a loose bound, 0.6 s, well
// clear of the scheduling and well short of the 1 s default)
check.((readings[0] == 0) and: { readings[1].isNil } and: { readings[2] == 0 } and: { readings[3] == 0 } and: { readings[4] < 0.6 }
    and: { readings[5] == 0 } and: { readings[6] == 1 },
    "freeze: a ring head read whose reply is held past its timeout gives up and frees its responder and its timer (#1014: /c_set responders on the bus before %, the read's answer %, responders once it gave up %, timers %, given up after % s (the check's timeout 0.1), responders after the hold %, the timeout put back to % s)".format(
        readings[0], readings[1], readings[2], readings[3], readings[4].round(0.001), readings[5], readings[6]));
// A read answered: its timer is stopped at the reply, never left to run
// out its time. The reply is held until the read is in flight (its timer
// in \headTimers, waiting), then let go when the hold ends; the read
// answers at once
{
    var timers, answer, done = false;
    holdHead.(inputRing[2].index, {
        fork({ answer = engine.areaCall(\ringHeadFrame, inputRing[2]); done = true }, SystemClock);
        h.waitFor({ (state[\headTimers] ? []).notEmpty }, 0.5);
        timers = (state[\headTimers] ? []).asArray;
    });
    h.waitFor({ done }, 2);
    timers = [timers.size, timers.collect(_.isPlaying), answer.notNil, done, state[\headTimers] !? { arg each; each.size }];
    check.((timers[0] == 1) and: { timers[1] == [false] } and: { timers[2] } and: { timers[3] } and: { timers[4] == 0 },
        "freeze: a ring head read answered stops its timer at the reply (timers in flight %, waiting after the reply %, answered %, done %, timers left %)".format(
            *timers));
}.value;

// ---- Spectral writers (a high engine) ----
root = h.tempDir +/+ "freeze-high/";
write = { arg path, text; File.use(path, "w", { arg file; file.write(text) }) };
File.mkdir(root);
write.(root +/+ "performance.data", "performance high\nbuffer_seconds 60\n");
write.(root +/+ "model", "Raspberry Pi 4 Model B Rev 1.4");
write.(root +/+ "meminfo", "MemTotal:        8000000 kB\nMemFree:         6000000 kB\nMemAvailable:    7000000 kB\n");
other = h.startEngine((settingsDir: root, modelPath: root +/+ "model", meminfoPath: root +/+ "meminfo"));
otherCommand = { arg name ... args; h.commandTo(other, name, *args) };
high = other.tier == \high;
// the spectral writer's def is added by a high engine only (so not in the
// runner's allDefs, which the structure area checks on the standard engine)
check.(high and: { SynthDescLib.global.at(\strataRingWriteSpectral).notNil }
    and: { SynthDescLib.global.at(\strataRingWriteSpectral).controlNames.collect(_.asSymbol) == [\in, \bufL, \bufR, \phaseOut, \resume, \fftL, \fftR] }
    and: { other.areaState[\freeze][\spectralBuffers].size == other.numVoices }
    and: { other.areaState[\freeze][\spectralBuffers].flat.every({ arg buffer; buffer.numFrames == other.spectralFrames }) },
    "freeze: a high engine adds strataRingWriteSpectral, with strataRingWrite's controls and a voice's FFT pair (fftL, fftR)");
check.(engine.areaState[\freeze][\spectralBuffers] == [],
    "freeze: a standard engine allocates no spectral FFT buffers");
writerNodes = {
    h.synthTree(other.voiceGroup).select({ arg node; [\strataRingWrite, \strataRingWriteSpectral].includes(node.def) })
};
otherCommand.(\voiceOn, 0, 220.0, 0.2, 0.0, 0.1, 10.0, 1.0);
otherCommand.(\setGrainParam, 0, \freezeMode, 1.0);
h.awaitSync;
toggles = 20.collect({ arg index;
    var frozen = index.even, nodes, spectral, key = other.ringWriterKeys[0];
    otherCommand.(\setGrainParam, 0, \freeze, if (frozen) { 1.0 } { 0.0 });
    h.awaitSync; 0.05.wait;
    nodes = writerNodes.value;
    spectral = nodes.select({ arg node; node.def == \strataRingWriteSpectral });
    (nodes.size == (other.numVoices + 1)) and: { spectral.size == if (frozen) { 1 } { 0 } }
        and: { nodes.any({ arg node; node.id == other.synths[key].nodeID }) }
        and: { frozen.not or: { spectral[0].id == other.synths[key].nodeID } }
        and: { frozen.not or: { spectral[0].controls[\in] == other.granBuses[0].index } }
        and: { phaseMoves.(other.areaState[\rings][\phaseBuses][0]) }
});
check.(high and: { toggles.every(_.value) } and: { other.areaState[\freeze][\frozen][0].not },
    "freeze: spectral writer replacement leaves one writer per voice (high %, 20 toggles: %)".format(high, toggles));
// #1000: scsynth's Node_SetRun pauses a node that has not had its first
// block by setting Graph_NullFirstCalc (its constructors run at that
// block), but a second pause there sets Node_NullCalc, so the constructors
// never run and a later run calculates units never constructed (scsynth
// crashed, 3.14.1 and 3.13 alike); a run there is ignored (the writer stays
// paused). The smallest burst that crashed it, sent without a yield (one
// block) from a settled spectral freeze of voice 1 (engine voice 0): the mode
// to hold (the writer's replace and the new writer's pause), an unfreeze
// (its run), a hold freeze (a second pause) and an unfreeze (its run). Judged
// by what the engine sent: each writer the burst makes gets one /n_run at
// most, in its /s_new's packet; and by the test's own record (the voice
// unfrozen at the end): the voice's one writer, a plain one, writes. The
// burst never yields, so no /n_go comes in the middle of it and every writer
// it touches is one still waiting for its first block (the replace path): a
// writer that has started and is then paused or run inside a burst is the
// issue's reproducer's case (4000 draws with a sync every 10 commands, run on
// the fixed engine for #1000 three times on 3.14.1 and three on 3.13, not in
// this area: it takes about 19 s, more than the check's room for #1000)
otherCommand.(\setGrainParam, 0, \freeze, 1.0);
h.awaitSync; 0.1.wait;
precondition = other.spectralHoldsVoice(0);
kept = sentDuring.({
    otherCommand.(\setGrainParam, 0, \freezeMode, 0.0);
    otherCommand.(\setGrainParam, 0, \freeze, 0.0);
    otherCommand.(\setGrainParam, 0, \freeze, 1.0);
    otherCommand.(\setGrainParam, 0, \freeze, 0.0);
});
h.awaitSync; 0.1.wait;
readings = (
    // [node, its /s_new's packet index, the packet index of each /n_run to it]
    runs: { var made = IdentityDictionary.new, runs = IdentityDictionary.new;
        kept.do({ arg packet, index;
            packet.do({ arg msg;
                var name = msg[0].asString;
                if (["9", "/s_new", "s_new"].includesEqual(name)) { made[msg[2]] = index };
                if (["12", "/n_run", "n_run"].includesEqual(name)) { runs[msg[1]] = (runs[msg[1]] ? []) ++ [index] };
            });
        });
        made.keys.asArray.sort.collect({ arg node; [node, made[node], runs[node] ? []] })
    }.value,
    nodes: writerNodes.value
);
ok = readings[\runs].notEmpty and: { readings[\runs].every({ arg each; (each[2].size <= 1) and: { each[2].every({ arg index; index == each[1] }) } }) };
check.(high and: { precondition } and: { ok } and: { other.areaState[\freeze][\frozen][0].not }
    and: { readings[\nodes].size == (other.numVoices + 1) }
    and: { readings[\nodes].every({ arg node; node.def == \strataRingWrite }) }
    and: { other.ringWriterFor(0).defName.asSymbol == \strataRingWrite }
    and: { phaseMoves.(other.areaState[\rings][\phaseBuses][0]) },
    "freeze: a burst of freezeMode and freeze changes in one block from a spectral freeze sends each new writer one /n_run at most, in its /s_new's packet, and leaves the unfrozen voice's one plain writer writing (#1000: spectral before %, [writer, its packet, its runs' packets] %, writers %)".format(
        precondition, readings[\runs], readings[\nodes].collect({ arg node; [node.id, node.def] })));
otherCommand.(\setGrainParam, 0, \freezeMode, 1.0);
h.awaitSync;
// #801: a writer that replaces another goes on from the write head. A
// writer reports on its phase bus the frame it writes at the start of each
// block. On SuperCollider 3.13 a replaced writer used to start at frame 0
// (its Phasor never saw the reset to the phase bus on its first sample):
// at a spectral freeze the frozen grains, grainMaxSeconds behind the head,
// then read the ring's end, silence where the voice had not played, for
// about half a second, and an unfreeze from spectral left a seam. Voice 6:
// a steady tone on its bus (its voice synth played elsewhere), its grains
// through the rectangular envelope, the tone started 0.8 s before the
// freeze with the head between a quarter and 0.4 of the ring (the ring's
// end then holds only the silence written before the tone). The step
// probe, in processGroup (after every writer), reads the voice's phase bus
// each block: every step from one block to the next (wrapped at the ring's
// frames) must be exactly headStepFrames, one block, across a spectral
// freeze and its unfreeze (a replaced writer that started at its phase bus
// itself, not a block on, would read 0 there; 3.13's jump to frame 0 reads
// the rest of the ring). Over a hold's run 0 and 1 the steps are 0 while
// paused and one block while running, nothing else (the writer is never
// replaced); over the voice's start, one block throughout. The gap: the
// synth path's longest silence over the second after the freeze
steps = { var values = h.readBus(stepBus); (min: values[0], max: values[1], other: values[2], still: values[3]) };
stepBus = Bus.control(server, 4);
// the voice's ring writer now: [its node, its def] (#833: the step check
// holds only while the writers it reads were replaced inside its window)
writerNow = { var writer = other.synths[other.ringWriterKeys[6]]; [writer.nodeID, writer.defName.asSymbol] };
stepProbe = Synth(\strataCheckFreezeHeadStep, [\in, other.areaState[\rings][\phaseBuses][6], \out, stepBus,
    \frames, other.ringBuffersFor(6, 0)[0].numFrames, \block, headStepFrames], other.processGroup, \addToHead);
gapBus = Bus.control(server, 1);
otherCommand.(\setGrainParam, 6, \freezeMode, 1.0);
h.waitFor({ var head = h.readBusValue(other.areaState[\rings][\phaseBuses][6]), frames = other.ringBuffersFor(6, 0)[0].numFrames;
    (head > (frames * 0.25)) and: { head < (frames * 0.4) } }, 5);
stepProbe.set(\t_reset, 1);
h.awaitSync; 0.05.wait;
tone = Synth(\strataCheckSine, [\out, other.granBuses[6], \freq, 440], other.voiceGroup, \addToHead);
otherCommand.(\voiceOn, 6, 220.0, 0.2, 0.0, 0.1, 10.0, 1.0);
h.awaitSync;
other.synths[other.voiceKey(6)].set(\out, quietBus.index);
[\posSpread, \panSpread].do({ arg control; otherCommand.(\setGrainParam, 6, control, 0.0) });
other.synths[other.grainKey(6)].set(\envBuf, rectEnv.bufnum);
gapProbe = Synth(\strataCheckFreezeGap, [\in, other.voicePathBus(6, 0), \out, gapBus],
    other.synths[other.voiceMixKey(6)], \addBefore);
h.awaitSync;
0.8.wait;
readings = steps.value;
check.((readings[\min] == headStepFrames) and: { readings[\max] == headStepFrames } and: { readings[\other] == 0 },
    "freeze: a voice's start leaves its writer's head stepping exactly % frames a block (steps % to %)".format(
        headStepFrames, readings[\min], readings[\max]));
stepProbe.set(\t_reset, 1);
gapProbe.set(\t_reset, 1);
h.awaitSync; 0.05.wait;
writers = [writerNow.value];
otherCommand.(\setGrainParam, 6, \freeze, 1.0);
1.0.wait;
writers = writers.add(writerNow.value);
check.(high and: { h.readBusValue(gapBus) <= gapLimitSeconds },
    "freeze: a spectral freeze has no gap: the synth path's longest silence over the second after it is at most % s (#801: % s)".format(
        gapLimitSeconds, h.readBusValue(gapBus).round(0.001)));
otherCommand.(\setGrainParam, 6, \freeze, 0.0);
0.3.wait;
writers = writers.add(writerNow.value);
readings = steps.value;
// both replaces fell inside the probe's window: three writers, one after
// the other, the spectral one between two of the voice bus (#833)
check.(high and: { readings[\min] == headStepFrames } and: { readings[\max] == headStepFrames } and: { readings[\other] == 0 }
    and: { writers.collect(_.first).asSet.size == 3 }
    and: { writers.collect(_.last) == [\strataRingWrite, \strataRingWriteSpectral, \strataRingWrite] },
    "freeze: across a spectral freeze and its unfreeze, both replaces inside the window, the replaced writers' head steps exactly % frames a block (#801, #833: steps % to %, % runs of other steps; writers %)".format(
        headStepFrames, readings[\min], readings[\max], readings[\other], writers));
// a hold's writer, paused (run 0) and run again (run 1), is never replaced:
// the head stands still the whole pause (0.3 s; at least holdStillSeconds
// at once, not one block, #833) and goes on one block a step either side
otherCommand.(\setGrainParam, 6, \freezeMode, 0.0);
stepProbe.set(\t_reset, 1);
h.awaitSync; 0.05.wait;
writers = [writerNow.value];
otherCommand.(\setGrainParam, 6, \freeze, 1.0);
0.3.wait;
writers = writers.add(writerNow.value);
otherCommand.(\setGrainParam, 6, \freeze, 0.0);
0.3.wait;
writers = writers.add(writerNow.value);
readings = steps.value;
check.((readings[\min] == 0) and: { readings[\max] == headStepFrames } and: { readings[\other] == 0 }
    and: { readings[\still] >= holdStillSeconds } and: { readings[\still] < 0.5 }
    and: { writers.every({ arg writer; writer == writers.first }) } and: { writers.first.last == \strataRingWrite },
    "freeze: a hold's paused writer stands still the whole pause and its run goes on from where it stood (steps % to %, % runs of steps neither 0 nor %; still % s at once, at least %; writers %)".format(
        readings[\min], readings[\max], readings[\other], headStepFrames, readings[\still].round(0.001),
        holdStillSeconds, writers));
otherCommand.(\voiceOff, 6);
h.awaitSync;
gapProbe.free; stepProbe.free; tone.free; gapBus.free; stepBus.free;
// spectral on silence (a stopped voice: its bus is silent) writes only the
// dither, far below hearing: no buzz at the hop rate
otherCommand.(\setGrainParam, 4, \freezeMode, 1.0);
otherCommand.(\setGrainParam, 4, \freeze, 1.0);
h.awaitSync; 0.6.wait;
readings = {
    var condition = Condition(false), values;
    other.ringBuffersFor(4, 0)[0].loadToFloatArray(action: { arg array; values = array; condition.test = true; condition.signal });
    h.awaitReply(condition, 10);
    (values ? [1]).abs.maxItem
}.value;
check.((writerNodes.value.count({ arg node; node.def == \strataRingWriteSpectral }) == 1) and: { readings < 0.001 },
    "freeze: a spectral writer frozen on silence writes nothing audible (ring peak %)".format(readings));
otherCommand.(\setGrainParam, 4, \freeze, 0.0);
h.awaitSync;
// #495 with a spectral input freeze: a frozen input voice at amp 0
// switched to its synth keeps its synth path silent (the spectral writer
// of the input writes the copy ring only)
tone = Synth(\strataCheckSine, [\out, other.inputBus, \freq, 440], other.voiceGroup, \addToHead);
standard = meters.(other, 5);
otherCommand.(\setGrainSource, 5, other.inputSource);
otherCommand.(\voiceOn, 5, 100.0, 0.0, 0.0, 0.1, 10.0, 1.0);
otherCommand.(\setGrainParam, 5, \freezeMode, 1.0);
h.awaitSync; 0.2.wait;
otherCommand.(\setGrainParam, 5, \freeze, 1.0);
ok = h.waitFor({ other.areaState[\freeze][\copied][5] }, 0.5);
0.5.wait;   // the spectral writer writes the held input meanwhile
otherCommand.(\setGrainSource, 5, 0);
readings = peaksOver.(standard, 1.0);
check.(ok and: { readings[0] < 1e-4 },
    "freeze: a frozen input voice switched to its synth keeps its synth path silent (spectral, high tier: copied %, synth path peak % over the first second)".format(
        ok, readings[0].round(0.0001)));
otherCommand.(\voiceOff, 5);
h.awaitSync;
tone.free;
[\synthPath, \main].do({ arg key; standard[key].free });
standard[\buses].do(_.free);
// spectral on an input voice: the copy, then a spectral writer of the
// input into the voice's copy ring, a node of its own (copyWriterKeys);
// the voice's own writer still writes its voice bus
otherCommand.(\setGrainSource, 2, other.inputSource);
otherCommand.(\voiceOn, 2, 220.0, 0.2, 0.0, 0.1, 10.0, 1.0);
otherCommand.(\setGrainParam, 2, \freezeMode, 1.0);
h.awaitSync; 0.2.wait;
writerBefore = other.ringWriterFor(2);
otherCommand.(\setGrainParam, 2, \freeze, 1.0);
h.waitFor({ other.areaState[\freeze][\copied][2] }, 0.5);
// the copy writer, a new node (never a replacement), starts at the copy's
// end, its phase bus's 0 (#801): its head, read just after, has gone on no
// further than the wait's step (50 ms), the read and a block
copiedAt = Main.elapsedTime;
copyHead = h.readBusValue(other.copyRingFor(2)[2]);
copiedAt = (Main.elapsedTime - copiedAt + 0.05) * sampleRate;
check.(copyHead.inclusivelyBetween(0, copiedAt + block + (periodSlack * sampleRate)),
    "freeze: a spectral input freeze's copy writer starts at the copy's end (its head % frames after at most % frames)".format(
        copyHead, copiedAt.round));
h.awaitSync;
readings = writerNodes.value;
kept = readings.detect({ arg node; node.id == (other.synths[other.copyWriterKeys[2]] !? { arg synth; synth.nodeID }) });
readings = readings.detect({ arg node; node.id == other.ringWriterFor(2).nodeID });
check.(kept.notNil and: { kept.def == \strataRingWriteSpectral } and: { kept.controls[\in] == other.inputBus.index }
    and: { kept.controls[\bufL] == other.copyRingFor(2)[0].bufnum } and: { kept.controls[\phaseOut] == other.copyRingFor(2)[2].index }
    and: { getControl.(other.synths[other.grainKey(2)], \bufL) == other.copyRingFor(2)[0].bufnum }
    and: { phaseMoves.(other.copyRingFor(2)[2]) }
    and: { other.ringWriterFor(2) === writerBefore } and: { readings.notNil } and: { readings.def == \strataRingWrite }
    and: { readings.controls[\in] == other.granBuses[2].index },
    "freeze: spectral on an input voice writes the held input into its copy ring, which its grain synth reads; the voice's own writer still writes its voice bus (copy writer %, own writer %)".format(
        kept !? { arg node; node.def }, readings !? { arg node; node.def }));
// a mode change while frozen: spectral -> hold pauses the writer instead
// (voice 2's copy writer is the one spectral writer left)
otherCommand.(\setGrainParam, 0, \freeze, 1.0);
otherCommand.(\setGrainParam, 0, \freezeMode, 0.0);
h.awaitSync; 0.05.wait;
check.((other.areaState[\freeze][\mode][0] == \hold) and: { writerNodes.value.count({ arg node; node.def == \strataRingWriteSpectral }) == 1 }
    and: { phaseMoves.(other.areaState[\rings][\phaseBuses][0]).not },
    "freeze: a mode change while frozen freezes again in the new mode");
check.(other.grainControls[0][\freeze] == 1,
    "freeze: a freezeMode change keeps a frozen voice's freeze control (kept %)".format(other.grainControls[0][\freeze]));
// #834: a mode change from spectral to hold sends the writer's replace,
// the type switch that waited for the unfreeze and the hold's pause in one
// packet (as unfreezeWithControl does), so the new writer never writes a
// block into the held ring. Voice 1 (engine voice 0), running on its synth
otherCommand.(\setGrainParam, 0, \freeze, 0.0);
otherCommand.(\setGrainParam, 0, \freezeMode, 1.0);
otherCommand.(\setGrainParam, 0, \freeze, 1.0);
h.awaitSync; 0.05.wait;
otherCommand.(\setVoiceType, 0, 1);
h.awaitSync;
precondition = [other.synths[other.voiceKey(0)].notNil, other.spectralHoldsVoice(0), other.voiceTypeWaits(0)];
attempt = other.voiceDefFor(0);
kept = sentDuring.({ otherCommand.(\setGrainParam, 0, \freezeMode, 0.0) });
h.awaitSync; 0.05.wait;
readings = other.ringWriterFor(0) !? { arg writer; writer.nodeID };
ok = kept.any({ arg packet;
    var command = { arg msg, names; names.includesEqual(msg[0].asString) };
    var started = { arg defName, nodeID; packet.any({ arg msg; command.(msg, ["9", "/s_new", "s_new"])
        and: { msg[1].asSymbol == defName } and: { nodeID.isNil or: { msg[2] == nodeID } } }) };
    started.(\strataRingWrite, readings) and: { started.(attempt, nil) }
        and: { packet.any({ arg msg; command.(msg, ["12", "/n_run", "n_run"]) and: { msg[1] == readings } and: { msg[2] == 0 } }) }
});
check.(precondition.every(_.value) and: { ok } and: { other.areaState[\freeze][\mode][0] == \hold }
    and: { other.voiceTypeWaits(0).not } and: { phaseMoves.(other.areaState[\rings][\phaseBuses][0]).not },
    "freeze: a mode change from spectral to hold sends the writer's replace, the waiting type switch (%) and the pause in one packet (#834: [running, spectral, type waits] %, one packet %, packets %)".format(
        attempt, precondition, ok, kept.collect({ arg packet; packet.collect({ arg msg; msg.keep(3) }) })));
other.numVoices.do({ arg voice; otherCommand.(\setGrainParam, voice, \freeze, 0.0) });
h.awaitSync;
check.(other.synths[other.copyWriterKeys[2]].isNil and: { writerNodes.value.count({ arg node; node.def == \strataRingWriteSpectral }) == 0 }
    and: { writerNodes.value.size == (other.numVoices + 1) },
    "freeze: an unfreeze frees the spectral copy writer (no copyWrite node, one writer per ring)");
// The freeze's kinds (#887): each state of the freeze's table reached by
// commands on the high engine (spectral there), and what the four readers
// of the kind answer in it: [frozenOnInput, spectralHoldsVoice,
// readsInputCopy, frozenSynthVoice]. A copy is caught pending straight
// after its freeze (its routine runs only once the check yields) and held
// once \copied. The stale states are a frozen voice moved to another
// source while stopped (no switch unfreezes it); in them frozenSynthVoice
// is judged apart: a voice frozen on a slot or on its input and moved to
// its synth holds no ring of its own, so it is no frozen synth voice (the
// one answer #887 changes), and neither is a synth freeze moved to a slot
{
    var run = otherCommand, rows = List.new(14), expected, first = other.voiceSourceFirst, answers, record, staleNote;
    var start = { arg voice, source, mode;
        run.(\setGrainSource, voice, source);
        run.(\setGrainParam, voice, \freezeMode, mode);
        run.(\voiceOn, voice, 220.0, 0.2, 0.0, 0.1, 10.0, 1.0);
    };
    var moveStopped = { arg voice, source; run.(\voiceOff, voice); run.(\setGrainSource, voice, source) };
    answers = { arg voice; [other.frozenOnInput(voice), other.spectralHoldsVoice(voice), other.readsInputCopy(voice),
        other.frozenSynthVoice(voice)] };
    record = { arg label, voice;
        rows.add([label, answers.(voice), other.tryPerform(\freezeKind, voice), other.tryPerform(\freezeStale, voice)]) };
    start.(0, 0, 0.0);
    record.(\unfrozen, 0);
    run.(\setGrainParam, 0, \freeze, 1.0);
    record.(\holdSynth, 0);
    moveStopped.(0, 1);
    record.(\staleSynthOnSlot, 0);
    start.(1, 0, 1.0);
    run.(\setGrainParam, 1, \freeze, 1.0);
    record.(\spectralSynth, 1);
    moveStopped.(1, other.inputSource);
    record.(\staleSpectralOnInput, 1);
    start.(3, 1, 0.0);
    run.(\setGrainParam, 3, \freeze, 1.0);
    record.(\holdSlot, 3);
    moveStopped.(3, 0);
    record.(\staleSlotOnSynth, 3);
    // #887's effect: that voice started with no freeze resent (still frozen
    // on its slot, now on its synth) and given an extra note: the note is a
    // voice synth of its type (noteKindFor's \voice), never a stream of a
    // ring no writer holds (\stream, a \strataGrainRing)
    run.(\setNotePool, 1);
    run.(\voiceOn, 3, 220.0, 0.2, 0.0, 0.1, 10.0, 1.0);
    run.(\noteOn, 3, 1, 60.0, 220.0, 1.0, 1.0);
    staleNote = [other.areaState[\freeze][\frozen][3], other.areaState[\freeze][\source][3], other.grainSource[3],
        other.noteRecord(3, 1)[\kind], other.noteRecord(3, 1)[\synth] !? { arg synth; synth.defName.asSymbol }];
    run.(\noteOff, 3, 1, 1);
    run.(\voiceOff, 3);
    run.(\setNotePool, 0);
    check.((staleNote.keep(3) == [true, 1, 0]) and: { staleNote[3] == \voice } and: { staleNote[4] == other.voiceDefFor(3) },
        "freeze: an extra note on a voice frozen on its slot and moved to its synth while stopped starts as a voice synth of its type, not a stream (#887: [frozen, frozen source, source, kind, def] %, its type's def %)".format(
            staleNote, other.voiceDefFor(3)));
    start.(4, other.inputSource, 0.0);
    run.(\setGrainParam, 4, \freeze, 1.0);
    record.(\copyPending, 4);
    start.(5, other.inputSource, 1.0);
    run.(\setGrainParam, 5, \freeze, 1.0);
    record.(\copyPendingSpectral, 5);
    run.(\setGrainSource, 6, first);
    run.(\setGrainParam, 6, \freezeMode, 0.0);
    run.(\setGrainParam, 6, \freeze, 1.0);
    record.(\copyPendingVoiceSource, 6);
    ok = h.waitFor({ [4, 5, 6].every({ arg voice; other.areaState[\freeze][\copied][voice] }) }, 2);
    record.(\copyHeld, 4);
    record.(\copyHeldSpectral, 5);
    record.(\copyHeldVoiceSource, 6);
    moveStopped.(4, 0);
    record.(\staleCopyOnSynth, 4);
    // [state, [frozenOnInput, spectralHoldsVoice, readsInputCopy,
    // frozenSynthVoice (nil: judged apart, below)], freezeKind, freezeStale]
    expected = [
        [\unfrozen, [false, false, false, false], \none, false],
        [\holdSynth, [false, false, false, true], \holdSynth, false],
        [\staleSynthOnSlot, [false, false, false, nil], \holdSynth, true],
        [\spectralSynth, [false, true, false, true], \spectralSynth, false],
        [\staleSpectralOnInput, [false, true, false, false], \spectralSynth, true],
        [\holdSlot, [false, false, false, false], \holdSlot, false],
        [\staleSlotOnSynth, [false, false, false, nil], \holdSlot, true],
        [\copyPending, [true, false, false, false], \copyPending, false],
        [\copyPendingSpectral, [true, false, false, false], \copyPending, false],
        [\copyPendingVoiceSource, [true, false, false, false], \copyPending, false],
        [\copyHeld, [true, false, true, false], \copyHeld, false],
        [\copyHeldSpectral, [true, false, true, false], \copyHeld, false],
        [\copyHeldVoiceSource, [true, false, true, false], \copyHeld, false],
        [\staleCopyOnSynth, [true, false, false, nil], \copyHeld, true]
    ];
    readings = [rows.asArray, expected].flop.reject({ arg pair;
        (pair[0][0] == pair[1][0]) and: { [pair[0][1], pair[1][1]].flop.every({ arg each; each[1].isNil or: { each[0] == each[1] } }) }
    }).collect({ arg pair; pair[0].keep(2) });
    check.(ok and: { other.synths[other.copyWriterKeys[5]].notNil } and: { rows.size == expected.size } and: { readings.isEmpty },
        "freeze: the four readers of the freeze's kind answer as its state table says in each state, reached by commands (copies in %; [state, answers] not as expected %)".format(
            ok, readings));
    // #887: frozenSynthVoice in the stale states but the spectral one's
    readings = rows.select({ arg row; [\staleSynthOnSlot, \staleSlotOnSynth, \staleCopyOnSynth].includes(row[0]) })
        .collect({ arg row; [row[0], row[1][3]] });
    check.((readings.size == 3) and: { readings.every({ arg each; each[1] == false }) },
        "freeze: a stopped voice frozen on one source and moved to another is no frozen synth voice: a synth freeze moved to a slot, a slot's or an input copy's moved to the synth (#887: [state, frozenSynthVoice] %)".format(readings));
    // the kind and the staleness by name (freezeKind, freezeStale)
    readings = [rows.asArray, expected].flop.reject({ arg pair; (pair[0][2] == pair[1][2]) and: { pair[0][3] == pair[1][3] } })
        .collect({ arg pair; [pair[0][0], pair[0][2], pair[0][3]] });
    check.(readings.isEmpty,
        "freeze: freezeKind names what is frozen and freezeStale whether the voice has left the source it froze, in each state (#887: [state, kind, stale] not as expected %)".format(readings));
    [0, 1, 3, 4, 5, 6].do({ arg voice;
        run.(\setGrainParam, voice, \freeze, 0.0);
        run.(\voiceOff, voice);
        run.(\setGrainSource, voice, 0);
        run.(\setGrainParam, voice, \freezeMode, 0.0);
    });
    h.awaitSync;
}.value;
// free with a spectral copy writer running (#503; voice 2, still on the
// input, freezeMode 1). The freeze area's own stop frees the writer: run
// here alone, before any other area's stop (free runs the voices area's
// later, and freeing voiceGroup would take the writer with it, so a free
// alone would not show it). Then the engine's free frees the FFT buffers
otherCommand.(\setGrainParam, 2, \freeze, 1.0);
ok = h.waitFor({ other.synths[other.copyWriterKeys[2]].notNil }, 0.5);
kept = other.areaState[\freeze][\spectralBuffers].flat;
other.strataAreaFreeze[\stop].value;
h.awaitSync;
readings = [writerNodes.value.count({ arg node; node.def == \strataRingWriteSpectral }),
    other.copyWriterKeys.count({ arg key; other.synths[key].notNil })];
check.(ok and: { readings[0] == 0 } and: { readings[1] == 0 } and: { writerNodes.value.size == (other.numVoices + 1) },
    "freeze: the freeze area's stop alone frees a running spectral copy writer (copy writer running %; spectral nodes left %, copyWrite keys left %)".format(
        ok, readings[0], readings[1]));
h.stopAllVoices(other);
h.freeEngine(other);
h.teardownSync("free high engine"); 0.2.wait;
check.((kept.size == (2 * other.numVoices)) and: { kept.every({ arg buffer; buffer.bufnum.isNil }) }
    and: { h.synthNames(other.context.xg).includes(\strataRingWriteSpectral).not },
    "freeze: free frees the high tier's FFT buffers (% of % freed)".format(
        kept.count({ arg buffer; buffer.bufnum.isNil }), kept.size));

// ---- a freeze at the engine's start (#1018), a writer's failed start (#1019) ----
// The rings area makes the first ring writers at the engine's start, and
// one the server lost is started again just before the engine reports
// itself ready (#1386; three lost here, below), so a freeze Lua sends at
// once can reach a first writer before its first block, where
// scsynth's Node_SetRun breaks (#1000: a pause, then a run, loses the run;
// a second pause skips the constructors, and the run after crashes the
// server). A second standard engine (built here, not by h.startEngine, so
// its commands run inside its ready callback, as early as any can; #503's
// check below then uses it): voice 1's (engine voice 0's) hold, unfreeze
// and hold again at that instant, with no yield; then, its ring held, the
// unfreeze. The ring is held, then moves, the server answers, and the
// engine keeps one writer a voice (replace, never stack). Judged by the
// check's own record of what it sent (the hold last, then the release)
// against the writer's phase bus. Before #1018 the server crashed at the
// release; a single hold at the ready instant, released later, passed on
// that engine too (its run reached a node past its first block).
// In the same callback, #1019's writers: a replace whose /s_new fails
// (held back from its packet, as the #497 checks hold a grain synth's,
// with the /n_run in it, so the server sees neither and posts nothing).
// Voice 4 (engine voice 3): a hold, whose paused replace is held back;
// voice 5 (engine voice 4): a hold and an unfreeze, both replaces held
// back (the second replaces the first, which never existed). Past twice
// startConfirmWait, with no command, each voice's record names its old
// writer, which still runs on the server (the replace never happened),
// and no \writerStarts entry is left: voice 4's paused (its hold kept,
// the ring held), voice 5's writing; then voice 4's unfreeze moves its
// ring; and from the callback to the end no message names a held-back
// writer (judged against the check's own list of the node ids it held
// back). Before #1019 voice 4's record kept the dead writer, and its
// unfreeze replaced a node the server never had
{
    var root = h.tempDir +/+ "freeze-ready/", done = Condition(false), saved, phase, held, moved, answered, start = Main.elapsedTime;
    var heldBack = List.new(8), deadMessages = List.new(8), realAddr = server.addr, writersOf, liveRecord, readings1019;
    // the writers under voiceGroup, as the server has them
    writersOf = { h.synthTree(other.voiceGroup).select({ arg node; [\strataRingWrite, \strataRingWriteSpectral].includes(node.def) }) };
    // the voice's record names a writer the server has
    liveRecord = { arg voice, nodes;
        var writer = other.ringWriterFor(voice);
        writer.notNil and: { nodes.any({ arg node; node.id == writer.nodeID }) }
    };
    // what reaches the server while function runs, but each writer's
    // /s_new (and any /n_run to it), whose node id goes on heldBack
    holdingBack = { arg function;
        var keep = { arg msgs;
            msgs.reject({ arg msg;
                var name = msg[0].asString;
                if (["9", "/s_new", "s_new"].includesEqual(name) and: { msg[1].asSymbol == \strataRingWrite }) {
                    heldBack.add(msg[2]); true
                } { ["12", "/n_run", "n_run"].includesEqual(name) and: { heldBack.includes(msg[1]) } }
            })
        };
        protect {
            server.addr = (
                addr: realAddr.addr, port: realAddr.port, isLocal: realAddr.isLocal, hostname: realAddr.hostname,
                socket: realAddr.socket, hasBundle: false,
                sendMsg: { arg self ... msg; var kept = keep.([msg]); if (kept.notEmpty) { realAddr.sendMsg(*kept[0]) } },
                sendBundle: { arg self, time ... msgs; var kept = keep.(msgs); if (kept.notEmpty) { realAddr.sendBundle(time, *kept) } },
                sendClumpedBundles: { arg self, time ... msgs; var kept = keep.(msgs); if (kept.notEmpty) { realAddr.sendClumpedBundles(time, *kept) } }
            );
            function.value;
        } { server.addr = realAddr };
    };
    File.mkdir(root);
    readyContext = CroneAudioContext.new(server);
    readyContext.out_b = Bus.audio(server, 2);  // keep it silent
    h.awaitSync;
    saved = [Engine_Strata.settingsDir, Engine_Strata.modelPath];
    Engine_Strata.settingsDir = root;
    Engine_Strata.modelPath = root +/+ "no-board-model";
    // (a command as matron's OSC would call it, on this engine, whose
    // commands the runner never took)
    otherCommand = { arg name ... args;
        other.commands.detect({ arg each; each.name == name }).oscdef.func.value([("/command/" ++ name).asSymbol] ++ args)
    };
    other = nil;
    // Since #1386 the engine reports itself ready only after its start's
    // check has had the server's answer, so a first writer the server made
    // has had its first block by then. One it lost has not: the check
    // starts it again just before the ready callback, and the callback's
    // commands reach the server with it, before its first block, as every
    // first writer did here before #1386 (the server-side #1000 case). So
    // the build's /s_new of engine voices 0, 3 and 4's writers (the first,
    // fourth and fifth strataRingWrite it sends, in voice order) are
    // dropped, and the start's check sends them again (their ids
    // unchanged, the same watchWriterStart waiting for their /n_go)
    {
        var writersSent = 0, restarted;
        var drop = { arg msg;
            (["9", "/s_new", "s_new"].includesEqual(msg[0].asString) and: { msg[1].asSymbol == \strataRingWrite })
            and: { writersSent = writersSent + 1; [1, 4, 5].includes(writersSent) }
        };
        var pass = { arg msgs; msgs.reject({ arg msg; drop.(msg) }) };
        server.addr = (
            addr: realAddr.addr, port: realAddr.port, isLocal: realAddr.isLocal, hostname: realAddr.hostname,
            socket: realAddr.socket, hasBundle: false,
            sendMsg: { arg self ... msg; if (pass.([msg]).notEmpty) { realAddr.sendMsg(*msg) } },
            sendBundle: { arg self, time ... msgs; var kept = pass.(msgs); if (kept.notEmpty) { realAddr.sendBundle(time, *kept) } },
            sendClumpedBundles: { arg self, time ... msgs; var kept = pass.(msgs); if (kept.notEmpty) { realAddr.sendClumpedBundles(time, *kept) } },
            sendRaw: { arg self, raw; realAddr.sendRaw(raw) },
            sendStatusMsg: { arg self; realAddr.sendStatusMsg }
        );
        protect {
            Engine_Strata.new(readyContext, { arg built;
                server.addr = realAddr;
                other = built;
                // (the three writers lost at the build, started again
                // and still waiting for their /n_go)
                restarted = [0, 3, 4].collect({ arg voice; built.areaState[\freeze][\writerStarts][voice].notNil });
                [1.0, 0.0, 1.0].do({ arg value; otherCommand.(\setGrainParam, 0, \freeze, value) });
                holdingBack.({ otherCommand.(\setGrainParam, 3, \freeze, 1.0) });
                holdingBack.({ otherCommand.(\setGrainParam, 4, \freeze, 1.0); otherCommand.(\setGrainParam, 4, \freeze, 0.0) });
                start = Main.elapsedTime;
                done.test = true; done.signal;
            });
            h.awaitReply(done, 30);
        } { server.addr = realAddr };
        other !? {
            check.((restarted == [true, true, true]) and: { (other.areaState[\persistent][\restarted] ? ())[\count] == 3 },
                "freeze: the three first writers lost at the build are started again just before the ready callback, still waiting for their first block (#1018, #1386; waiting at the callback %, started again %)".format(
                    restarted, other.areaState[\persistent][\restarted]));
        };
    }.value;
    Engine_Strata.settingsDir = saved[0];
    Engine_Strata.modelPath = saved[1];
    if (other.isNil) {
        check.(false, "freeze: the second standard engine reports itself ready within 30 s (#1018)");
    } {
        // every message from here on, passed on; those naming a held-back
        // writer kept (a /s_new as its node or its target, any other as its
        // first argument)
        server.addr = (
            addr: realAddr.addr, port: realAddr.port, isLocal: realAddr.isLocal, hostname: realAddr.hostname,
            socket: realAddr.socket, hasBundle: false,
            noteDead: { arg self, msgs;
                msgs.do({ arg msg;
                    var ids = if (["9", "/s_new", "s_new"].includesEqual(msg[0].asString)) { [msg[2], msg[4]] } { [msg[1]] };
                    if (ids.any({ arg id; heldBack.includes(id) })) { deadMessages.add(msg) };
                })
            },
            sendMsg: { arg self ... msg; self.noteDead([msg]); realAddr.sendMsg(*msg) },
            sendBundle: { arg self, time ... msgs; self.noteDead(msgs); realAddr.sendBundle(time, *msgs) },
            sendClumpedBundles: { arg self, time ... msgs; self.noteDead(msgs); realAddr.sendClumpedBundles(time, *msgs) }
        );
        protect {
            0.1.wait;
            phase = other.areaState[\rings][\phaseBuses][0];
            held = phaseMoves.(phase).not;
            otherCommand.(\setGrainParam, 0, \freeze, 0.0);
            0.1.wait;
            moved = phaseMoves.(phase);
            answered = h.readBusValue(phase).notNil;
            check.(held and: { moved } and: { answered } and: { writersOf.value.size == (other.numVoices + 1) },
                "freeze: a hold, unfreeze and hold sent as the engine reports itself ready hold the first writer's ring, and the unfreeze after moves it, the server answering, one writer a voice (#1018: held %, moved %, answered %, writers %; % s with the engine's build)".format(
                    held, moved, answered, writersOf.value.size, (Main.elapsedTime - start).round(0.01)));
            // (#1019) past twice startConfirmWait from the callback, with no command
            (((2 * other.startConfirmWait) + 0.25) - (Main.elapsedTime - start)).max(0).wait;
            readings1019 = [
                heldBack.size,
                [3, 4].collect({ arg voice; liveRecord.(voice, writersOf.value) }),
                [3, 4].collect({ arg voice; other.areaState[\freeze][\writerStarts][voice].isNil }),
                phaseMoves.(other.areaState[\rings][\phaseBuses][3]).not,
                phaseMoves.(other.areaState[\rings][\phaseBuses][4])
            ];
            otherCommand.(\setGrainParam, 3, \freeze, 0.0);
            0.1.wait;
            readings1019 = readings1019 ++ [phaseMoves.(other.areaState[\rings][\phaseBuses][3]), writersOf.value.size];
        } { server.addr = realAddr };
        check.((readings1019[0] == 3) and: { readings1019[1] == [true, true] } and: { readings1019[2] == [true, true] }
            and: { readings1019[3] } and: { readings1019[4] } and: { readings1019[5] } and: { readings1019[6] == (other.numVoices + 1) }
            and: { deadMessages.isEmpty },
            "freeze: a writer whose /s_new failed is in no record past startConfirmWait: its voice's record names the old writer, which still runs, held or writing as asked, one writer a voice, and no message names it (#1019: held back %, records live %, no start waiting %, the held ring still %, the other moving %, the unfreeze moves it %, writers %, messages naming a held-back writer %)".format(
                *(readings1019 ++ [deadMessages.collect({ arg msg; msg.copyRange(0, 4) })])));

        // ---- free with an input copy waiting for its fade (#503) ----
        // The second standard engine with bufferFadeWait 1 s: an input voice frozen,
        // unfrozen and frozen again at once (its live grain synth still reads the
        // old copy, so the second copy waits), then the engine freed inside the
        // wait: the copy never runs against the freed rings and buses (no server
        // failure, no error, \copied false)
        other.bufferFadeWait = 1.0;
        otherCommand.(\setGrainSource, 2, other.inputSource);
        otherCommand.(\voiceOn, 2, 100.0, 0.2, 0.0, 0.1, 10.0, 1.0);
        h.awaitSync; 0.2.wait;
        otherCommand.(\setGrainParam, 2, \freeze, 1.0);
        ok = h.waitFor({ other.areaState[\freeze][\copied][2] }, 0.5);
        otherCommand.(\setGrainParam, 2, \freeze, 0.0);
        otherCommand.(\setGrainParam, 2, \freeze, 1.0);
        readings = [ok, other.areaState[\freeze][\faded][2].notEmpty, other.areaState[\freeze][\copied][2].not];
        fails = List.new(8);
        failWatcher = OSCFunc({ arg msg; fails.add(msg.copyRange(1, 2)) }, '/fail', server.addr);
        h.freeEngine(other);
        1.5.wait; h.teardownSync("free engine during a copy");
        failWatcher.free;
        check.(readings.every({ arg value; value == true }) and: { other.areaState[\freeze][\copied][2].not } and: { fails.isEmpty },
            "freeze: free with an input copy waiting for its fade runs none of it (copied, waiting, not copied: %; copied after the free %; server failures %)".format(
                readings, other.areaState[\freeze][\copied][2], fails));
    };
    // The context's analysis synths (CroneAudioContext makes them after its
    // groups, not in them) are freed with the groups, before the buses they
    // write: a bus freed under a running writer is handed to a later area
    // (the record area's guard bus, run after this area, was overwritten so)
    (readyContext.amp_in_s ++ readyContext.amp_out_s ++ readyContext.pitch_in_s).do(_.free);
    [readyContext.ig, readyContext.xg, readyContext.og].do(_.free);
    h.awaitSync;
    (readyContext.in_b ++ readyContext.amp_in_b ++ readyContext.amp_out_b ++ readyContext.pitch_in_b ++ [readyContext.out_b]).do(_.free);
}.value;
h.awaitSync;

probeGroup.free;
[quietBus, nowBus, clockBus, readOut].do(_.free);
rectEnv.free;
h.awaitSync;
}
