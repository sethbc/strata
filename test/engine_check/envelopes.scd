// test/engine_check/envelopes.scd
// The envelopes area (lib/engine/StrataEnvelopes.sc, 3.7, design §7.3): its
// order, its two commands (their signatures, their checks and clips), the
// envelope nodes in fastModGroup (at most one per route at every moment, a
// releasing one included, and none made by a hit), the hits that fire a
// route (its source voice's retrigger, start and extra note, no other
// voice's), the shape on the channel a route writes (the hold a gated
// voice's gateSeconds, none for an ungated voice, sustain 0 an attack and
// decay, a hit from the level it is at, loop, depth, two routes adding),
// and the zeroing of a channel no route writes any more. See
// docs/notes/engine/envelopes.md.
{ arg h;
var engine = h.engine, server = h.server;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var area = engine.strataAreas.detect({ arg each; each[\name] == \envelopes });
var state = engine.areaState[\envelopes], modulation = engine.areaState[\modulation];
// every voice's grain controls as the area found them (it puts them back)
var foundControls = engine.grainControls.collect(_.copy);
var ignoredLines = List.new;
var routes = 16;
var nodeCounts, groupNodes, envNodes, channel, channelBus, readChannel, readAll, placeSynth, setEnv;
var resetEnvelopes, withOffsetsPaused, tracker, sampleHit, gateVoice, restoreVoices;
var checkState, checkCommands, checkPlaces, checkHits, checkShape, checkUngated, checkSustainZero, checkFromLevel;
var checkEdit, checkSourceChange, checkSourceFade, checkMoveFade, checkEnterRamp, checkHitUnchanged, checkSecondChange, checkHeldAfterEnd, checkLateRelease, checkOwnSink, checkLoop, checkLoopPeriod, checkDepth, checkSeries, checkZeroing, checkIgnored, checkLeft;

// [synths, groups] on the server, from one /status reply
nodeCounts = {
    var condition = Condition(false), reply;
    OSCFunc({ arg msg; reply = msg; condition.test = true; condition.signal }, '/status.reply', server.addr).oneShot;
    server.sendMsg('/status');
    h.awaitReply(condition);
    reply !? { [reply[3], reply[4]] }
};
// fastModGroup's synths (id, def, controls); its envelope nodes
groupNodes = { modulation[\fastModGroup] !? { arg group; h.synthTree(group) } ? [] };
envNodes = { groupNodes.value.select({ arg node; node[\def] == \strataEnvelope }) };
// A fast-modulation channel's index, as a one-channel Bus (no allocation), and its value
channel = { arg voice, destination; engine.fastModChannel(voice, 0, destination) };
channelBus = { arg voice, destination; Bus.new(\control, channel.(voice, destination), 1, server) };
readChannel = { arg voice, destination; h.readBusValue(channelBus.(voice, destination)) };
readAll = { h.readBus(modulation[\fastModBus]) };
// The node a route's place holds (nil without one)
placeSynth = { arg route; state[\routes] !? { arg places; places[route] !? { arg place; place[\synth] } } };
// setFastEnv with the shape's defaults for what is not given
setEnv = { arg route, source, voice, destination, depth = 1.0, attack = 0.05, decay = 0.05, sustain = 0.5, release = 0.05,
    curve = -4.0, loop = 0;
    command.(\setFastEnv, route, source, voice, destination, depth, attack, decay, sustain, release, curve, loop);
};
// Every route stopped and its release over (each check starts from this)
resetEnvelopes = {
    routes.do({ arg route; command.(\stopFastEnv, route) });
    h.awaitSync; 0.15.wait; h.awaitSync;
};
// body run with the offset node paused (it writes every channel first in
// every block, so a channel no other node writes holds its last value only
// while it is paused); it runs again however body ends
withOffsetsPaused = { arg body;
    var node = engine.synths[\fastOffsets];
    if (node.notNil) { server.sendMsg('/n_run', node.nodeID, 0) };
    h.awaitSync;
    body.protect({ if (node.notNil) { server.sendMsg('/n_run', node.nodeID, 1) } });
};
// A check-only tracker right after fastModGroup (so it reads what the
// group's nodes wrote in the same block), on a voice's channel: [the
// synth, the control bus it writes]
tracker = { arg def, voice, destination, size = 1, args;
    var bus = Bus.control(server, size);
    bus.setAll(0);
    [Synth(def, [\in, channel.(voice, destination), \out, bus] ++ (args ? []), modulation[\fastModGroup], \addAfter), bus]
};
// A hit on source (retrigger; voice unless given) 0.1 s from now, and the
// values of voice's destination channel at times (s) after it, read by a
// sampler started in the hit's bundle
sampleHit = { arg voice, destination, times, source;
    var sampler = tracker.(\strataCheckEnvSampler, voice, destination, 8, [\times, times ++ (0 ! (8 - times.size))]), values;
    h.awaitSync;
    server.makeBundle(0.1, { command.(\retrigger, source ? voice, 1.0); sampler[0].set(\t_start, 1) });
    (0.15 + times.maxItem).wait; h.awaitSync;
    values = h.readBus(sampler[1]).keep(times.size);
    sampler[0].free; sampler[1].free;
    values
};
// A voice's step gate as Lua sends it (setGrainParam: kept in grainControls)
gateVoice = { arg voice, seqGate, gateSeconds;
    command.(\setGrainParam, voice, \seqGate, seqGate);
    command.(\setGrainParam, voice, \gateSeconds, gateSeconds);
};
// Every voice's gate back at the stage's defaults and its grain controls as found
restoreVoices = {
    engine.numVoices.do({ arg voice;
        if (engine.grainControls[voice] != foundControls[voice]) {
            command.(\setGrainParam, voice, \seqGate, 0);
            command.(\setGrainParam, voice, \gateSeconds, 0.1);
            engine.grainControls[voice] = foundControls[voice].copy;
        };
    });
    h.awaitSync;
};

// The check's own SynthDefs: a sampler that latches its input at up to
// eight times after t_start; a peak of the input's magnitude since
// t_reset; and a count of its rises past 0.5 in the window (s) from
// t_reset (timed on the server: sclang's waits stretch on a loaded machine)
SynthDef(\strataCheckEnvSampler, { arg in, out, t_start = 0;
    var elapsed = Sweep.kr(t_start, 1), value = In.kr(in, 1);
    Out.kr(out, \times.kr(0 ! 8).collect({ arg time; Latch.kr(value, elapsed >= time) }));
}).add;
SynthDef(\strataCheckEnvPeak, { arg in, out, t_reset = 0;
    Out.kr(out, RunningMax.kr(In.kr(in, 1).abs, t_reset));
}).add;
// ... the largest change of its input from one block to the next since
// t_reset, and the input
SynthDef(\strataCheckEnvStep, { arg in, out, t_reset = 0;
    var value = In.kr(in, 1);
    Out.kr(out, [RunningMax.kr((value - Delay1.kr(value)).abs, t_reset), value]);
}).add;
// ... and, for a looping envelope, its rises past 0.5 since t_reset, and
// the shortest and longest time between two of them, in control blocks
// (each rise latches the block count; the previous rise's is the latch's
// value a block before)
SynthDef(\strataCheckEnvPeriod, { arg in, out, t_reset = 0;
    var up = In.kr(in, 1) > 0.5, rise = up * (1 - Delay1.kr(up)), now = Sweep.kr(t_reset, ControlRate.ir);
    var last = Latch.kr(now, rise), interval = last - Latch.kr(Delay1.kr(last), rise);
    var count = PulseCount.kr(rise, t_reset), valid = rise * (count >= 2);
    Out.kr(out, [count, RunningMin.kr(Select.kr(valid, [1e9, interval]), t_reset), RunningMax.kr(Select.kr(valid, [0, interval]), t_reset)]);
}).add;
SynthDef(\strataCheckEnvCount, { arg in, out, t_reset = 0, window = 0.5;
    var open = Sweep.kr(t_reset, 1) < window;
    Out.kr(out, PulseCount.kr((In.kr(in, 1) > 0.5) * open, t_reset));
}).add;
h.awaitSync;

// The area's order, its state at the start, and its numbers
checkState = {
    check.((area[\order] == 190) and: { engine.numEnvRoutes == routes } and: { state[\routes].size == routes }
        and: { state[\routes].every(_.isNil) } and: { state[\stopped] == false } and: { envNodes.value.isEmpty },
        "envelopes: the area runs at order 190 with sixteen empty routes and no node (order %, numEnvRoutes %, routes %, nodes %)".format(
            area[\order], engine.numEnvRoutes, state[\routes] !? { arg places; places.count(_.notNil) }, envNodes.value.size));
};

// The two commands' signatures, and what each records (the continuous
// arguments clipped: depth -2 to 2, the times 0.001 to 10, sustain 0 to 1,
// curve -8 to 8)
checkCommands = {
    var signatures = [[\setFastEnv, "iiiiffffffi"], [\stopFastEnv, "i"]];
    var calls = [
        [[\setFastEnv, 0, 0, 0, 0, 1.0, 0.005, 0.2, 0.0, 0.2, -4.0, 0], [0, 0, 0, 0, 1.0, 0.005, 0.2, 0.0, 0.2, -4.0, 0]],
        [[\setFastEnv, 15, 6, 6, 4, 2.0, 10.0, 10.0, 1.0, 10.0, 8.0, 1], [15, 6, 6, 4, 2.0, 10.0, 10.0, 1.0, 10.0, 8.0, 1]],
        [[\setFastEnv, 3, 2, 1, 2, -2.5, 0.0, 20.0, -0.5, 0.0001, -9.0, 0], [3, 2, 1, 2, -2.0, 0.001, 10.0, 0.0, 0.001, -8.0, 0]],
        [[\setFastEnv, 4, 5, 3, 1, 3.0, 11.0, -1.0, 1.5, 12.0, 9.5, 1], [4, 5, 3, 1, 2.0, 10.0, 0.001, 1.0, 10.0, 8.0, 1]],
        [[\stopFastEnv, 0], [0]],
        [[\stopFastEnv, 15], [15]]
    ];
    var recorded = calls.collect({ arg call;
        command.(*call[0]);
        state[\received][call[0][0]] == call[1]
    });
    check.(signatures.every({ arg pair; h.formatOf(pair[0]) == pair[1] }),
        "envelopes: the two commands exist with their signatures (got %)".format(signatures.collect({ arg pair; h.formatOf(pair[0]) })));
    check.(recorded.every(_ == true),
        "envelopes: each command records its arguments, the continuous ones clipped (wrong: %)".format(
            calls.select({ arg call, index; recorded[index].not }).collect({ arg call; [call[0], state[\received][call[0][0]]] })));
    resetEnvelopes.value;
};

// Every command's node is in fastModGroup, and a hit (retrigger, on a
// running voice and a stopped one, with routes on both) makes none at all
checkPlaces = {
    var outside = { var counts = nodeCounts.value; counts !? { [counts[0] - groupNodes.value.size, counts[1]] } };
    var before = outside.value, counts = List.new, all, after;
    [
        { setEnv.(0, 1, 0, 0) }, { setEnv.(1, 1, 2, 3, 0.5) }, { setEnv.(2, 3, 2, 3, -1.0, loop: 1) },
        { setEnv.(1, 1, 4, 4) }, { command.(\stopFastEnv, 0) }, { setEnv.(0, 1, 0, 1) }, { command.(\stopFastEnv, 2) }
    ].do({ arg step;
        step.value;
        h.awaitSync;
        counts.add(outside.value);
    });
    command.(\setGrainSource, 1, 0);
    command.(\voiceOn, 1, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync; 0.1.wait; h.awaitSync;
    all = nodeCounts.value;
    20.do({ arg index; command.(\retrigger, [1, 3][index % 2], 1.0) });
    h.awaitSync;
    after = nodeCounts.value;
    check.(before.notNil and: { counts.every({ arg each; each == before }) } and: { all.notNil } and: { after == all },
        "envelopes: no command and no hit makes a node outside fastModGroup, and a hit makes none at all (synths and groups outside it before %, after each command %; every node before twenty hits %, after %)".format(
            before, counts.asSet.asArray, all, after));
    command.(\voiceOff, 1);
    h.stopAllVoices;
    resetEnvelopes.value;
};

// Each kind of hit fires every route of its source voice and no other
// voice's: routes 0 and 1 on voice 2's hits, route 2 on voice 3's, each on
// a channel of its own, read by a peak tracker reset before each hit. A
// running voice's voiceOn is no hit
checkHits = {
    var trackers = [[0, 0], [5, 3], [2, 2]].collect({ arg pair; tracker.(\strataCheckEnvPeak, *pair) });
    var expected = [[1, 1, 0], [1, 1, 0], [1, 1, 0], [0, 0, 0], [0, 0, 1]], results;
    var fire = { arg action;
        trackers.do({ arg each; each[0].set(\t_reset, 1) });
        h.awaitSync;
        action.value;
        h.awaitSync; 0.2.wait; h.awaitSync;
        trackers.collect({ arg each; h.readBusValue(each[1]) })
    };
    setEnv.(0, 2, 0, 0, attack: 0.01, decay: 0.01);
    setEnv.(1, 2, 5, 3, attack: 0.01, decay: 0.01);
    setEnv.(2, 3, 2, 2, attack: 0.01, decay: 0.01);
    command.(\setGrainSource, 2, 0);
    command.(\setNotePool, 2);
    h.awaitSync; 0.05.wait;
    results = [
        // retrigger of a stopped voice
        fire.({ command.(\retrigger, 2, 1.0) }),
        // a start
        fire.({ command.(\voiceOn, 2, 220.0, 0.2, 0.0, 0.1, 20.0, 1.0) }),
        // an extra note that sounds
        fire.({ command.(\noteExpression, 2, 1, 1.0, 1.0, 0.0, 0.0, 0.0); command.(\noteOn, 2, 1, 64.0, 330.0, 1.0, 1.0) }),
        // a running voice's voiceOn: no hit
        fire.({ command.(\voiceOn, 2, 220.0, 0.2, 0.0, 0.1, 20.0, 1.0) }),
        // another voice's retrigger
        fire.({ command.(\retrigger, 3, 1.0) })
    ];
    check.([results, expected].flop.every({ arg pair; [pair[0], pair[1]].flop.every({ arg each;
            if (each[1] == 1) { each[0] > 0.9 } { each[0] < 1e-6 } }) }),
        "envelopes: a hit fires every route of its source voice and no other voice's (peaks on routes 0 and 1, voice 2's, and route 2, voice 3's: retrigger %, a start %, an extra note %, a running voice's voiceOn %, voice 3's retrigger %)".format(
            *results.collect({ arg each; each.round(0.001) })));
    command.(\noteOff, 2, 1, 1);
    command.(\voiceOff, 2);
    command.(\setNotePool, 0);
    trackers.do({ arg each; each[0].free; each[1].free });
    h.stopAllVoices;
    resetEnvelopes.value;
};

// The shape (design §7.1) on a gated voice with gateSeconds 0.2: attack
// 0.05 s to 1, decay 0.05 s to the sustain 0.5, held for the hold
// (gateSeconds), released over 0.05 s. The peak is read at 0.048 s: the
// attack lasts 37 control blocks (0.0493 s), and one block into the
// decay (curve -4) it has already fallen to about 0.95. A curve -4 attack
// is near 1 well before its end, so a linear one (curve 0, 0.1 s) pins
// the timing: a quarter, half and three quarters of the way, within 0.03
// (3 ms)
checkShape = {
    var times = [0.048, 0.12, 0.28, 0.4], expected = [1, 0.5, 0.5, 0], values;
    var linearTimes = [0.025, 0.05, 0.075], linearExpected = [0.25, 0.5, 0.75], linear;
    gateVoice.(4, 1, 0.2);
    setEnv.(0, 4, 4, 1);
    h.awaitSync; 0.05.wait;
    values = sampleHit.(4, 1, times);
    resetEnvelopes.value;
    setEnv.(0, 4, 4, 1, attack: 0.1, curve: 0.0);
    h.awaitSync; 0.05.wait;
    linear = sampleHit.(4, 1, linearTimes);
    check.((values.size == 4) and: { [values, expected].flop.keep(3).every({ arg pair; (pair[0] - pair[1]).abs < 0.05 }) }
        and: { values[3].abs < 1e-3 }
        and: { (linear.size == 3) and: { [linear, linearExpected].flop.every({ arg pair; (pair[0] - pair[1]).abs < 0.03 }) } },
        "envelopes: the shape: attack 0.05, decay 0.05, sustain 0.5, release 0.05, depth 1, a gated voice with gateSeconds 0.2: the channel reads 1 (within 0.05) at % s (the attack's last block), 0.5 at % s and at % s, and 0 by % s (got %); a linear attack of 0.1 s reads % (within 0.03) at % s (got %)".format(
            times[0], times[1], times[2], times[3], values.round(0.001), linearExpected, linearTimes, linear.round(0.001)));
    restoreVoices.value;
    resetEnvelopes.value;
};

// The same checkpoints as the Lua model's mid-attack edit, timed on the server.
checkEdit = {
    var sampler = tracker.(\strataCheckEnvSampler, 4, 1, 8, [\times, [0.75, 1.75] ++ (0 ! 6)]), values;
    setEnv.(0, 4, 4, 1, attack: 1.0, decay: 0.1, sustain: 0, curve: 0);
    h.awaitSync;
    server.makeBundle(0.1, { command.(\retrigger, 4, 1.0); sampler[0].set(\t_start, 1) });
    server.makeBundle(0.6, { setEnv.(0, 4, 4, 1, attack: 8.0, decay: 0.1, sustain: 0, curve: 0) });
    server.makeBundle(1.35, { command.(\retrigger, 4, 1.0) });
    1.95.wait; h.awaitSync;
    values = h.readBus(sampler[1]).keep(2);
    check.(((values[0] - 0.75).abs < 0.02) and: { (values[1] - 0.0625).abs < 0.01 },
        "envelopes: editing the attack mid-hit leaves its segment running; the next hit takes the new attack (levels %)".format(values));
    sampler[0].free; sampler[1].free;
    resetEnvelopes.value;
};

checkSourceChange = {
    var set = { arg route, source; setEnv.(route, source, 4, route, attack: 0.01, decay: 5.0, sustain: 0, curve: 0) };
    [false, true].do({ arg releasing;
        var before, after, control, fired, nodes;
        set.(0, 2);
        h.awaitSync;
        command.(\retrigger, 2, 1.0);
        0.08.wait; h.awaitSync;
        before = readChannel.(4, 0);
        server.makeBundle(nil, {
            if (releasing) { command.(\stopFastEnv, 0) };
            set.(0, 3); set.(1, 3);
        });
        0.08.wait; h.awaitSync;
        after = readChannel.(4, 0); control = readChannel.(4, 1);
        command.(\retrigger, 3, 1.0);
        0.08.wait; h.awaitSync;
        fired = readChannel.(4, 0); nodes = envNodes.value.size;
        check.((before > 0.5) and: { after == 0 } and: { control == 0 } and: { fired > 0.5 } and: { nodes == 2 },
            "envelopes: changing a route's source drops the old tail and takes the new source's hits (releasing %, before %, after %, fresh %, hit %, nodes %)"
                .format(releasing, before, after, control, fired, nodes));
        resetEnvelopes.value;
    });
};

// A source change on a route whose output is nonzero fades it (#1309): an
// amp route (destination 4, which the stage reads unlagged) held at its
// sustain, 0.5, on a gated voice's hit, then moved to another source on the
// same channel, running and (stopped in the change's bundle) releasing.
// Read right after fastModGroup, the channel's largest step from one block
// to the next stays within a 20 ms ramp's (the level x a block / 20 ms,
// fastLfoFadeSeconds, with 5 % for rounding; a step to 0 in one block is
// the level), against the steady sustain's (under 1e-4) in the 0.1 s
// before; it reaches 0 (the new source has not fired) within 0.1 s, with
// one node for the route
checkSourceFade = {
    var block = server.options.blockSize / server.sampleRate, fade = engine.fastLfoFadeSeconds;
    var set = { arg source; setEnv.(0, source, 4, 4, depth: 1.0, attack: 0.01, decay: 0.01, sustain: 0.5, release: 0.05) };
    gateVoice.(2, 1, 5.0);
    h.awaitSync;
    [false, true].do({ arg releasing;
        var stepper = tracker.(\strataCheckEnvStep, 4, 4, 2), steady, after, nodes, limit;
        set.(2);
        h.awaitSync;
        command.(\retrigger, 2, 1.0);
        0.1.wait; h.awaitSync;
        stepper[0].set(\t_reset, 1);
        0.1.wait; h.awaitSync;
        steady = h.readBus(stepper[1]);
        server.makeBundle(nil, {
            stepper[0].set(\t_reset, 1);
            if (releasing) { command.(\stopFastEnv, 0) };
            set.(3);
        });
        0.1.wait; h.awaitSync;
        after = h.readBus(stepper[1]); nodes = envNodes.value.size;
        limit = steady[1] * block / fade * 1.05;
        check.(((steady[1] - 0.5).abs < 0.01) and: { steady[0] < 1e-4 } and: { after[0] <= limit } and: { after[1].abs < 1e-6 }
            and: { nodes == 1 },
            "envelopes: a source change fades a route's output to the new source's over 20 ms (releasing %; largest step a block % against a ramp's %, steady % at %; then % with % node)"
                .format(releasing, after[0].round(0.0001), limit.round(0.0001), steady[0], steady[1].round(0.001), after[1], nodes));
        stepper[0].free; stepper[1].free;
        resetEnvelopes.value;
    });
    restoreVoices.value;
};

// A route that leaves a channel fades it (#1315): an amp route (voice 4's
// destination 4) held at its sustain, 0.5, on a gated voice's hit, then
// moved to another voice (5), to another destination of the same voice
// (3), and to another voice with a source change (3). Read right after
// fastModGroup, the channel it leaves steps from one block to the next by
// no more than a 20 ms ramp's (the level x a block / 20 ms, with 5 % for
// rounding; /c_fill stepped it by the level in one block), against the
// steady sustain's (under 1e-4) in the 0.1 s before; it reads 0 within
// 0.1 s, and the route has one node
checkMoveFade = {
    var block = server.options.blockSize / server.sampleRate, fade = engine.fastLfoFadeSeconds;
    var set = { arg source, voice, destination;
        setEnv.(0, source, voice, destination, depth: 1.0, attack: 0.01, decay: 0.01, sustain: 0.5, release: 0.05) };
    gateVoice.(2, 1, 5.0);
    h.awaitSync;
    [[2, 5, 4, "to another voice"], [2, 4, 3, "to another destination"], [3, 5, 4, "to another voice with a source change"]].do({ arg move;
        var stepper = tracker.(\strataCheckEnvStep, 4, 4, 2), steady, after, nodes, limit;
        set.(2, 4, 4);
        h.awaitSync;
        command.(\retrigger, 2, 1.0);
        0.1.wait; h.awaitSync;
        stepper[0].set(\t_reset, 1);
        0.1.wait; h.awaitSync;
        steady = h.readBus(stepper[1]);
        server.makeBundle(nil, {
            stepper[0].set(\t_reset, 1);
            set.(move[0], move[1], move[2]);
        });
        0.1.wait; h.awaitSync;
        after = h.readBus(stepper[1]); nodes = envNodes.value.size;
        limit = steady[1] * block / fade * 1.05;
        check.(((steady[1] - 0.5).abs < 0.01) and: { steady[0] < 1e-4 } and: { after[0] <= limit } and: { after[1].abs < 1e-6 }
            and: { nodes == 1 },
            "envelopes: a route moved % fades the channel it leaves over 20 ms (largest step a block % against a ramp's %, steady % at %; then % with % node)"
                .format(move[3], after[0].round(0.0001), limit.round(0.0001), steady[0], steady[1].round(0.001), after[1], nodes));
        stepper[0].free; stepper[1].free;
        resetEnvelopes.value;
    });
    restoreVoices.value;
};

// A route that enters a channel ramps it up (#1316): the same held amp
// route (voice 4's destination 4, sustain 0.5) moved with its source to
// another voice (5) and to another destination of its voice (3). Read right
// after fastModGroup, the channel it enters steps from one block to the
// next by no more than a 20 ms ramp's (the level x a block / 20 ms, with
// 5 % for rounding; the node used to write its level there at once)
// against that channel's steady step before (under 1e-4, unwritten); it
// reaches the level within 0.1 s, and the level bus a later fade reads
// holds the ramped level (the route's channel of \levels, read with the
// entered channel in the move's first blocks, never above it)
checkEnterRamp = {
    var block = server.options.blockSize / server.sampleRate, fade = engine.fastLfoFadeSeconds;
    var set = { arg voice, destination;
        setEnv.(0, 2, voice, destination, depth: 1.0, attack: 0.01, decay: 0.01, sustain: 0.5, release: 0.05) };
    var levelSampler = SynthDef(\strataCheckEnvLevelPair, { arg in, level, out, t_start = 0;
        var elapsed = Sweep.kr(t_start, 1), pair = [In.kr(in, 1), In.kr(level, 1)];
        Out.kr(out, [0.002, 0.006, 0.012].collect({ arg time; pair.collect({ arg value; Latch.kr(value, elapsed >= time) }) }).flat);
    }).add;
    gateVoice.(2, 1, 5.0);
    h.awaitSync;
    [[5, 4, "to another voice"], [4, 3, "to another destination"]].do({ arg move;
        var held = tracker.(\strataCheckEnvStep, 4, 4, 2), entered = tracker.(\strataCheckEnvStep, move[0], move[1], 2);
        var pairs = Bus.control(server, 6), sampler, steady, before, after, level, nodes, limit, early;
        set.(4, 4);
        h.awaitSync;
        command.(\retrigger, 2, 1.0);
        0.1.wait; h.awaitSync;
        held[0].set(\t_reset, 1); entered[0].set(\t_reset, 1);
        0.1.wait; h.awaitSync;
        steady = h.readBus(held[1]); before = h.readBus(entered[1]);
        sampler = Synth(\strataCheckEnvLevelPair, [\in, channel.(move[0], move[1]), \level, state[\levels].index, \out, pairs],
            modulation[\fastModGroup], \addAfter);
        h.awaitSync;
        server.makeBundle(nil, {
            entered[0].set(\t_reset, 1);
            sampler.set(\t_start, 1);
            set.(move[0], move[1]);
        });
        0.1.wait; h.awaitSync;
        after = h.readBus(entered[1]); nodes = envNodes.value.size;
        early = h.readBus(pairs).clump(2);
        limit = steady[1] * block / fade * 1.05;
        check.(((steady[1] - 0.5).abs < 0.01) and: { before[0] < 1e-4 } and: { after[0] <= limit }
            and: { (after[1] - steady[1]).abs < 0.01 } and: { nodes == 1 }
            and: { early.every({ arg pair; (pair[0] < (steady[1] * 0.9)) and: { (pair[1] - pair[0]).abs < 1e-6 } }) },
            "envelopes: a route moved % ramps the channel it enters over 20 ms (largest step a block % against a ramp's %, before %; then % of %, % node; [entered, level bus] early %)"
                .format(move[2], after[0].round(0.0001), limit.round(0.0001), before[0], after[1].round(0.001), steady[1].round(0.001),
                    nodes, early.round(0.001)));
        [held, entered].do({ arg each; each[0].free; each[1].free });
        sampler.free; pairs.free;
        resetEnvelopes.value;
    });
    restoreVoices.value;
};

// A start from a hit is the pre-#1316 graph's, sample for sample (#1316):
// \strataCheckEnvPre1316 is \strataEnvelope as it was before the move ramp
// (no t_enter). A node of each, never moved, with the same controls on
// buses of their own, started in one bundle, gets the same hit in one
// bundle, a plain one and one that loops; a check-only comparer after both
// reads them every block from the hit: the largest difference is exactly
// 0, and the shape ran (its peak at least 0.9 of the depth)
checkHitUnchanged = {
    var fade = engine.fastLfoFadeSeconds, group = Group.after(modulation[\fastModGroup]);
    var outs = Bus.control(server, 4), sinks = Bus.control(server, 4), compared = Bus.control(server, 4), comparers, values;
    var settings = [[\loop, 0, \hold, 0.1], [\loop, 1, \hold, 0]];
    SynthDef(\strataCheckEnvPre1316, { arg out, depth = 0, attack = 0.005, decay = 0.2, sustain = 0, release = 0.2, curve = -4,
        loop = 0, hold = 0, t_hit = 0, gate = 1, t_fade = 0;
        var ended = LocalIn.kr(1, 1), held = sustain > 0, level = \level.kr(0), leave = \leave.kr(0);
        var trigger, shape, gateEnv, carried, sig;
        trigger = t_hit + ((loop > 0) * ended);
        shape = EnvGen.kr(Env([0, 1, sustain, sustain, 0], [attack, decay, hold * held, release * held], curve), trigger);
        LocalOut.kr(Done.kr(shape).max(PulseCount.kr(trigger) < 1));
        gateEnv = EnvGen.kr(Env.asr(fade, 1, fade), engine.openedGate(gate), doneAction: 2);
        carried = Latch.kr(In.kr(level), t_fade) * (1 - Sweep.kr(t_fade, fade.reciprocal)).max(0);
        sig = shape * depth.lag(fade) * gateEnv;
        ReplaceOut.kr(level, sig + (carried * BinaryOpUGen('==', leave, out)));
        Out.kr(out, sig);
        Out.kr(leave, carried);
    }).add;
    SynthDef(\strataCheckEnvCompare, { arg a, b, out, t_reset = 0;
        var x = In.kr(a, 1), y = In.kr(b, 1);
        Out.kr(out, [RunningMax.kr((x - y).abs, t_reset), RunningMax.kr(x, t_reset)]);
    }).add;
    h.awaitSync;
    server.makeBundle(nil, {
        settings.do({ arg extra, index;
            var common = [\depth, 0.8, \attack, 0.03, \decay, 0.05, \sustain, 0.6, \release, 0.05, \curve, -4] ++ extra;
            [\strataEnvelope, \strataCheckEnvPre1316].do({ arg name, which;
                var channel = (2 * index) + which;
                Synth(name, common ++ [\out, outs.index + channel, \level, sinks.index + channel, \leave, sinks.index + channel],
                    group, \addToHead);
            });
        });
    });
    comparers = settings.collect({ arg extra, index;
        Synth(\strataCheckEnvCompare, [\a, outs.index + (2 * index), \b, outs.index + (2 * index) + 1,
            \out, compared.index + (2 * index)], group, \addToTail)
    });
    h.awaitSync; 0.1.wait;
    server.makeBundle(nil, {
        group.set(\t_hit, 1);
        comparers.do(_.set(\t_reset, 1));
    });
    0.6.wait; h.awaitSync;
    values = h.readBus(compared).clump(2);
    check.(values.every({ arg pair; (pair[0] == 0) and: { pair[1] >= (0.8 * 0.9) } }),
        "envelopes: a start from a hit is the pre-#1316 graph's, sample for sample (never moved; [largest difference, peak] plain and looping: %)".format(values));
    group.free; h.awaitSync;
    [outs, sinks, compared].do(_.free);
};

// A second change of a route within 20 ms keeps the first one's fade whole
// (#1317): the held amp route (voice 4's destination 4, sustain 0.5) moved
// to voice 5, then 5 ms later either given another source or moved again
// to voice 6. Read right after fastModGroup, the channel the first change
// left steps from one block to the next by no more than a 20 ms ramp's
// (the level x a block / 20 ms, with 5 %), as does the channel the second
// change leaves; within 0.15 s the second change has been applied (the
// route's source or channel), the first channel reads 0, and the route has
// one node.
// What it measures is the engine's timing, in sclang's clock: the hold
// (envChangeSeconds, counted by envNow in wall time) between the first
// change's messages and the held one's. For its two cases every message to
// the server goes as a bundle stamped with sclang's wall time at its send
// and `latency` more (a stand-in for server.addr), so scsynth applies each
// at the moment the engine sent it, as long as it arrives within
// `latency`. Sent as they came, two changes the engine sent 21 ms apart
// could reach scsynth in one block when scsynth or the network thread was
// held (a loaded machine: one step of 0.50 seen, and failures at load
// averages of 43 to 145 on unchanged code, #1930). A held change applied
// early (no hold) is sent less than 20 ms after the first and still fails
checkSecondChange = {
    var block = server.options.blockSize / server.sampleRate, fade = engine.fastLfoFadeSeconds;
    var set = { arg source, voice;
        setEnv.(0, source, voice, 4, depth: 1.0, attack: 0.01, decay: 0.01, sustain: 0.5, release: 0.05) };
    var real = server.addr, latency = 0.2, stamp, stamped;
    // a bundle's time is counted from the sending thread's logical time
    stamp = { arg time; Main.elapsedTime - thisThread.seconds + latency + (time ? 0) };
    stamped = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
        hasBundle: false,
        sendMsg: { arg self ... msg; real.sendBundle(stamp.(nil), msg) },
        sendBundle: { arg self, time ... msgs; real.sendBundle(stamp.(time), *msgs) },
        sendClumpedBundles: { arg self, time ... msgs; real.sendClumpedBundles(stamp.(time), *msgs) },
        sendRaw: { arg self, raw; real.sendRaw(raw) },
        sendStatusMsg: { arg self; real.sendStatusMsg });
    gateVoice.(2, 1, 5.0);
    gateVoice.(3, 1, 5.0);
    h.awaitSync;
    server.addr = stamped;
    protect { [[3, 5, "a source change"], [2, 6, "a second move"]].do({ arg second;
        var first = tracker.(\strataCheckEnvStep, 4, 4, 2), middle = tracker.(\strataCheckEnvStep, 5, 4, 2);
        var steady, left, between, place, nodes, limit, applied;
        set.(2, 4);
        h.awaitSync;
        command.(\retrigger, 2, 1.0);
        0.1.wait; h.awaitSync;
        first[0].set(\t_reset, 1);
        0.1.wait; h.awaitSync;
        steady = h.readBus(first[1]);
        server.makeBundle(nil, { first[0].set(\t_reset, 1); middle[0].set(\t_reset, 1); set.(2, 5) });
        0.005.wait;
        set.(second[0], second[1]);
        0.15.wait; h.awaitSync;
        left = h.readBus(first[1]); between = h.readBus(middle[1]);
        place = state[\routes][0]; nodes = envNodes.value.size;
        applied = place.notNil and: { place[\source] == second[0] } and: { place[\channel] == channel.(second[1], 4) };
        limit = steady[1] * block / fade * 1.05;
        check.(((steady[1] - 0.5).abs < 0.01) and: { left[0] <= limit } and: { between[0] <= limit } and: { left[1].abs < 1e-6 }
            and: { applied } and: { nodes == 1 },
            "envelopes: a move and then % 5 ms later keep each left channel's fade whole (largest steps a block % and % against a ramp's %; first channel then %; the second change applied %, % node; every message stamped with its send time)"
                .format(second[2], left[0].round(0.0001), between[0].round(0.0001), limit.round(0.0001), left[1], applied, nodes));
        [first, middle].do({ arg each; each[0].free; each[1].free });
        resetEnvelopes.value;
    }) } { server.addr = real };
    restoreVoices.value;
};

// A held change is applied even when the route's node ended first
// (#1317): a move, a stop and a set with a new channel in one go (the set
// held: the move's fade runs), then the released node freed and its end
// handled at once, long before the hold's 21 ms (a stop's 20 ms release
// can end first by a hair). Within 0.15 s the route holds the last set: a
// place on its channel and source, running, with one node
checkHeldAfterEnd = {
    var set = { arg voice;
        setEnv.(0, 2, voice, 4, depth: 1.0, attack: 0.01, decay: 0.01, sustain: 0.5, release: 0.05) };
    var place, nodes, ended;
    gateVoice.(2, 1, 5.0);
    set.(4);
    h.awaitSync;
    command.(\retrigger, 2, 1.0);
    0.1.wait; h.awaitSync;
    set.(5);
    command.(\stopFastEnv, 0);
    set.(6);
    // the node freed, and its end handled at once (fastEnvEnded, as its
    // onFree calls it; the onFree's own call later finds the node no
    // longer its place's), inside the hold: the route is forgotten before
    // the held set goes
    state[\routes][0] !? { arg released; released[\synth] !? { arg synth;
        server.sendMsg('/n_free', synth.nodeID);
        engine.areaCall(\fastEnvEnded, 0, synth);
    } };
    ended = state[\routes][0].isNil;
    0.15.wait; h.awaitSync;
    place = state[\routes][0]; nodes = envNodes.value;
    check.(ended and: { place.notNil } and: { place[\running] == true } and: { place[\source] == 2 } and: { place[\channel] == channel.(6, 4) }
        and: { nodes.size == 1 },
        "envelopes: a held change is applied when the route's node ended first (ended first %; then place %, running %, channel % of %, % node)".format(
            ended, place.notNil, place !? { place[\running] }, place !? { place[\channel] }, channel.(6, 4), nodes.size));
    resetEnvelopes.value;
    restoreVoices.value;
};

// A held change that sclang applies late dates its route's next fade
// window from when it was applied, not from when its release was
// scheduled (#1340: in a late SystemClock callback, SystemClock.seconds is
// the scheduled time). The held amp route (voice 4's destination 4,
// sustain 0.5), every change made from a SystemClock callback as a held
// release is: moved to voice 5 at T, then to voice 6 at T + 5 ms (held
// until T + 21.3 ms), with the interpreter busy from T + 15 ms to T + 42
// ms, so the held move is applied at T + 42 ms or later; then moved back
// to voice 4 at T + 43 ms, just after the window its scheduled release
// would have dated (T + 42.7 ms). The window must end at least
// envChangeSeconds after the busy spell ended (before the held move could
// go), and the third move must be held. Read right after fastModGroup,
// the channel the held move left (voice 5's) steps from one block to the
// next by no more than a 20 ms ramp's (the level x a block / 20 ms, with
// 5 %): a third move applied with the late one, before the fix, stepped
// it 0.5 in one block whenever both reached the server in one period.
// Within 0.4 s the third move has been applied, with one node.
// Only the release may run late, from the check's own busy spell: an
// attempt where sclang itself ran a callback of the scenario (the
// moves', the busy spell's start) more than lateLimit late is not clean
// (a stall of 21 ms or more moves the windows the check compares) and is
// run again, up to attempts times; the check judges the first clean
// attempt, and an attempt whose callbacks all ran on time shows the
// fault whether or not the fix is in (the late release is the busy
// spell's, and the third move's time is its scheduled one)
checkLateRelease = {
    var block = server.options.blockSize / server.sampleRate, fade = engine.fastLfoFadeSeconds;
    var attempts = 3, lateLimit = 0.01, go, attempt, result, tried = 0, lateness = [], limit;
    go = { arg voice; engine.setFastEnv(0, 2, voice, 4, 1.0, 0.01, 0.01, 0.5, 0.05, -4.0, 0) };
    // one run of the scenario: what it measured, and how late sclang ran
    // the scenario's own callbacks (the largest, s)
    attempt = {
        var left, steady, place, times = (late: 0);
        var late = { times[\late] = times[\late].max(Main.elapsedTime - SystemClock.seconds) };
        gateVoice.(2, 1, 5.0);
        h.awaitSync;
        go.(4);
        h.awaitSync;
        command.(\retrigger, 2, 1.0);
        0.2.wait; h.awaitSync;
        left = tracker.(\strataCheckEnvStep, 5, 4, 2);
        steady = tracker.(\strataCheckEnvStep, 4, 4, 2);
        h.awaitSync; 0.1.wait; h.awaitSync;
        times[\steady] = h.readBus(steady[1])[1];
        steady[0].free; steady[1].free;
        SystemClock.sched(0.05, {
            var start = SystemClock.seconds;
            late.value;
            left[0].set(\t_reset, 1);
            go.(5);
            SystemClock.sched(0.005, { late.value; go.(6); times[\secondHeld] = state[\held][0].notNil; nil });
            SystemClock.sched(0.015, {
                var until = start + 0.042;
                late.value;
                while { Main.elapsedTime < until } { };
                times[\busyEnd] = Main.elapsedTime;
                nil
            });
            SystemClock.sched(0.043, {
                late.value;
                times[\window] = state[\routes][0] !? { arg each; each[\fadeUntil] };
                go.(4);
                times[\thirdHeld] = state[\held][0].notNil;
                nil
            });
            nil
        });
        0.4.wait; h.awaitSync;
        times[\step] = h.readBus(left[1])[0];
        left[0].free; left[1].free;
        place = state[\routes][0];
        times[\nodes] = envNodes.value.size;
        times[\applied] = place.notNil and: { place[\channel] == channel.(4, 4) };
        resetEnvelopes.value;
        restoreVoices.value;
        times
    };
    while { tried < attempts and: { result.isNil or: { result[\late] > lateLimit } } } {
        result = attempt.value;
        tried = tried + 1;
        lateness = lateness.add((result[\late] * 1000).round(0.01));
    };
    limit = result[\steady] * block / fade * 1.05;
    if (result[\late] > lateLimit) {
        // sclang stalled in every attempt: nothing measured cleanly, which
        // says nothing of the fix, nor fails it; the unmeasured line (the
        // runner and the 3.13 classifier count them, #1375) names the stalls
        h.notMeasured("envelopes: a held change applied late dates the route's next fade window from when it ran: sclang ran the scenario's callbacks late in all % attempts (largest lateness ms %, over %)".format(
            tried, lateness, (lateLimit * 1000).round(0.01)));
    } {
        check.((result[\secondHeld] == true) and: { result[\busyEnd].notNil } and: { result[\window].notNil }
            and: { result[\window] >= (result[\busyEnd] + engine.envChangeSeconds) } and: { result[\thirdHeld] == true }
            and: { ((result[\steady] - 0.5).abs < 0.01) } and: { result[\step] <= limit } and: { result[\applied] } and: { result[\nodes] == 1 },
            "envelopes: a held change applied late dates the route's next fade window from when it ran (attempt % of %, largest lateness ms per attempt %; second move held %; window ends % ms after the busy spell, at least % needed; third move held %; left channel's largest step a block % against a ramp's %; third move applied %, % node)".format(
                tried, attempts, lateness, result[\secondHeld],
                result[\window] !? { arg window; result[\busyEnd] !? { arg busyEnd; ((window - busyEnd) * 1000).round(0.01) } },
                (engine.envChangeSeconds * 1000).round(0.01), result[\thirdHeld], result[\step].round(0.0001), limit.round(0.0001),
                result[\applied], result[\nodes]));
    };
};

// Every node writes only its own engine's channels: a second engine on the
// server (freeze.scd's) rebuilds \strataEnvelope with its own sink as the
// default of level and leave, and that engine's bus is freed with it. Here
// the def is rebuilt with a scratch bus as the sink (set to a sentinel),
// then a route starts a node, which must get this engine's sink: the
// scratch sink keeps its sentinel (a node writing it would overwrite it
// with 0, as the first writer of a block)
checkOwnSink = {
    var levels = state[\levels], scratch = Bus.control(server, routes + 1), sentinel = 0.75, kept, nodes;
    scratch.setAll(sentinel);
    protect {
        state[\levels] = scratch;
        engine.areaCall(\addEnvelopeDefs);
    } { state[\levels] = levels };
    h.awaitSync;
    setEnv.(0, 5, 5, 2);
    h.awaitSync; 0.2.wait; h.awaitSync;
    kept = h.readBusValue(Bus.new(\control, scratch.index + routes, 1, server));
    nodes = envNodes.value.size;
    resetEnvelopes.value;
    engine.areaCall(\addEnvelopeDefs);
    h.awaitSync;
    scratch.free;
    check.((kept == sentinel) and: { nodes == 1 },
        "envelopes: a node started after the def was rebuilt with another sink writes nothing outside its own engine's channels (the other sink % of %, % node)".format(
            kept, sentinel, nodes));
};

// A voice that is not gated holds nothing, whatever its gateSeconds: the
// release follows the decay at once. Voice 6 has never had a seqGate (nil
// until Lua sends one), and one with seqGate 0 sent is the same
checkUngated = {
    var never = engine.grainControls[6][\seqGate].isNil, times = [0.048, 0.12, 0.2], values, sent;
    command.(\setGrainParam, 6, \gateSeconds, 0.3);
    setEnv.(0, 6, 6, 2);
    h.awaitSync; 0.05.wait;
    values = sampleHit.(6, 2, times);
    gateVoice.(6, 0, 0.3);
    h.awaitSync;
    sent = sampleHit.(6, 2, times);
    check.(never and: { [values, sent].every({ arg each; (each.size == 3) and: { (each[0] - 1).abs < 0.05 } and: { each[1] < 0.3 }
        and: { each[2].abs < 1e-3 } }) },
        "envelopes: an ungated voice's hold is 0 (the release follows the decay at once; gateSeconds 0.3, no seqGate yet: %; at % s: % with no seqGate, % with seqGate 0)".format(
            never, times, values.round(0.001), sent.round(0.001)));
    restoreVoices.value;
    resetEnvelopes.value;
};

// Sustain 0 is an attack and a decay, whatever the hold: a gated voice with
// gateSeconds 0.3 reads 0 from the decay's end, through what would be its hold
checkSustainZero = {
    var times = [0.048, 0.12, 0.2, 0.35], values;
    gateVoice.(4, 1, 0.3);
    setEnv.(0, 4, 4, 3, sustain: 0.0);
    h.awaitSync; 0.05.wait;
    values = sampleHit.(4, 3, times);
    check.((values.size == 4) and: { (values[0] - 1).abs < 0.05 } and: { values.drop(1).every({ arg value; value.abs < 1e-3 }) },
        "envelopes: sustain 0 is attack and decay whatever the hold (gateSeconds 0.3; at % s: %)".format(
            times, values.round(0.001)));
    restoreVoices.value;
    resetEnvelopes.value;
};

// A hit in the middle of the release (linear: curve 0) starts the attack
// from the level it has reached, 0.25 at 0.2 s, with no drop to 0 first:
// sampled from the second hit to the attack's end, every value is at least
// that level and none is below the one before, and the attack reaches 1
checkFromLevel = {
    var times = [0.19, 0.2, 0.2014, 0.2027, 0.205, 0.21, 0.23, 0.25], values, rising;
    var sampler = tracker.(\strataCheckEnvSampler, 6, 0, 8, [\times, times]);
    setEnv.(0, 6, 6, 0, attack: 0.05, decay: 0.05, sustain: 0.5, release: 0.2, curve: 0.0);
    h.awaitSync; 0.05.wait;
    server.makeBundle(0.1, { command.(\retrigger, 6, 1.0); sampler[0].set(\t_start, 1) });
    server.makeBundle(0.3, { command.(\retrigger, 6, 1.0) });
    0.5.wait; h.awaitSync;
    values = h.readBus(sampler[1]);
    rising = (2 .. (values.size - 1)).every({ arg index; values[index] >= (values[index - 1] - 1e-4) });
    check.((values.size == 8) and: { (values[0] - 0.275).abs < 0.03 } and: { values.drop(1).every({ arg value; value > 0.2 }) }
        and: { rising } and: { (values.last - 1).abs < 0.05 },
        "envelopes: a hit during the release starts the attack from the level it is at (no drop to 0 first: at %, s after the first hit, %; the second hit at 0.2 s)".format(
            times, values.round(0.001)));
    sampler[0].free; sampler[1].free;
    resetEnvelopes.value;
};

// Loop on: the envelope starts again each time it ends, with no hit and its
// voice stopped (0.04 s of attack and decay and three blocks a cycle:
// about 11 in 0.5 s, counted in a window the server times);
// with loop off it never starts without a hit, and a route that never ran
// starts once its loop is set
checkLoop = {
    var looped = tracker.(\strataCheckEnvCount, 5, 4), still = tracker.(\strataCheckEnvCount, 5, 3), counts, later;
    setEnv.(0, 5, 5, 4, attack: 0.02, decay: 0.02, sustain: 0.0, release: 0.02, loop: 1);
    setEnv.(1, 5, 5, 3, attack: 0.02, decay: 0.02, sustain: 0.0, release: 0.02, loop: 0);
    h.awaitSync; 0.05.wait;
    [looped, still].do({ arg each; each[0].set(\t_reset, 1) });
    0.6.wait; h.awaitSync;
    counts = [looped, still].collect({ arg each; h.readBusValue(each[1]) });
    server.makeBundle(nil, {
        setEnv.(1, 5, 5, 3, attack: 0.02, decay: 0.02, sustain: 0.0, release: 0.02, loop: 1);
        still[0].set(\t_reset, 1, \window, 0.3);
    });
    h.awaitSync; 0.4.wait; h.awaitSync;
    later = h.readBusValue(still[1]);
    check.((engine.voiceRunning(5).not) and: { counts[0] >= 9 } and: { counts[0] <= 13 } and: { counts[1] == 0 } and: { later >= 4 },
        "envelopes: loop starts again at the end with no hit (cycles in 0.5 s: % with loop on, of about 11, % with it off; % in 0.3 s once a route that never ran is set to loop)".format(
            counts[0], counts[1], later));
    [looped, still].do({ arg each; each[0].free; each[1].free });
    resetEnvelopes.value;
};

// A looping envelope's period, in control blocks (#1301), which Lua's
// model (S.lib.envelopes) follows: each segment takes whole blocks (on
// 3.13, its time x the control rate, rounded down, and at least one: a
// hold or release of no time takes one), and the loop starts again a
// block after its end (the end reaches LocalIn a block later). The
// server's block is engine.envControlBlockFrames' (64), Lua's
// ENV.control_block (a unit test compares them). Three routes loop at once
// with no hit, sustain 0, for 3.2 s: attack 0.005 and decay 0.2 (the
// defaults, 0.205 s: 3 + 150 + 1 + 1 + 1 = 156 blocks, 0.208 s), 0.1 and
// 0.1 (75 + 75 + 3 = 153) and 0.0071 and 0.0502 (5.325 and 37.65 blocks:
// 5 + 37 + 3 = 45); every cycle measured has its count of blocks exactly.
// The three are the same on 3.14.1, whose EnvGen carries each segment's
// fraction into the next (none of them crosses a whole block)
checkLoopPeriod = {
    var settings = [[0.005, 0.2, 156], [0.1, 0.1, 153], [0.0071, 0.0502, 45]];
    var probes = settings.collect({ arg each, index; tracker.(\strataCheckEnvPeriod, 6, index, 3) }), values;
    settings.do({ arg each, index; setEnv.(index, 6, 6, index, attack: each[0], decay: each[1], sustain: 0.0, release: 0.2, loop: 1) });
    h.awaitSync; 0.3.wait;
    server.makeBundle(nil, { probes.do({ arg probe; probe[0].set(\t_reset, 1) }) });
    3.2.wait; h.awaitSync;
    values = probes.collect({ arg probe; h.readBus(probe[1]) });
    check.((server.options.blockSize == engine.envControlBlockFrames)
        and: { [settings, values].flop.every({ arg pair; var blocks = pair[0][2], read = pair[1];
            (read[0] >= ((3.2 * server.sampleRate / server.options.blockSize / blocks).floor - 1)) and: { read[1] == blocks } and: { read[2] == blocks } }) },
        "envelopes: a looping envelope's period is its segments in whole control blocks, each at least one, and a block to start again (server block % of %; [attack, decay, blocks]: %; [rises, shortest, longest]: %)".format(
            server.options.blockSize, engine.envControlBlockFrames, settings, values));
    probes.do({ arg probe; probe[0].free; probe[1].free });
    resetEnvelopes.value;
};

// Depth is the peak's: -2 reads -2; and two routes on one channel add
// (depths 0.3 and 0.2, sustain 1, a gated voice: 0.5 while both hold)
checkDepth = {
    var peak, both;
    setEnv.(0, 1, 3, 0, -2.0);
    h.awaitSync; 0.05.wait;
    peak = sampleHit.(3, 0, [0.048], 1);
    resetEnvelopes.value;
    gateVoice.(1, 1, 0.5);
    setEnv.(1, 1, 3, 2, 0.3, 0.01, 0.01, 1.0);
    setEnv.(2, 1, 3, 2, 0.2, 0.01, 0.01, 1.0);
    h.awaitSync; 0.05.wait;
    both = sampleHit.(3, 2, [0.1], 1);
    check.((peak.size == 1) and: { (peak[0] + 2).abs < 0.1 } and: { both.size == 1 } and: { (both[0] - 0.5).abs < 0.01 },
        "envelopes: depth -2 reads -2 at the peak, and two routes on one channel add (the peak %; 0.3 and 0.2 together %)".format(
            peak.round(0.001), both.round(0.001)));
    restoreVoices.value;
    resetEnvelopes.value;
};

// The series (design §7.3, as modulation's for the LFOs): starts, moves,
// shape sets, stops and stops re-set in the same tick, of the sixteen
// routes at 20 Hz for 2 s (seeded), with a hit on a random voice at every
// step. One tree read a step, asked for in the step's tick with no sync
// between: every envelope node on the server is its route's place's node,
// so at most one per route, a releasing one included; each running route
// has exactly one, writing its channel; each route stopped in the step
// before, 50 ms earlier, past its 20 ms release, has none and no place. A
// stop and the set after it in one tick can reach the server in two of its
// callbacks, the release ending before the re-gate (modulation's #677):
// the engine starts the route again when the node's end reaches sclang,
// and such a step waits for that (at most 0.5 s) and reads again
checkSeries = {
    var steps = 40, period = 0.05, wrong = List.new, maxNodes = 0, maxReleasing = 0, actions = Bag.new;
    var settings = Array.newClear(routes), stoppedBefore = [], t0, final, restarted = 0;
    var placeNodes = { (0 .. routes - 1).collect({ arg route; placeSynth.(route) !? _.nodeID }) };
    var breaks = { arg nodes, own, excused;
        var ids = nodes.collect(_[\id]);
        (ids.asSet.size != ids.size) or: { ids.any({ arg id; own.includes(id).not }) }
            or: { settings.any({ arg each, route;
                var node = nodes.detect({ arg node; node[\id] == own[route] });
                each.notNil and: { excused.includes(route).not }
                    and: { node.isNil or: { node[\controls][\out] != channel.(each[1], each[2]) } } }) }
    };
    var shape = { [exprand(0.001, 0.5), exprand(0.001, 0.5), 1.0.rand, exprand(0.001, 0.5), 8.0.rand2, 2.rand] };
    thisThread.randSeed = 3701;
    t0 = Main.elapsedTime;
    steps.do({ arg step;
        var stopped = List.new, regated = List.new, own, releasing, nodes, ids, ended;
        ((t0 + (period * step)) - Main.elapsedTime).max(0).wait;
        routes.do({ arg route;
            var action = [\start, \move, \set, \stop, \restart, \none].wchoose([0.25, 0.15, 0.15, 0.2, 0.15, 0.1].normalizeSum);
            var current = settings[route];
            if (current.isNil and: { [\move, \set, \restart].includes(action) }) { action = \start };
            actions.add(action);
            switch (action)
            { \start } { current = [7.rand, 7.rand, 5.rand, 4.0.rand2] ++ shape.value }
            { \move } { current = current.copy.put(1, 7.rand).put(2, 5.rand) }
            { \set } { current = current.keep(3) ++ [4.0.rand2] ++ shape.value }
            { \stop } { current = nil; command.(\stopFastEnv, route); stopped.add(route) }
            { \restart } { command.(\stopFastEnv, route); regated.add(route) };
            if (current.notNil and: { action != \none }) { command.(\setFastEnv, route, *current) };
            settings[route] = current;
        });
        command.(\retrigger, 7.rand, 1.0);
        own = placeNodes.value;
        releasing = (0 .. routes - 1).select({ arg route; state[\routes][route] !? { arg place; place[\running].not } ? false })
            .collect({ arg route; own[route] });
        nodes = envNodes.value;
        ids = nodes.collect(_[\id]);
        maxNodes = maxNodes.max(ids.size);
        maxReleasing = maxReleasing.max(ids.count({ arg id; releasing.includes(id) }));
        ended = regated.select({ arg route; ids.includes(own[route]).not });
        if (breaks.(nodes, own, ended)
            or: { stoppedBefore.any({ arg route; settings[route].isNil and: { own[route].notNil } }) }
            or: { ended.notEmpty and: {
                restarted = restarted + ended.size;
                h.waitFor({ ended.every({ arg route; placeSynth.(route) !? { arg synth; synth.nodeID != own[route] } ? false }) }, 0.5).not
                    or: { breaks.(envNodes.value, placeNodes.value, []) } } }) {
            wrong.add([step, ids.size]);
        };
        stoppedBefore = stopped;
    });
    routes.do({ arg route; command.(\stopFastEnv, route) });
    0.1.wait; h.awaitSync;
    final = envNodes.value;
    check.(wrong.isEmpty and: { maxNodes <= routes } and: { maxReleasing > 0 } and: { final.isEmpty }
        and: { state[\routes].every(_.isNil) } and: { state[\nodeChannels].isEmpty } and: { readAll.value.every(_ == 0) },
        "envelopes: one node per route through starts, moves, shape sets and stops at 20 Hz for 2 s, and none once stopped (at each step's commands every envelope node is its route's, a releasing one included, each running route has one on its channel, and each stopped a step before has none: steps wrong %, at most % nodes and % releasing at once, % left, % re-sets that found their node ended and waited for its restart, actions %)".format(
            wrong.keep(4), maxNodes, maxReleasing, final.size, restarted, actions.contents));
    resetEnvelopes.value;
};

// With the offset node paused (so only the routes write the channels): a
// stopped route's channel returns to 0 once no route writes it, keeping
// the other route's value meanwhile, and a moved route zeroes its old
// channel. The routes loop at a value that holds near their depth (a
// 1 ms attack and decay to sustain 1, then a linear 10 s release)
checkZeroing = {
    var holding = { arg route, voice, destination, depth;
        setEnv.(route, 0, voice, destination, depth, 0.001, 0.001, 1.0, 10.0, 0.0, 1);
    };
    var one, none, moved;
    withOffsetsPaused.({
        holding.(0, 2, 3, 0.3);
        holding.(1, 2, 3, 0.2);
        h.awaitSync; 0.1.wait;
        command.(\stopFastEnv, 0);
        h.awaitSync; 0.1.wait;
        one = readChannel.(2, 3);
        command.(\stopFastEnv, 1);
        h.awaitSync; 0.1.wait;
        none = readChannel.(2, 3);
        holding.(2, 2, 1, 0.4);
        h.awaitSync; 0.1.wait;
        holding.(2, 2, 4, 0.4);
        h.awaitSync; 0.1.wait;
        moved = [readChannel.(2, 1), readChannel.(2, 4)];
        command.(\stopFastEnv, 2);
        h.awaitSync; 0.1.wait;
    });
    check.(((one - 0.2).abs < 0.02) and: { none == 0 } and: { moved[0] == 0 } and: { (moved[1] - 0.4).abs < 0.02 },
        "envelopes: a stopped route's channel returns to 0, and a moved route zeroes its old channel (one of two stopped: %, of 0.2; both: %; moved: old % and new %, of 0.4)".format(
            one.round(0.001), none, moved[0], moved[1].round(0.001)));
    resetEnvelopes.value;
};

// Out-of-range indices and every continuous argument's non-finite value
// (NaN passes clip): each posts one line, records nothing, makes no node
// and changes no channel
checkIgnored = {
    var nan = 0.0 / 0.0;
    var env = { arg route, source, voice, destination, loop = 0; [\setFastEnv, route, source, voice, destination, 1.0, 0.05, 0.05, 0.5, 0.05, -4.0, loop] };
    var bad = [
        env.(16, 0, 0, 0), env.(-1, 0, 0, 0), env.(0, 7, 0, 0), env.(0, -1, 0, 0), env.(0, 0, 7, 0), env.(0, 0, -1, 0),
        env.(0, 0, 0, 5), env.(0, 0, 0, -1), env.(0, 0, 0, 0, 2), env.(0, 0, 0, 0, -1), env.(0.5, 0, 0, 0),
        [\stopFastEnv, 16], [\stopFastEnv, -1], [\stopFastEnv, 0.5]
    ] ++ (5 .. 10).collect({ arg index; env.(0, 0, 0, 0).put(index, nan) })
      ++ (5 .. 10).collect({ arg index; env.(0, 0, 0, 0).put(index, [inf, inf.neg][index % 2]) });
    var kept = state[\received].deepCopy, before = nodeCounts.value, lines = List.new, unchanged = List.new;
    modulation[\postIgnored] = { arg line; ignoredLines.add(line) };
    bad.do({ arg call;
        var count = ignoredLines.size;
        command.(*call);
        lines.add(ignoredLines.size - count);
        unchanged.add((state[\received].size == kept.size) and: { kept.keys.every({ arg key; kept[key] == state[\received][key] }) });
    });
    h.awaitSync;
    modulation[\postIgnored] = nil;
    check.(unchanged.every(_ == true) and: { lines.every(_ == 1) } and: { nodeCounts.value == before }
        and: { ignoredLines.every({ arg line; line.beginsWith("strata: ") }) } and: { readAll.value.every(_ == 0) }
        and: { state[\routes].every(_.isNil) },
        "envelopes: out-of-range indices and non-finite values are ignored, one line each, and change no channel (% calls; changed by %; lines %)".format(
            bad.size, bad.select({ arg call, index; unchanged[index].not }), lines.asSet.asArray));
};

// What the area leaves for the areas after it: no route, no node, every
// channel at 0, every voice stopped with the grain controls it found
checkLeft = {
    var running = (0 .. engine.numVoices - 1).select({ arg voice; engine.voiceRunning(voice) });
    var changed = (0 .. engine.numVoices - 1).reject({ arg voice; engine.grainControls[voice] == foundControls[voice] });
    check.(readAll.value.every(_ == 0) and: { envNodes.value.isEmpty } and: { state[\routes].every(_.isNil) }
        and: { running.isEmpty } and: { changed.isEmpty },
        "envelopes: the area leaves every channel at 0 (no route, % nodes; running voices %, grain controls changed on %)".format(
            envNodes.value.size, running, changed));
};

if (area.isNil or: { state.isNil }) {
    check.(false, "envelopes: the area runs at order 190 (no strataAreaEnvelopes)");
} {
    checkState.value;
    checkCommands.value;
    checkIgnored.value;
    checkPlaces.value;
    checkHits.value;
    checkShape.value;
    checkEdit.value;
    checkSourceChange.value;
    checkSourceFade.value;
    checkMoveFade.value;
    checkEnterRamp.value;
    checkHitUnchanged.value;
    checkSecondChange.value;
    checkHeldAfterEnd.value;
    checkLateRelease.value;
    checkOwnSink.value;
    checkUngated.value;
    checkSustainZero.value;
    checkFromLevel.value;
    checkLoop.value;
    checkLoopPeriod.value;
    checkDepth.value;
    checkSeries.value;
    checkZeroing.value;
    restoreVoices.value;
    checkLeft.value;
};
}
