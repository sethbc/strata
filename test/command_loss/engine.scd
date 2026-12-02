// test/command_loss/engine.scd
// #1391's reproduction, on demand (docs/notes/test-harness/command-loss.md):
// the engine on a booted scsynth, sclang's socket as small as norns' (the
// LD_PRELOAD shim, rcvbuf.c), counting in band what arrives. run.sh starts
// it through test/run_engine_check.sh (STRATA_ENGINE_CHECK_SCRIPT, SCLANG
// the shim's wrapper); STRATA_LOSS_DIR is the run's folder, where it writes
// ready.txt (sclang's port) and, at each /loss/read, read-<n>.txt: the
// commands that arrived since /loss/zero, each command's handler time and
// each voice's state. send.py sends the commands, or live.lua (Lua live
// against this engine): with STRATA_LOSS_REPLY_PORT set, the commandCheck
// poll runs and answers there, as on norns it answers matron.
(
var server = Server.local;
var dir = "STRATA_LOSS_DIR".getenv;
var portText = "STRATA_SC_PORT".getenv ? "57800";
var tier = "STRATA_LOSS_TIER".getenv ? "standard";
var context, engine, counts, handlerTimes, zeroAt, reads = 0, recv, readOut;
counts = IdentityDictionary.new;
handlerTimes = IdentityDictionary.new;
zeroAt = Main.elapsedTime;
readOut = {
    var lines = List.new, path;
    reads = reads + 1;
    path = dir +/+ ("read-" ++ reads ++ ".txt");
    lines.add("span " ++ (Main.elapsedTime - zeroAt).round(0.001));
    counts.keys.asArray.sort.do({ arg key; lines.add("count " ++ key ++ " " ++ counts[key]) });
    handlerTimes.keys.asArray.sort.do({ arg key; var t = handlerTimes[key];
        lines.add("handler " ++ key ++ " n " ++ t[0] ++ " total_ms " ++ (t[1] * 1000).round(0.01)
            ++ " max_ms " ++ (t[2] * 1000).round(0.01)) });
    engine.numVoices.do({ arg voice;
        var vs = engine.synths[engine.voiceKey(voice)], gs = engine.synths[engine.grainKey(voice)];
        lines.add("voice % source % running % voiceSynth % grainSynth % grainDef %".format(voice,
            engine.grainSource[voice], engine.voiceRunning(voice), vs.notNil, gs.notNil, gs !? { gs.defName }));
    });
    File.use(path, "w", { arg file; lines.do({ arg line; file.write(line ++ "\n") }) });
    ("command loss read " ++ reads).postln;
};
recv = { arg msg, time, addr, port;
    var path = msg[0].asString, key;
    key = case
    { path.beginsWith("/command/") } { "lua" }
    { addr.port == server.addr.port } { "server" ++ path }
    { path.beginsWith("/loss/") } { "marker" }
    { true } { "other" ++ path };
    key = key.asSymbol;
    counts[key] = (counts[key] ? 0) + 1;
    if (path == "/loss/zero") { counts.clear; handlerTimes.clear; zeroAt = Main.elapsedTime };
    if (path == "/loss/read") { AppClock.sched(0, { readOut.value; nil }) };
};
server.addr = NetAddr("127.0.0.1", portText.asInteger);
server.options.numInputBusChannels = 2;
server.options.memSize = 8192;
SystemClock.sched(1800, { "command loss timeout".postln; server.quit; SystemClock.sched(1, { 1.exit }); nil });
server.waitForBoot({
    var done = Condition(false);
    if (server.pid.notNil) {
        File.use("STRATA_CHECK_TMPDIR".getenv +/+ "scsynth.pid", "w", { arg f; f.write(server.pid.asString ++ "\n") })
    };
    CroneDefs.sendDefs(server);
    server.sync;
    context = CroneAudioContext.new(server);
    context.out_b = Bus.audio(server, 2);  // silent
    server.sync;
    Crone.remoteAddr = NetAddr.localAddr;
    File.mkdir(dir +/+ "settings");
    File.use(dir +/+ "settings" +/+ "performance.data", "w", { arg file; file.write("performance " ++ tier ++ "\n") });
    Engine_Strata.settingsDir = dir +/+ "settings/";
    Engine_Strata.modelPath = dir +/+ "no-board-model";
    engine = Engine_Strata.new(context, { done.test = true; done.signal });
    done.wait;
    server.sync;
    engine.scratchDir = dir +/+ "scratch/";
    // each command's handler timed
    engine.commands.do({ arg cmd;
        var func = cmd.oscdef.func, name = cmd.name;
        OSCdef(name, { arg msg, time, addr, port;
            var began = Main.elapsedTime, took, t;
            func.value(msg, time, addr, port);
            took = Main.elapsedTime - began;
            t = handlerTimes[name];
            if (t.isNil) { t = [0, 0, 0]; handlerTimes[name] = t };
            t[0] = t[0] + 1; t[1] = t[1] + took; t[2] = t[2].max(took);
        }, ("/command/" ++ name).asSymbol);
    });
    engine.bufferStatePoll.start;
    if (("STRATA_LOSS_REPLY_PORT".getenv ? "").size > 0) {
        var answer = CronePollRegistry.getPollFromName(\commandCheck);
        answer.oscAddr = NetAddr("127.0.0.1", "STRATA_LOSS_REPLY_PORT".getenv.asInteger);
        answer.start;
        ("command loss: commandCheck answers on " ++ answer.oscAddr.port).postln;
    };
    thisProcess.addOSCRecvFunc(recv);
    File.use(dir +/+ "ready.txt", "w", { arg file; file.write(NetAddr.langPort.asString ++ "\n") });
    ("command loss ready on " ++ NetAddr.langPort).postln;
});
)
