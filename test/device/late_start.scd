// #1379. Read the actual reader and its slot at voiceOn's execution.
// The right channel independently places these device events in the WAV.
// The voice itself is measured only on the left channel.
{
    arg token, hold = false;
    var e = Crone.engine, server = Crone.server, slot = 7, key = e.grainKey(0);
    var command, forward, reader, start, samples = List.new(6), mark, markDef;
    var stop, result, heldAt, heldNode;
    ~rigLateStop !? { ~rigLateStop.() };
    command = OSCdef.all.values.detect({ arg def; def.path.asString == "/command/voiceOn" });
    if (command.isNil) { Error("no voiceOn OSCdef").throw };
    forward = command.func;
    markDef = SynthDef(\strataRigLateMarker, {
        var running = Line.ar(1, 1, 0.025, doneAction: 2);
        Out.ar(1, Impulse.ar(0) * running * 0.8);
    });
    stop = {
        command.prFunc_(forward);
        OSCdef(\strataRigLateSample).free;
        ~rigLateStop = nil;
    };
    mark = { Synth.tail(RootNode(server), \strataRigLateMarker) };
    result = {
        postln("rig-late-sc token " ++ token);
        start !? { postln("rig-late-sc start " ++ start.collect(_.asString).join(" ")) };
        heldAt !? { postln("rig-late-sc held " ++ heldAt.asString ++ " " ++ heldNode.asString) };
        samples.do({ arg row; postln("rig-late-sc sample " ++ row.collect(_.asString).join(" ")) });
        postln("rig-late-sc end");
    };
    fork {
        markDef.send(server);
        server.sync;
        ~rigLateStop = stop;
        ~rigLateResult = result;
        command.prFunc_({ arg msg, time, addr, port;
            var at = Main.elapsedTime, load = e.bufferStateLoad(slot), frames = e.bufferFrames[slot], g;
            var old = e.synths[key];
            forward.value(msg, time, addr, port);
            if ((msg[1] == 0) and: { start.isNil }) {
                reader = e.synths[key];
                g = e.grainControls[0];
                if (reader.notNil and: { old !== reader }) {
                    start = [at, load, frames, reader.nodeID, e.grainSource[0],
                        g[\scanMode], g[\bufScan], g[\bufPos], msg[6], msg[7]];
                    mark.();
                    if (hold) {
                        // On the loaded control, stop the server's reader in the
                        // first quarter without changing Lua's model of it.
                        SystemClock.sched(0.06, {
                            if (e.synths[key] === reader) {
                                e.setSynth(key, \scanHold, 1);
                                heldAt = Main.elapsedTime;
                                heldNode = reader.nodeID;
                            };
                            nil
                        });
                    };
                };
            };
        });
        OSCdef(\strataRigLateSample, { arg msg;
            var index = msg[2], synth = e.synths[key];
            if ((msg.size == 3) and: { msg[1].asString == token } and: { index == (samples.size + 1) }
                and: { samples.size < 6 } and: { start.notNil }) {
                samples.add([index, Main.elapsedTime, e.bufferFrames[slot],
                    e.bufferSampleRates[slot], synth !? { synth.nodeID } ?? { -1 }]);
                mark.();
            };
        }, '/strataRigLateSample');
        SystemClock.sched(25, { if (~rigLateStop === stop) { stop.(); ~rigLateResult = nil }; nil });
        postln("rig-late-sc armed");
    };
}
