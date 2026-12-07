// Exercise the public slot command and a real own/extra reader, including
// retirement of a previously qualified region when its controls change.
// Voice 1 (and voice 2 in the sliced slots' check) gets every control
// readyStretchInfo reads and its controls back at the end (#1847), so no
// check here depends on what an earlier check left on the voice.
{ arg h;
    var engine = h.engine, rate = h.server.sampleRate, voice = 1, slot = 5, otherSlot = 6;
    var frames = rate.asInteger, length = (frames / 4).asInteger;
    var markers = [0, length, 2*length, 3*length].join(",");
    var file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(1).sampleRate_(rate);
    var path = h.tempDir +/+ "stretch-playback.wav", otherPath = h.tempDir +/+ "stretch-other.wav";
    var map, synth, extra, neutral = engine.neutralStretchMap.bufnum;
    var saved = [1, 2].collect({ arg each; [engine.grainControls[each].copy, engine.voiceControls[each].copy] });
    var settings, capture, measured, stock, corrected, checkInfo, foreignDefault, originalMap;
    var bound, rebind, readers, detached;
    // Every control readyStretchInfo reads, at the value a prepared note
    // needs; pan wander at its default (0.5, #1845)
    settings = { arg which;
        [\scanMode, 2, \followRate, 1, \repitchRegion, 0, \bufScan, 0.75, \bufPos, 0, \bufRate, 1, \posSpread, 0,
            \panSpread, 0.5, \windowShape, 0.5, \windowSkew, 0, \intervalCount, 0, \freeze, 0, \scanHold, 0,
            \scrubRate, 0, \sizeJitter, 0, \pitchJitter, 0, \reverseProb, 0, \overlapOn, 0, \grainMode, 0,
            \quantize, 0, \arpOn, 0, \pitchShift, 1, \grainProb, 1, \grainSize, 0.02, \grainDensity, 100,
            \regionStart, 0, \regionLength, 0].pairsDo({ arg key, value; h.command(\setGrainParam, which, key, value) });
        h.command(\setVoiceParam, which, \bend, 1);
    };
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
    bound = { arg reader; reader.notNil and: { h.getControl(reader, \stretchPhaseMap) == map.bufnum } };
    detached = { arg reader; reader.notNil and: { h.getControl(reader, \stretchPhaseMap) == neutral } };
    // The own note's and the extra note's anchored restarts
    rebind = {
        h.command(\setGrainParam, voice, \regionLength, 0.25);
        h.command(\noteRegion, voice, 1, 0.25, 0.25);
        h.awaitSync;
    };
    readers = {
        synth = engine.synths[engine.grainKey(voice)];
        extra = engine.noteRecord(voice, 1)[\synth];
    };
    SynthDef(\strataCheckStretchAudio, { arg input, buffer;
        RecordBuf.ar(In.ar(input, 2), buffer, loop: 0, doneAction: 2);
    }).add;
    file.openWrite(path); file.writeData(Signal.newClear(frames).addSine(576, 0.3)); file.close;
    file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(1).sampleRate_(rate);
    file.openWrite(otherPath); file.writeData(Signal.newClear(frames).addSine(300, 0.3)); file.close;
    h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
    h.command(\loadBuffer, otherSlot, otherPath, 0); h.awaitLoad(otherSlot);
    h.command(\setGrainSource, voice, slot + 1);
    settings.(voice);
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
    rebind.value;
    h.check(h.getControl(synth, \stretchPhaseMap) == map.bufnum and: {h.getControl(extra, \stretchPhaseMap) == map.bufnum},
        "loops: anchored starts can reuse a confirmed table after the pitch offset returns to zero");
    // Pan wander is a level after both GrainBufs: it moves no grain start
    // or phase, so a change keeps both tables (#1845)
    h.command(\setGrainParam, voice, \panSpread, 1);
    h.awaitSync;
    h.check(bound.(synth) and: { bound.(extra) }, "loops: a pan wander change keeps the tables of both readers");
    h.command(\setGrainParam, voice, \panSpread, 0.5);
    // A note expression that moves bend, position or size detaches that
    // note's table alone; the next anchored restart binds it again (#1834)
    [[1.5, 0, 0], [1, 0.2, 0], [1, 0, 0.2]].do({ arg moved;
        [0, 1].do({ arg noteSlot;
            var reader = [synth, extra][noteSlot], other = [extra, synth][noteSlot], off, kept;
            h.command(\noteExpression, voice, noteSlot, moved[0], 1, moved[1], moved[2], 0);
            h.awaitSync;
            off = detached.(reader);
            kept = bound.(other);
            h.command(\noteExpression, voice, noteSlot, 1, 1, 0, 0, 0);
            rebind.value;
            h.check(off and: { kept } and: { bound.(reader) },
                "loops: a note expression of bend %, position %, size % on the % note detaches its table alone, and its next restart binds it again (detached %, other kept %)"
                    .format(moved[0], moved[1], moved[2], ["own", "extra"][noteSlot], off, kept));
        });
    });
    // syncScan away from 0 leaves the own reader on the neutral map; a sync
    // to 0 binds its table again in the same message (#1834)
    h.command(\syncScan, voice, 0.5);
    h.awaitSync;
    detached.(synth).if({
        h.command(\syncScan, voice, 0);
        h.awaitSync;
        h.check(bound.(synth), "loops: syncScan at 0.5 puts the own reader on the neutral map, and syncScan at 0 binds its table again");
    }, {
        h.check(false, "loops: syncScan at 0.5 puts the own reader on the neutral map, and syncScan at 0 binds its table again (at 0.5 the map stayed)");
    });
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
    h.command(\setGrainParam, voice, \grainDensity, 100);
    rebind.value;
    // A source switch: the voice's new readers on another slot take no
    // table; back on the prepared slot, a restart binds it again (#1834)
    h.command(\setGrainSource, voice, otherSlot + 1);
    h.awaitSync;
    readers.value;
    rebind.value;
    h.check(detached.(synth) and: { detached.(extra) },
        "loops: after a source switch to another slot the voice's own and extra readers are on the neutral map");
    h.command(\setGrainSource, voice, slot + 1);
    h.awaitSync;
    readers.value;
    rebind.value;
    h.check(bound.(synth) and: { bound.(extra) }, "loops: back on the prepared slot, the new readers' restarts bind its table");
    // A recording into the slot detaches both readers (#1834)
    h.command(\recordBuffer, slot, 0.2, 1.0, 1.0, 0, 0, 0, 0);
    h.awaitSync;
    h.check(detached.(synth) and: { detached.(extra) }, "loops: a recording into the slot puts both readers on the neutral map");
    h.awaitTake(slot);
    rebind.value;
    h.check(detached.(synth) and: { detached.(extra) }, "loops: after the recording, a restart keeps both readers on the neutral map");
    h.command(\noteOff, voice, 1, 1); h.command(\setNotePool, 0); h.command(\voiceOff, voice);
    h.command(\prepareStretch, voice, slot, 0, 0, 0, 0, "");
    h.command(\setGrainSource, voice, 0);
    h.command(\clearBuffer, slot); h.command(\clearBuffer, otherSlot); h.awaitSync;
    h.waitFor({engine.grainSlots.includesKey(synth).not and: {engine.grainSlots.includesKey(extra).not}}, 3);
    engine.grainRelease.wait;
    File.delete(path); File.delete(otherPath);

    // #1846: a voice on a slot of stretchMarkerLimit (64) slices gets a table
    // for every slice, a mono file and then, beside it, a second voice on a
    // stereo one; two in-order passes of both voices then bind a table on
    // every note. The feeder runs between the passes, so a table evicted by
    // a miss would show in the second pass
    {
        var count = engine.stretchMarkerLimit, sliceFrames = 3200, total = count * sliceFrames;
        var sliced = [[1, 3, [576]], [2, 4, [400, 480]]];
        var state = engine.areaState[\buffers][\stretch], text = (0 .. count - 1).collect({ arg n; n * sliceFrames }).join(",");
        var tabled = { arg which; state[\tables].count({ arg table; table[\key].notNil and: { table[\key][0][0] == which } }) };
        var feederIdle = { h.waitFor({ state[\running].not and: { state[\queue].isEmpty } }, 120) };
        var counts = List.new, passes, started, seconds = List.new, paths;
        paths = sliced.collect({ arg each, index;
            var where = h.tempDir +/+ "stretch-sliced-%.wav".format(index), channels = each[2].size;
            var pcm = Signal.newClear(total * channels);
            var sound = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(channels).sampleRate_(rate);
            each[2].do({ arg hz, side;
                pcm.putEach((side, side + channels .. (total * channels) - 1), Signal.newClear(total).addSine(hz * total / rate, 0.3));
            });
            sound.openWrite(where); sound.writeData(pcm); sound.close;
            where
        });
        sliced.do({ arg each, index;
            h.command(\loadBuffer, each[1], paths[index], 0); h.awaitLoad(each[1]);
            h.command(\setGrainSource, each[0], each[1] + 1);
            settings.(each[0]);
        });
        sliced.do({ arg each;
            started = Main.elapsedTime;
            h.command(\prepareStretch, each[0], each[1], total, 0.75, 0.02, 100, text);
            feederIdle.value;
            seconds.add((Main.elapsedTime - started).round(0.1));
            counts.add(sliced.collect({ arg other; tabled.(other[1]) }));
        });
        sliced.do({ arg each; h.command(\voiceOn, each[0], 200.0, 0.5, 0.0, 0.02, 100.0, 1.0) });
        h.awaitSync;
        passes = 2.collect({
            var hits = 0 ! sliced.size;
            count.do({ arg n;
                sliced.do({ arg each;
                    h.command(\setGrainParam, each[0], \regionStart, n / count);
                    h.command(\setGrainParam, each[0], \regionLength, 1 / count);
                });
                h.awaitSync;
                sliced.do({ arg each, index;
                    var reader = engine.synths[engine.grainKey(each[0])];
                    if (h.getControl(reader, \stretchPhaseMap) != neutral) { hits[index] = hits[index] + 1 };
                });
            });
            feederIdle.value;
            hits
        });
        h.check(counts.asArray == [[count, 0], [count, count]],
            "loops: every slice of a 64-slice slot has a table after prepareStretch, mono alone and beside a second voice's stereo slot (tables per slot after each request %, of % tables; feeder % s)"
                .format(counts.asArray, engine.stretchTableLimit, seconds.asArray));
        h.check(passes == [[count, count], [count, count]],
            "loops: two in-order passes of two voices on 64-slice slots bind a table on every note (bound notes per pass and voice %)"
                .format(passes));
        sliced.do({ arg each;
            h.command(\prepareStretch, each[0], each[1], 0, 0, 0, 0, "");
            h.command(\voiceOff, each[0]);
            h.command(\setGrainSource, each[0], 0);
            h.command(\clearBuffer, each[1]);
        });
        h.awaitSync;
        engine.grainRelease.wait;
        paths.do({ arg where; File.delete(where) });
    }.value;
    [1, 2].do({ arg each, index;
        engine.grainControls[each] = saved[index][0];
        engine.voiceControls[each] = saved[index][1];
    });
}
