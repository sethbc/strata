// Compile a score from the registered engine handlers. The local reference engine
// has a private output bus; only the independent NRT server writes the takes.
(
var server = Server.local, dir = "STRATA_SLICE_DIR".getenv, source = "STRATA_SLICE_SOURCE".getenv;
var header = "STRATA_SLICE_ARM".getenv, score = List.new, nodes = Set.new;
var engine, stage, readFile, command, readback, capture, add, run;
var port = "STRATA_SC_PORT".getenv.asInteger, occupied = false;
var defNames = #[strataGrainBuf, strataVoiceMix, strataFilter, strataMaster];
var witness = SynthDef(\sliceScoreFrame, {
    Out.ar(2, Impulse.ar(0) * \label.ir(0));
    Line.kr(0, 1, 0.005, doneAction: 2);
});
add = { |frame, messages| if(messages.notEmpty) { score.add([frame / 48000] ++ messages) } };
command = { |name, args|
    var entry = engine.commands.detect { |cmd| cmd.name == name };
    if(entry.isNil) { Error("unregistered command " ++ name).throw };
    args = args.collect { |val, i| if(entry.format.asString[i] == $i) { val.asInteger } { val } };
    entry.oscdef.func.value([("/command/" ++ name).asSymbol] ++ args)
};
// /s_get reads the actual live control values, including the values supplied by
// new-note defaults. Request names so the reply carries stable keys.
readback = { |synth, frame|
    var ready = Condition(false), values, names = SynthDescLib.global.at(synth.defName).controlNames;
    OSCFunc({ |reply| values = reply.drop(2); ready.test = true; ready.signal },
        '/n_set', server.addr, argTemplate: [synth.nodeID]).oneShot;
    server.sendMsg('/s_get', synth.nodeID, *names);
    ready.wait;
    readFile.write(([frame, synth.defName, synth.nodeID] ++ values).join(Char.tab) ++ "\n");
    values
};
// NetAddr's nested bundles flatten into this outer bundle. Store the actual
// server messages for the measured grain nodes and dry stage, in arrival order.
capture = { |frame, actions|
    var bundle = server.makeBundle(nil, actions);
    var measured = bundle.select { |m|
        var create = m[0] == 9 and: { m[1].asSymbol == \strataGrainBuf };
        if(create) { nodes.add(m[2]) };
        create or: { #[15, 11, 12].includes(m[0]) and: { nodes.includes(m[1]) } }
    };
    add.(frame, measured);
};
run = {
    var ctx, ready = Condition(false), slot = 7, group, init, previous = 0;
    var lines, lastFrame, marker = 0, exitCode = 0, slotBuffers;
    File.use("STRATA_CHECK_TMPDIR".getenv +/+ "scsynth.pid", "w", { |f| f.write(server.pid.asString) });
    try {
        Crone.server = server;
        Crone.remoteAddr = NetAddr.localAddr;
        CroneDefs.sendDefs(server); server.sync;
        ctx = CroneAudioContext.new(server);
        ctx.out_b = Bus.audio(server, 2); // keep every live sound off hardware outputs
        Engine_Strata.settingsDir = "STRATA_CHECK_TMPDIR".getenv ++ "/";
        Engine_Strata.modelPath = Engine_Strata.settingsDir ++ "no-board";
        engine = Engine_Strata.new(ctx, { ready.test = true; ready.signal });
        ready.wait; server.sync;
        command.(\loadBuffer, [slot, source, 0]);
        while { engine.bufferFrames[slot] != 96000 } { 0.02.wait };
        server.sync;
        if(server.sampleRate != 48000) { Error("local reference server must run at 48000 Hz").throw };
        command.(\setMasterDrift, [0]);
        command.(\setFilter, [5000, 0.5, 0, 0]);
        server.sync;
        readFile = File(dir +/+ (header ++ ".readbacks.tsv"), "w");
        stage = engine.synths[engine.voiceMixKey(0)];
        group = engine.voiceMixGroup(0).nodeID;
        nodes.add(stage.nodeID);
        init = defNames.collect { |key|
            var bytes = SynthDescLib.global.at(key).def.asBytes;
            File.use(dir +/+ (header ++ "-" ++ key.asString ++ ".scsyndef"), "wb", { |f| f.write(bytes) });
            [\d_recv, bytes]
        };
        init = init ++ [[\d_recv, witness.asBytes], [\g_new, 1, 0, 0], [\g_new, group, 1, 1],
            [\c_set, engine.slotHeadBus(slot).index, -1], [\b_alloc, engine.scaleBuffer.bufnum, engine.tuningTableFrames, 1]];
        // Quantization is off and windowShape 0.5/skew 0 selects GrainBuf's
        // native Hann. Still populate the normal engine tables for every graph.
        add.(0, init);
        add.(0, [engine.tuningTableMsg(engine.scaleBuffer.bufnum)]);
        engine.windowTables(engine.windowBank.first.numFrames).do { |samples, index|
            var buffer = engine.windowBank[index];
            add.(0, [[\b_alloc, buffer.bufnum, buffer.numFrames, 1,
                [\b_setn, buffer.bufnum, 0, buffer.numFrames] ++ samples.asArray]]);
        };
        init = [];
        slotBuffers = [engine.buffersL[slot], engine.buffersR[slot]];
        slotBuffers.do { |buf, chan|
            init = init.add([\b_alloc, buf.bufnum, buf.numFrames, 1,
                [\b_readChannel, buf.bufnum, "source.wav", 0, 96000, 0, 0, chan]]);
        };
        add.(0, init);
        [stage,engine.synths[\filter],engine.synths[\master]].do { |synth, i|
            var controls = readback.(synth, 0);
            if(i == 2) { controls = controls ++ [\out, 0] };
            add.(64, [[\s_new, synth.defName, synth.nodeID, 1, if(i == 0) {group} {1}] ++ controls]);
        };
        lines = File.readAllString(dir +/+ (header ++ ".tsv")).stripWhiteSpace.split(Char.nl);
        lines.do { |line|
            var row = line.split(Char.tab), frame = row[0].asInteger, name = row[1].asSymbol;
            var args = row.drop(2).collect { |v|
                if(v.beginsWith("@")) { v.drop(1).asSymbol } { v.asFloat }
            };
            var synth;
            if(frame < previous) { Error("unordered trace").throw };
            ((frame - previous) / 48000).wait;
            previous = frame;
            if(name == \hit) {
                marker = marker + 1;
                add.(frame, [[\s_new, \sliceScoreFrame, -1, 1, 1, \label, marker / 128]]);
                synth = if(args[0] == 0) { engine.synths[engine.grainKey(0)] } { engine.noteRecord(0,args[0].asInteger)[\synth] };
                if(synth.isNil) { Error("no grain node for hit " ++ marker).throw };
                readFile.write([frame, \Engine_Strata, 0, \slot, args[0].asInteger, \grainNode, synth.nodeID, \source, engine.grainSource[0],
                    \root, engine.areaState[\notes][\rootNotes][0], \pool, engine.areaState[\notes][\pool],
                    \bufFrames, engine.bufferFrames[slot], \sourceRate, engine.bufferSampleRates[slot],
                    \bufnumL, slotBuffers[0].bufnum, \bufnumR, slotBuffers[1].bufnum].join(Char.tab) ++ "\n");
                readback.(synth, frame);
                if(marker == 1) { readback.(stage, frame) };
            } {
                if(name != \end) { capture.(frame, { command.(name,args) }) };
            };
        };
        lastFrame = previous + 48000;
        add.(lastFrame - 128, [[\g_freeAll, 1]]);
        add.(lastFrame, [[0]]);
        Score.write(score.asArray, dir +/+ (header ++ ".osc"), (tempo: 1));
        readFile.close;
        "ENGINE CHECK PASSED".postln;
    } { |error| error.reportError; exitCode = 1 };
    server.quit; 0.5.wait; exitCode.exit;
};
server.addr = NetAddr("127.0.0.1",port);
server.options.sampleRate = 48000;
server.options.blockSize = 64;
OSCFunc({ occupied = true }, '/status.reply', server.addr).oneShot;
server.addr.sendMsg('/status');
SystemClock.sched(0.3,{
    if(occupied) { "requested port is in use".postln; 1.exit } { server.waitForBoot(run) };
    nil
});
)
