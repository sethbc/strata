// Exercise the public slot command and a real own/extra reader, including
// retirement of a previously qualified region when its controls change.
{ arg h;
    var engine = h.engine, rate = h.server.sampleRate, voice = 1, slot = 5;
    var frames = rate.asInteger, length = (frames / 4).asInteger;
    var markers = [0, length, 2*length, 3*length].join(",");
    var file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(1).sampleRate_(rate);
    var path = h.tempDir +/+ "stretch-playback.wav", map, synth, extra, neutral = engine.neutralStretchMap.bufnum;
    var settings = [\scanMode, 2, \bufScan, 0.75, \bufPos, 0, \bufRate, 1, \posSpread, 0, \panSpread, 0.5, \windowShape, 0.5,
        \pitchShift, 1, \grainProb, 1, \grainSize, 0.02, \grainDensity, 100];
    var capture, measured, stock, corrected, checkInfo, foreignDefault, originalMap;
    capture = {
        var recorder = Buffer.alloc(h.server, 8192, 2), samples;
        var condition = Condition(false);
        h.awaitSync;
        h.server.makeBundle(nil, {
            h.command(\setGrainParam, voice, \regionLength, 0.25);
            Synth.tail(h.server.defaultGroup, \strataCheckStretchAudio,
                [\input, engine.voicePathBus(voice, slot + 1).index, \buffer, recorder.bufnum]);
        });
        (recorder.numFrames / rate + 0.05).wait;
        recorder.loadToFloatArray(action: { arg data; samples = data; condition.test = true; condition.signal });
        h.awaitReply(condition, 5);
        recorder.free;
        2.collect({ arg side;
            var size = 4096, spectrum, power, bin;
            var window = Signal.fill(size, { arg n; samples[((n + 3072) * 2) + side] }) * Signal.hanningWindow(size);
            spectrum = window.fft(Signal.newClear(size), Signal.fftCosTable(size));
            power = spectrum.real.squared + spectrum.imag.squared;
            bin = power.copyRange(1, size div: 2).maxIndex + 1;
            if (window.peak < 0.0001) { 0 } { bin * rate / size }
        })
    };
    SynthDef(\strataCheckStretchAudio, { arg input, buffer;
        RecordBuf.ar(In.ar(input, 2), buffer, loop: 0, doneAction: 2);
    }).add;
    file.openWrite(path); file.writeData(Signal.newClear(frames).addSine(576, 0.3)); file.close;
    h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
    h.command(\setGrainSource, voice, slot + 1);
    settings.pairsDo({ arg key, value; h.command(\setGrainParam, voice, key, value) });
    // The server can hold a definition installed by a second engine. An
    // unprepared reader still belongs to the engine that starts it.
    foreignDefault = Buffer.alloc(h.server, 1, 1);
    originalMap = engine.neutralStretchMap;
    engine.areaState[\grains][\neutralStretchMap] = foreignDefault;
    engine.addGrainDefs;
    engine.areaState[\grains][\neutralStretchMap] = originalMap;
    h.awaitSync;
    h.command(\voiceOn, voice, 200.0, 0.5, 0.0, 0.02, 100.0, 1.0);
    h.awaitSync;
    synth = engine.synths[engine.grainKey(voice)];
    h.check(h.getControl(synth, \stretchPhaseMap) == neutral,
        "loops: a cold reader explicitly selects its own engine's neutral buffer");
    h.command(\voiceOff, voice); engine.grainRelease.wait; h.awaitSync;
    engine.addGrainDefs; h.awaitSync; foreignDefault.free;
    h.command(\prepareStretch, voice, slot, frames, 0.75, 0.02, 100, markers);
    h.check(engine.areaState[\positions][\stretchRequests][voice].notNil, "loops: the public Stretch request accepted the actual slot and marked regions");
    h.waitFor({map = engine.stretchMapFor(slot, 0.25, 0.25, 0.75, 0.02, 1, 100, 0); map.bufnum != neutral}, 5);
    h.command(\setGrainParam, voice, \regionStart, 0.25);
    h.command(\setGrainParam, voice, \regionLength, 0.25);
    h.command(\voiceOn, voice, 200.0, 0.5, 0.0, 0.02, 100.0, 1.0);
    h.awaitSync;
    synth = engine.synths[engine.grainKey(voice)];
    h.check(map.bufnum != neutral and: {h.getControl(synth, \stretchPhaseMap) == map.bufnum},
        "loops: the first own slice starts with its prewarmed table on the real source, at pan wander 0.5");
    h.command(\prepareStretch, voice, slot, 0, 0, 0, 0, "");
    stock = capture.value;
    // Load the source table while following its native tempo; the actual tempo
    // then moves on the existing reader without another scan reset.
    h.command(\setGrainParam, voice, \bufScan, 1);
    h.command(\prepareStretch, voice, slot, frames, 1, 0.02, 100, markers);
    measured = capture.value;
    checkInfo = engine.stretchMapInfo(slot, 0.25, 0.25, 0.02, 1);
    h.check(h.getControl(synth, \stretchPhaseMap) == map.bufnum and: {
        (h.getControl(synth, \stretchBaseL) - (engine.stretchPhaseBins * checkInfo[\cycles][0])).abs < 0.00001
    }, "loops: native-tempo warmup binds the measured source phases before any tempo edit");
    h.command(\setGrainParam, voice, \bufScan, 0.75);
    h.command(\prepareStretch, voice, slot, frames, 0.75, 0.02, 100, markers);
    h.awaitSync;
    h.check(h.getControl(synth, \stretchPhaseMap) == map.bufnum,
        "loops: a tempo edit keeps the existing source table on the running note");
    corrected = capture.value;
    h.check(stock.every({arg hz; (hz - 576).abs > (576 * 0.05) and: {hz > 450} })
        and: { (measured ++ corrected).every({arg hz; (hz - 576).abs < (576 * 0.05)}) },
        "loops: real stereo output at 90 BPM and pan wander 0.5 stays on the source pitch; control %, unity %, corrected %".format(stock, measured, corrected));
    h.command(\setNotePool, 2);
    h.command(\noteRegion, voice, 1, 0.25, 0.25);
    h.command(\noteOn, voice, 1, 60, 261.626, 1, 1);
    h.awaitSync;
    extra = engine.noteRecord(voice, 1)[\synth];
    h.check(extra.notNil and: {h.getControl(extra, \stretchPhaseMap) == map.bufnum},
        "loops: the first extra-slice note reads its own ready table");
    h.command(\setGrainParam, voice, \regionStart, 0.5);
    h.command(\setGrainParam, voice, \regionLength, 0.25);
    h.command(\setGrainParam, voice, \bufRate, 1.5);
    h.awaitSync;
    h.check(h.getControl(synth, \stretchPhaseMap) == neutral and: { h.getControl(extra, \bufRate) == 1 }
        and: { h.getControl(extra, \stretchPhaseMap) == map.bufnum },
        "loops: changing the own slice and pitch preserves the independent playing extra");
    h.command(\setGrainParam, voice, \bufRate, 1);
    h.command(\setGrainParam, voice, \regionStart, 0.25);
    h.command(\setGrainParam, voice, \regionLength, 0.25);
    h.command(\setFastOffset, voice, 0, 0, 0.5);
    h.command(\setGrainParam, voice, \regionLength, 0.25);
    h.awaitSync;
    h.check(h.getControl(synth, \stretchPhaseMap) == neutral and: {h.getControl(extra, \stretchPhaseMap) == neutral},
        "loops: a live pitch offset detaches the previous table and forbids an incorrect restart");
    h.command(\setFastOffset, voice, 0, 0, 0);
    0.2.wait;
    h.command(\setGrainParam, voice, \regionLength, 0.25);
    h.command(\noteRegion, voice, 1, 0.25, 0.25);
    h.awaitSync;
    h.check(h.getControl(synth, \stretchPhaseMap) == map.bufnum and: {h.getControl(extra, \stretchPhaseMap) == map.bufnum},
        "loops: anchored starts can reuse a confirmed table after the pitch offset returns to zero");
    // Pan wander is a level after both GrainBufs: it moves no grain start
    // or phase, so a change keeps both tables (#1845)
    h.command(\setGrainParam, voice, \panSpread, 1);
    h.awaitSync;
    h.check(h.getControl(synth, \stretchPhaseMap) == map.bufnum and: {h.getControl(extra, \stretchPhaseMap) == map.bufnum},
        "loops: a pan wander change keeps the tables of both readers");
    h.command(\setGrainParam, voice, \panSpread, 0.5);
    h.command(\setGrainParam, voice, \rootNote, 72);
    h.awaitSync;
    h.check(h.getControl(extra, \bufRate) == 0.5 and: { h.getControl(extra, \stretchPhaseMap) == neutral }
        and: { h.getControl(synth, \stretchPhaseMap) == map.bufnum },
        "loops: changing the pitch root detaches just the retuned held extra note");
    h.command(\setGrainParam, voice, \rootNote, 60);
    h.command(\noteRegion, voice, 1, 0.25, 0.25);
    h.command(\setGrainParam, voice, \grainDensity, 57);
    h.awaitSync;
    h.check(h.getControl(synth, \stretchPhaseMap) == neutral and: {h.getControl(extra, \stretchPhaseMap) == neutral},
        "loops: a real density change detaches incompatible maps from both readers");
    h.command(\noteOff, voice, 1, 1); h.command(\setNotePool, 0); h.command(\voiceOff, voice);
    h.command(\setGrainSource, voice, 0);
    h.command(\clearBuffer, slot); h.awaitSync;
    h.waitFor({engine.grainSlots.includesKey(synth).not and: {engine.grainSlots.includesKey(extra).not}}, 3);
    engine.grainRelease.wait;
    File.delete(path);
}
