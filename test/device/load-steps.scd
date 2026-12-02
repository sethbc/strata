// #1388, the device probe's steps (test/device/section1388.py, `step
// load_steps`): a load of the rig's long file into slot 7 (Lua's buffer 8)
// taken apart, one step per ~loadSteps.run(\name), in the running
// Engine_Strata (Crone.engine), mirroring loadSlot and applyLoad step for
// step. Evaluated once in sclang's REPL; section1388 reads JACK's xruns
// (matron) before each step and 3 s after it ends. Buffer 8 is empty and
// read by no voice; the rig clears it after and puts back the peaks file and
// buffers.data. RIG_LONG_FILE and RIG_SCRATCH are replaced by section1388.
(
~loadSteps = ();
~loadSteps[\e] = Crone.engine;
~loadSteps[\slot] = 7;
~loadSteps[\path] = "RIG_LONG_FILE";
~loadSteps[\scratch] = "RIG_SCRATCH";
~loadSteps[\state] = \idle;
~loadSteps[\frames] = { var e = ~loadSteps[\e]; (e.bufferSeconds * e.context.server.sampleRate).asInteger };
~loadSteps[\snap] = nil;
~loadSteps[\steps] = (
    // A: the check's decode and the snapshot write, as loadSlot does it
    // (at once at 16 s slots, yielding chunk by chunk above)
    decode: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value, file = SoundFile.openRead(~loadSteps[\path]);
        var snapshot = e.openLoadSnapshot(~loadSteps[\slot], 900000 + 1000.rand, file.numChannels, file.sampleRate);
        var peaks = FloatArray.newClear(e.waveformPoints);
        file.seek(0, 0);
        e.fileDecodes(file, frames, frames > e.loadCheckAtOnceFrames, peaks, nil, snapshot);
        e.checkedLoadSnapshot(snapshot, frames);
        file.close;
        ~loadSteps[\snap] = snapshot.path;
        ~loadSteps[\peaks] = peaks;
    },
    // A': sclang alone busy for as long as the decode (no file work)
    busy: { var until = Main.elapsedTime + (~loadSteps[\decodeSeconds] ? 0.2); while { Main.elapsedTime < until } { 1000.do({ 1.0.sqrt }) } },
    // B: the two /b_zero of the slot (scsynth's NRT thread)
    zero: { var e = ~loadSteps[\e]; e.buffersL[~loadSteps[\slot]].zero; e.buffersR[~loadSteps[\slot]].zero; e.context.server.sync },
    // C: the two /b_readChannel of the stereo snapshot, as applyLoad sends them
    read: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value;
        e.buffersL[~loadSteps[\slot]].readChannel(~loadSteps[\snap], 0, frames, 0, false, [0]);
        e.buffersR[~loadSteps[\slot]].readChannel(~loadSteps[\snap], 0, frames, 0, false, [1]);
        e.context.server.sync;
    },
    // C1: one of them
    readL: {
        var e = ~loadSteps[\e];
        e.buffersL[~loadSteps[\slot]].readChannel(~loadSteps[\snap], 0, ~loadSteps[\frames].value, 0, false, [0]);
        e.context.server.sync;
    },
    // C2: the same audio from two mono float files read with no channel list
    readMono: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value;
        e.buffersL[~loadSteps[\slot]].read(~loadSteps[\monoL], 0, frames, 0, false);
        e.buffersR[~loadSteps[\slot]].read(~loadSteps[\monoR], 0, frames, 0, false);
        e.context.server.sync;
    },
    // C3: C in one-second pieces, a pair every 50 ms
    readPieces: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value, piece = e.context.server.sampleRate.asInteger, start = 0;
        while { start < frames } {
            var count = piece.min(frames - start);
            e.buffersL[~loadSteps[\slot]].readChannel(~loadSteps[\snap], start, count, start, false, [0]);
            e.buffersR[~loadSteps[\slot]].readChannel(~loadSteps[\snap], start, count, start, false, [1]);
            start = start + count;
            0.05.wait;
        };
        e.context.server.sync;
    },
    // D: the peaks stored and written, to the write's action
    peaks: {
        var e = ~loadSteps[\e], done = Condition.new;
        e.storeSlotPeaks(~loadSteps[\slot], ~loadSteps[\peaks]);
        e.writeSlotPeaks(~loadSteps[\slot], ~loadSteps[\frames].value, { done.test = true; done.signal }, nil, 48000);
        done.wait;
    },
    // E: the snapshot's removal
    unlink: { ~loadSteps[\e].removeLoadSnapshot(~loadSteps[\snap]) },
    // F': the engine's whole load with no Lua (compare with load_buffer(8, ...))
    engineLoad: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value;
        e.loadSlot(~loadSteps[\slot], ~loadSteps[\path], 0);
        while { (e.bufferFrames[~loadSteps[\slot]] != frames) or: { e.areaState[\buffers][\snapshots].notEmpty } } { 0.05.wait };
    },
    // setup for C2, not measured: the mono float files from the buffers
    // (after a read step), as a save's temporaries are written
    mono: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value;
        ~loadSteps[\monoL] = ~loadSteps[\scratch] +/+ "rig-load-steps-L.wav";
        ~loadSteps[\monoR] = ~loadSteps[\scratch] +/+ "rig-load-steps-R.wav";
        e.buffersL[~loadSteps[\slot]].write(~loadSteps[\monoL], "wav", "float", frames);
        e.buffersR[~loadSteps[\slot]].write(~loadSteps[\monoR], "wav", "float", frames);
        e.context.server.sync;
    },
    // cleanup: the probe's own files, by name
    cleanup: {
        [~loadSteps[\monoL], ~loadSteps[\monoR]].do({ arg path; if (path.notNil and: { File.exists(path) }) { File.delete(path) } });
        if (~loadSteps[\snap].notNil and: { File.exists(~loadSteps[\snap]) }) { ~loadSteps[\e].removeLoadSnapshot(~loadSteps[\snap]) };
    }
);
// Start a step in a routine; ~loadSteps[\state] reads \running, then \done
// (or \failed), and ~loadSteps[\seconds] its time
~loadSteps[\run] = { arg self, name;
    ~loadSteps[\state] = \running;
    fork({
        var began = Main.elapsedTime;
        try { ~loadSteps[\steps][name].value; ~loadSteps[\state] = \done } { arg error; ~loadSteps[\state] = \failed; error.reportError };
        ~loadSteps[\seconds] = Main.elapsedTime - began;
        if (name == \decode) { ~loadSteps[\decodeSeconds] = ~loadSteps[\seconds] };
    }, SystemClock);
    \started
};
postln("load steps ready: engine " ++ ~loadSteps[\e].class ++ ", " ++ ~loadSteps[\frames].value ++ " frames a slot");
)
