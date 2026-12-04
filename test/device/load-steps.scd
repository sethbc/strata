// #1388, the device probe's steps (test/device/section1388.py, `step
// load_steps`): a load of the rig's long file into slot 7 (Lua's buffer 8)
// taken apart, one step per ~loadSteps.run(\name), in the running
// Engine_Strata (Crone.engine), step for step as loadSlot and applyLoad do
// it at the head (lib/engine/StrataBuffers.sc): the check's decode into
// the snapshot (a slot of standardBufferSeconds or less stages the played
// pair interleaved, one write a chunk; a longer one writes the two mono
// files as it decodes, yielding), the stage's split into the two mono files
// (a staged load only), the two /b_zero, the two plain /b_read of the mono
// files, the peaks write, the snapshot's removal. `readChannel` is the form
// before #1388's fix (two /b_readChannel of the stereo stage), kept for
// contrast, and `busy` sclang alone busy as long as the decode. Evaluated
// once in sclang's REPL; section1388 reads JACK's xruns (matron) before
// each step and 3 s after it ends. Buffer 8 is empty and read by no voice;
// the rig clears it after and puts back the peaks file and buffers.data.
// RIG_LONG_FILE is replaced by section1388. A step whose file is missing,
// or whose server command fails (/fail), throws: its state reads \failed
// (#1408: the snapshot's name is no file; its files are its paths).
(
~loadSteps = ();
~loadSteps[\e] = Crone.engine;
~loadSteps[\slot] = 7;
~loadSteps[\path] = "RIG_LONG_FILE";
~loadSteps[\state] = \idle;
~loadSteps[\frames] = { var e = ~loadSteps[\e], file = SoundFile.openRead(~loadSteps[\path]), frames; frames = file.numFrames.min([(file.sampleRate * e.bufferSeconds).floor.asInteger, e.buffersL[~loadSteps[\slot]].numFrames].minItem); file.close; frames };
// (as loadSlot: the lesser of the file, from its start, and the slot at the file's rate)
~loadSteps[\snapshot] = nil;
// the files a step reads, each there, else an Error naming it
~loadSteps[\needFiles] = { arg paths;
    if (paths.isNil or: { paths.isEmpty }) { Error("load steps: no snapshot (run decode first)").throw };
    paths.do({ arg path; if (File.exists(path).not) { Error("load steps: no file " ++ path).throw } });
    paths
};
// reads sent by `send`, then a sync; any /fail meanwhile for the slot's
// buffers is an Error naming it
~loadSteps[\serverReads] = { arg send;
    var e = ~loadSteps[\e], failed = List.new(4), bufnums, watcher;
    bufnums = [e.buffersL[~loadSteps[\slot]].bufnum, e.buffersR[~loadSteps[\slot]].bufnum];
    watcher = OSCFunc({ arg msg; if (bufnums.includes(msg[3])) { failed.add(msg[1].asString ++ " " ++ msg[2]) } },
        '/fail', e.context.server.addr);
    protect { send.value; e.context.server.sync } { watcher.free };
    if (failed.notEmpty) { Error("load steps: the server failed " ++ failed.asArray.join("; ")).throw };
};
~loadSteps[\steps] = (
    // A: the check's decode and the snapshot's write, as loadSlot does them
    // (at once, staged, at a standard slot's length or less; yielding
    // chunk by chunk, two mono files, above)
    decode: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value, file = SoundFile.openRead(~loadSteps[\path]);
        var atOnce = frames <= e.loadCheckAtOnceFrames, snapshot, peaks = FloatArray.newClear(e.waveformPoints);
        if (file.isNil) { Error("load steps: cannot read " ++ ~loadSteps[\path]).throw };
        snapshot = e.openLoadSnapshot(~loadSteps[\slot], 900000 + 1000.rand, file.numChannels, file.sampleRate, atOnce, frames);
        if (snapshot.isNil or: { snapshot == \busy }) { file.close; Error("load steps: no snapshot: " ++ snapshot).throw };
        ~loadSteps[\snapshot] = snapshot;
        file.seek(0, 0);
        protect {
            if (e.fileDecodes(file, frames, atOnce.not, peaks, nil, snapshot).not) { Error("load steps: decode failed").throw };
            e.checkedLoadSnapshot(snapshot, frames);
        } { file.close };
        ~loadSteps[\peaks] = peaks;
    },
    // A': sclang alone busy for as long as the decode (no file work)
    busy: { var until = Main.elapsedTime + (~loadSteps[\decodeSeconds] ? 0.2); while { Main.elapsedTime < until } { 1000.do({ 1.0.sqrt }) } },
    // A2: the stage split into the two mono files, as applyLoad's routine
    // does it (a staged load only: a longer one has no stage, \skipped)
    split: {
        var e = ~loadSteps[\e], snapshot = ~loadSteps[\snapshot], result;
        if (snapshot.isNil) { Error("load steps: no snapshot (run decode first)").throw };
        if (snapshot[\stage].isNil) { ~loadSteps[\skipped] = true } {
            ~loadSteps[\needFiles].([snapshot[\stagePath]]);
            result = e.splitLoadSnapshot(snapshot, ~loadSteps[\frames].value, { true });
            if (result != true) { Error("load steps: split failed: " ++ result).throw };
        };
    },
    // B: the two /b_zero of the slot (scsynth's NRT thread)
    zero: { var e = ~loadSteps[\e]; e.buffersL[~loadSteps[\slot]].zero; e.buffersR[~loadSteps[\slot]].zero; e.context.server.sync },
    // C: the two plain /b_read of the mono files, as applyLoad sends them
    read: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value;
        var paths = ~loadSteps[\needFiles].(~loadSteps[\snapshot] !? { arg s; s[\paths] });
        ~loadSteps[\serverReads].({
            e.buffersL[~loadSteps[\slot]].read(paths.first, 0, frames, 0, false);
            e.buffersR[~loadSteps[\slot]].read(paths.last, 0, frames, 0, false);
        });
    },
    // C1: one of them
    readL: {
        var e = ~loadSteps[\e], paths = ~loadSteps[\needFiles].(~loadSteps[\snapshot] !? { arg s; s[\paths] });
        ~loadSteps[\serverReads].({ e.buffersL[~loadSteps[\slot]].read(paths.first, 0, ~loadSteps[\frames].value, 0, false) });
    },
    // C2: before the fix: the two /b_readChannel of the stereo stage (a
    // staged load only, \skipped otherwise; the stage stays until unlink)
    readChannel: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value, snapshot = ~loadSteps[\snapshot], stage;
        if (snapshot.notNil and: { snapshot[\stage].isNil }) { ~loadSteps[\skipped] = true } {
            stage = ~loadSteps[\needFiles].(snapshot !? { arg s; [s[\stagePath]] }).first;
            ~loadSteps[\serverReads].({
                e.buffersL[~loadSteps[\slot]].readChannel(stage, 0, frames, 0, false, [0]);
                e.buffersR[~loadSteps[\slot]].readChannel(stage, 0, frames, 0, false, [1]);
            });
        };
    },
    // D: the peaks stored and written, to the write's action
    peaks: {
        var e = ~loadSteps[\e], done = Condition.new;
        e.storeSlotPeaks(~loadSteps[\slot], ~loadSteps[\peaks]);
        e.writeSlotPeaks(~loadSteps[\slot], ~loadSteps[\frames].value, { done.test = true; done.signal }, nil, 48000);
        done.wait;
    },
    // E: the snapshot's removal (its name: every file it may have), each file gone after
    unlink: {
        var e = ~loadSteps[\e], snapshot = ~loadSteps[\snapshot];
        if (snapshot.isNil) { Error("load steps: no snapshot (run decode first)").throw };
        e.removeLoadSnapshot(snapshot[\path]);
        (snapshot[\paths] ++ (snapshot[\stagePath] !? { arg p; [p] } ? [])).do({ arg path;
            if (File.exists(path)) { Error("load steps: left " ++ path).throw } });
        ~loadSteps[\snapshot] = nil;
    },
    // F': the engine's whole load with no Lua (compare with load_buffer(8, ...))
    engineLoad: {
        var e = ~loadSteps[\e], frames = ~loadSteps[\frames].value;
        e.loadSlot(~loadSteps[\slot], ~loadSteps[\path], 0);
        while { (e.bufferFrames[~loadSteps[\slot]] != frames) or: { e.areaState[\buffers][\snapshots].notEmpty } } { 0.05.wait };
    },
    // cleanup: the probe's own snapshot, by its name
    cleanup: {
        ~loadSteps[\snapshot] !? { arg snapshot; ~loadSteps[\e].closeLoadSnapshot(snapshot); ~loadSteps[\e].removeLoadSnapshot(snapshot[\path]) };
        ~loadSteps[\snapshot] = nil;
    }
);
// Start a step in a routine; ~loadSteps[\state] reads \running, then \done,
// \skipped (a step that does not apply to this slot's length) or \failed,
// and ~loadSteps[\seconds] its time
~loadSteps[\run] = { arg self, name;
    ~loadSteps[\state] = \running;
    ~loadSteps[\skipped] = false;
    fork({
        var began = Main.elapsedTime;
        try {
            ~loadSteps[\steps][name].value;
            ~loadSteps[\state] = if (~loadSteps[\skipped]) { \skipped } { \done };
        } { arg error; ~loadSteps[\state] = \failed; error.reportError };
        ~loadSteps[\seconds] = Main.elapsedTime - began;
        if (name == \decode) { ~loadSteps[\decodeSeconds] = ~loadSteps[\seconds] };
    }, SystemClock);
    \started
};
postln("load steps ready: engine " ++ ~loadSteps[\e].class ++ ", " ++ ~loadSteps[\frames].value ++ " frames a slot, "
    ++ "staged " ++ (~loadSteps[\frames].value <= ~loadSteps[\e].loadCheckAtOnceFrames));
)
