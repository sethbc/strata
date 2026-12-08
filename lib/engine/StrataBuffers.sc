// StrataBuffers.sc
// The buffers area: the eight slots, the live input, the slot commands and
// the bufferState and bufferLoadFailed polls (recording is the record area's:
// StrataRecord.sc). See docs/notes/engine/buffers.md.

+ Engine_Strata {
    // The buffers area (order 40)
    strataAreaBuffers {
        ^(
            order: 40,
            allocState: { this.areaCall(\allocBufferState) },
            addDefs: { this.areaCall(\addBufferDefs); [] },
            addCommands: { this.areaCall(\addBufferCommands) },
            start: { this.areaCall(\startInputSynth) },
            stop: { this.areaCall(\stopBuffers) },
            free: { this.areaCall(\freeBuffers) }
        )
    }

    // bufferState value = (load number * (numBuffers + 1) + slot index) *
    // stride + valid seconds (Lua's BUFFER_STATE_STRIDE; bufferStateReport)
    bufferStateStride { ^1000 }

    // The load numbers a bufferState report names: the slot's loadBuffer
    // count modulo this (Lua's BUFFER_STATE_LOADS, #578). 7 keeps the
    // largest value, (6 * 9 + 7) * 1000 + 300 = 61300, below 2^16, where a
    // 32-bit float holds it to 2^-8 s
    bufferStateLoads { ^7 }

    allocBufferState {
        // Buffer slots: a left/right pair of mono buffers each, bufferSeconds
        // at the server rate (the performance area sets it first: 16 s on
        // standard, 8 slots x 2 x 16 s x 48 kHz x 4 bytes = about 49 MB; up to
        // 300 s, about 922 MB, on high)
        buffersL = Array.fill(numBuffers, { Buffer.alloc(context.server, context.server.sampleRate * bufferSeconds, 1) });
        buffersR = Array.fill(numBuffers, { Buffer.alloc(context.server, context.server.sampleRate * bufferSeconds, 1) });
        bufferFrames = Array.fill(numBuffers, 0);
        bufferSampleRates = Array.fill(numBuffers, { context.server.sampleRate });
        slotChanges = Array.fill(numBuffers, 0);
        bufferLoads = Array.fill(numBuffers, 0);
        this.allocStretchState;
        // Each snapshot's name maps to the paths it successfully created.
        areaState[\buffers][\snapshots] = Dictionary.new;
        areaState[\buffers][\unremovedSnapshots] = Set.new;
        // a memory snapshot's name -> the bytes it holds of the memory
        // folder's room (#1404: memoryScratchClaim), until its files are gone
        areaState[\buffers][\snapshotBytes] = Dictionary.new;
        areaState[\buffers][\deferredLoads] = IdentityDictionary.new;
        // Per slot: the newest load number that can no longer take effect (loadsSuperseded)
        areaState[\buffers][\loadsSuperseded] = Array.fill(numBuffers, 0);
        // Per slot: the load numbers whose check routine runs (a long file
        // on the high tier, from its command to its outcome), which no
        // bufferState report names (bufferStateLoad, #983). Nothing else
        // records it: a load rejected at once and a check still running
        // leave bufferLoads, loadsSuperseded and slotChanges alike
        // The value is true during decode. While a take's ownership is
        // unresolved it is the action that closes this check on teardown.
        areaState[\buffers][\checks] = Array.fill(numBuffers, { IdentityDictionary.new });
        // Per slot: its gain (3.7, design §4.4: setSlotGain's, 0-16; 1 at
        // alloc and whenever its audio is replaced: setSlotGainValue), and
        // what setSlotGain last took, for the engine check
        areaState[\buffers][\gains] = Array.fill(numBuffers, 1);
        areaState[\buffers][\received] = IdentityDictionary.new;
        // Per slot: the seconds bufferChanged last sent, which the periodic
        // poll repeats with the slot's load number of that moment
        // (announcedBufferState)
        areaState[\buffers][\announced] = Array.fill(numBuffers, { arg index; this.bufferStateSeconds(index) });
        inputBus = Bus.audio(context.server, 2);
        // Equals Lua's _path.audio .. "strata/scratch/" on norns
        scratchDir = Platform.userHomeDir +/+ "dust/audio/strata/scratch/";
    }

    addBufferDefs {
        // Live input copied to inputBus for input-sourced grain synths and recording
        SynthDef(\strataInput, {
            arg out;
            Out.ar(out, SoundIn.ar([0, 1]));
        }).add;
    }

    startInputSynth {
        this.areaCall(\startPersistent, { inputSynth = Synth(\strataInput, [\out, inputBus], voiceGroup, \addToHead) });
    }

    addBufferCommands {
        // msg: slot index (0-7), sound file path, start seconds into the
        // file (at its own rate; clipped to the file; 0 = the beginning)
        this.addCommand(\loadBuffer, "isf", { arg msg;
            this.areaCall(\loadSlot, msg[1], msg[2].asString, msg[3]);
        });

        this.addCommand(\clearBuffer, "i", { arg msg;
            this.areaCall(\clearSlot, msg[1]);
        });

        // recordBuffer and stopRecord are the record area's;
        // saveBuffer and its bufferSaveResult poll are the files area's

        // A slot's gain (3.7, design §4.4): slot 0-7, gain 0-16. 3.5's
        // command rules: a slot outside 0..numBuffers - 1 or a non-finite
        // gain is ignored with one line (fastModIndicesValid,
        // fastModValuesFinite), the gain clipped, what it took recorded
        this.addCommand(\setSlotGain, "if", { arg msg;
            var slot = msg[1], gain;
            if (this.fastModIndicesValid(\setSlotGain, [[\slot, slot, numBuffers - 1]])
                and: { this.fastModValuesFinite(\setSlotGain, [[\gain, msg[2]]]) }) {
                gain = msg[2].clip(0, 16);
                areaState[\buffers][\received][\setSlotGain] = [slot, gain];
                this.setSlotGainValue(slot, gain);
            };
        });

        // Valid seconds per slot. matron only accepts single-float value
        // polls (/poll/value is typed "if"), so each message carries one
        // slot and the load it was sent after (bufferStateReport: (load
        // number * (numBuffers + 1) + slot index) * bufferStateStride +
        // seconds, #578). The periodic poll cycles through the slots and
        // then the slot length (bufferLengthValue: slot index numBuffers);
        // every change is also sent at once. A slot's periodic value is the
        // seconds bufferChanged last announced, never bufferFrames itself:
        // an arming takes its new length before its peaks file is written,
        // and announces it after (takeArmed)
        bufferStatePoll = this.addPoll(\bufferState, {
            var value = if (bufferStateCursor < numBuffers) {
                this.announcedBufferState(bufferStateCursor)
            } { this.bufferLengthValue };
            bufferStateCursor = (bufferStateCursor + 1) % (numBuffers + 1);
            value
        });

        // A load whose file cannot be used, whether or not the slot held
        // audio: one message per failed load, sent at once (rejectLoad) or,
        // when the server's read fails after the slot was zeroed, once the
        // reads are done (the slot is then emptied). It names the slot, that
        // slot's load number and whether the slot was emptied
        // (bufferLoadFailedValue: emptied when this load zeroed the slot, its
        // read failed and nothing called slotChanged since, #1035), so Lua
        // undoes exactly that load and
        // never a later one. Not periodic; a value request resends the last
        // report (Lua ignores a repeat).
        bufferLoadFailedPoll = this.addPoll(\bufferLoadFailed, { bufferLoadFailedPoll.value ? 0.0 }, false);
    }

    // Waiting slot changes, then the input synth (the record area's stop
    // has canceled the recordings first, so none completes and writes on
    // free): a slot change drops a load or zeroing still waiting for its fade
    stopBuffers {
        this.stopStretchState;
        numBuffers.do({ arg index;
            var checks = areaState[\buffers][\checks][index];
            this.slotChanged(index);
            checks.values.do({ arg owner; if (owner.isKindOf(Function)) { owner.value } });
            checks.clear;
        });
        inputSynth.free;
    }

    // The slots and buses (every area's nodes are gone by now). Every live
    // snapshot is removed at once (#1404: one in the memory folder holds RAM
    // until a reboot otherwise); a routine that still holds one finds its
    // files gone, removes nothing more and reports nothing past the stop
    freeBuffers {
        this.freeStretchState;
        this.retryLoadSnapshotCleanup;
        areaState[\buffers][\snapshots].keys.do({ arg key; this.areaCall(\removeLoadSnapshot, key) });
        buffersL.do({ arg buffer; buffer.free });
        buffersR.do({ arg buffer; buffer.free });
        inputBus.free;
    }

    // A slot's valid seconds as bufferState reports them, to 0.01 s: a slot
    // that holds frames reports at least 0.01 s (a single cycle of 128
    // frames would round to 0.00, which Lua takes as empty, #456); an empty
    // one 0
    bufferStateSeconds { arg index;
        var seconds = (bufferFrames[index] / bufferSampleRates[index]).round(0.01);
        if (bufferFrames[index] > 0) { seconds = seconds.max(0.01) };
        ^seconds
    }

    // The load a slot's bufferState reports name (#578, #983): the newest
    // of its loadBuffer commands (bufferLoads, which Lua's load_buffer
    // counts alike) that, with every load before it, has an outcome: it
    // took effect, was rejected or failed, or can no longer take effect
    // (loadsSuperseded). A load still in its check is never named, nor any
    // after it, so a report of the slot's old audio sent during a long
    // load's check names the load before that one
    bufferStateLoad { arg index;
        var superseded = this.loadsSuperseded(index), first = bufferLoads[index] + 1;
        areaState[\buffers][\checks][index].keysDo({ arg load; if (load > superseded) { first = first.min(load) } });
        ^first - 1
    }

    // One bufferState message (#578): (load number * (numBuffers + 1) +
    // index) * bufferStateStride + seconds, a Float (matron's /poll/value
    // is typed "if"). The load number is bufferStateLoad's modulo
    // bufferStateLoads, whatever change the report is of (a load, a clear,
    // a recording, a periodic repeat): Lua acts on a slot's report only
    // when it names Lua's own count, so a report sent before the engine had
    // a load, or before a load's check ended, never settles that load,
    // while the reports of anything after it (a clear, a recording, a
    // rejected load) name it.
    // The slots' length (index numBuffers) names none (0). Largest value:
    // (6 * 9 + 7) * 1000 + 300 = 61300, below 2^16: a 32-bit float keeps
    // it to 2^-8 s, the hundredths exactly once rounded, and the slot and
    // load exactly. named: a load number to report instead of
    // bufferStateLoad's (rejectLoad's re-report, #1016)
    bufferStateReport { arg index, seconds, named;
        var load = if (index < numBuffers) { (named ?? { this.bufferStateLoad(index) }) % this.bufferStateLoads } { 0 };
        var value = ((((load * (numBuffers + 1)) + index) * this.bufferStateStride) + seconds).asFloat;
        // The sign carries availability without costing a bit of length precision.
        if (index < numBuffers and: { seconds > 0 } and: { areaState[\waveform][\writeFailed][index] }) { ^value.neg };
        ^value
    }

    // The slot's bufferState value now: its valid seconds and load number
    bufferStateValue { arg index; ^this.bufferStateReport(index, this.bufferStateSeconds(index)) }

    // What the periodic poll reports for a slot: the seconds bufferChanged
    // last sent, so a length is never announced before the peaks file it
    // describes is in place (docs/notes/engine/waveform.md), with the
    // slot's load number now (bufferStateLoad: a load rejected since, which
    // Lua counted too, is named, so the state Lua puts back is settled by
    // it; a load still in its check is not)
    announcedBufferState { arg index; ^this.bufferStateReport(index, areaState[\buffers][\announced][index]) }

    // The slots' length (bufferSeconds) as a bufferState message for the
    // slot index after the last slot: numBuffers * bufferStateStride +
    // seconds (load number 0). Lua caps its slot length to it (an old
    // active file the engine could not replace may name more than it
    // allocated, #153)
    bufferLengthValue { ^this.bufferStateReport(numBuffers, bufferSeconds) }

    // One float, as bufferState (matron's /poll/value is typed "if"):
    // (load * 2 + emptied) * numBuffers + slot index, where load is the
    // slot's load number (counted from 1) and emptied is 1 when the failed
    // load left the slot empty (the server's read failed after the zeroing)
    // and nothing has called slotChanged since (a later load taking effect,
    // a clear, a recording, a stop, a load canceling a recording, #1035), 0
    // when it left the slot as it was or such a change decides it. Exact
    // for the first 2^20 loads of a slot (a float32 holds integers exactly
    // up to 2^24).
    bufferLoadFailedValue { arg index, load, emptied;
        ^((((load * 2) + emptied.binaryValue) * numBuffers) + index).asFloat
    }

    bufferRateScale { arg index;
        ^bufferSampleRates[index] / context.server.sampleRate
    }

    // A slot's valid length or rate changed: tell the grain synths reading it and Lua.
    // A voice's live grain synths, its own and its live extra notes' (3.5:
    // noteSynths), take the slot's length (and, when it holds
    // audio, its rate: slotLengthPairs). Any other strataGrainBuf still
    // reading it (releasing after voiceOff, fading or cutting after a source
    // switch) only ever takes bufFrames 0: it fades out (hasAudio) before
    // the slot is zeroed or overwritten, never replays the new take in its
    // tail, and keeps its rate. voiceOn re-gates a releasing one with the
    // slot as it is then (gateVoice), unless the slot reads 0 s: then it
    // fades and a new reader starts (#1379). The seconds sent are the slot's
    // announced ones from now on, which the periodic poll repeats.
    bufferChanged { arg index;
        var live = this.slotLiveReaders(index), seconds;
        this.slotGrainSynths(index).do({ arg synth;
            if (live.includes(synth)) {
                this.sendToSynth(synth.setMsg(*this.slotLengthPairs(index)));
            } {
                if (bufferFrames[index] == 0) { this.sendToSynth(synth.setMsg(\bufFrames, 0)) };
            };
        });
        seconds = this.bufferStateSeconds(index);
        areaState[\buffers][\announced][index] = seconds;
        bufferStatePoll.update(this.bufferStateReport(index, seconds));
    }

    // The live strataGrainBuf synths reading a slot: a voice's own grain
    // synth and its live extra notes' (3.5: noteSynths) that read it, never
    // one releasing, fading or cutting
    slotLiveReaders { arg index;
        var live = numVoices.collect({ arg voice; [synths[this.grainKey(voice)]] ++ this.noteSynths(voice, \grain) }).flatten;
        ^this.slotGrainSynths(index).select({ arg synth; live.includes(synth) })
    }

    // A slot's gain (3.7): kept and sent to every live reader at once
    // (lagged 50 ms there); a reader started later takes it with the slot's
    // length (slotLengthPairs). The engine sets it to 1 itself wherever the
    // slot's audio is replaced or recorded into (applyLoad, clearSlot,
    // recordSlot), so new audio never plays at an old gain
    setSlotGainValue { arg index, gain;
        var readers = this.slotLiveReaders(index);
        areaState[\buffers][\gains][index] = gain;
        if (readers.notEmpty) { this.sendToSynth(*readers.collect({ arg synth; synth.setMsg(\slotGain, gain) })) };
    }

    slotGain { arg index; ^areaState[\buffers][\gains][index] }

    // The strataGrainBuf synths reading a slot that have not freed: a
    // running voice's, and those still releasing, fading or cutting
    slotGrainSynths { arg index;
        var readers = List.new;
        grainSlots.keysValuesDo({ arg synth, slot; if ((slot == index) and: { synth.isPlaying }) { readers.add(synth) } });
        ^readers
    }

    // Stage the selected region during its existing decode pass, in the
    // memory folder while it has room for the snapshot's bytes
    // (loadSnapshotBytes, #1404: tmpfs, so the SD card never writes out a
    // file that lives seconds and its delete never waits for a write-out),
    // else in scratchDir; a snapshot the memory folder could not make (full,
    // or gone) is made in scratchDir instead, for that load. As one mono
    // float file a played channel (#1388: the
    // server reads each into its buffer with a plain /b_read, straight into
    // the buffer; a /b_readChannel of a stereo file allocates and frees a
    // temporary of the whole region times its channels in the server, which
    // cost a period on a Pi 4 at every load). A mono source stages one
    // file, which both buffers read. Each admitted snapshot has at most the
    // slot's frames in two float files, with up to numBuffers outstanding
    // per engine. The snapshot is an Event: path, its name (the key
    // snapshots and unremovedSnapshots hold, no file itself), paths, its
    // files' names (loadSnapshotPaths), and files, their SoundFiles while
    // written. nil when it cannot be made, \busy while all are taken.
    // interleaved (a standard slot's load of a stereo or multichannel
    // file, whose check runs in its command): the check writes the played
    // pair as it decodes it, interleaved, to one more file, the stage
    // (loadSnapshotStagePath: stage, its SoundFile, stagePath), one write a
    // chunk, and a routine splits it into the two mono files after the
    // command (splitLoadSnapshot), so no command splits a whole file.
    // Each file is created by SoundFile.openWrite on a name that does not
    // exist (the name is this engine's alone: pid, instance, slot, load; a
    // name that exists is refused), never reserved by creating it first:
    // reopening an existing file truncates it, and on ext4 a truncation to
    // zero arms auto_da_alloc, so the file's close would start writeback of
    // the whole snapshot and its delete after the reads wait for that
    // writeback, holding sclang (#1388: 51-78 ms at a 60 s load on CI, 0.5 s
    // at 40 MB/s; an SD card writes slower). Created fresh, a snapshot
    // deleted within seconds is never written out at all
    openLoadSnapshot { arg index, load, channels, rate, interleaved = false, frames = 0;
        var live = areaState[\buffers][\snapshots], key, paths, files, owned, opened, stage, stagePath, dir, result;
        var bytes = this.loadSnapshotBytes(frames, channels, interleaved);
        var open = { arg path, count;
            var file;
            if (opened) {
                if (File.type(path) == \not_found) {
                    file = SoundFile.openWrite(path, "WAV", "float", count, rate);
                };
                if (file.isNil) { opened = false } { owned.add(path) };
            };
            file
        };
        this.retryLoadSnapshotCleanup;
        if (live.size >= numBuffers) {
            ^if (live.size > areaState[\buffers][\unremovedSnapshots].size) { \busy }
        };
        dir = this.memoryScratchClaim(bytes);
        // the memory folder first when it has room, then scratchDir
        while { result.isNil } {
            key = (dir ? scratchDir) +/+ "strata-load-%-%.%-%".format(thisProcess.pid, instanceTag, index, load);
            paths = this.loadSnapshotPaths(key, channels);
            files = List.new(2); owned = List.new(3); opened = true; stage = nil; stagePath = nil;
            live[key] = owned;
            if (dir.notNil) { areaState[\buffers][\snapshotBytes][key] = bytes };
            try {
                if (dir.isNil) { File.mkdir(scratchDir) };
                paths.do({ arg path; open.(path, 1) !? { arg file; files.add(file) } });
                if (interleaved and: { channels > 1 }) {
                    stagePath = this.loadSnapshotStagePath(key);
                    stage = open.(stagePath, 2);
                };
            } { opened = false };
            if (opened) {
                if (dir.notNil) { this.rememberMemoryFiles(key, bytes, if (stagePath.isNil) { paths } { paths ++ [stagePath] }) };
                result = (path: key, paths: paths, files: files.asArray, stage: stage, stagePath: stagePath,
                    memory: dir.notNil, bytes: bytes);
            } {
                files.do({ arg file; try { file.close } });
                stage !? { try { stage.close } };
                if (dir.notNil) { this.memoryScratchShort };
                this.removeLoadSnapshot(key);
                result = if (dir.isNil) { false };
                dir = nil;
            };
        };
        ^if (result == false) { nil } { result }
    }

    // The bytes a snapshot of `frames` takes in the memory folder (#1404):
    // one float file a played channel (two at most), and a stereo load
    // checked in its command's interleaved stage, a header each, rounded up
    loadSnapshotBytes { arg frames, channels, interleaved = false;
        var count = channels.clip(1, 2), bytes = (frames.asFloat * 4 * count) + (8192 * count);
        if (interleaved and: { channels > 1 }) { bytes = bytes + (frames.asFloat * 8) + 8192 };
        ^bytes
    }

    // A snapshot's files: its name and -L.part, then -R.part for a stereo
    // (or multichannel) source; .part last, so deleteStaleParts finds the
    // ones a crash left
    loadSnapshotPaths { arg key, channels;
        ^["L", "R"].keep(channels.clip(1, 2)).collect({ arg side; key ++ "-" ++ side ++ ".part" })
    }

    // An interleaved snapshot's stage (openLoadSnapshot): its name and -LR.part
    loadSnapshotStagePath { arg key; ^key ++ "-LR.part" }

    // Close a snapshot's files still open for writing
    closeLoadSnapshot { arg snapshot;
        snapshot[\files].do({ arg file; if (file.isOpen) { file.close } });
        snapshot[\stage] !? { arg stage; if (stage.isOpen) { stage.close } };
    }

    retryLoadSnapshotCleanup {
        areaState[\buffers][\unremovedSnapshots].asArray.do({ arg old; this.areaCall(\removeLoadSnapshot, old) });
    }

    // A partial open owns only its successful files. Retry only the files
    // still present after cleanup, even after another call at teardown.
    removeLoadSnapshot { arg path;
        var live = areaState[\buffers][\snapshots], retry = areaState[\buffers][\unremovedSnapshots];
        var remaining = (live[path] ? []).reject({ arg file;
            try { File.delete(file) or: { File.type(file) == \not_found } } { false }
        });
        if (remaining.isEmpty) {
            retry.remove(path);
            live.removeAt(path);
            // its bytes of the memory folder's room are free again (#1404)
            areaState[\buffers][\snapshotBytes].removeAt(path) !? { arg held; this.memoryScratchRelease(held, path) };
        } {
            live[path] = remaining;
            retry.add(path);
        };
        this.scheduleDeferredLoads;
    }

    // Validation accepts this load now, including ending an active take.
    // After its fade the buffers are zero: disappearance before the stage
    // becomes available reports this accepted load as emptied.
    deferCheckedLoad { arg index, load, path, start;
        var change = this.beginCheckedLoad(index, load);
        this.afterSlotFade(index, change, {
            buffersL[index].zero;
            buffersR[index].zero;
            areaState[\buffers][\deferredLoads][index] = [load, path, start, change];
            this.areaCall(\scheduleDeferredLoads);
        });
    }

    scheduleDeferredLoads {
        var state = areaState[\buffers];
        if (state[\deferredLoads].notEmpty and: { state[\drainScheduled] != true }) {
            state[\drainScheduled] = true;
            SystemClock.sched(0, {
                state[\drainScheduled] = false;
                this.areaCall(\drainDeferredLoads);
                nil
            });
        };
    }

    drainDeferredLoads {
        var state = areaState[\buffers], pending = state[\deferredLoads], live = state[\snapshots];
        pending.keys.asArray.do({ arg index;
            var candidate;
            if ((live.size < numBuffers) or: { live.size == state[\unremovedSnapshots].size }) {
                candidate = pending.removeAt(index);
                this.areaCall(\loadSlot, index, candidate[1], candidate[2], candidate[0], candidate[3]);
            };
        });
    }

    // Every file of a snapshot, closed and read back, holds the frames: an
    // interleaved one's stage, until it is split (splitLoadSnapshot), else
    // its mono files. One in the memory folder that is short tells the
    // folder it has less room than measured (memoryScratchShort, #1404); the
    // load fails as a short snapshot on storage does
    checkedLoadSnapshot { arg snapshot, frames, split = false;
        var stage = snapshot[\stage];
        var short = { if (snapshot[\memory] == true) { this.memoryScratchShort } };
        if (stage.notNil and: { split.not }) {
            if (stage.isOpen) { stage.close };
            ^this.checkedLoadFiles([snapshot[\stagePath]], frames, short)
        };
        snapshot[\files].do({ arg file; if (file.isOpen) { file.close } });
        ^this.checkedLoadFiles(snapshot[\paths], frames, short)
    }

    checkedLoadFiles { arg paths, frames, short;
        paths.do({ arg path;
            var info = SoundFile.openRead(path);
            if (info.isNil or: { protect { info.numFrames != frames } { info.close } }) {
                short.value;
                Error("load snapshot is missing or short").throw;
            };
        });
        ^true
    }

    // In a routine (applyLoad): an interleaved snapshot's stage, which its
    // load's command wrote and checked, read back a chunk at a time (a
    // fresh array each read, freshReadArray) and split into its two mono
    // files (writeLoadSnapshot), yielding after every chunk (yieldToCommands)
    // so no command waits longer than one chunk's read, split and writes
    // (#1388). Answers true once both files hold the frames
    // (checkedLoadSnapshot), a String saying why it failed, or nil when
    // keepGoing answers false after a chunk (the slot changed: it stops
    // there). The stage goes with the snapshot (removeLoadSnapshot)
    splitLoadSnapshot { arg snapshot, frames, keepGoing;
        var stage = SoundFile.openRead(snapshot[\stagePath]), done = 0, chunk, decoded, result;
        if (stage.isNil) { ^"cannot read load stage " ++ snapshot[\stagePath] };
        result = try {
            while { (done < frames) and: { result.isNil } } {
                chunk = this.freshReadArray(loadCheckFrames.min(frames - done) * 2);
                stage.readData(chunk);
                decoded = chunk.size div: 2;
                // a refused write is caught by the readback at the end
                // (checkedLoadSnapshot): writeData never reports one (#1825)
                if (decoded < 1) { result = "load stage % is short".format(snapshot[\stagePath]) } {
                    this.writeLoadSnapshot(snapshot, chunk, decoded, true);
                    done = done + decoded;
                    if (done < frames) {
                        this.yieldToCommands(0);
                        if (keepGoing.value.not) { result = \superseded };
                    };
                };
            };
            if (result.isNil) { this.checkedLoadSnapshot(snapshot, frames, true) } { result };
        } { arg error;
            "cannot split load stage % (%)".format(snapshot[\stagePath], error.tryPerform(\what) ? error.class.name)
        };
        try { stage.close };
        ^if (result == \superseded) { nil } { result }
    }

    // Read up to bufferSeconds of a sound file into a slot (channel 0 to the
    // left buffer, channel 1, or 0 again for a mono file, to the right).
    // At most bufferSeconds at the server rate fit (the buffers' size), so a
    // file at twice the server rate keeps half as many seconds. A missing,
    // unreadable, empty or damaged file (one that stops decoding before its
    // frames end: fileDecodes) leaves the slot unchanged (rejectLoad). A
    // file of up to standardBufferSeconds at the server rate is checked at
    // once; a longer one (high tier only) in a routine that yields between
    // chunks, so the commands go on meanwhile: the load cancels a recording
    // in the slot at once, but takes effect (applyLoad) only after the
    // check, and is dropped silently, reporting nothing, if a record, clear
    // or stop, or a later load that took effect, arrived meanwhile
    // (loadsSuperseded; the check stops at its next chunk and closes the
    // file, #375). bufferLoads counts at the command either way, so
    // bufferLoadFailed's numbering is the same.
    // start: seconds into the file at its own rate, clipped to the file. The
    // check begins at that frame and stages it as the first frame read by
    // the server. At most bufferSeconds
    // from it fit. A start past the file's end loads its last frames, as
    // many as the slot holds (a stale start, the file having been replaced
    // by a shorter one, still loads something a player can hear). The check
    // also makes the load's peaks (one FloatArray), which become the slot's
    // only if the load takes effect (applyLoad).
    loadSlot { arg index, path, start = 0, load, change;
        var file, frames, sampleRate, decodes, damaged, startFrame, slotFrames, peaks, snapshot, canceled = false, decode, begin, checks, take, standard;
        var current = { if (change.isNil) { load > this.loadsSuperseded(index) } { slotChanges[index] == change } };
        var failedLoad = { arg reason;
            case
            { change.notNil } { this.areaCall(\reportFailedLoadRead, index, load, change, reason) }
            { checks.notNil } {
                // A long check already handled its original recording at
                // begin. A queued successor may have started during decode.
                this.finishRejectedLoad(index, load, reason, canceled, false)
            }
            { this.areaCall(\rejectLoad, index, load, reason, canceled) }
        };
        if (this.validBuffer(index).not) { ^this };
        take = areaState[\record][\takes][index];
        if (load.isNil) {
            bufferLoads[index] = bufferLoads[index] + 1;
            load = bufferLoads[index];
            // A playable replacement waiting for a tree may have to cancel
            // a live predecessor. This newer load cancels both in that case.
            // An already-ended predecessor still publishes its real frames.
            if (take.notNil and: { take[\queued].notNil }) { take[\queued][\loadPending] = true };
        };
        // libsndfile opens a 1024-byte path cut to its 1023-byte prefix (another
        // file could load), and standardizePath cuts at 4095 bytes without an
        // error: a path past sndfilePathLimit, before or after standardizing,
        // is refused before anything opens (#2102)
        standard = if (path.size > this.sndfilePathLimit) { path } { path.standardizePath };
        if ((path.size > this.sndfilePathLimit) or: { standard.size > this.sndfilePathLimit }) {
            ^failedLoad.("cannot read sound file %... (its path of % bytes passes the % a sound file can be opened at)".format(
                path.keep(60), standard.size.max(path.size), this.sndfilePathLimit))
        };
        file = SoundFile.openRead(standard);
        if (file.isNil) { ^failedLoad.("cannot read sound file " ++ path) };
        sampleRate = file.sampleRate;
        slotFrames = [(sampleRate * bufferSeconds).floor.asInteger, buffersL[index].numFrames].minItem;
        // compared as a Float, before converting: an int32 overflows about
        // 12.4 h into a 48 kHz file (asFloat: an Integer start, as a client
        // may send, would overflow in the multiplication itself)
        startFrame = start.asFloat.max(0) * sampleRate;
        startFrame = if (startFrame >= file.numFrames) { (file.numFrames - slotFrames).max(0) } { startFrame.floor.asInteger };
        frames = (file.numFrames - startFrame).min(slotFrames);
        damaged = "sound file " ++ path ++ " is damaged (it stops decoding early)";
        if (frames < 1) { file.close; ^failedLoad.("sound file " ++ path ++ " is empty") };
        // a file checked at once stages its played pair interleaved, so the
        // command writes what it checked and splits nothing (#1388)
        snapshot = this.openLoadSnapshot(index, load, file.numChannels, sampleRate, frames <= this.loadCheckAtOnceFrames, frames);
        if (snapshot.isNil) { file.close; ^failedLoad.("cannot stage sound file " ++ path) };
        if (snapshot == \busy) { snapshot = nil };
        file.seek(startFrame, 0);
        peaks = FloatArray.newClear(this.waveformPoints);
        if (frames <= this.loadCheckAtOnceFrames) {
            decodes = try {
                this.fileDecodes(file, frames, false, peaks, nil, snapshot) and: { snapshot.isNil or: { this.checkedLoadSnapshot(snapshot, frames) } }
            } { arg error;
                damaged = "cannot check or stage sound file % (%)".format(path, error.tryPerform(\what) ? error.class.name);
                false
            };
            file.close;
            if (decodes.not) {
                snapshot !? {
                    this.closeLoadSnapshot(snapshot);
                    this.areaCall(\removeLoadSnapshot, snapshot[\path]);
                };
                ^failedLoad.(damaged)
            };
            if (snapshot.isNil) { ^this.deferCheckedLoad(index, load, path, start) };
            ^this.applyLoad(index, load, path, frames, sampleRate, snapshot, peaks, change)
        };
        // a long file: in its check from now until its outcome, so no
        // report names it meanwhile (bufferStateLoad, #983), the cancel's
        // length below included. Whatever the check finds, the recording is
        // over (Lua's load_buffer ends it), but for a take that is ending,
        // which completes (takeEnding, #890)
        checks = areaState[\buffers][\checks][index];
        // (stops at the first chunk after something supersedes the load,
        // #375). An sclang error in the check still ends the load (#885):
        // the file closed, and a load not superseded meanwhile is rejected,
        // its bufferLoadFailed naming its number
        decode = Routine({
            var failed = false;
            try {
                decodes = this.fileDecodes(file, frames, true, peaks, current, snapshot)
                    and: { snapshot.isNil or: { this.checkedLoadSnapshot(snapshot, frames) } };
                this.loadCheckFaultHook.value(index, load);
            } { arg error;
                // the error's class and what it says (never its errorString,
                // which begins with the word the engine check fails on: the
                // check injects this); a thrown object that is no Exception
                // has no what
                failed = true;
                damaged = "sound file % could not be checked (%: %)".format(path, error.class.name,
                    error.tryPerform(\what) ? "no message");
            };
            try { file.close };
            // the check has its outcome: from here the reports name it
            checks.removeAt(load);
            if (current.value and: { failed.not } and: { decodes }) {
                if (snapshot.isNil) {
                    this.areaCall(\deferCheckedLoad, index, load, path, start)
                } {
                    this.areaCall(\applyLoad, index, load, path, frames, sampleRate, snapshot, peaks, change)
                }
            } {
                snapshot !? {
                    this.closeLoadSnapshot(snapshot);
                    this.areaCall(\removeLoadSnapshot, snapshot[\path]);
                };
                if (current.value) { failedLoad.(damaged) };
            };
        });
        begin = {
            checks[load] = true;
            if (current.value and: { areaState[\record][\takes][index] === take }
                and: { this.slotRecording(index) } and: { this.takeEnding(index).not }) {
                canceled = true;
                this.cancelSlotRecording(index, load - 1);
            };
            decode.play(SystemClock);
        };
        if (this.takeMayHaveEnded(index)) {
            checks[load] = {
                try { file.close };
                snapshot !? {
                    this.closeLoadSnapshot(snapshot);
                    this.areaCall(\removeLoadSnapshot, snapshot[\path]);
                };
            };
            this.areaCall(\resolveTakeEnd, index, take, begin);
        } { begin.value };
    }

    // A test hook (nil on norns): a function a long load's check calls in
    // its routine, after the file's chunks, with the slot and the load's
    // number, so the engine check can throw inside the check (#885)
    loadCheckFaultHook { ^areaState[\buffers][\loadCheckFaultHook] }
    loadCheckFaultHook_ { arg hook; areaState[\buffers][\loadCheckFaultHook] = hook }

    // The most frames loadSlot checks at once (standardBufferSeconds at the
    // server rate: about 9 ms for a FLAC on a desktop); longer files are
    // checked in a routine (fileDecodes, yielding)
    loadCheckAtOnceFrames { ^(this.standardBufferSeconds * context.server.sampleRate).floor.asInteger }

    // Loads of the slot numbered up to this can no longer take effect: a
    // record, clear or stop supersedes every load sent before it, a load
    // that takes effect every earlier one (slotChanged)
    loadsSuperseded { arg index; ^areaState[\buffers][\loadsSuperseded][index] }

    // A load that passed its checks takes effect: it cancels a recording
    // (a take that is ending is reported ended: stopRecording), supersedes
    // every earlier load and empties the slot at once. The file's sample
    // rate becomes the slot's bufRateScale with its length, so it plays at
    // pitch.
    // The voices reading the slot fade out first (afterSlotFade): the slot
    // reads 0 frames until the reads have completed (a sync after them),
    // then its length and rate reach the grain synths and the poll, only if
    // nothing else changed the slot meanwhile (slotChanges). A server read
    // that fails, or a source no longer accessible after the fade,
    // leaves the slot zeroed, so it stays
    // empty and the load is reported as failed with the slot emptied; or,
    // when anything called slotChanged meanwhile (a later load taking
    // effect, a clear, a recording, a stop, a load canceling a recording),
    // as failed with the slot not emptied, the later change
    // deciding what it holds: so an emptied report says the slot is empty
    // with no load applied since, which Lua relies on to undo a load it no
    // longer tracks (#1035).
    // A load that read its frames sets the slot's peaks and writes its peaks
    // file first, and reports its length once the file is in place, so every
    // bufferState report that announces audio finds it there.
    beginCheckedLoad { arg index, load;
        var change;
        this.stopRecording(index);
        change = this.slotChanged(index, load);
        bufferFrames[index] = 0;
        // an empty slot is at the server's rate: a recording sent before the
        // length is reported is judged by what the slot holds, nothing (#374,
        // #946; with 0 frames slotLengthPairs sends no rate, so fading
        // grains keep theirs)
        bufferSampleRates[index] = context.server.sampleRate;
        // (3.7: the new audio plays at gain 1 until Lua sends its own)
        this.setSlotGainValue(index, 1);
        this.bufferChanged(index);
        ^change
    }

    reportFailedLoadRead { arg index, load, change, reason;
        var emptied = slotChanges[index] == change;
        postln("strata: " ++ reason ++ "; buffer " ++ (index + 1)
            ++ if (emptied) { " emptied" } { " changed since by a later command" });
        if (emptied) {
            bufferSampleRates[index] = context.server.sampleRate;
            this.clearSlotPeaks(index);
            this.bufferChanged(index);
        };
        bufferLoadFailedPoll.update(this.bufferLoadFailedValue(index, load, emptied));
    }

    // snapshot: openLoadSnapshot's, its files checked (checkedLoadSnapshot).
    // An interleaved one (a standard slot's stereo load, its stage written
    // and checked in the command) is split into its mono files in a routine
    // beside the fade (splitLoadSnapshot, yielding after every chunk,
    // #1388); the reads wait for both. A split that fails reports the load
    // failed with the slot emptied, as a failed read does; one the slot
    // changed during reports nothing.
    applyLoad { arg index, load, path, frames, sampleRate, snapshot, peaks, change;
        var readFailed, failWatcher, successes, confirmations, bufnums, paths = snapshot[\paths];
        var split = snapshot[\stage].isNil, faded = false;
        var read = {
            // Preserve the emptied failure for a drive removed during the
            // fade. The original supplies no audio here: the server takes
            // both channels from the region that supplied the peak scan.
            readFailed = try { File.use(path.standardizePath, "rb", { arg source; source.isOpen.not }) } { true };
            bufnums = [buffersL[index].bufnum, buffersR[index].bufnum];
            failWatcher = OSCFunc({ arg msg;
                if ((msg[1].asSymbol == '/b_read') and: { bufnums.includes(msg[3]) }
                    and: { paths.any({ arg each; msg[2].asString.contains("'" ++ each ++ "'") }) }) { readFailed = true };
            }, '/fail', context.server.addr);
            // one plain /b_read a buffer, of its own mono file (a mono
            // source's one file for both): straight into the buffer, with no
            // temporary in the server (#1388)
            if (readFailed.not) {
                // scsynth runs a read's completion command only on success.
                // Each read carries a different /sync, also across loads of
                // this slot. These ids never serve a retryable barrier.
                var ids = Array.fill(2, { UniqueID.next.neg });
                successes = IdentitySet.new;
                confirmations = ids.collect({ arg id;
                    OSCFunc({ successes.add(id) }, '/synced', context.server.addr, argTemplate: [id]).oneShot
                });
                // A local send can fail after the other channel was queued.
                // Keep the snapshot and responders through the same barrier.
                try {
                    buffersL[index].readNoUpdate(paths.first, 0, frames, 0, false, ['/sync', ids[0]]);
                    buffersR[index].readNoUpdate(paths.last, 0, frames, 0, false, ['/sync', ids[1]]);
                } { readFailed = true };
            };
            fork({
                // answered once both reads are done (after any /fail). A
                // give-up fails the load through its report (#1352): the
                // reads may still be queued, so the slot is emptied and Lua
                // told, never announced with audio it may not hold
                var bound = this.fileSyncSeconds(frames, sampleRate);
                var synced = this.areaCall(\strataSync, "buffer %'s load".format(index + 1), "the load fails", bound);
                // The two completion /syncs are themselves asynchronous.
                // Once the first barrier answers, both successful reads
                // have issued them. A second barrier, only if needed,
                // drains those replies without forging a success by resend.
                if (synced and: { readFailed.not } and: { successes.size < 2 } and: { this.pastStop.not }) {
                    synced = this.areaCall(\strataSync, "buffer %'s read confirmations".format(index + 1), "the load fails", bound);
                    readFailed = successes.size < 2;
                };
                confirmations !? { confirmations.do(_.free) };
                failWatcher.free;
                this.areaCall(\removeLoadSnapshot, snapshot[\path]);
                // nothing more once the engine is past its stop (#1352): the
                // wait can outlive the free by its bound, and the next
                // engine may hold the server's buffers by then (a freed
                // Buffer's nil bufnum goes out as buffer 0). The slot change
                // free's stop makes (stopBuffers) fails the guard below too
                if ((readFailed or: { synced.not }) and: { this.pastStop.not }) {
                    if (confirmations.notNil and: { slotChanges[index] == change }) {
                        // One channel may have succeeded. Empty its samples
                        // too, unless a later command has taken the slot.
                        this.areaCall(\afterSlotFade, index, change, {
                            buffersL[index].zero;
                            buffersR[index].zero;
                        });
                    };
                    this.areaCall(\reportFailedLoadRead, index, load, change, if (readFailed) {
                        "the server could not read sound file " ++ path
                    } { "the server did not answer the reads of sound file % within % s".format(path, bound.round(0.01)) });
                } {
                    // the file's rate goes to the peaks file and becomes the
                    // slot's with its frames, so the slot is never at the
                    // file's rate with 0 frames (#946)
                    if (synced and: { slotChanges[index] == change } and: { this.pastStop.not }) {
                        // Buffer's cache reads the first entry of each /b_info.
                        context.server.sendBundle(nil, ['/b_query', bufnums[0]], ['/b_query', bufnums[1]]);
                        this.storeSlotPeaks(index, peaks);
                        this.areaCall(\writeSlotPeaks, index, frames, {
                            bufferSampleRates[index] = sampleRate;
                            bufferFrames[index] = frames;
                            this.bufferChanged(index);
                        }, nil, sampleRate);
                    };
                };
            }, SystemClock);
        };
        if (change.isNil) {
            change = this.beginCheckedLoad(index, load);
        } {
            faded = true; // a deferred load has already faded and emptied the slot
        };
        if (split.not) {
            fork({
                var result = this.areaCall(\splitLoadSnapshot, snapshot, frames, { slotChanges[index] == change });
                if ((result == true) and: { slotChanges[index] == change } and: { this.pastStop.not }) {
                    split = true;
                    if (faded) { read.value };
                } {
                    this.closeLoadSnapshot(snapshot);
                    this.areaCall(\removeLoadSnapshot, snapshot[\path]);
                    if (result.isString and: { slotChanges[index] == change } and: { this.pastStop.not }) {
                        this.areaCall(\reportFailedLoadRead, index, load, change, result);
                    };
                };
            }, SystemClock);
        };
        if (faded) { if (split) { read.value } } {
            this.afterSlotFade(index, change, {
                buffersL[index].zero;
                buffersR[index].zero;
                faded = true;
                if (split) { read.value };
            }, {
                // a split still running sees the change and removes the snapshot itself
                if (split) { this.areaCall(\removeLoadSnapshot, snapshot[\path]) }
            });
        };
    }

    // A load whose file cannot be used leaves the slot as it is, except that
    // it cancels a recording in progress (its stop fade included) or
    // waiting to start, as Lua's load_buffer expects: that take never
    // completes, so it is never adopted under the bad file's name.
    // The canceled take leaves the slot as it left it: untouched before its
    // preparation (a synced replace take still waiting keeps the slot's
    // audio, #311), empty after it; "canceled" is followed by the slot's
    // length (cancelSlotRecording), then the failure. Either way the
    // bufferLoadFailed poll reports the failure (load is the slot's load
    // number), so Lua puts back what the slot held (its bufferState reports
    // cannot tell a rejected load over audio from a good one).
    // A take that is ending (its record synth freed, its frame count or
    // peaks file awaited: takeEnding) is not canceled, whichever kind it is,
    // and completes after the failure (#890).
    // canceled: a long file's command already canceled the slot's
    // recording; its length then was reported under the load before this
    // one (the load was in its check, bufferStateLoad), so it is reported
    // again now, under this load's own number, before the failure: either
    // way a load that canceled a recording reports the length the cancel
    // left under its own number first, which Lua's undo reads (#983). Its
    // own number, never bufferStateLoad's: a later load rejected during
    // the check would be named then, and Lua would take the slot's old
    // audio for the end of the check that later load's failure gave back
    // (#1016). Once every later load has failed, no other report names
    // the checked load: bufferStateLoad names one before it while it is
    // checked, the newest after
    rejectLoad { arg index, load, reason, canceled = false;
        var state = areaState[\record], take = state[\takes][index], change = slotChanges[index], queued;
        if (this.takeMayHaveEnded(index)) {
            queued = take[\queued];
            this.areaCall(\resolveTakeEnd, index, take, {
                this.areaCall(\finishRejectedLoad, index, load, reason, canceled,
                    (state[\takes][index] === take) and: { slotChanges[index] == change } and: { take[\queued] === queued }
                    and: { bufferLoads[index] == load });
            });
        } { this.finishRejectedLoad(index, load, reason, canceled) };
    }

    finishRejectedLoad { arg index, load, reason, canceled, current = true;
        var recording = current and: { this.slotRecording(index) } and: { this.takeEnding(index).not };
        postln("strata: " ++ reason ++ "; buffer " ++ (index + 1)
            ++ (if (recording or: { canceled }) { " recording canceled" } { " unchanged" }));
        if (recording) { this.cancelSlotRecording(index) };
        if (canceled) { bufferStatePoll.update(this.bufferStateReport(index, areaState[\buffers][\announced][index], load)) };
        bufferLoadFailedPoll.update(this.bufferLoadFailedValue(index, load, false));
    }

    // true when a grain synth reads the slot: a running voice's, or one
    // still releasing, fading or cutting (slotGrainSynths)
    slotPlaying { arg index;
        ^this.slotGrainSynths(index).notEmpty
    }

    // Run action (zeroing or overwriting a slot) once the voices reading it
    // have faded out: the caller has set its bufFrames to 0 (bufferChanged),
    // which strataGrainBuf's hasAudio lag fades, so the sound never cuts
    // off. bufferFadeWait later when a running voice reads the slot, at once
    // otherwise. A delayed action runs only if nothing changed the slot
    // meanwhile (slotChanges), so a later load, record or clear always wins.
    afterSlotFade { arg index, change, action, canceled;
        if (this.slotPlaying(index).not) { ^action.value };
        SystemClock.sched(bufferFadeWait, {
            if (slotChanges[index] == change) { action.value } { canceled.value };
            nil
        });
    }

    // Count a change to a slot (load, record, clear, stop) and return the
    // new count: a reply that arrives later applies only if it is unchanged.
    // A stopped take's frame count still awaited (stopReplies) is dropped
    // with it, so a bad load sent after this change sees no take to cancel
    // and never cancels this change instead (rejectLoad); stopRecordSlot
    // sets its own entry after its change. The loads up to throughLoad
    // (every load sent so far unless given) can no longer take effect
    // (loadsSuperseded): a long file still in its check is dropped.
    slotChanged { arg index, throughLoad;
        this.invalidateStretchSlot(index);
        slotChanges[index] = slotChanges[index] + 1;
        stopReplies[index] = nil;
        this.supersedeSlotLoads(index, throughLoad ? bufferLoads[index]);
        ^slotChanges[index]
    }

    // A queued record takes precedence over older loads at its command.
    // When it eventually starts it cannot erase a load that arrived later.
    supersedeSlotLoads { arg index, throughLoad;
        var superseded = areaState[\buffers][\loadsSuperseded], pending = areaState[\buffers][\deferredLoads][index];
        superseded[index] = superseded[index].max(throughLoad);
        if (pending.notNil and: { pending[0] <= superseded[index] }) {
            areaState[\buffers][\deferredLoads].removeAt(index);
        };
    }

    // Empty a slot: it reads 0 frames at once (the voices reading it fade
    // out) and is zeroed after the fade (afterSlotFade)
    clearSlot { arg index;
        var change;
        if (this.validBuffer(index).not) { ^this };
        this.stopRecording(index);
        change = this.slotChanged(index);
        bufferFrames[index] = 0;
        bufferSampleRates[index] = context.server.sampleRate;
        this.clearSlotPeaks(index);
        this.setSlotGainValue(index, 1);  // (3.7)
        this.bufferChanged(index);
        this.afterSlotFade(index, change, {
            buffersL[index].zero;
            buffersR[index].zero;
        });
    }
}
