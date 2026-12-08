// test/engine_check/structure.scd
// The engine's structure: every SynthDef is built, the command signatures,
// the state of a fresh engine (empty slots, synth sources, the live input),
// commands on a never-started voice, node ordering inside context.xg, and
// free (on a second engine, with fades still pending). Runs first, so the
// fresh-engine checks see the engine as alloc left it.
{ arg h;
var engine = h.engine, server = h.server, context = h.context;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var formatOf = { arg name; h.formatOf(name) };
var synthNames = { arg group; h.synthNames(group) };
var getControl = { arg synth, control; h.getControl(synth, control) };
var voiceDefs = h.voiceDefs, allDefs = h.allDefs, grainDefs = h.grainDefs, chainDefs = h.chainDefs;
var names, voiceNames, grainIndices, firstGrain, other, otherLine;

// free with fades still pending (#22, #47): with a long fade wait, a
// clear, a load and a recording on slots that running voices read (voices 1-3,
// engine 0-2, read slots 1-3), then free at once. Nothing that waited runs
// afterward: no zeroing, read or record synth reaches the freed buffers and
// nodes (the server reports no failure) and no slot change completes. Frees
// the engine (a second instance, so the other areas keep theirs).
var freeDuringPendingFades = { arg engine, stereoPath;
    var command = { arg name ... args; h.commandTo(engine, name, *args) };
    var fails = List.new, watcher = OSCFunc({ arg msg; fails.add(msg.copyRange(1, 2)) }, '/fail', server.addr), waiting;
    var sent, realAddr, nodeFrees, bufferFrees;
    engine.bufferFadeWait = 0.5;
    command.(\clearBuffer, 0);
    command.(\loadBuffer, 1, stereoPath, 0);
    command.(\recordBuffer, 2, 0.2, 1.0, 0, 0, 0, 0, 0);
    waiting = (0..2).every({ arg slot; engine.slotPlaying(slot) }) and: { engine.recordSynths[2].notNil };
    // every message free sends, in order (free yields only in its own
    // syncs, drainReplies, #1387, so only the engine's messages pass
    // through the recording address meanwhile; hasBundle: what the server's
    // status watcher asks of the address while free waits)
    // (Server.addr_ reads addr and isLocal; Server.sendMsg, listSendMsg,
    // sendBundle and listSendBundle all go through sendMsg and sendBundle)
    sent = List.new; realAddr = server.addr;
    protect {
        server.addr = (
            addr: realAddr.addr, port: realAddr.port, isLocal: realAddr.isLocal, hasBundle: false,
            sendMsg: { arg self ... msg; sent.add(msg); realAddr.sendMsg(*msg) },
            sendBundle: { arg self, time ... msgs; sent.addAll(msgs); realAddr.sendBundle(time, *msgs) }
        );
        h.freeEngine(engine);
    } { server.addr = realAddr };
    nodeFrees = sent.selectIndices({ arg msg; ["11", "/n_free", "n_free"].includesEqual(msg[0].asString) });
    bufferFrees = sent.selectIndices({ arg msg; ["32", "/b_free", "b_free"].includesEqual(msg[0].asString) });
    check.(nodeFrees.notEmpty and: { bufferFrees.notEmpty } and: { nodeFrees.maxItem < bufferFrees.minItem },
        "free sends every node free before any buffer free (node frees at %, buffer frees from %)".format(
            nodeFrees, bufferFrees.minItem));
    1.0.wait; h.awaitSync;
    watcher.free;
    check.(waiting and: { fails.isEmpty } and: { engine.bufferFrames[1] == 0 } and: { engine.recordSynths.every(_.isNil) },
        "free with a clear, a load and a recording waiting for their fade runs none of them (waiting %, server failures %)".format(
            waiting, fails));
};

// A group's own children, in order: one [node ID, def name] per child (the
// def name nil for a group), from one /g_queryTree
var childrenOf = { arg group;
    var condition = Condition(false), reply, children = List.new, index = 2, parse;
    OSCFunc({ arg msg; reply = msg; condition.test = true; condition.signal },
        '/g_queryTree.reply', server.addr, argTemplate: [0, group.nodeID]).oneShot;
    server.sendMsg('/g_queryTree', group.nodeID, 0);
    if (h.awaitReply(condition).not) { reply = [nil, 0, group.nodeID, 0] };
    // depth 0 is the group itself; a child is listed once its own children are read
    parse = { arg depth;
        var nodeID = reply[index], numChildren = reply[index + 1], def;
        index = index + 2;
        if (numChildren == -1) { def = reply[index].asSymbol; index = index + 1 } { numChildren.do({ parse.(depth + 1) }) };
        if (depth == 1) { children.add([nodeID, def]) };
    };
    parse.(0);
    children.asArray
};

// What an engine still holds after free: [nodes in its context's engine
// group, buses not freed, buffers not freed] (nil state, never made, counts
// as freed)
// line: the delay's line, held before free (freeDelayLine forgets it, so
// a freed engine's state no longer names it; #807); the engine's own while
// it still holds one
var engineLeft = { arg target, line;
    var rings = target.areaState[\rings], record = target.areaState[\record], mix = target.areaState[\mix];
    var outRings = target.areaState[\outRings] ? ();
    var buses = [target.inputBus, target.silentBus, target.mainBus, target.filterBus, target.delayBus, target.reverbBus]
        ++ target.granBuses ++ target.modBuses ++ target.recordFrameBuses ++ (rings[\phaseBuses] ? [])
        ++ (outRings[\phaseBuses] ? [])
        ++ (record[\headBuses] ? []) ++ (record[\voiceTaps] ? []) ++ [record[\tapSink], record[\idleHead]]
        ++ [\delaySend, \reverbSend, \delaySendPost, \reverbSendPost].collect({ arg name; mix[name] })
        ++ (mix[\synthPaths] ? []) ++ (mix[\otherPaths] ? []);
    var buffers = (target.areaState[\grains][\windowBank] ? []) ++ target.buffersL ++ target.buffersR
        ++ (rings[\voiceL] ? []) ++ (rings[\voiceR] ? []) ++ [rings[\inputL], rings[\inputR], target.areaState[\scale][\buffer]]
        ++ (target.areaState[\waveform][\peakBuffers] ? []) ++ (outRings[\left] ? []) ++ (outRings[\right] ? [])
        ++ (target.areaState[\effects][\shimmerRings] ? []) ++ (target.areaState[\effects][\delayLine] ? line ? []);
    [childrenOf.(target.context.xg).size, buses.count({ arg bus; bus.notNil and: { bus.index.notNil } }),
        buffers.count({ arg buffer; buffer.notNil and: { buffer.bufnum.notNil } })]
};

// free runs every area's stop and free though one raises (#499): a
// check-only area between the rings (70) and the scale (80), whose stop and
// free raise, is put into a second engine's areas. free reports each (one
// invariant line, captured here), runs on, and leaves no node, bus or
// buffer. Before the fix the first raise ended free: every stop below it
// and every free were skipped.
var checkFreeContained = {
    var target = h.startEngine, lines = List.new, raised, areas, left, delayLine, pastStop;
    target.postInvariantWarning = { arg line; lines.add(line) };
    delayLine = target.delayLine;
    areas = target.instVarAt(\areas);
    // (pastStop: as the engine runs, then as an area's stop meets it, #942)
    pastStop = [target.tryPerform(\pastStop)];
    target.instVarPut(\areas, areas.select({ arg area; area[\order] < 75 })
        ++ [(name: \checkRaises, order: 75,
            stop: { pastStop = pastStop.add(target.tryPerform(\pastStop)); Error("check: this area's stop raises").throw },
            free: { Error("check: this area's free raises").throw })]
        ++ areas.select({ arg area; area[\order] > 75 }));
    try { h.freeEngine(target) } { arg error; raised = error };
    h.freeEngine(target);  // (the commands back to h.engine, should free have raised)
    h.teardownSync("free engine after an area hook");
    left = engineLeft.(target, delayLine);
    check.(raised.isNil and: { delayLine.size == 2 } and: { left == [0, 0, 0] },
        "structure: free frees every node, bus and buffer though an area's stop and free raise (#499; raised: %, left nodes, buses, buffers: %)".format(
            raised !? _.errorString, left));
    // (the message never quotes the lines: run_engine_check.sh would fail on them)
    check.((lines.size == 2) and: { lines.every({ arg line; line.find("checkRaises").notNil }) }
        and: { lines.any({ arg line; line.find("'s stop raised").notNil }) } and: { lines.any({ arg line; line.find("'s free raised").notNil }) },
        "structure: free reports each area phase that raised, by name (% lines)".format(lines.size));
    check.((pastStop[0] == false) and: { pastStop[1] == true },
        "structure: pastStop is false while the engine runs and true once free has begun the stop phase (#942; running, then in an area's stop: %)".format(pastStop));
};

// What an engine's alloc and free make the server send sclang (#1387):
// every reply from the server's address, by kind, and by stretch: the
// replies between two /synced, which are those of what was sent between
// two of sclang's waits, so what can pile up at sclang's socket while it
// runs on (sclang's own /status.reply left out). On a Pi 4 that socket
// holds about 190 small replies (a first run, about 248 behind one
// stretch, lost about 60): a reload once lost the /synced norns' own
// unbounded sync waits for after free, and no engine loaded. So no
// stretch of an alloc or a free may pass its replyStretchCeilings, and
// free returns with every reply read: none comes between its return and the
// /synced of a sync sent then (norns' deinit's). The totals are pinned
// too (replyTotalCeilings), so a change that adds a flood of nodes or
// buffers is seen. The engine is a second one, built up to the most a
// played session holds (#1815): its seven voices started, the full note
// pool (notePoolMax extra notes), every engine LFO, scatter, every
// envelope route held by its loop and fired, a recording armed in every
// slot (waiting for a level silence never reaches), then every voice
// switched to the input, so each holds a fading set; freed once the
// switches' cuts have ended (117 /n_end at the head). Free's stop pass
// is drained once, at its end, so its stretch is an /n_end for every node
// the engine holds; the alloc's largest are the defs (74), and the window
// bank's 120 buffers go in chunks of windowBankChunk (40) with a drain
// between, each way (#1387's review), as the sliced Stretch tables' 128
// go in chunks of drainBatch (40, #1846), so alloc's ceiling is 95. Free's is
// set from the socket with a stated margin (#2056): about 190 replies, the
// lower of the two device estimates (the first run's above, and about 210
// of Strata's datagrams in its 180224 bytes in #1391's device run,
// command-loss.md), which differ by about 20; less what this session cannot
// hold (a switch's 50 ms cutting sets, 14 own and 16 note synths, and the
// copy writers of 7 frozen input or voice-source voices: 37); less a margin
// of 23, more than those 20: 130 (130 + 37 = 167; lifecycle.md, What the
// start and the free send sclang).
var replyStretchCeilings = (alloc: 95, free: 130), replyTotalCeilings = (alloc: 500, free: 480);
var checkReplyFlood = {
    var counts = Dictionary.new, stretches = List.new, stretch = 0, total = 0, counting = false, freed = false, left = 0;
    var counter, target, alloc, free, nodes, seconds = ();
    var take = { var taken = (counts: counts, stretches: stretches.add(stretch).asArray, total: total);
        counts = Dictionary.new; stretches = List.new; stretch = 0; total = 0; taken };
    counter = { arg msg, time, addr;
        var key = msg[0].asString;
        if (counting and: { addr == server.addr } and: { key != "/status.reply" }) {
            if (key == "/done") { key = key ++ " " ++ msg[1].asString };
            if ((key == "/n_end") or: { key == "/n_go" }) { key = key ++ if (msg[5] == 1) { " group" } { " synth" } };
            counts[key] = (counts[key] ? 0) + 1;
            total = total + 1;
            if (key == "/synced") { stretches.add(stretch); stretch = 0; freed = false } {
                stretch = stretch + 1;
                if (freed) { left = left + 1 };
            };
        };
    };
    thisProcess.addOSCRecvFunc(counter);
    protect {
        counting = true;
        seconds[\alloc] = Main.elapsedTime;
        target = h.startEngine;
        seconds[\alloc] = Main.elapsedTime - seconds[\alloc];
        alloc = take.value;
        h.commandTo(target, \setNotePool, target.notePoolMax);
        target.numVoices.do({ arg voice; h.commandTo(target, \voiceOn, voice, 110.0 + voice, 0.2, 0.0, 0.1, 10.0, 1.0) });
        // the extra notes slot by slot across the voices, until the pool is full
        target.notePoolMax.do({ arg note;
            var voice = note % target.numVoices, slot = (note div: target.numVoices) + 1;
            h.commandTo(target, \noteOn, voice, slot, 60.0 + slot, 261.6, 1.0, 0.8);
        });
        target.numFastLfos.do({ arg lfo; h.commandTo(target, \setFastLfo, lfo, lfo % target.numVoices, 0, 0, 1.0, 0.1, 0.0) });
        h.commandTo(target, \setScatter, 0.5, 0.2, 31, 127);
        target.numEnvRoutes.do({ arg route;
            var voice = route % target.numVoices;
            h.commandTo(target, \setFastEnv, route, voice, voice, route % 5, 0.5, 0.01, 0.1, 0.8, 1.0, 0.0, 1);
        });
        target.numVoices.do({ arg voice; h.commandTo(target, \retrigger, voice, 0.8) });
        target.numBuffers.do({ arg slot; h.commandTo(target, \recordBuffer, slot, 1.0, 1.0, 0.0, 0, 0.9, 0, 0.0, -1.0) });
        h.awaitSync("reply flood: the session started"); 0.3.wait;
        target.numVoices.do({ arg voice; h.commandTo(target, \setGrainSource, voice, 9) });
        h.awaitSync("reply flood: every voice switched"); 0.3.wait;
        nodes = h.synthNames(target.context.xg).size;
        take.value;
        seconds[\free] = Main.elapsedTime;
        h.freeEngine(target);
        seconds[\free] = Main.elapsedTime - seconds[\free];
        freed = true;
        h.awaitSync("reply flood: after free");
        free = take.value;
    } { counting = false; thisProcess.removeOSCRecvFunc(counter) };
    [[\alloc, alloc], [\free, free]].do({ arg pair;
        var name = pair[0], taken = pair[1];
        // (the time the build or the free took, for the notes: lifecycle.md)
        check.(taken[\stretches].maxItem <= replyStretchCeilings[name],
            "structure: no stretch of an engine's % passes % replies to sclang (#1387, #1815; % in all, stretches %: %; % s)".format(
                name, replyStretchCeilings[name], taken[\total], taken[\stretches], taken[\counts].asSortedArray, seconds[name].round(0.001)));
        check.(taken[\total] <= replyTotalCeilings[name],
            "structure: an engine's % makes the server send sclang at most % replies (#1387; %, % synths running)".format(
                name, replyTotalCeilings[name], taken[\total], if (name == \free) { nodes } { 0 }));
    });
    check.(left == 0, "structure: free returns with every reply read: none before the /synced of a sync sent then (#1387; % came)".format(left));
};

// A second free while the first waits (#1387's review): norns' deinit runs
// in a routine and free now waits for the server between areas, so a
// second /engine/load meanwhile calls free on the same engine again, which
// re-entered its areas half freed (areas is cleared only by a failed
// alloc). The second call waits for the first and frees nothing itself. The
// highest area's stop starts the second free (it runs while the first
// waits in the stop pass's drain), and the waveform area's free counts its
// runs.
var checkFreeReentry = {
    var target = h.startEngine, areas = target.instVarAt(\areas), order = List.new, runs = 0, forked = false;
    var last = areas.last, waveform = areas.detect({ arg area; area[\name] == \waveform });
    var stopBefore = last[\stop], freeBefore = waveform[\free];
    last[\stop] = {
        stopBefore.value;
        if (forked.not) { forked = true; Routine({ target.free; order.add(\second) }).play(SystemClock) };
    };
    waveform[\free] = { runs = runs + 1; freeBefore.value };
    h.freeEngine(target);
    order.add(\first);
    h.waitFor({ order.size == 2 }, 5);
    check.(forked and: { runs == 1 } and: { order.asArray == [\first, \second] },
        "structure: a second free while the first waits for the server waits for it and frees nothing again (#1387; second begun %, the waveform area's free ran % times, returns %)".format(
            forked, runs, order.asArray));
    // what free leaves to say a free is under way keeps no thread, function
    // or condition (round 2: on norns the first free's thread is Crone's
    // setEngine fork, whose function keeps its home frames, #211)
    {
        var kept = (target.areaState[\freeing] ? ()).values.select({ arg value;
            value.isKindOf(Thread) or: { value.isKindOf(Function) } or: { value.isKindOf(Condition) } });
        check.(target.areaState[\freeing].notNil and: { kept.isEmpty },
            "structure: once free has returned, its record of the free under way holds no thread, function or condition (#211, #1387; %)".format(
                target.areaState[\freeing] !? { arg freeing; freeing.keys.asArray.sort.collect({ arg key; [key, freeing[key].class] }) }));
    }.value;
    h.teardownSync("free engine twice");
};

// A free whose routine dies part way (#1387's review, round 2): norns'
// deinit waits on free with no bound, so a second free waiting on a first
// that never finishes would hang every later engine load. A first free
// stopped in its stop pass's drain: the second waits its bound
// (freeWaitSeconds, here 3 x a give-up of 0.4 s), posts one line and frees
// nothing (no area's stop or free runs again). A first free that raises
// outside every area's try (its stop pass's drain, given a give-up
// serverReply cannot add to): its ensure marks the free done, so the
// second returns at once, freeing nothing. Each engine's free pass, which
// the dead free never reached, is run alone afterward.
var checkFreeAfterDeadFirst = {
    var finishFree = { arg target, areas;
        target.areaState[\freeing] = nil;
        target.runAreaPhases(areas, \free);
        target.instVarPut(\areas, nil);  // (h.freeEngine's free then returns at once)
        h.freeEngine(target);
    };
    var counted = { arg target, areas, counts, onLastStop;
        var waveform = areas.detect({ arg area; area[\name] == \waveform }), freeBefore = waveform[\free], stopBefore = areas.first[\stop];
        waveform[\free] = { counts[\frees] = counts[\frees] + 1; freeBefore.value };
        areas.first[\stop] = { stopBefore.value; counts[\stops] = counts[\stops] + 1; onLastStop.value };
    };
    // (the second free in a routine of its own, waited for past its bound,
    // so a free that never returns fails the check instead of hanging it)
    var secondFree = { arg target, wait;
        var returned = false, start = Main.elapsedTime;
        Routine({ target.free; returned = true }).play(SystemClock);
        h.waitFor({ returned }, wait);
        [returned, Main.elapsedTime - start]
    };
    var target, areas, counts, first, second, elapsed, bound, given, raised;
    // the first free stopped part way
    target = h.startEngine; areas = target.instVarAt(\areas); counts = (frees: 0, stops: 0);
    counted.(target, areas, counts, { if (counts[\stops] == 1) { SystemClock.sched(0, { first.stop; nil }) } });
    target.syncGiveUpSeconds = 0.4;
    first = Routine({ target.free }).play(SystemClock);
    h.waitFor({ counts[\stops] == 1 }, 3); 0.1.wait;
    bound = if (target.respondsTo(\freeWaitSeconds)) { target.freeWaitSeconds } { 1.2 };
    second = secondFree.(target, bound + 1.5);
    elapsed = second[1];
    given = target.areaState[\freeGivenUp];
    check.(second[0] and: { counts[\stops] == 1 } and: { counts[\frees] == 0 } and: { elapsed >= (bound - 0.1) } and: { elapsed < (bound + 1) }
        and: { (given !? { given[\count] == 1 }) == true }
        // (the line says the first may still finish, and when to restart)
        and: { ["may still finish", "SYSTEM > RESTART"].every({ arg words; given[\line].find(words).notNil }) },
        "structure: a second free whose first was stopped part way waits its bound, posts one line saying the first may still finish and when to restart norns, and frees nothing (#1387; bound %, returned %, after % s, stops %, frees %, lines %, the line's advice %)".format(
            bound, second[0], elapsed.round(0.01), counts[\stops], counts[\frees], given !? { given[\count] },
            given !? { ["may still finish", "SYSTEM > RESTART"].collect({ arg words; given[\line].find(words).notNil }) }));
    target.syncGiveUpSeconds = nil;
    finishFree.(target, areas);
    h.teardownSync("free engine after a stopped free");
    // the first free raising part way
    target = h.startEngine; areas = target.instVarAt(\areas); counts = (frees: 0, stops: 0);
    counted.(target, areas, counts, nil);
    target.syncGiveUpSeconds = ();  // (start + () raises in serverReply)
    first = Routine({ raised = try { target.free; false } { true } }).play(SystemClock);
    h.waitFor({ raised.notNil }, 3);
    target.syncGiveUpSeconds = nil;
    second = secondFree.(target, 2);
    elapsed = second[1];
    check.((raised == true) and: { second[0] } and: { counts[\stops] == 1 } and: { counts[\frees] == 0 } and: { elapsed < 0.5 }
        and: { target.areaState[\freeGivenUp].isNil },
        "structure: a second free whose first raised part way returns at once, freeing nothing (#1387; first raised %, returned %, after % s, stops %, frees %)".format(
            raised, second[0], elapsed.round(0.01), counts[\stops], counts[\frees]));
    0.2.wait;  // (the raised drain's /synced ends its responder)
    finishFree.(target, areas);
    h.teardownSync("free engine after a raised free");
};

// An engine built with the server's address replaced by a forwarding
// stand-in (#1386): every call reaches the server but the messages drop
// rejects, and each call's messages are kept as one unit (a message, or a
// bundle as makeBundle sends it). Returns [engine, units]. (The stand-in
// carries what the build and the server's status watcher ask of an
// address; strataSync's and the check's responders match it by addr and
// port.)
var buildThrough = { arg drop;
    var real = server.addr, units = List.new, standIn, target;
    var pass = { arg msgs; var kept = msgs.reject({ arg msg; drop.(msg, msgs) }); units.add(msgs); kept };
    standIn = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
        hasBundle: false,
        sendMsg: { arg self ... msg; if (pass.([msg]).notEmpty) { real.sendMsg(*msg) } },
        sendBundle: { arg self, time ... msgs; var kept = pass.(msgs); if (kept.notEmpty) { real.sendBundle(time, *kept) } },
        sendClumpedBundles: { arg self, time ... msgs; var kept = pass.(msgs); if (kept.notEmpty) { real.sendClumpedBundles(time, *kept) } },
        sendRaw: { arg self, raw; units.add([raw]); real.sendRaw(raw) },
        sendStatusMsg: { arg self; real.sendStatusMsg });
    server.addr = standIn;
    protect { target = h.startEngine } { server.addr = real };
    [target, units.asArray]
};
// A message's command, whatever form sclang gave it (9, '/s_new', "s_new")
var commandOf = { arg msg;
    var name = msg[0];
    case { name == 9 } { \s_new } { name == 21 } { \g_new }
        { name.isKindOf(Symbol) or: { name.isKindOf(String) } } { name.asString.replace("/", "").asSymbol } { nil }
};
// A stage's /s_new (\strataVoiceMix) for the voice
var isStageOf = { arg msg, voice;
    var at = msg.detectIndex({ arg item; item.asString == "voice" });
    (commandOf.(msg) == \s_new) and: { msg[1].asString == "strataVoiceMix" } and: { at.notNil } and: { msg[at + 1] == voice }
};

// A ring writer lost at the engine's start whose start judgment
// (judgeWriterStart, 0.5 s after it) comes before the start's check's
// answer (#1396: the check's first /g_queryTree withheld, so its answer
// comes with the resend a second later). The judgment found the writer
// missing and forgot it, then the check started it again under its old
// id: the server ran a writer the engine no longer held, and the voice's
// freeze did nothing all session. The judgment waits for the start's
// check, which owns a node lost at the start until it has answered: the
// engine ends its start holding, under the voice's ringWrite key, the one
// writer the server runs for the ring, and a hold freeze pauses it.
var checkStartCheckBeforeJudgment = {
    var writers = 0, queries = 0, built = buildThrough.({ arg msg, unit;
        ((commandOf.(msg) == \s_new) and: { msg[1].asString == "strataRingWrite" } and: { writers = writers + 1; writers == 3 })
        or: { (commandOf.(msg) == \g_queryTree) and: { queries = queries + 1; queries == 1 } }
    }), target = built[0];
    var key = target.ringWriterKeys[2], phase = target.areaState[\rings][\phaseBuses][2], nodes, held, first, paused;
    h.awaitSync("start check before judgment");
    (2 * target.startConfirmWait).wait;
    nodes = childrenOf.(target.voiceGroup).select({ arg node; node[1] == \strataRingWrite }).collect(_[0]);
    held = target.ringWriterKeys.collect({ arg each; target.synths[each] !? _.nodeID });
    h.commandTo(target, \setGrainParam, 2, \freeze, 1.0);
    h.awaitSync("start check before judgment: a hold"); 0.1.wait;
    first = h.readBusValue(phase); 0.2.wait;
    paused = h.readBusValue(phase) == first;
    h.commandTo(target, \setGrainParam, 2, \freeze, 0.0);
    check.((queries >= 2) and: { target.synths[key].notNil } and: { nodes == held } and: { paused },
        "structure: a ring writer lost at the start and judged before the start's check answers is the engine's writer once the check starts it again, and a hold freeze pauses its ring (#1396; queries %, the engine holds %, voiceGroup's writers %, ring paused %)".format(
            queries, held, nodes, paused));
    h.freeEngine(target);
    h.teardownSync("free engine after a late start check");
};

// The start's check starts again only a node the engine still holds
// (#1396): one whose holder (its key in synths) now names another node,
// replaced meanwhile (a stage's bad-value replacement, its restart, an
// effect's bypass), or none, is left alone, with a line, so the server
// never runs a second stage, writer or effect the engine does not hold.
// Called on a built engine with the record of a stage the engine holds no
// more (its id unused, its key naming the running stage) and a tree that
// lacks it.
var checkStartCheckHeld = {
    var target = h.startEngine, key = target.voiceMixKey(4), group = target.voiceMixGroup(4), stale = 99000 + 4;
    var msg = [9, \strataVoiceMix, stale, 1, group.nodeID] ++ target.voiceMixArgs(4), skipped;
    target.restartMissingNodes([msg], IdentitySet.new, IdentityDictionary[stale -> key]);
    h.awaitSync("start check: a node the engine holds no more");
    skipped = target.areaState[\persistent][\skipped];
    check.((childrenOf.(group) == [[target.synths[key].nodeID, \strataVoiceMix]]) and: { (skipped !? { skipped[\count] == 1 }) == true },
        "structure: the start's check leaves alone a missing node whose holder names another node now, with a line (#1396; the group holds %, skipped %)".format(
            childrenOf.(group), skipped));
    h.freeEngine(target);
    h.teardownSync("free engine after a node held no more");
};

// The start's check stops being pending even when starting its nodes again
// raises (round 1 of #1396's review): its flag is cleared and its waiter
// signaled in an ensure, so alloc goes on and the ring writers' start
// judgments run; left pending, every first writer's judgment would poll
// for good. A missing node's record with no place (an \s_new without its
// add action) makes restartMissingNodes raise in the query's responder,
// whose error the check's stand-in dispatcher catches (one would print an
// ERROR line); a writer start that never reached the server, watched
// before the check, is judged (forgotten) once the flag is clear.
var checkStartCheckRaises = {
    var target = h.startEngine, state = target.areaState[\persistent], starts = target.areaState[\freeze][\writerStarts];
    var dispatcher = OSCFunc.defaultDispatcher, caught = List.new, filter, returned = false, writer, entry, voice = 3;
    filter = { arg msg, time, addr, port; try { dispatcher.value(msg, time, addr, port) } { arg error; caught.add(error.errorString) } };
    writer = Synth.basicNew(\strataRingWrite, server, 99000 + 8);
    target.areaCall(\watchWriterStart, voice, writer, true, nil);
    entry = starts[voice];
    state[\made] = [[9, \strataRingWrite, 99000 + 7]];
    state[\holders] = IdentityDictionary.new;
    state[\checkPending] = true;
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect {
        fork({ target.areaCall(\confirmPersistentNodes); returned = true }, SystemClock);
        (2 * target.startConfirmWait + target.syncRetrySeconds).wait;
    } { thisProcess.replaceOSCRecvFunc(filter, dispatcher) };
    check.((caught.size == 1) and: { returned } and: { target.startCheckPending.not } and: { starts[voice].isNil },
        "structure: the start's check that raises as it starts its nodes again stops being pending, so its waiter goes on and a writer's start judgment runs (#1396; raised %, returned %, pending %, the writer's start judged %)".format(
            caught, returned, target.startCheckPending, starts[voice] !== entry));
    state[\checkPending] = false;
    h.freeEngine(target);
    h.teardownSync("free engine after a raised start check");
};

// A stage whose /s_new never reached the server at the engine's start
// (#1386: on a device one stage's /s_new arrived before its group, and the
// voice was silent all session) is started again by the start's check, in
// its place (the tail of its mix group, under the node the engine holds),
// with one line (counted in areaState[\persistent][\restarted])
var checkStartRecovers = {
    var dropped = 0, writers = 0, wholeUnit, built = buildThrough.({ arg msg, unit;
        // (the first of each only: the check's own sends go through) the
        // sixth voice's stage, the third ring writer, which goes back
        // before the fourth, at the tail of voiceGroup as it was, and the
        // third voice's whole bundle, its mix group and its stage
        ((dropped == 0) and: { isStageOf.(msg, 5) } and: { dropped = 1; true })
        or: { (commandOf.(msg) == \s_new) and: { msg[1].asString == "strataRingWrite" }
            and: { writers = writers + 1; writers == 3 } }
        or: { (wholeUnit.isNil or: { wholeUnit === unit }) and: { unit.any({ arg each; isStageOf.(each, 2) }) }
            and: { wholeUnit = unit; true } }
    }), target = built[0], units = built[1];
    var withheld = units.any({ arg unit; unit.any({ arg msg; isStageOf.(msg, 5) }) });
    var stage = target.synths[target.voiceMixKey(5)], group = target.voiceMixGroup(5), children, restarted, ringOrder;
    h.awaitSync("start check: a stage withheld");
    children = childrenOf.(group);
    ringOrder = childrenOf.(target.voiceGroup).select({ arg node; node[1] == \strataRingWrite }).collect(_[0]);
    restarted = target.areaState[\persistent] !? { arg state; state[\restarted] };
    check.(withheld and: { stage.notNil } and: { children.size == 1 } and: { children[0] == [stage.nodeID, \strataVoiceMix] },
        "structure: a stage whose /s_new was withheld at the engine's start is started again at its mix group's tail (#1386; withheld %, the group holds %, the engine's stage %)".format(
            withheld, children, stage !? _.nodeID));
    check.(ringOrder == target.ringWriterKeys.collect({ arg key; target.synths[key] !? _.nodeID }),
        "structure: a ring writer withheld at the engine's start is started again in its place among the others (#1386; voiceGroup's writers %)".format(ringOrder));
    // the third voice's group and stage: both back, the group between the
    // second's and the fourth's, sent again as one bundle (#1386's review)
    {
        var groups = target.areaState[\mix][\mixGroups].collect(_.nodeID), held = childrenOf.(target.voiceMixGroup(2));
        var order = childrenOf.(target.processGroup).collect(_[0]).select({ arg id; groups.includes(id) });
        var again = units.select({ arg unit; unit.any({ arg each; (commandOf.(each) == \g_new) and: { each[1] == groups[2] } }) });
        check.((order == groups) and: { held == [[target.synths[target.voiceMixKey(2)].nodeID, \strataVoiceMix]] }
            and: { again.size == 2 } and: { again.last.any({ arg each; isStageOf.(each, 2) }) },
            "structure: a mix group and its stage withheld at the engine's start are started again in their place, in one bundle (#1386; mix groups %, the group holds %, bundles naming the group %)".format(
                order, held, again.collect({ arg unit; unit.collect({ arg each; commandOf.(each) }) })));
    }.value;
    check.((restarted !? { restarted[\count] == 4 and: { restarted[\line].find(stage.nodeID.asString).notNil } }) == true,
        "structure: the start's check posts one line for each node it started again (#1386; %)".format(restarted));
    h.freeEngine(target);
    h.teardownSync("free engine after a withheld stage");
};

// Every persistent node the engine's start makes is placed into a group
// made in the same bundle, or after a sync that followed the group's own
// (#1386): a group and what it holds cannot reach the server in the wrong
// order. scsynth runs a bundle's messages in order, so a node sent in its
// group's bundle always finds it, where two datagrams (the synth's first)
// fail with the line the device printed (shown here with the server's
// error reports off: two datagrams, then the same pair in one bundle).
var checkStartBundles = {
    var built = buildThrough.({ false }), target = built[0], units = built[1], made = IdentityDictionary.new, bad = List.new;
    var ids = 3.collect({ server.nextNodeID }), parent = Group.tail(server), sink = Bus.control(server, 1), split, bundled;
    var engineGroups = ([target.voiceGroup, target.processGroup, target.areaState[\record][\tapGroup],
        target.areaState[\modulation][\fastModGroup]] ++ target.areaState[\mix][\mixGroups]).collect(_.nodeID).as(IdentitySet);
    units.do({ arg unit, index;
        unit.do({ arg msg;
            var command = commandOf.(msg), group = case { command == \s_new } { msg[4] } { command == \g_new } { msg[3] };
            var placed = made[group];
            if (placed.notNil and: { placed != index }
                and: { Array.series(index - placed - 1, placed + 1).every({ arg between;
                    units[between].every({ arg each; commandOf.(each) != \sync }) }) }) {
                bad.add([command, if (command == \s_new) { msg[1] } { \group }, group]);
            };
            if ((command == \g_new) and: { engineGroups.includes(msg[1]) }) { made[msg[1]] = index };
        });
    });
    check.((made.size == engineGroups.size) and: { bad.isEmpty },
        "structure: every node the start places into a group it made is in that group's bundle or after a sync (#1386; % of % groups seen, placed early: %)".format(
            made.size, engineGroups.size, bad));
    h.freeEngine(target);
    h.teardownSync("free engine after the start's bundles");
    // the device's order: the synth's datagram, then its group's
    SynthDef(\strataCheckIdle, { Out.kr(\out.kr(0), DC.kr(0)) }).add;
    h.awaitSync("start check: its def");
    server.sendMsg('/error', 0);
    server.sendMsg('/s_new', \strataCheckIdle, ids[1], 1, ids[0], \out, sink.index);
    server.sendMsg('/g_new', ids[0], 1, parent.nodeID);
    server.sendMsg('/error', 1);
    h.awaitSync("start check: two datagrams");
    split = childrenOf.(parent).collect(_[0]) ++ childrenOf.(Group.basicNew(server, ids[0])).collect(_[0]);
    server.sendBundle(nil, ['/g_new', ids[2], 1, parent.nodeID], ['/s_new', \strataCheckIdle, ids[1], 1, ids[2], \out, sink.index]);
    h.awaitSync("start check: one bundle");
    bundled = childrenOf.(Group.basicNew(server, ids[2])).collect(_[0]);
    parent.free;
    h.awaitSync("start check: its groups freed");
    sink.free;
    check.((split == [ids[0]]) and: { bundled == [ids[1]] },
        "structure: a synth sent before its group in two datagrams is lost, and the pair in one bundle is not (#1386; two datagrams leave %, one bundle %)".format(
            split, bundled));
};

// No frame the engine's SynthDef functions keep points at a freed frame
// (#211): each function's home method frame was called through areaCall,
// so its callers, walked from there, are live method frames up to an
// Engine_Strata:areaCall frame (whose own caller areaCall cleared). Only
// the engine's own defs are walked (their home method is an Engine_Strata
// method); a caller that is not a method frame (a function's, freed when
// it returned: what the rule prevents) ends the walk as a failure before it
// is read any further.
var checkDefCallers = {
    var areaCall = Engine_Strata.findMethod(\areaCall), walked = 0, bad = List.new;
    // (a frame sclang has freed reads as empty: its method is nil)
    var frameMethod = { arg frame; if (frame.isKindOf(Frame)) { try { frame.instVarAt(0) } } };
    SynthDescLib.global.synthDescs.keysValuesDo({ arg name, desc;
        var func = desc.def !? { desc.def.func }, frame, method, found = false, steps = 0;
        if (func.isKindOf(Function)) {
            frame = func.instVarAt(1);  // the function's context
            frame = if (frame.isKindOf(Frame)) { frame.instVarAt(3) };  // its home method frame
            method = frameMethod.(frame);
            if (method.isKindOf(Method) and: { method.ownerClass == Engine_Strata }) {
                walked = walked + 1;
                while { found.not and: { method.isKindOf(Method) } and: { steps < 16 } } {
                    if (method === areaCall) { found = true } {
                        frame = frame.instVarAt(1);  // the caller
                        method = frameMethod.(frame);
                        steps = steps + 1;
                    };
                };
                if (found.not) { bad.add(name) };
            };
        };
    });
    check.((walked >= 20) and: { bad.isEmpty },
        "structure: each engine SynthDef function's home frame was called through areaCall, so it keeps no freed caller (#211; walked %, not through areaCall: %)".format(
            walked, bad.asArray.sort));
};

// The same walk for every function an engine's areas keep for its life
// (#211, #1387's review): each hook, each grainParamHandlers function and
// each grainDefs predicate of h.engine's areas (the private areas, read by
// name). A hook made inside a method alloc calls straight (strataAreas,
// as #1387's first allocState wrapper was) keeps alloc's frame, whose
// caller is norns' fork function frame, freed: the walk finds no areaCall
var checkHookCallers = {
    var areaCall = Engine_Strata.findMethod(\areaCall), walked = 0, bad = List.new;
    var frameMethod = { arg frame; if (frame.isKindOf(Frame)) { try { frame.instVarAt(0) } } };
    // the method names walked, ending with areaCall's when it was found
    var chainOf = { arg func;
        var frame = func.instVarAt(1), method, chain = List.new, steps = 0;
        frame = if (frame.isKindOf(Frame)) { frame.instVarAt(3) };
        method = frameMethod.(frame);
        while { method.isKindOf(Method) and: { (chain.notEmpty and: { chain.last == \areaCall }).not } and: { steps < 16 } } {
            chain.add(method.name);
            if (method !== areaCall) { frame = frame.instVarAt(1); method = frameMethod.(frame) };
            steps = steps + 1;
        };
        chain
    };
    (engine.instVarAt(\areas) ? []).do({ arg area;
        var funcs = List.new;
        area.keysValuesDo({ arg key, value;
            case
            { value.isKindOf(Function) } { funcs.add([key, value]) }
            { key == \grainParamHandlers } { value.keysValuesDo({ arg name, each; funcs.add([name, each]) }) }
            { key == \grainDefs } { value.do({ arg each; funcs.add([\grainDefs, each.key]) }) };
        });
        funcs.do({ arg pair;
            var home = pair[1].instVarAt(1), chain;
            home = frameMethod.(if (home.isKindOf(Frame)) { home.instVarAt(3) });
            // (a closed function, keeping no frame of the engine's, is compiled
            // in no Engine_Strata method: nothing to walk, as checkDefCallers)
            if (home.isKindOf(Method) and: { home.ownerClass == Engine_Strata }) {
                chain = chainOf.(pair[1]);
                walked = walked + 1;
                if (chain.last != \areaCall) { bad.add("%'s % (frames %)".format(area[\name], pair[0], chain.asArray)) };
            };
        });
    });
    check.((walked >= 40) and: { bad.isEmpty },
        "structure: each function the engine's areas keep (hooks, grain param handlers, grain def predicates) has a home frame called through areaCall, so it keeps no freed caller (#211; walked %, not through areaCall: %)".format(
            walked, bad.asArray.sort));
};

// alloc that raises frees what it built, then raises again (#499). The
// engine's context reads as norns' does, but its output bus raises when the
// effects area's start asks for it (the master's out): every area's
// allocState has run by then (the slots and rings allocated) and the
// voices', buffers' and effects' nodes partly started. Engine_Strata.new
// runs alloc in a fork of its own, where nothing could catch the error, so
// the engine is made with newCopyArgs, given the state CroneEngine's init
// gives, and the check calls alloc itself. The performance area's files go
// below the check's temp dir, as buildEngine's. Returns (engine, raised,
// lines: the invariant lines it posted, group: its engine group, freed by
// the caller after h.freeEngine, which gives the OSC defs back to h.engine;
// delayLine: the delay's line as alloc raised).
var failingAlloc = {
    var group = Group.tail(server), built = Engine_Strata.newCopyArgs, lines = List.new, raised, delayLine;
    var settings = [Engine_Strata.settingsDir, Engine_Strata.modelPath];
    // (the delay's line is held as the output bus raises: the rollback's
    // freeDelayLine forgets it, #807)
    built.instVarPut(\context, (server: server, xg: group, out_b: {
        delayLine = built.areaState[\effects][\delayLine];
        Error("check: no output bus").throw }));
    built.instVarPut(\commands, List.new);
    built.instVarPut(\commandNames, Dictionary.new);
    built.instVarPut(\pollNames, Set.new);
    built.postInvariantWarning = { arg line; lines.add(line) };
    Engine_Strata.settingsDir = h.tempDir +/+ "settings-rollback/";
    Engine_Strata.modelPath = h.tempDir +/+ "no-board-model";
    try { built.alloc } { arg error; raised = error };
    Engine_Strata.settingsDir = settings[0];
    Engine_Strata.modelPath = settings[1];
    h.awaitSync;
    (engine: built, raised: raised, lines: lines, group: group, delayLine: delayLine)
};

// free after an alloc that raised part way through the rings area's
// allocState (70), with free's two passes over every area (#942): the
// areas below the rings made their state, the rings a part of theirs (the
// voice rings' left buffers), the areas above none, and no area started.
// The voices' stop and the mix area's free meet that (no groups, no mix
// state) and raise nothing (an area phase that raises is one invariant
// line, naming its area). No area can be made to raise inside alloc here,
// so alloc's first steps are run as alloc runs them (the areas, their
// state, each allocState in order), with a part of the rings' own.
var checkFreeAfterPartialAlloc = {
    var group = Group.tail(server), built = Engine_Strata.newCopyArgs, lines = List.new, raised, areas, named;
    var settings = [Engine_Strata.settingsDir, Engine_Strata.modelPath];
    built.instVarPut(\context, (server: server, xg: group, out_b: { Error("check: no output bus").throw }));
    built.instVarPut(\commands, List.new);
    built.instVarPut(\commandNames, Dictionary.new);
    built.instVarPut(\pollNames, Set.new);
    built.postInvariantWarning = { arg line; lines.add(line) };
    Engine_Strata.settingsDir = h.tempDir +/+ "settings-partial/";
    Engine_Strata.modelPath = h.tempDir +/+ "no-board-model";
    try {
        areas = built.strataAreas;
        built.instVarPut(\areas, areas);
        built.instVarPut(\areaState, IdentityDictionary.new);
        areas.do({ arg area; built.areaState[area[\name]] = IdentityDictionary.new });
        built.instVarPut(\grainParamHandlers, IdentityDictionary.new);
        areas.select({ arg area; area[\order] < 70 }).do({ arg area; area[\allocState].value });
        built.areaState[\rings][\voiceL] = Array.fill(built.numVoices, { Buffer.alloc(server, 64, 1) });
        built.free;
    } { arg error; raised = error };
    Engine_Strata.settingsDir = settings[0];
    Engine_Strata.modelPath = settings[1];
    h.awaitSync;
    named = lines.select({ arg line; ["voices", "mix"].any({ arg name; line.find("the " ++ name ++ " area's").notNil }) });
    check.(raised.isNil and: { named.isEmpty },
        "structure: free after an allocState that failed in the rings area raises nothing in voices and mix (#942; raised %, % of % invariant lines name the voices or the mix)".format(
            raised !? _.errorString, named.size, lines.size));
    group.free;
};

// The polls the engine's areas register: every `this.addPoll(\name` in its
// sources (lib/Engine_Strata.sc and lib/engine/Strata*.sc) outside a //
// comment, as the Lua stub reads them, so a new poll needs no change here
var declaredPolls = {
    var classFile = Engine_Strata.filenameSymbol.asString, marker = "this.addPoll(\\", names = Set.new;
    ([classFile] ++ (PathName(classFile).pathOnly +/+ "engine/Strata*.sc").pathMatch).do({ arg path;
        var text = File.readAllString(path);
        (text.findAll(marker) ? []).do({ arg at;
            var lineStart = (text.copyRange(0, at).findBackwards("\n") ? -1) + 1;
            var start = at + marker.size, end = start;
            while { (end < text.size) and: { text[end].isAlphaNum or: { text[end] == $_ } } } { end = end + 1 };
            if (text.copyRange(lineStart, at).find("//").isNil) { names.add(text.copyRange(start, end - 1).asSymbol) };
        });
    });
    names
};

// The rollback also undoes what norns' deinit would (Crone calls it only on
// an engine whose alloc returned): the commands' OSC defs are freed, and
// the polls another engine holds under the same names (h.engine's, here:
// CronePollRegistry keeps the first poll of a name) stay that engine's.
var checkAllocRolledBack = {
    var names = engine.pollNames.asArray, held = names.collect({ arg name; CronePollRegistry.getPollFromName(name) });
    var failed = failingAlloc.value, built = failed[\engine], lines = failed[\lines], raised = failed[\raised];
    var left = engineLeft.(built, failed[\delayLine]), defsLeft = built.commands.select({ arg command; OSCdef.all[command.name].notNil });
    check.((raised !? { raised.errorString.find("check: no output bus").notNil }) == true,
        "structure: alloc raises the error that stopped it again (#499; got %)".format(raised !? _.errorString));
    check.((failed[\delayLine].size == 2) and: { left == [0, 0, 0] },
        "structure: alloc that raises leaves no node, bus or buffer of what it built, the delay's line among them (#499, #807; line held: %, left nodes, buses, buffers: %)".format(
            failed[\delayLine].size, left));
    // every area that had begun stops and frees what it partly made without
    // raising (an area phase that raised would be reported in a line; the
    // message names the phases without quoting the lines)
    // the waveform area's peaks mover (a shell reading a FIFO, started in
    // its allocState, before the effects area's start raised) is stopped:
    // its FIFO closed and its shell gone; and the files area's writes are
    // retired (#1387's review: both stop in stop now, which the rollback
    // runs only for areas whose start began)
    {
        var mover = built.areaState[\waveform][\mover];
        var exited = mover.notNil and: { h.waitFor({ mover[\exited] == true }, 3) };
        check.(mover.notNil and: { mover[\file].isNil } and: { mover[\freed] == true } and: { exited }
            and: { built.areaState[\files][\retired] == true },
            "structure: alloc that raises stops the peaks mover (its FIFO closed, its shell gone) and retires the files area's writes (#499, #1387; mover %, FIFO open %, shell exited %, writes retired %)".format(
                mover.notNil, mover !? { mover[\file].notNil }, exited, built.areaState[\files][\retired]));
    }.value;
    check.(lines.isEmpty, "structure: alloc's rollback raises in no area's stop or free (% reported: %)".format(lines.size,
        lines.collect({ arg line; line.copyRange(line.find("the ") ? 0, (line.find(" raised") ? line.size) - 1) })));
    check.(built.commands.notEmpty and: { defsLeft.isEmpty },
        "structure: alloc that raises frees its commands' OSC defs (#499; % commands, % left)".format(built.commands.size, defsLeft.size));
    check.((names.asSet == declaredPolls.value) and: { names.notEmpty }
        and: { names.every({ arg name, index; CronePollRegistry.getPollFromName(name) === held[index] }) },
        "structure: alloc that raises leaves the polls another engine holds under its names (% of the engine's %)".format(names, declaredPolls.value.asArray));
    h.freeEngine(built);  // (the commands back to h.engine)
    h.teardownSync("free engine after partial alloc");
    failed[\group].free;
};

// A rolled-back engine leaves no poll of its own (#499). Polls a failed
// alloc registered stayed in norns' CronePollRegistry, which keeps the
// first poll of a name, so the next engine got the dead one's: its periodic
// bufferState reported the dead engine's slots. On norns a failed load is
// the only engine; here h.engine's polls are taken out of the registry
// first, so the failing engine registers its own, then a new engine is
// built, loads slot 1 (0.5 s) and must report it through the registry's
// bufferState (its function, called here: one slot per call, then the
// slots' length). Afterward h.engine's polls go back, the very objects h.engine
// holds, at their indices (h.pollValues reads by index), running as before
// (h.putBackPolls): copies registered in their place were never started, and
// an engine a later area built (the files area's 60 s save) reported through
// them, so its reports never arrived (#652).
var checkRollbackPolls = {
    var names = engine.pollNames.asArray.sort({ arg a, b;
        CronePollRegistry.getPollFromName(a).index < CronePollRegistry.getPollFromName(b).index });
    var held = names.collect({ arg name; CronePollRegistry.getPollFromName(name) });
    var running = held.collect({ arg poll; poll.instVarAt(\isRunning) == true });
    var failed, fresh, left, reports, slotOne, restored;
    names.do({ arg name; CronePollRegistry.remove(name) });
    failed = failingAlloc.value;
    left = names.select({ arg name; CronePollRegistry.getPollFromName(name).notNil });
    fresh = h.startEngine;
    h.commandTo(fresh, \loadBuffer, 0, h.stereoPath, 0);
    h.waitFor({ fresh.bufferFrames[0] > 0 }, 3);
    reports = (fresh.numBuffers + 1).collect({ CronePollRegistry.getPollFromName(\bufferState).instVarAt(\function).value });
    // slot index 0's report: its thousands are (load number * (numBuffers + 1) + 0) (#578)
    slotOne = reports.detect({ arg value; ((value.abs / fresh.bufferStateStride).floor.asInteger % (fresh.numBuffers + 1)) == 0 });
    h.freeEngine(failed[\engine]);
    h.freeEngine(fresh);
    h.teardownSync("free rollback engines");
    failed[\group].free;
    // h.engine's polls back: the very objects, at their indices, running as before
    h.putBackPolls(held.collect({ arg poll, index; [poll, running[index]] }));
    restored = held.every({ arg poll, index;
        (CronePollRegistry.getPollFromName(poll.name) === poll) and: { CronePollRegistry.getPollFromIndex(poll.index) === poll }
            and: { (poll.instVarAt(\isRunning) == true) == running[index] } });
    check.(left.isEmpty, "structure: alloc that raises leaves no poll of its own in norns' poll registry (#499; left: %)".format(left));
    // its own slot 1 after its one load: (1 * 9 + 0) * 1000 + 0.5 s (the dead engine's would read 0)
    check.((slotOne !? { (slotOne - 9000.5).abs < 0.01 }) == true,
        "structure: the engine built after a failed one reports its own slots through bufferState (#499; slot 1 reads %)".format(slotOne));
    check.(restored and: { names.notEmpty } and: { names.asSet == declaredPolls.value },
        "structure: h.engine's polls are back in the registry, the same objects at their indices, running as before (#652; % of the engine's %)".format(
            names, declaredPolls.value.asArray));
};

// 3.7's voiceHit (design §0.2): an area's optional hook hears a voice's
// start (voiceOn on a stopped voice, a releasing one included), a retrigger
// (of a valid voice, running or not) and an extra note that sounds
// (extraNoteOn, where it opens the step gate: a start or a re-strike), each
// once per area, in ascending order, with the voice and the kind, a start
// once the voice runs (after voiceOn's bundle). A running
// voice's voiceOn, a refused extra note (the pool full, the voice stopped)
// and an invalid voice tell nothing. Two check-only areas between the rings
// (70) and the scale (80), at orders no other check uses, are put into
// h.engine's areas for the time and record their calls (h.engine's own
// areas have no hook: the checks above and every other area play as before)
var checkVoiceHit = {
    var voice = 3, calls = List.new, areas = engine.instVarAt(\areas), failed = List.new;
    // each call records whether the voice runs as the hook hears it: true at
    // \start proves the hit comes after voiceOn's bundle (gateVoice)
    var hook = { arg order; { arg hitVoice, kind; calls.add([order, hitVoice, kind, engine.voiceRunning(hitVoice)]) } };
    var both = { arg kind, running = true; [[76, voice, kind, running], [77, voice, kind, running]] };
    var expect = { arg what, expected; var got = calls.asArray; calls.clear; if (got != expected) { failed.add([what, got]) } };
    engine.instVarPut(\areas, areas.select({ arg area; area[\order] < 76 })
        ++ [(name: \checkHitFirst, order: 76, voiceHit: hook.(76)), (name: \checkHitSecond, order: 77, voiceHit: hook.(77))]
        ++ areas.select({ arg area; area[\order] > 77 }));
    protect {
        command.(\setNotePool, 1);
        command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
        expect.(\startStopped, both.(\start));
        command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
        expect.(\startRunning, []);
        command.(\retrigger, voice, 0.8);
        expect.(\retrigger, both.(\retrigger));
        command.(\noteOn, voice, 1, 64.0, 329.63, 1.26, 0.8);
        expect.(\noteStart, both.(\note));
        command.(\noteOn, voice, 1, 65.0, 349.23, 1.33, 0.8);
        expect.(\noteRestrike, both.(\note));
        command.(\noteOn, voice, 2, 67.0, 392.0, 1.5, 0.8);
        expect.(\notePoolFull, []);
        command.(\voiceOff, voice);
        expect.(\voiceOff, []);
        command.(\noteOn, voice, 2, 67.0, 392.0, 1.5, 0.8);
        expect.(\noteVoiceStopped, []);
        command.(\retrigger, voice, 0.8);
        expect.(\retriggerStopped, both.(\retrigger, false));
        command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
        expect.(\startReleasing, both.(\start));
        command.(\voiceOn, 99, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
        command.(\retrigger, 99, 0.8);
        expect.(\invalidVoice, []);
    } {
        engine.instVarPut(\areas, areas);
        command.(\setNotePool, 0);
    };
    h.stopAllVoices;
    check.(failed.isEmpty,
        "structure: voiceHit runs every area's hook in order with the voice and the kind (wrong: %)".format(failed.asArray));
};

// A real file's recovery, and each newer slot mutation between the lost
// answer and its retry (#1551). A check never sends a second copy of audio.
var checkLostLoadReceipt = {
    var target = h.startEngine, slot = 2, number = 0, result = List.new;
    var state = target.areaState[\commands], count = target.numVoices + 2;
    var lost = { arg loads, ack = 0;
        var counts = target.commandsTaken;
        counts[count - 1] = counts[count - 1] + 1;
        number = number + 1;
        target.checkCommands([\checkCommands, number, ack, 0] ++ counts ++ loads);
        ((state[\answer].abs.asInteger >> (count + slot)) & 1) == 1
    };
    // Withhold the answer for two slots. Only an accepted take on the first
    // slot can replace its selected file; the other slot must still replay.
    var checkRequest = { arg id, seconds, accepted;
        var other = slot + 1, both = (1 << slot) | (1 << other), loads, before, first, retry, settled, take;
        var mask = { arg ack = 0;
            number = number + 1;
            h.commandTo(target, \checkCommands, number, ack, 0, *(target.commandsTaken ++ loads));
            (state[\answer].abs.asInteger >> count) & ((1 << target.numBuffers) - 1)
        };
        [slot, other].do({ arg index; h.commandTo(target, \clearBuffer, index) });
        loads = target.bufferLoads.copy;
        [slot, other].do({ arg index; loads[index] = loads[index] + 1 });
        first = mask.value;
        before = target.commandsTaken[count - 1];
        h.commandTo(target, \recordBufferRequest, slot, seconds, 1.0, 0.0, 0, 0.9, 0, 0.0, -1.0, id);
        check.(target.commandsTaken[count - 1] == ((before + 1) % target.commandCountModulus),
            "structure: numbered recording % counts once on arrival (#1689)".format(id));
        take = target.areaState[\record][\takes][slot];
        retry = mask.value;
        [slot, other].do({ arg index;
            if (retry.bitTest(index)) {
                h.commandTo(target, \loadBuffer, index, h.stereoPath, 0);
                loads[index] = loads[index] + 1;
                h.awaitLoad(index, target);
            };
        });
        settled = mask.(number);
        check.((first == both) and: { retry == if (accepted) { 1 << other } { both } }
            and: { if (accepted) { take.notNil and: { take[\number] == id.neg } } { take.isNil } }
            and: { target.bufferFrames[slot] == if (accepted) { 0 } { 11025 } }
            and: { target.bufferFrames[other] == 11025 } and: { target.bufferLoads == loads } and: { settled == 0 },
            "structure: numbered record % (% s, accepted %) leaves the matching file loads for retry and settles on ack (#1689; masks %, %, %; frames %, %)"
                .format(id, seconds, accepted, first, retry, settled, target.bufferFrames[slot], target.bufferFrames[other]));
    };
    // The receiver first learns the lost file's count after the take. Only
    // accepting this very start can suppress creation of the new slot bit.
    var checkBoundStart = { arg seconds, request, numbered, accepted;
        var original = target.bufferLoads[slot], loads, taken, first, retry, settled, take;
        var cmd = { arg name ... args; h.commandTo(target, name, *args) };
        var inspect = { arg ack = 0;
            number = (number % target.commandCheckNumbers) + 1;
            cmd.(\checkCommands, number, ack, 0, *(target.commandsTaken ++ loads));
            (state[\answer].abs.asInteger >> (count + slot)) & 1
        };
        cmd.(\clearBuffer, slot);
        loads = target.bufferLoads.copy;
        loads[slot] = original + 1;
        taken = target.commandsTaken[count - 1];
        cmd.(\recordBufferAfterLoad, slot, seconds, 1.0, 0.0, 0, 0.9, 0, 0.0, -1.0, request, numbered, loads[slot]);
        take = target.areaState[\record][\takes][slot];
        first = inspect.value;
        retry = inspect.value;
        check.(target.commandsTaken[count - 1] == ((taken + 1) % target.commandCountModulus),
            "structure: bound recording counts once, including a rejected request (#1702)");
        if (retry == 1) {
            cmd.(\loadBuffer, slot, h.stereoPath, 0);
            loads[slot] = loads[slot] + 1;
            h.awaitLoad(slot, target);
        };
        settled = inspect.(number);
        check.((first == if (accepted) { 0 } { 1 }) and: { retry == first } and: { settled == 0 }
            and: { if (accepted) {
                take.notNil and: { if (numbered == 1) { take[\number] == request.neg } { take[\number] > 0 } }
            } { take.isNil } }
            and: { target.bufferFrames[slot] == if (accepted) { 0 } { 11025 } }
            and: { accepted or: { (h.bufferSample(target.buffersL[slot], 100) - 0.5).abs < 0.001 } },
            "structure: bound record %, namespace %, duration % frames; accepted %, retry bit %, final %, file frames % (#1702)"
                .format(request, numbered, seconds * server.sampleRate, accepted, retry, settled, target.bufferFrames[slot]));
    };
    protect {
        [\none, \loadBuffer, \clearBuffer, \recordBuffer].do({ arg change;
            var loads = target.bufferLoads.copy, first, retry, settled, original = loads[slot], frames, recorded = true;
            loads[slot] = original + 1;  // the load Lua counted but the engine never received
            first = lost.(loads);  // the reply is withheld
            switch(change,
                \loadBuffer, { h.commandTo(target, change, slot, h.stereoPath, 0); loads[slot] = loads[slot] + 1 },
                \clearBuffer, { h.commandTo(target, change, slot) },
                \recordBuffer, {
                    h.commandTo(target, change, slot, 0.25, 1.0, 0.0, 0, 0.0, 0, 0.0, 0.0);
                    recorded = target.areaState[\record][\takes][slot].notNil;
                });
            retry = lost.(loads);
            if (retry) { h.commandTo(target, \loadBuffer, slot, h.stereoPath, 0); loads[slot] = loads[slot] + 1 };
            if ([\none, \loadBuffer].includes(change)) { h.awaitLoad(slot, target) };
            frames = target.bufferFrames[slot];
            settled = lost.(loads, number);
            result.add([change, first, retry, settled, target.bufferLoads[slot] - original, frames, recorded]);
        });
        check.(result.every({ arg row;
            row[1] and: { row[6] } and: { row[2] == (row[0] == \none) } and: { row[3].not }
            and: { if ([\none, \loadBuffer].includes(row[0])) { (row[4] == 2) and: { row[5] > 0 } } { row[4] == 1 } }
        }), "structure: a lost load answer replays the selected file once, unless a newer load, clear or record superseded it (#1551; %)".format(result.asArray));
        checkRequest.(0, 0.12, false);
        checkRequest.(target.maxRecordNumber + 1, 0.12, false);
        checkRequest.(1, 0.12, true);
        checkRequest.(target.maxRecordNumber, 0.12, true);
        checkRequest.(1, 0.49 / server.sampleRate, false);
        if (formatOf.(\recordBufferAfterLoad) == "ifffififfiii") {
            checkBoundStart.(0.49 / server.sampleRate, 7, 1, false);
            checkBoundStart.(0.51 / server.sampleRate, 7, 1, true);
            checkBoundStart.(0.12, 0, 1, false);
            checkBoundStart.(0.12, target.maxRecordNumber + 1, 1, false);
            checkBoundStart.(0.12, 0, 0, true);
        } {
            check.(false, "structure: bound recording command registration has its file-count signature (#1702)");
        };
    } {
        target.free;
        h.teardownSync("lost load receipt fixture freed");
    };
};

// #1391: the commands area. Every command taken counts in its bucket
// (a voice's for a voice command, the buffers' for a buffer command, the
// global one otherwise; a check itself nowhere); checkCommands answers on
// commandCheck: number << 17 | slots << 9 | buckets, a bucket differing
// when Lua's count less the engine's is not the baseline the last
// acknowledged repair left, a slot when its load count is not Lua's (which
// the engine then takes). The checks are the shared vectors
// (test/command_check_vectors.txt, which engine_gate_test.lua runs against
// the stub engine's copy). Ends with areaState[\commands], the slots' load
// counts and voice 2's grain controls as it found them
var checkCommandCounts = {
    var voices = engine.numVoices, buckets = voices + 2, failed = List.new, taken, loads, answers, steps, running;
    var state = engine.areaState[\commands], modulus = engine.commandCountModulus;
    // areaState[\commands] as found: put back at the end, so a later area's
    // counts start where this one found them
    var foundState = (taken: state[\taken].copy, baseline: state[\baseline].copy, lastNumber: state[\lastNumber],
        lastDiff: state[\lastDiff].copy, pendingSlots: state[\pendingSlots],
        recordedAfterLoad: state[\recordedAfterLoad].copy, answer: state[\answer]);
    // voice 2's grain controls as found: the counted setGrainParam below is
    // put back, so a later area (variation's grainProb check) finds them so
    var foundControls = engine.grainControls[2].copy, foundLoads = engine.bufferLoads.copy;
    var expect = { arg what, got, wanted; if (got != wanted) { failed.add([what, got, wanted]) } };
    // (the poll's value comes back over OSC, so wait for it)
    var check1391 = { arg number, ack, mask, counts, slotLoads;
        var before = h.pollValues(\commandCheck).size;
        command.(\checkCommands, number, ack, mask, *(counts ++ slotLoads));
        h.waitFor({ h.pollValues(\commandCheck).size > before }, 2);
        answers = h.pollValues(\commandCheck);
        if (answers.size > before) { answers.last.asInteger } { nil };
    };
    // the vectors' steps: [number, ack, mask, counts, loads, buckets, slots, text]
    var readVectors = {
        var found = List.new;
        File.readAllString(h.testDir +/+ "command_check_vectors.txt").split($\n).do({ arg line;
            var parts, numbers;
            if (line.stripWhiteSpace.notEmpty and: { line.stripWhiteSpace[0] != $# }) {
                parts = line.split($|);
                numbers = parts.collect({ arg part; part.split($ ).reject(_.isEmpty).collect(_.asInteger) });
                found.add([numbers[0][0], numbers[0][1], numbers[0][2], numbers[1], numbers[2],
                    numbers[3][0], numbers[3][1], line]);
            };
        });
        found
    };
    CronePollRegistry.getPollFromName(\commandCheck).start;  // Lua starts it at its start step
    expect.(\format, formatOf.(\checkCommands), "i".dup(3 + buckets + engine.numBuffers).join);
    expect.(\voiceBucket, engine.commandBucket(\setGrainParam, [nil, 2, \grainProb, 0.5]), 2);
    expect.(\voiceOutOfRange, engine.commandBucket(\voiceOff, [nil, voices]), voices);
    expect.(\bufferBucket, engine.commandBucket(\loadBuffer, [nil, 0, "x", 0]), voices + 1);
    expect.(\globalBucket, engine.commandBucket(\setFilter, [nil, 1000.0, 0.5, 0, 1.0]), voices);
    expect.(\numbers, engine.commandCheckNumbers, 127);
    taken = engine.commandsTaken;
    command.(\setGrainParam, 2, \grainProb, 0.5);
    expect.(\counted, engine.commandsTaken[2], (taken[2] + 1) % modulus);
    // the vectors, from the counts and loads as they are now, every voice
    // stopped first (the steps' running bits, #1420, are Lua's view against
    // engine voices stopped, as the Lua reader stops its own); the voices
    // running are started again after
    running = (0..(voices - 1)).select({ arg voice; engine.voiceRunning(voice) });
    running.do({ arg voice; command.(\voiceOff, voice) });
    expect.(\voicesStopped, (0..(voices - 1)).every({ arg voice; engine.voiceRunning(voice).not }), true);
    steps = readVectors.value;
    expect.(\vectors, steps.size >= 8, true);
    taken = engine.commandsTaken; loads = engine.bufferLoads.copy;
    steps.do({ arg step, index;
        var counts = Array.fill(buckets, { arg bucket; (taken[bucket] + step[3][bucket]) % modulus });
        var slotLoads = Array.fill(engine.numBuffers, { arg slot; (loads[slot] + step[4][slot]) % modulus });
        var wanted = ((step[0] % (engine.commandCheckNumbers + 1)) << 17) | (step[6] << 9) | step[5];
        expect.(("step " ++ (index + 1) ++ ": " ++ step[7]).asSymbol, check1391.(step[0], step[1], step[2], counts, slotLoads), wanted);
        expect.(\checkUncounted, engine.commandsTaken, taken);
    });
    expect.(\loadsBack, engine.bufferLoads, foundLoads);
    running.do({ arg voice; command.(\voiceOn, voice, 220.0, 0.3, 0.0, 0.1, 10.0, 1.0) });
    command.(\setGrainParam, 2, \grainProb, foundControls[\grainProb] ? 1.0);  // the def's default
    engine.grainControls[2] = foundControls;
    expect.(\grainControlsBack, engine.grainControls[2], foundControls);
    // areaState[\commands] put back, and seen back
    state[\taken] = foundState[\taken].copy; state[\baseline] = foundState[\baseline].copy;
    state[\lastNumber] = foundState[\lastNumber]; state[\lastDiff] = foundState[\lastDiff].copy;
    state[\pendingSlots] = foundState[\pendingSlots];
    state[\recordedAfterLoad] = foundState[\recordedAfterLoad].copy;
    state[\answer] = foundState[\answer];
    expect.(\takenBack, engine.commandsTaken, foundState[\taken]);
    expect.(\baselineBack, state[\baseline], foundState[\baseline]);
    expect.(\lastNumberBack, state[\lastNumber], foundState[\lastNumber]);
    expect.(\lastDiffBack, state[\lastDiff], foundState[\lastDiff]);
    expect.(\answerBack, state[\answer], foundState[\answer]);
    CronePollRegistry.getPollFromName(\commandCheck).stop;  // as the check found it
    check.(failed.isEmpty, "structure: commands count by bucket and checkCommands answers the shared vectors on commandCheck, its state put back (#1391) (wrong: %)"
        .format(failed.asArray));
};

// SynthDefs
allDefs.do({ arg name;
    check.(SynthDescLib.global.at(name).notNil, "SynthDef % built".format(name));
});

// Command signatures
check.(formatOf.(\voiceOn) == "iffffff", "voiceOn signature is iffffff (C1)");
check.(formatOf.(\retrigger) == "if", "retrigger signature is if (voice, velocity)");
check.(formatOf.(\setFilter) == "ffif", "setFilter signature is ffif");
check.(formatOf.(\setDelay) == "ffff", "setDelay signature is ffff");
check.(formatOf.(\setGrainSource) == "ii", "setGrainSource ii");
check.(formatOf.(\loadBuffer) == "isf" and: { formatOf.(\recordBuffer) == "ifffififf" }
    and: { formatOf.(\clearBuffer) == "i" } and: { formatOf.(\saveBuffer) == "isff" }
    and: { formatOf.(\stopRecord) == "i" }, "buffer command signatures");

// A fresh engine: empty slots, every voice on its synth, the live input
check.(engine.bufferFrames == Array.fill(8, 0), "every slot starts empty");
check.(engine.grainSource == Array.fill(engine.numVoices, 0), "every voice starts on its synth source");
check.(engine.inputBus.numChannels == 2 and: { engine.inputBus.rate == \audio }, "inputBus is a stereo audio bus");
check.(engine.inputSynth.defName == \strataInput
    and: { getControl.(engine.inputSynth, \out) == engine.inputBus.index }, "strataInput writes inputBus");
names = synthNames.(engine.voiceGroup);
check.(names.asArray == ([\strataInput] ++ (\strataRingWrite ! (engine.numVoices + 1))),
    "strataInput and the ring writers run in the voice group (got %)".format(names));

// Commands on never-started voices must not throw (M6)
command.(\voiceOff, 2);
command.(\setVoiceParam, 2, \fold, 2.0);
command.(\setGrainParam, 2, \grainSize, 0.2);
command.(\setModSource, 2, 1, 0);
command.(\setModAmpAmt, 2, 1, 0.5);
command.(\setModFreqAmt, 2, 1, 0.5);
command.(\setModSpeed, 2, 5.0);
command.(\retrigger, 2, 1.0);
command.(\setGrainParam, 2, \bufPos, 0.5);
command.(\setGrainSource, 2, 0);
check.(true, "commands on a never-started voice do not throw (M6)");

// Node ordering inside context.xg (M5)
h.startAllVoices;
// (the record area's tap group, after the master, is checked below with xg's own nodes)
names = synthNames.(context.xg).reject({ arg name; [\strataTapPreMaster, \strataRecord, \strataOutRingWrite].includes(name) });
voiceNames = names.select({ arg name; voiceDefs.includes(name) });
grainIndices = names.collect({ arg name, index; if (grainDefs.includes(name) or: { name == \strataMod }) { index } }).reject(_.isNil);
firstGrain = grainIndices.minItem;
check.(names.size == (1 + ((engine.numVoices - 1) * 3) + 2 + 1 + (engine.numVoices + 1) + engine.numVoices + 6),
    "xg holds the offset node, % voice trios, 1 buffer voice (grain + mod), the input synth, the ring writers, the stages, filter x3, delay, reverb and master (got %)".format(
        engine.numVoices - 1, names.size));
check.(names.indexOf(\strataInput) < firstGrain, "the input synth runs before grain synths");
check.(names.indexOf(voiceNames.last) < firstGrain, "voices run before grain/mod synths");
check.(grainIndices.maxItem < names.indexOf(\strataFilter), "grain/mod synths run before the effects chain");
if (engine.respondsTo(\voiceMixKey).not) {
    check.(false, "structure: the node order is voiceGroup, processGroup (synth-source grain synths, then each voice's mix group before its mod synth), then the effects chain");
} {
    // the groups' order in the engine group's tree: voiceGroup, processGroup,
    // then the effects chain; inside processGroup the synth-source grain
    // synths (head), then each voice's mix group, its mod synth just after it
    var nodes = h.synthTree(context.xg), synthPaths, firstStage, lastSynthGrain;
    var positionOf = { arg def; nodes.detectIndex({ arg node; node.def == def }) };
    var stageAndMod = { arg voice;
        var stageAt = nodes.detectIndex({ arg node; (node.def == \strataVoiceMix) and: { node.controls[\mirrorOut] == engine.granBuses[voice].index } });
        var modAt = nodes.detectIndex({ arg node; (node.def == \strataMod) and: { node.controls[\in] == engine.granBuses[voice].index } });
        [stageAt, modAt]
    };
    synthPaths = engine.areaState[\mix][\synthPaths].collect(_.index);
    firstStage = nodes.detectIndex({ arg node; node.def == \strataVoiceMix });
    lastSynthGrain = nodes.selectIndices({ arg node; (node.def == \strataGrainRing) and: { synthPaths.includes(node.controls[\out].asInteger) } }).maxItem;
    check.((positionOf.(\strataInput) < firstStage) and: { nodes.detectIndex({ arg node; node.def == voiceDefs[0] }) < firstStage }
        and: { lastSynthGrain.notNil } and: { lastSynthGrain < firstStage }
        and: { (0..engine.numVoices - 1).every({ arg voice;
            var pair = stageAndMod.(voice); pair[0].notNil and: { pair[1].notNil } and: { pair[1] == (pair[0] + 1) } }) }
        and: { firstStage < positionOf.(\strataFilter) },
        "structure: the node order is voiceGroup, processGroup (synth-source grain synths, then each voice's mix group before its mod synth), then the effects chain");
};
check.(names.copyRange(names.size - 4, names.size - 1).asArray == chainDefs,
    "xg ends filter -> delay -> reverb -> master (got %)".format(names.copyRange(names.size - 4, names.size - 1)));
// xg's own nodes, in order (#525: the flat list above leaves out the tap
// group): the modulation area's fastModGroup (3.4), the voice and process
// groups, the effects chain, the master, then the record area's tap group,
// last, with strataTapPreMaster at its head
{
    var tapGroup = engine.areaState[\record][\tapGroup], children = childrenOf.(context.xg);
    var expected = [engine.areaState[\modulation][\fastModGroup].nodeID, engine.voiceGroup.nodeID, engine.processGroup.nodeID]
        ++ engine.effectChainKeys.collect({ arg key; engine.synths[key].nodeID }) ++ [tapGroup.nodeID];
    var tapHead = childrenOf.(tapGroup).first;
    check.((children.collect(_[0]) == expected) and: { children.last[1].isNil }
        and: { tapHead.notNil } and: { tapHead[1] == \strataTapPreMaster },
        "structure: xg runs fastModGroup, voiceGroup, processGroup, filter x3, delay, reverb, master, then the tap group, last, strataTapPreMaster at its head (#525; got %)".format(
            children.collect({ arg child; child[1] ? \group })));
}.value;
// 3.4's fastModGroup heads the engine's group, with the offset node first
// in it, so the offsets are written before anything reads them in a block
{
    var children = childrenOf.(context.xg), group = engine.areaState[\modulation][\fastModGroup];
    var inside = group !? { childrenOf.(group) } ? [];
    check.(group.notNil and: { children.notEmpty } and: { children[0][0] == group.nodeID } and: { children[0][1].isNil }
        and: { inside.notEmpty } and: { inside[0][1] == \strataFastOffsets },
        "structure: fastModGroup is the first node of the engine's group (xg's first node %, fastModGroup %, its first node %)".format(
            children.first, group !? _.nodeID, inside.first));
}.value;
check.(synthNames.(context.og).includes(\strataMaster).not, "master is not placed after og (M5)");
h.stopAllVoices;

// The 3.3 surface
check.(engine.strataAreas.select({ arg area; [\record, \waveform, \positions].includes(area[\name]) })
    .collect({ arg area; [area[\name], area[\order]] }) == [[\record, 130], [\waveform, 140], [\positions, 150]],
    "structure: the record, waveform and positions areas run at orders 130, 140 and 150");
check.(grainDefs.every({ arg name;
        var controls = SynthDescLib.global.at(name).controlNames.collect(_.asSymbol);
        [\recHeadBus, \scrubRate, \scanHold, \t_scanReset].every({ arg control; controls.includes(control) })
    }), "structure: both grain defs declare recHeadBus, scrubRate, scanHold and t_scanReset");
check.((engine.waveformPoints == 64) and: { engine.areaState[\waveform][\peakBuffers].size == 8 }
    and: { engine.areaState[\waveform][\peakBuffers].every({ arg buffer; (buffer.numFrames == 64) and: { buffer.numChannels == 1 } }) },
    "structure: waveformPoints is 64 and the waveform area holds eight 64-frame peak buffers");
engine.numVoices.do({ arg voice;
    command.(\setGrainSource, voice, voice + 1);
    command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
});
h.awaitSync;
check.(engine.numVoices.collect({ arg voice;
        var control = getControl.(engine.synths[engine.grainKey(voice)], \recHeadBus);
        (control == engine.slotHeadBus(voice).index) and: { control != engine.areaState[\record][\idleHead].index }
    }).every(_ == true), "structure: every buffer grain synth gets its slot's recHeadBus");
h.stopAllVoices;

// A triggered buffer grain, from the engine's def and from the copy of 3.2's
// in the check (h.def32), both with no spreads: identical on the server
{
    var rate = server.sampleRate.asInteger, path = h.tempDir +/+ "structure-grain.wav";
    var period = Array.fill(1000, { arg i; sin(2pi * 7 * i / 1000) * 0.5 });
    var file = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16").numChannels_(2).sampleRate_(rate);
    var buses = 2.collect({ Bus.audio(server, 2) }), sink = Bus.audio(server, 2), peaks = Bus.control(server, 2);
    var group = Group.after(engine.processGroup), ids, values;
    var args = { arg out; [\out, out, \mirrorOut, sink, \bufnumL, engine.buffersL[0].bufnum, \bufnumR, engine.buffersR[0].bufnum,
        \bufRateScale, 1, \bufFrames, rate * 2, \bufPos, 0.25, \grainSize, 0.1, \grainMode, 1, \posSpread, 0, \panSpread, 0,
        \delaySendOut, sink.index, \reverbSendOut, sink.index] };
    file.openWrite(path);
    h.writePeriodicSeconds(file, period, 2, rate);
    file.close;
    command.(\loadBuffer, 0, path, 0);
    h.waitFor({ engine.bufferFrames[0] > 0 });
    ids = 2.collect({ server.nextNodeID });
    // both grain synths in one bundle, so both start in one block
    // (3.2's def has the sends: at 0 its dry output is the signal itself)
    server.sendBundle(nil,
        (['/s_new', \strataGrainBuf, ids[0], 1, group.nodeID] ++ args.(buses[0])).asOSCArgArray,
        (['/s_new', h.def32[\grainBuf], ids[1], 1, group.nodeID] ++ args.(buses[1]) ++ [\delaySend, 0, \reverbSend, 0]).asOSCArgArray);
    h.awaitSync;
    Synth(\strataCheckBusDiff, [\a, buses[0], \b, buses[1], \out, peaks], group, \addToTail);
    0.3.wait;                  // past the grain synths' attack
    server.sendBundle(nil, ['/n_set', ids[0], \t_trig, 1], ['/n_set', ids[1], \t_trig, 1]);
    0.3.wait; h.awaitSync;
    values = h.readBus(peaks);
    group.free; h.awaitSync;
    command.(\clearBuffer, 0);
    buses.do(_.free); sink.free; peaks.free;
    check.((values[1] > 0.001) and: { values[0] < 1e-6 },
        "structure: a triggered buffer grain with spreads 0 matches 3.2's within 1e-6 (difference %, level %)".format(values[0], values[1]));
}.value;

// free, on a second engine whose voices 1-3 read slots 1-3
other = h.startEngine;
3.do({ arg voice;
    h.commandTo(other, \setGrainSource, voice, voice + 1);
    h.commandTo(other, \voiceOn, voice, 110.0, 0.2, 0.0, 0.5, 20.0, 1.0);
});
h.awaitSync; 0.2.wait;
otherLine = other.delayLine;  // (free forgets it: freeDelayLine, #807)
freeDuringPendingFades.(other, h.stereoPath);
h.teardownSync("free engine during pending fades");
check.(synthNames.(other.context.xg).size == 0, "free removes every engine node");
check.((other.areaState[\grains][\windowBank] ? []).notEmpty
    and: { other.areaState[\grains][\windowBank].every({ arg buffer; buffer.bufnum.isNil }) }, "free frees the window bank");
check.((other.buffersL ++ other.buffersR).every({ arg buffer; buffer.bufnum.isNil }), "free frees the buffer slots");
check.(([other.inputBus, other.silentBus, other.mainBus, other.filterBus, other.delayBus, other.reverbBus]
    ++ other.granBuses ++ other.modBuses ++ other.recordFrameBuses).every({ arg bus; bus.index.isNil }),
    "free frees every engine bus");
check.((other.areaState[\record][\headBuses] ++ other.areaState[\record][\voiceTaps]
        ++ [other.areaState[\record][\tapSink], other.areaState[\record][\idleHead]]).every({ arg bus; bus.index.isNil })
    and: { other.areaState[\waveform][\peakBuffers].every({ arg buffer; buffer.bufnum.isNil }) },
    "structure: free frees the head buses, the voice taps and the peak buffers");
// (3.8) the output rings, their phase buses and their writers
check.((other.areaState[\outRings][\left] ++ other.areaState[\outRings][\right]).every({ arg buffer; buffer.bufnum.isNil })
    and: { other.areaState[\outRings][\phaseBuses].every({ arg bus; bus.index.isNil }) }
    and: { other.outRingWriterKeys.every({ arg key; other.synths[key].isNil }) },
    "structure: free frees the output rings, their phase buses and their writers");
check.((otherLine.size == 2) and: { otherLine.every({ arg buffer; buffer.bufnum.isNil }) },
    "structure: free frees the delay's line (#807; % buffers held)".format(otherLine.size));
// (engineLeft counts a running engine's nodes, buses and buffers, and none of a freed one's)
check.(engineLeft.(engine).every(_ > 0) and: { engineLeft.(other, otherLine) == [0, 0, 0] },
    "structure: engineLeft counts what an engine holds (running %, freed %)".format(engineLeft.(engine),
        engineLeft.(other, otherLine)));
// (#807) and a delay's line held before free while its two buffers are
// still allocated, as a free that left the line would leave them. The
// engine's own free left so (freeDelayLine forgetting the line without
// freeing its buffers: #837's mutation, reverted) fails four checks here:
// "free frees the delay's line", "engineLeft counts what an engine holds"
// (freed [0, 0, 2]), and checkFreeContained's and checkAllocRolledBack's
// (each left [0, 0, 2])
{
    var kept = 2.collect({ Buffer.alloc(server, 64, 1) }), counted;
    h.awaitSync;
    counted = engineLeft.(other, kept);
    kept.do(_.free); h.awaitSync;
    check.(counted == [0, 0, 2], "structure: engineLeft counts a delay's line free left allocated (#807; counted %)".format(counted));
}.value;

// Drop the first sync reply, then every reply to each kind of barrier. An
// 8 s safety release lets even an unbounded implementation return.
[['/synced', true], ['/synced', false], ['/g_queryTree.reply', false]].do({ arg test;
    var path = test[0], allowRetry = test[1], dispatcher = OSCFunc.defaultDispatcher;
    var first, seen = 0, timer, raised, elapsed, start, released = false;
    var keeper = OSCFunc({}, '/strataCheckTeardown', server.addr);
    var filter = { arg msg, time, addr, port;
        if ((addr == server.addr) and: { msg[0] == path }
            and: { first.isNil or: { msg == first } }) {
            seen = seen + 1;
            if (first.isNil) {
                first = msg;
                timer = Routine({ released = true; dispatcher.value(msg, time, addr, port) });
                SystemClock.schedAbs(Main.elapsedTime + 8, timer);
            } {
                if (allowRetry) { dispatcher.value(msg, time, addr, port) };
            };
        } { dispatcher.value(msg, time, addr, port) }
    };
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect {
        start = Main.elapsedTime;
        try { h.stopAllVoices } { arg error; raised = error.errorString };
        elapsed = Main.elapsedTime - start;
    } {
        thisProcess.replaceOSCRecvFunc(filter, dispatcher);
        timer !? { timer.stop };
        keeper.free;
    };
    if (allowRetry) {
        check.((seen == 2) and: { released.not } and: { raised.isNil },
            "structure: a stop whose first /synced was dropped completes on the same sync ID's second reply (% replies, %)"
                .format(seen, raised));
    } {
        check.((seen == if (path == '/synced') { 2 } { 1 }) and: { released.not } and: { raised.notNil }
            and: { raised.contains("structure teardown: stop voices") } and: { raised.contains(path.asString) },
            "structure: teardown identifies withheld % replies before the safety release (% replies in % s, %)"
                .format(path, seen, elapsed.round(0.01), raised));
    };
});
h.stopAllVoices;

checkVoiceHit.value;
checkCommandCounts.value;
checkLostLoadReceipt.value;
checkFreeContained.value;
checkReplyFlood.value;
checkFreeReentry.value;
checkFreeAfterDeadFirst.value;
checkStartRecovers.value;
checkStartCheckBeforeJudgment.value;
checkStartCheckHeld.value;
checkStartCheckRaises.value;
checkStartBundles.value;
checkAllocRolledBack.value;
checkFreeAfterPartialAlloc.value;
checkRollbackPolls.value;
checkDefCallers.value;
checkHookCallers.value;
}
