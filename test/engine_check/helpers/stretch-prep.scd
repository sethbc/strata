// The feeder operates only on the current slot generation. A lost mapping
// permits the original sound immediately, without delaying a note.
{ arg h;
    var engine = h.engine, server = h.server, file, path = h.tempDir +/+ "stretch-carrier.wav";
    var rate = server.sampleRate, size = rate.asInteger, slot = 6, map, old, again, state;
    var args = [slot, 0, 0.25, 0.75, 0.02, 1, 100, 0];
    var info, unity, neutral, probe, second, rotated = true, count = 0;
    if (engine.respondsTo(\stretchMapInfo).not) {
        h.check(false, "buffers: the paired carrier preparation and receipt are available")
    } {
        var table = StrataStretchAnalysis.pairedTable([237.171, 311.991], 48000, 12000);
        h.check([0,1,15,16,180,255].collect({arg i; (table[i] * 12000).round.asInteger})
            == [0,10,1,11,263,-5],
            "buffers: a zero phase starts unshifted and the two carrier phases address joint offsets, left bin first");
        neutral = engine.neutralStretchMap;
        state = engine.areaState[\buffers][\stretch];
        file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(1).sampleRate_(rate);
        file.openWrite(path);
        file.writeData(Signal.newClear(size).addSine(576, 0.3));
        file.close;
        h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
        map = engine.stretchMapFor(*args);
        h.check(map === neutral, "buffers: a cold phase map immediately returns the owned zero table");
        h.waitFor({ map = engine.warmStretchMap(*args); map !== neutral }, 3);
        h.check(map !== neutral and: { engine.stretchMapFor(*args) === map }, "buffers: the verified carrier map is reused across matching hits");
        info = engine.stretchMapInfo(slot, 0, 0.25, 0.02, 1);
        unity = args.copy; unity[3] = 1; unity[6] = 20;
        h.check(info.notNil and: {info[\buffer] === map} and: {map.numFrames == 256}
            and: { info[\cycles].every({arg f; ((f*rate) - 576).abs < 1}) }
            and: { info[\width] == (size/4) } and: {info[\length] == (size/4)}
            and: {engine.warmStretchMap(*unity) === map},
            "buffers: a verified 16 by 16 map and both source periods serve every tempo and density");
        if (map !== neutral) {
            old = map;
            SynthDef(\probeStretchLease, { arg stretchPhaseMap=0; Out.kr(0, stretchPhaseMap * 0) }).send(server);
            h.awaitSync; probe = Synth(\probeStretchLease, [\stretchPhaseMap, map.bufnum], h.context.xg);
            engine.retainStretchMap(probe, map); h.awaitSync;
            h.command(\clearBuffer, slot);
            h.check(engine.stretchMapFor(*args) === neutral, "buffers: clear invalidates a warmed region even while its old reader is alive");
            h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
            h.waitFor({ again=engine.warmStretchMap(*args); again !== neutral }, 3);
            h.check(again !== old and: {again !== neutral}, "buffers: replacement never overwrites a retained old table");
            // Drop a rebind but request settlement; both tables stay protected.
            engine.retainStretchMap(probe, again); 0.04.wait;
            h.check(engine.stretchMapPinned(old) and: {engine.stretchMapPinned(again)},
                "buffers: a node still reading the displaced map keeps it pinned after an unacknowledged rebind");
            probe.set(\stretchPhaseMap, again.bufnum); engine.retainStretchMap(probe, again); h.awaitSync;
            h.waitFor({engine.stretchMapPinned(old).not}, 2);
            h.check(engine.stretchMapPinned(again) and: {engine.stretchMapPinned(old).not}, "buffers: observed rebind retires the preceding pin on a reused synth");
            34.do({ arg i;
                var request = args.copy, chosen;
                request[1] = (i+1)/128;
                h.waitFor({ chosen=engine.warmStretchMap(*request); chosen !== neutral }, 3);
                if (chosen === neutral) {rotated=false} {
                    probe.set(\stretchPhaseMap,chosen.bufnum); engine.retainStretchMap(probe,chosen); h.awaitSync;
                    h.waitFor({state[\pins][probe][\held].size == 1}, 1);
                    rotated = rotated and: {state[\pins][probe][\held].size == 1};
                    again = chosen; count = count+1;
                };
            });
            h.check(rotated and: {count==34} and: {state[\tables].size==32},
                "buffers: one live reader can play more distinct prepared regions than the entire fixed table pool");
            NodeWatcher.register(probe,true); engine.grainSlots[probe] = slot;
            h.command(\clearBuffer,slot); h.awaitSync;
            h.check(h.getControl(probe,\stretchPhaseMap) == neutral.bufnum and: {engine.hasStretchMap(probe).not},
                "buffers: replacing a live reader's slot resets its phase table on the actual server");
            probe.free; h.awaitSync; engine.forgetGrainReader(probe);
            h.check(engine.stretchMapPinned(again).not, "buffers: a completed reader retires the last map owner");
        };
        h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
        second = args.copy; second[1]=0.25;
        engine.warmStretchMap(*second);
        h.command(\clearBuffer,slot); 0.04.wait;
        h.check(engine.stretchMapFor(*second) === neutral, "buffers: a source replaced during preparation never publishes its stale map");
        [0, 1].do({ arg silentLane;
            var lanes = [Signal.newClear(size).addSine(576, 0.3), Signal.newClear(size)];
            if (silentLane == 0) { lanes = lanes.reverse };
            [false, true].do({ arg foreignEdge;
                var pcm = Signal.newClear(size * 2);
                if (foreignEdge) { lanes[silentLane][2] = 0.5 };
                file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(2).sampleRate_(rate);
                pcm.putEach((0, 2 .. (size * 2) - 2), lanes[0]);
                pcm.putEach((1, 3 .. (size * 2) - 1), lanes[1]);
                file.openWrite(path); file.writeData(pcm); file.close;
                h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
                engine.stretchMapInfo(slot, 0, 0.25, 0.02, 1);
                h.waitFor({state[\running].not}, 3);
                info = engine.stretchMapInfo(slot, 0, 0.25, 0.02, 1);
                h.check(if (foreignEdge) { info.isNil } {
                    info.notNil and: { info[\pitches][silentLane].isNil }
                        and: { info[\cycles][0] == info[\cycles][1] }
                        and: { ((info[\cycles][0] * rate) - 576).abs < 1 }
                }, "buffers: lane % with % receives the correct single-carrier eligibility".format(
                    silentLane, if (foreignEdge) {"an audible leading sample"} {"verified silence"}));
            });
        });
        File.delete(path);
    };
}
