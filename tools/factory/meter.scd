// tools/factory/meter.scd
// The scene meter's SuperCollider half (4.0, design section 5;
// docs/notes/tools/factory-meter.md): a drafting aid, never a check. Only
// tools/factory/lib/meter.lua runs it, through the engine check's launcher
// (test/run_engine_check.sh with STRATA_ENGINE_CHECK_SCRIPT naming this
// file: the launcher's sclang config, class paths, timeout and server stop
// are reused, never copied), and it passes:
//   STRATA_METER_COMMANDS  the commands file (meter.write's: the preamble's
//                          block, then one block a scene, one call a line)
//   STRATA_METER_RESULTS   the file to write one result line a scene to
//   STRATA_METER_SECONDS   how long each scene is listened to
//   STRATA_METER_RING_OUT  the longest the effects ring out between scenes
//   STRATA_METER_TIER      high or standard: the engine's performance setting
// It boots a scsynth on $STRATA_SC_PORT with norns' memory and its output on
// a private bus (silent), builds the engine with a settings folder of its
// own under the launcher's work folder (never ~/dust), plays the preamble
// through the engine's own commands, as matron's OSC would call them (each
// load waited for until it is in place), then for each scene: stops every
// voice, lets the effects ring out, plays the scene's block, listens, and
// writes and posts its result line: the slot, the peak at the master's
// output, the mean squares of its left and right and of eight octave bands
// (63 Hz to 8 kHz) of their mono sum, and the peak of the master's input
// before its limiter, all linear, then the ring-out before it (stopped at
// its limit or not, its level, the level after the clearDelay sent at the
// limit). The calls are played in order without the
// session's timing. It ends with ENGINE CHECK PASSED when every scene was
// measured, which the launcher requires.
(
var server = Server.local;
var startFailed = false, failed = false, booted = false;
var setting = { arg name; name.getenv ? "" };
var stop = { arg message;
    ("ENGINE CHECK FAILED: meter: " ++ message).postln;
    startFailed = true;
    1.exit;
};
var fail = { arg message; failed = true; ("FAIL meter: " ++ message).postln };
var workDir = setting.("STRATA_CHECK_TMPDIR");
var commandsPath = setting.("STRATA_METER_COMMANDS");
var resultsPath = setting.("STRATA_METER_RESULTS");
var seconds = setting.("STRATA_METER_SECONDS").asFloat;
var ringOutLimit = setting.("STRATA_METER_RING_OUT").asFloat;
var tier = setting.("STRATA_METER_TIER");
var portText = setting.("STRATA_SC_PORT");
var deadline = { var given = setting.("STRATA_ENGINE_CHECK_DEADLINE").asInteger; if (given > 0) { given } { 2970 } }.value;
var scratch = workDir +/+ "meter";
// The bands' centers (Hz), an octave wide each
var bandFreqs = [63, 125, 250, 500, 1000, 2000, 4000, 8000];
// The ring-out ends when the output's level has stayed below this (linear)
// for longer than the delay time in force and silenceHoldMargin (s)
var silence = -70.dbamp;
var silenceHoldMargin = 0.5;
// The ring-out reads the level this often (s), and each reading covers at
// least the last levelWindowSeconds, longer than the time between reads
var levelReadSeconds = 0.25, levelWindowSeconds = 0.5;
var loadTimeout = 30, replyTimeout = 5, callsPerSync = 32;
// How long after a clearDelay the output's level is read (s)
var clearSettleSeconds = 0.5;
// After a clearDelay's own time the next scene waits this much more (s)
var clearWaitMargin = 0.05;
// \strataDelay's range for its time (s): its time.clip, which the engine
// does not name (a test compares the two)
var delayTimeRange = [0.01, 5.4];
// The high tier's slots, as the tool's session runs them (session.TIERS)
var highBufferSeconds = 60;
var context, engine, commandTable, preamble, scenes, meterValues, levelBus, levelSynth;

// A line's words, each [text, quoted]: a quoted string unescaped (\" \\ \n)
var words = { arg line;
    var list = List.new, index = 0, size = line.size, word;
    while { index < size } {
        if (line[index].isSpace) { index = index + 1 } {
            word = List.new;
            if (line[index] == $") {
                index = index + 1;
                while { (index < size) and: { line[index] != $" } } {
                    if ((line[index] == $\\) and: { index + 1 < size }) {
                        index = index + 1;
                        word.add(if (line[index] == $n) { $\n } { line[index] });
                    } { word.add(line[index]) };
                    index = index + 1;
                };
                index = index + 1;
                list.add([String.newFrom(word), true]);
            } {
                while { (index < size) and: { line[index].isSpace.not } } { word.add(line[index]); index = index + 1 };
                list.add([String.newFrom(word), false]);
            };
        };
    };
    list
};

// The commands file: preamble (a List of calls) and scenes (each an Event:
// slot, name, calls); a call is [name, word, ...]
var readCommands = { arg path;
    var current;
    preamble = List.new;
    scenes = List.new;
    File.readAllString(path).split($\n).do({ arg line;
        var list = words.(line);
        case
        { line == "-- preamble" } { current = preamble }
        { line.beginsWith("-- scene ") } {
            scenes.add((slot: list[2][0].asInteger, name: list[3][0], calls: List.new));
            current = scenes.last[\calls];
        }
        { list.notEmpty } {
            if (current.isNil) { Error("meter: a call before any block: " ++ line).throw };
            current.add([list[0][0].asSymbol] ++ list[1..]);
        };
    });
};

// Wait (inside the routine) until test is true, at most timeout seconds;
// whether it came true
var waitFor = { arg test, timeout;
    var start = Main.elapsedTime;
    while { test.value.not and: { (Main.elapsedTime - start) < timeout } } { 0.05.wait };
    test.value
};

// A control bus's values, or nil when the server does not answer
var busValues = { arg bus, count;
    var condition = Condition(false), values;
    bus.getn(count, { arg got; values = got; condition.test = true; condition.signal });
    SystemClock.sched(replyTimeout, { condition.test = true; condition.signal; nil });
    condition.wait;
    values
};

// One call through the engine's own command, its arguments typed by the
// command's format as matron's OSC types them; a load waited for until it
// is in place
var play = { arg call;
    var entry = commandTable[call[0]], format, slot, values;
    if (entry.isNil) { fail.("no engine command " ++ call[0]) } {
        format = entry[2];
        if (format.size != (call.size - 1)) {
            fail.("% takes % arguments, not %".format(call[0], format.size, call.size - 1));
        } {
            values = call[1..].collect({ arg word, index;
                switch (format[index])
                { $i } { word[0].asFloat.round.asInteger }
                { $f } { word[0].asFloat }
                { word[0] }
            });
            entry[0].value([entry[1]] ++ values);
            if (call[0] == \loadBuffer) {
                slot = values[0];
                server.sync;
                if (waitFor.({ (engine.loadsSuperseded(slot) >= engine.bufferLoads[slot]) and: { engine.bufferFrames[slot] > 0 } },
                    loadTimeout).not) {
                    fail.("slot % did not load % within % s".format(slot + 1, values[1], loadTimeout));
                };
            };
        };
    };
};

var playAll = { arg calls;
    calls.do({ arg call, index;
        play.(call);
        if ((index + 1) % callsPerSync == 0) { server.sync };
    });
    server.sync;
};

// Every voice stopped (its extra notes cut), as a stop between scenes
var stopVoices = {
    engine.numVoices.do({ arg voice;
        play.([\voiceOff, [voice.asString, false]]);
        (1 .. (engine.noteSlots - 1)).do({ arg slot; play.([\noteOff, [voice.asString, false], [slot.asString, false], ["1", false]]) });
    });
    server.sync;
};

// Wait until the output has stayed below silence for longer than the hold
// (ringOutHold), at most ringOutLimit seconds (#1343: with a long delay the
// echoes of a short burst come seconds apart, and the output falls under
// the level between two of them while the line still holds them). Each
// reading is the output's peak over the last levelWindowSeconds or more
// (the level synth's first channel), longer than the time between reads,
// so no echo, however short, passes between two of them unseen; held for
// the hold, a quiet stretch has met the next echo if there is one:
// [whether it stopped at the limit, the output's level: at the limit the
// last reading above silence, else the last reading]
var ringOut = {
    var start = Main.elapsedTime, hold = ringOutHold.value;
    var level = 1, lastLoud = 1, quietSince, held = false;
    while { held.not and: { (Main.elapsedTime - start) < ringOutLimit } } {
        levelReadSeconds.wait;
        level = (busValues.(levelBus, 2) ? [1])[0];
        if (level > silence) { quietSince = nil; lastLoud = level } {
            quietSince = quietSince ? Main.elapsedTime;
            held = (Main.elapsedTime - quietSince) > hold;
        };
    };
    [held.not, if (held) { level } { if (quietSince.isNil) { level } { lastLoud } }]
};

// The delay time in force (s): the engine's kept control, which the last
// setDelay played set and which setDelay keeps as it came (finite, not
// clipped), clipped as \strataDelay clips it (delayTimeRange)
var delayInForce = {
    (engine.areaState[\effects][\controls][\delay][\time] ? delayTimeRange[0]).clip(delayTimeRange[0], delayTimeRange[1])
};

// Whether an echo can come back: the delay runs (not bypassed: the
// engine's kept bypass) and its return is above 0 (its kept mix)
var delayReturns = {
    var effects = engine.areaState[\effects];
    (effects[\bypassed][\delay] != true) and: { (effects[\controls][\delay][\mix] ? 0) > 0 }
};

// How long the output must stay under silence before the ring-out ends
// (s): the delay time in force and silenceHoldMargin while an echo can
// come back, silenceHoldMargin alone otherwise
var ringOutHold = {
    if (delayReturns.value) { delayInForce.value + silenceHoldMargin } { silenceHoldMargin }
};

// How long a clearDelay sent now keeps the delay's return muted (s, #1335):
// the delay time in force (the engine's kept control, which the last
// setDelay played set) and the engine's own clear constants (its refill
// margin, the tap's closed time, the fade back in), then clearWaitMargin
var clearSeconds = {
    delayInForce.value + engine.delayClearMargin + engine.delayClearClosedSeconds + engine.delayClearOpenSeconds + clearWaitMargin
};

// One scene: the voices stopped, the effects rung out (at the limit, the
// delay emptied with its own clearDelay, so its tail cannot carry over,
// and the clear waited out, so the scene's own delay return is there from
// its start; the reverb's tail is left to the row's tail mark), its block
// played, listened to for seconds, its result line: the measures, then
// the ring-out (1 when it stopped at its limit, the level it had reached,
// and the level clearSettleSeconds after the clearDelay, 0 without one)
var measure = { arg scene;
    var bus = Bus.control(server, meterValues), synth, values, line, tail, cleared = 0, wait;
    stopVoices.value;
    tail = ringOut.value;
    if (tail[0]) {
        wait = clearSeconds.value;
        play.([\clearDelay]);
        server.sync;
        clearSettleSeconds.wait;
        cleared = (busValues.(levelBus, 2) ? [0, 0])[1];
        (wait - clearSettleSeconds).max(0).wait;
        ("meter: the ring-out before scene % stopped at its % s limit at % dBFS; clearDelay sent, % dBFS % s after, % s waited".format(
            scene[\slot], ringOutLimit, tail[1].ampdb.round(0.1), cleared.ampdb.round(0.1), clearSettleSeconds,
            wait.max(clearSettleSeconds).round(0.001))).postln;
    };
    playAll.(scene[\calls]);
    synth = Synth(\strataMeterScene, [\in, context.out_b, \out, bus], RootNode(server), \addToTail);
    seconds.wait;
    values = busValues.(bus, meterValues);
    synth.free;
    bus.free;
    if (values.isNil) { fail.("no reading for scene %".format(scene[\slot])) } {
        line = ([scene[\slot]] ++ (values ++ [if (tail[0]) { 1 } { 0 }, tail[1], cleared]).collect({ arg value;
            value.asFloat.asStringPrec(9) })).join(" ");
        File.use(resultsPath, "a", { arg file; file.write(line ++ "\n") });
        ("meter scene % %: peak % dBFS, rms % dBFS".format(scene[\slot], scene[\name], values[0].ampdb.round(0.1),
            (((values[1] + values[2]) / 2).sqrt.ampdb).round(0.1))).postln;
    };
};

var run = {
    var done = Condition(false);
    booted = true;
    if (server.pid.notNil) {
        try { File.use(workDir +/+ "scsynth.pid", "w", { arg file; file.write(server.pid.asString ++ "\n") }) };
    };
    try {
        readCommands.(commandsPath);
        File.use(resultsPath, "w", { arg file; file.write("") });
        CroneDefs.sendDefs(server);
        server.sync;
        context = CroneAudioContext.new(server);
        context.out_b = Bus.audio(server, 2);  // silent
        server.sync;
        Crone.remoteAddr = NetAddr.localAddr;  // the polls stay in this process
        // the engine's settings folder of its own: the tier, and no ~/dust
        File.mkdir(scratch +/+ "settings");
        File.use(scratch +/+ "settings" +/+ "performance.data", "w", { arg file;
            file.write("performance " ++ tier ++ "\nbuffer_seconds " ++ highBufferSeconds ++ "\n") });
        Engine_Strata.settingsDir = scratch +/+ "settings/";
        Engine_Strata.modelPath = scratch +/+ "no-board-model";
        engine = Engine_Strata.new(context, { done.test = true; done.signal });
        SystemClock.sched(loadTimeout, { done.test = true; done.signal; nil });
        done.wait;
        server.sync;
        engine.scratchDir = scratch +/+ "scratch/";
        commandTable = IdentityDictionary.new;
        engine.commands.do({ arg cmd;
            commandTable[cmd.name] = [cmd.oscdef.func, ("/command/" ++ cmd.name).asSymbol, cmd.format.asString] });
        ("meter: engine on the % tier, % scenes, % s each".format(tier, scenes.size, seconds)).postln;

        // The meter, after everything (the root's tail): the output's peak,
        // the mean squares of its channels and of the bands of their mono
        // sum, and the peak of the master's input (the engine's own sum)
        // before its limiter; and the output's level, for the ring-out
        SynthDef(\strataMeterScene, { arg in, out;
            var sig = In.ar(in, 2), mono = sig.sum * 0.5;
            var count = Integrator.ar(DC.ar(1)).max(1);
            var before = engine.masterSum(engine.filterBus, engine.delayBus, engine.reverbBus);
            var values = [Peak.ar(sig.abs.reduce(\max))]
                ++ sig.collect({ arg channel; Integrator.ar(channel.squared) / count })
                ++ bandFreqs.collect({ arg freq; Integrator.ar(BBandPass.ar(mono, freq, 1).squared) / count })
                ++ [Peak.ar(before.abs.reduce(\max))];
            Out.kr(out, A2K.kr(values));
        }).add;
        meterValues = 1 + 2 + bandFreqs.size + 1;
        // The output's level, two ways: the peak over the window that
        // ended at the last tick and the one running (Peak reset each
        // levelWindowSeconds, the last window's held by a Latch of the
        // value just before the reset), so it covers the last window or
        // more at every moment, for the ring-out; and a fast peak follower,
        // for the level just after a clearDelay
        SynthDef(\strataMeterLevel, { arg in, out;
            var sig = In.ar(in, 2).abs.reduce(\max), tick = Impulse.ar(levelWindowSeconds.reciprocal);
            var current = Peak.ar(sig, tick), previous = Latch.ar(Delay1.ar(current), tick);
            Out.kr(out, A2K.kr([current.max(previous), PeakFollower.ar(sig, 0.999)]));
        }).add;
        server.sync;
        levelBus = Bus.control(server, 2);
        levelSynth = Synth(\strataMeterLevel, [\in, context.out_b, \out, levelBus], RootNode(server), \addToTail);

        playAll.(preamble);
        scenes.do({ arg scene; measure.(scene) });
    } { arg error;
        error.reportError;
        fail.("an exception");
    };
    if (failed) { "ENGINE CHECK FAILED: meter".postln } { "ENGINE CHECK PASSED".postln };
    server.quit;
    1.wait;
    (if (failed) { 1 } { 0 }).exit;
};

case
{ workDir.isEmpty } { stop.("run it through tools/factory/lib/meter.lua (no STRATA_CHECK_TMPDIR)") }
{ File.exists(commandsPath).not } { stop.("no commands file \"" ++ commandsPath ++ "\"") }
{ resultsPath.isEmpty } { stop.("no STRATA_METER_RESULTS") }
{ seconds <= 0 } { stop.("STRATA_METER_SECONDS must be above 0") }
{ ["high", "standard"].includesEqual(tier).not } { stop.("STRATA_METER_TIER must be high or standard, not \"" ++ tier ++ "\"") }
{ portText.isEmpty.not and: { portText.every(_.isDecDigit).not or: { portText.asInteger.inclusivelyBetween(1, 65535).not } } } {
    stop.("STRATA_SC_PORT must be a port number from 1 to 65535, got \"" ++ portText ++ "\"") };

if (startFailed.not) {
    server.addr = NetAddr("127.0.0.1", if (portText.isEmpty) { 57110 } { portText.asInteger });
    server.options.numInputBusChannels = 2;
    server.options.memSize = 8192;  // norns' real-time pool
    SystemClock.sched(deadline, {
        ("FAIL meter did not finish within % s".format(deadline)).postln;
        "ENGINE CHECK FAILED: meter timed out".postln;
        server.quit;
        SystemClock.sched(1, { 1.exit });
        nil
    });
    // another server on the port would answer as if it were ours: boot only
    // if nothing answers, and stop if scsynth exits without booting
    OSCFunc({ startFailed = true }, '/status.reply', server.addr).oneShot;
    server.addr.sendMsg("/status");
    SystemClock.sched(0.5, {
        if (startFailed) {
            "ENGINE CHECK FAILED: meter: port % already has a server".format(server.addr.port).postln;
            SystemClock.sched(1, { 1.exit });
        } {
            SystemClock.sched(4, {
                if (booted.not) {
                    if (server.pid.isNil) {
                        "ENGINE CHECK FAILED: meter: scsynth did not boot".postln;
                        SystemClock.sched(1, { 1.exit });
                        nil
                    } { 1 }
                } { nil }
            });
            server.waitForBoot(run);
        };
        nil
    });
};
)
