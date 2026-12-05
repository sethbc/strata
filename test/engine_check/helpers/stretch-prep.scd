// The feeder operates only on the current slot generation. A lost mapping
// permits the original sound immediately, without delaying a note.
{ arg h;
    var engine = h.engine, server = h.server, file, path = h.tempDir +/+ "stretch-carrier.wav";
    var rate = server.sampleRate, size = rate.asInteger, slot = 6, map, old, again, state;
    var args = [slot, 0, 0.25, 0.75, 0.02, 1, 100, 0];
    var neutral, probe, second, rotated = true, count = 0;
    if (engine.respondsTo(\stretchMapFor).not) {
        h.check(false, "buffers: the bounded Stretch source preparation feeder is installed")
    } {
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
        File.delete(path);
    };
}
