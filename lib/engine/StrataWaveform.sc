// StrataWaveform.sc
// The waveform area: each slot's overview of waveformPoints peaks, kept in
// sclang and in the slot's peak buffer, and its peaks file, buf<n>.peaks in
// the settings folder, which Lua reads to draw the slot. See
// docs/notes/engine/waveform.md.

+ Engine_Strata {
    // The waveform area (order 140)
    strataAreaWaveform {
        ^(
            order: 140,
            allocState: { this.areaCall(\allocWaveformState) },
            // the mover stops in stop, which runs without a yield: free reads
            // the server's replies between areas (#1387), and a rename's
            // result read there must find the engine freed; and again in
            // free (a second stop does nothing), as an alloc that raises
            // runs stop only for the areas whose start began, but free for
            // every area whose allocState did, and the mover starts there
            stop: { this.areaCall(\stopPeaksMover) },
            free: {
                this.areaCall(\stopPeaksMover);
                areaState[\waveform][\peakBuffers].do({ arg buffer; buffer.free })
            }
        )
    }

    // Points of a slot's peak curve (Lua's WAVEFORM_POINTS)
    waveformPoints { ^64 }

    allocWaveformState {
        var state = areaState[\waveform];
        state[\peakBuffers] = Array.fill(numBuffers, { Buffer.alloc(context.server, this.waveformPoints, 1) });
        state[\peaks] = Array.fill(numBuffers, { FloatArray.newClear(this.waveformPoints) });
        // per slot: what the peaks file this engine last wrote holds
        // (peaksContent: frames, rate, the values as written), nil before one
        state[\written] = Array.newClear(numBuffers);
        state[\writeFailed] = Array.fill(numBuffers, false);
        state[\pendingActions] = Array.newClear(numBuffers);
        state[\generation] = 0;
        this.startPeaksMover;
    }

    slotPeakBuffer { arg index;
        ^areaState[\waveform][\peakBuffers][index]
    }

    // A slot's peaks file: buf<n>.peaks in the settings folder this engine
    // used at alloc (allocSettingsDirectory, as stalePartDirs uses it: the
    // engine check restores settingsDir after each build, so
    // settingsDirectory would write into ~/dust)
    peaksPath { arg index;
        ^this.allocSettingsDirectory +/+ ("buf" ++ (index + 1) ++ ".peaks")
    }

    // A load's peaks become the slot's: sclang's copy (no other array: the
    // FloatArray the load's scan made) and the peak buffer (one /b_setn)
    storeSlotPeaks { arg index, peaks;
        areaState[\waveform][\peaks][index] = peaks;
        this.slotPeakBuffer(index).setn(0, peaks.asArray);
    }

    // A peak as the file writes it: three decimals, always
    peakText { arg value, preserveNonzero = false;
        var milli = (value.clip(0, 1) * 1000).round.asInteger;
        // Lua uses an all-zero waveform for silence when normalizing.
        if (preserveNonzero and: { value > 0 }) { milli = milli.max(1) };
        ^(milli div: 1000).asString ++ "." ++ (milli % 1000).asString.padLeft(3, "0")
    }

    // Write a slot's peaks file, then run action. The file goes to
    // <path>.<instanceTag>-<generation>.part and is renamed into place with
    // mv -f by the mover (renameIntoPlace: no fork of sclang, #210);
    // action runs once the rename has ended, only if nothing
    // changed the slot meanwhile (slotChanges; or, given current, a
    // function, while it answers true: a playable recording's arming, whose
    // take a stop may change meanwhile). A failed write posts why and
    // still runs action: a waveform is a view, never a reason to hold up
    // audio. rate is the slot's own unless given (a load gives its file's,
    // which the slot takes with its frames in action, #946), so frames /
    // rate is what bufferState reports at any file rate. What the file holds
    // is kept (written), so a refresh can tell when it would write the same
    // (peaksUnchanged).
    writeSlotPeaks { arg index, frames, action, current, rate;
        var state = areaState[\waveform], change = slotChanges[index], path = this.peaksPath(index).standardizePath;
        var generation, content = this.peaksContent(index, frames, rate);
        var valid = current ?? { { slotChanges[index] == change } };
        // At most two actions can still be owed for one slot: a playable
        // arming (its current guard follows a stop), and a load or take end.
        // A refresh supplies neither and carries both forward. A later load
        // or take replaces the slot action; each old arming checks its guard.
        var pending = (state[\pendingActions][index] ? ()).copy;
        var finish = { arg written;
            if (state[\pendingActions][index] === pending) {
                state[\pendingActions][index] = nil;
                if (valid.value) {
                    var changed = state[\writeFailed][index] != written.not;
                    var announced = areaState[\buffers][\announced][index];
                    state[\writeFailed][index] = written.not;
                    // A playable take's refresh or end can change readiness
                    // without a length change. Send it before the take's action.
                    if (changed and: { announced > 0 } and: { announced == this.bufferStateSeconds(index) }) {
                        bufferStatePoll.update(this.announcedBufferState(index));
                    };
                    if (written.not) { postln("strata: cannot write " ++ path) };
                    state[\written][index] = if (written) { content };
                };
                pending[\arming].value;
                pending[\slot].value;
            };
        };
        if (action.notNil) {
            pending[if (current.notNil) { \arming } { \slot }] = { if (valid.value) { action.value } };
        };
        state[\pendingActions][index] = pending;
        state[\written][index] = nil;
        state[\generation] = state[\generation] + 1;
        generation = state[\generation];
        this.publishAnalysisPart(path, { arg part;
            this.writePeaksFile(index, content, generation, part)
        }, finish, { finish.(false) });
    }

    // The mover (#210, #217): one shell for the engine's life that renames
    // the .part files sclang writes into place, so a write never forks
    // sclang (a fork costs about 2.5 ms per 130 MB of sclang): every peaks
    // file (every peakRefreshSeconds while a slot records), and the files
    // area's saves and scratch takes (writeSlot). It starts with this
    // area's allocState (order 140, after the files area's): every write
    // that renames comes after alloc, and renameIntoPlace renames by
    // subprocess while there is none. sclang writes each rename to a FIFO
    // as three lines, the .part, the path and an acknowledgment file; the
    // shell runs mv -f for each, in order, then creates the acknowledgment,
    // or, for a failed mv whose .part is still there, creates the failure
    // file (moverFailPath) instead, leaving the source for sclang. sclang
    // opens its end read-write ("r+": it holds a reader too, so a mover
    // that died never SIGPIPEs sclang) and close-on-exec ("e": no
    // later child holds it open, so the mover ends on EOF when free closes
    // it). The FIFO's name goes as soon as the mover has opened it. Without a
    // mover (mkfifo failed, the mover died, a path holds a newline) a write
    // renames through a subprocess of its own, as before.
    peaksMoverPath {
        ^this.allocSettingsDirectory.standardizePath +/+ ("strata-peaks-mover." ++ instanceTag ++ ".part")
    }

    // How long a write waits on the mover before it renames by a
    // subprocess instead (s). The mover stays in use unless it is gone.
    peaksMoverTimeout { ^1 }

    // How often a write polls for the mover's acknowledgment (s), and
    // alloc for the FIFO's name to go; writeSlot waits as often for an
    // older rename to the same path (StrataFiles.sc)
    peaksMoverPollStep { ^0.002 }

    // How often a write that has renamed by subprocess (after
    // peaksMoverTimeout) polls for the mover's late acknowledgment (s)
    peaksMoverSlowPollStep { ^0.05 }

    // The longest a rename waits for the mover's answer (s, from its
    // handoff) before it ends whatever the mover does (#2106): a mover
    // stopped, or hung on a file system that never returns, would hold its
    // renames unreported and their credit for good. 30 s is twenty times
    // the longest stall a call on the card was measured to wait on a Pi 4
    // (1.5 s, a read behind a 115 MB write-out, files.md, The memory
    // folder), room for a CM3's slower card and a full backlog of four. A
    // healthy rename is one rename(2) and one create, and its fallback runs
    // after peaksMoverTimeout anyway: this bound only fails a rename both
    // carriers left unsettled. The engine check's override: answerSeconds
    peaksMoverAnswerSeconds { ^areaState[\waveform][\answerSeconds] ? 30 }

    // Renames the mover may hold unacknowledged: four (twelve lines), far
    // below a pipe's buffer, so a write to the FIFO never blocks sclang,
    // even with a mover that is stuck
    peaksMoverBacklog { ^4 }

    // A rename's acknowledgment file, and the file the mover creates
    // instead when its mv failed (the shell derives it from the
    // acknowledgment's name): named like a .part, so one a crash left goes
    // with deleteStaleParts
    peaksAckPath { arg partPath; ^partPath.drop(-5) ++ ".ack.part" }
    moverFailPath { arg partPath; ^partPath.drop(-5) ++ ".fail.part" }

    // Whether a part's markers have names the file system takes: the
    // failure file's, 5 bytes longer than the part's, is the longest. One
    // that has none could never be read (File.type throws on it, so the
    // poll would wait forever) and the mover, unable to make its
    // acknowledgment, would exit (#2115)
    moverNamesFit { arg partPath; ^this.moverFailPath(partPath).basename.size <= this.fileNameLimit }

    // The mover's process has ended (its exit action, or no /proc entry
    // for its pid where there is a /proc); a stopped or slow one has not
    peaksMoverGone { arg mover;
        ^mover[\exited] or: { File.exists("/proc/self") and: { File.exists("/proc/" ++ mover[\pid]).not } }
    }

    // The part and target are siblings. On Linux -T also rejects a
    // directory installed at the target after the language checked it.
    moverCommand { ^if (thisProcess.platform.name == \linux) { "mv -fT" } { "mv -f" } }

    startPeaksMover {
        var fifo = this.peaksMoverPath, file;
        var mover = (alive: false, exited: false, freed: false, pending: 0, pid: nil, file: nil);
        // a failed mv fails the write only if the .part is still there (one
        // a timed-out write renamed by subprocess is gone): the failure file
        // first. The language handles cleanup, so a fallback that finds the .part
        // gone also finds the failure (or the poll has noted it). A failure
        // file that cannot be made leaves the .part, and the fallback's own
        // mv reports. The caller's finish posts a failure.
        var script = "rm -f -- \"$0\"; while IFS= read -r part && IFS= read -r path && IFS= read -r ack; do "
            ++ "if " ++ this.moverCommand ++ " -- \"$part\" \"$path\" 2>/dev/null || [ ! -e \"$part\" ]; then : > \"$ack\" || exit 1; "
            ++ "else : > \"${ack%.ack.part}.fail.part\" || exit 1; fi; done";
        areaState[\waveform][\mover] = mover;
        try { File.mkdir(fifo.dirname) };
        // a name left by an engine of an earlier sclang session (instanceTag
        // restarts with sclang)
        try { if (File.exists(fifo)) { File.delete(fifo) } };
        if (this.boundedSystemCmd("mkfifo -m 600 " ++ fifo.shellQuote) != 0) {
            postln("strata: no mover (cannot make " ++ fifo ++ "); peaks files, saves and scratch takes rename by subprocess");
            ^this
        };
        // the shell's open blocks until sclang's end is open, then it removes the name
        mover[\pid] = ("exec sh -c " ++ script.shellQuote ++ " " ++ fifo.shellQuote ++ " < " ++ fifo.shellQuote).unixCmd({
            mover[\alive] = false;
            mover[\exited] = true;
            // the markers it made for renames already given up (#2106)
            mover[\late] !? { arg late; late.do({ arg marker; try { File.delete(marker) } }) };
        }, true);
        file = try { File(fifo, "r+e") };
        if (file.notNil and: { file.isOpen }) {
            mover[\file] = file;
            mover[\alive] = true;
            // alloc runs in a routine: wait (a few ms, at most 1 s) until the
            // mover has opened the FIFO and removed its name, so no listing of
            // the folder finds it once alloc is done. A name still there
            // then means a mover that never started reading: given up, as
            // one that cannot be opened is
            // Elapsed time, never the waits counted: norns allocs in a fork
            // that runs every allocState with no sync between, so it can be
            // behind schedule and run its late waits back to back
            if (thisThread.isKindOf(Routine)) {
                var started = Main.elapsedTime;
                while { File.exists(fifo) and: { (Main.elapsedTime - started) < this.peaksMoverTimeout } } { this.peaksMoverPollStep.wait };
                if (File.exists(fifo)) { this.areaCall(\abandonPeaksMover, mover, fifo, "it never opened " ++ fifo) };
            };
        } {
            this.abandonPeaksMover(mover, fifo, "cannot open " ++ fifo);
        };
    }

    // No mover for this engine: post why, remove the FIFO, end the shell;
    // every rename goes by subprocess
    abandonPeaksMover { arg mover, fifo, reason;
        postln("strata: no mover (" ++ reason ++ "); peaks files, saves and scratch takes rename by subprocess");
        mover[\alive] = false;
        mover[\file] !? { arg file; try { file.close } };
        mover[\file] = nil;
        try { File.delete(fifo) };
        ("kill " ++ mover[\pid]).unixCmd(nil, false);
    }

    // A mover that has not answered a rename within peaksMoverAnswerSeconds
    // is given up (#2106): no rename goes to it again (later ones go by
    // subprocess at once, as with no mover), and sclang's end of its FIFO
    // closes, so one that wakes does what it has read and ends on EOF. The
    // rename's markers, which it may still make, go when it ends (its exit
    // action), or now if it has: at most two for each of the backlog's
    // renames, so the list never grows past that
    giveUpPeaksMover { arg mover, ackPath, failPath;
        if (mover[\givenUp] != true) {
            mover[\givenUp] = true;
            if (mover[\freed].not and: { mover[\alive] }) {
                postln("strata: the mover has not answered in % s; renames go by subprocess".format(this.peaksMoverAnswerSeconds));
            };
            mover[\alive] = false;
            mover[\file] !? { arg file; try { file.close } };
            mover[\file] = nil;
            mover[\late] = List.new(this.peaksMoverBacklog * 2);
        };
        if (mover[\exited]) { [ackPath, failPath].do({ arg marker; try { File.delete(marker) } }) } {
            mover[\late].add(ackPath).add(failPath);
        };
    }

    // Close sclang's end: the mover renames what it has read, then reads EOF and ends
    stopPeaksMover {
        var mover = areaState[\waveform][\mover];
        if (mover.isNil) { ^this };
        mover[\alive] = false;
        mover[\freed] = true;
        mover[\file] !? { arg file; try { file.close } };
        mover[\file] = nil;
    }

    // Inspection can fail temporarily (for example when the directory loses
    // search permission). Only an observed result can settle a live request.
    moverResult { arg ack, fail;
        ^try {
            var ackType = File.type(ack), failType = File.type(fail);
            case
            { ackType == \not_found and: { failType == \not_found } } { \waiting }
            { ackType == \regular and: { failType == \not_found } } { \written }
            { failType == \regular and: { ackType == \not_found } } { \failed }
            { \malformed }
        } { \inaccessible }
    }

    // Rename partPath to path, then finish.(written), once: through the
    // mover when it is alive, holds fewer than peaksMoverBacklog renames
    // and no path holds a newline (the lines would split) and its markers
    // have names (moverNamesFit), else by a subprocess. Through the mover,
    // written is true once its acknowledgment is there, false once its
    // failure file is. A write the
    // mover has not done within peaksMoverTimeout renames by subprocess
    // instead (finish runs then, never again); the rename stays counted
    // until the mover acknowledges it (its late mv finds no .part and says
    // nothing), so a stuck mover fills the backlog and is skipped, and one
    // that catches up is used again. Only a mover that is gone stops its use.
    renameIntoPlace { arg partPath, path, finish, wav = false;
        var mover = areaState[\waveform][\mover], ackPath = this.peaksAckPath(partPath), started, finished = false;
        var failPath = this.moverFailPath(partPath);
        var enqueued = false, fifoDone = false, fifoWritten = false, failedFallback = false, delivered = false, blockedAt;
        var complete = { arg written; if (delivered.not) { delivered = true; finish.(written) } };
        var endPending = {
            mover[\pending] = mover[\pending] - 1;
            if (wav) { wavMoverPending = wavMoverPending - 1 };
            fifoDone = true;
        };
        var usable = try {
            mover.notNil and: { mover[\alive] } and: { mover[\pending] < this.peaksMoverBacklog }
                and: { wav.not or: { wavMoverPending < this.wavWorkLimit } }
                and: { [partPath, path, ackPath].every({ arg each; each.includes($\n).not }) }
                and: { this.moverNamesFit(partPath) }
        } { nil };
        var bySubprocess = {
            if (finished.not) {
                if (wav.not or: { this.reserveWavFallback }) {
                    finished = true;
                    try {
                        this.areaCall(\renameBySubprocess, partPath, path, { arg written;
                            var outcome;
                            if (wav) { this.releaseWavFallback };
                            if (written.not) {
                                if (enqueued and: { fifoDone.not }) {
                                    outcome = this.unlinkMoverPart(partPath);
                                    if (outcome == \blocked) {
                                        // Only the mover can still decide the result.
                                        failedFallback = true;
                                    } { complete.(outcome == \gone) };
                                } {
                                    if (fifoWritten.not) { File.delete(partPath) };
                                    complete.(fifoWritten);
                                };
                            } { complete.(written) };
                        })
                    } {
                        if (wav) { this.releaseWavFallback };
                        if (enqueued and: { fifoDone.not }) {
                            // No fallback started. The queued mover still owns
                            // its part, its credit and the eventual result.
                            failedFallback = true;
                        } {
                            if (fifoWritten.not) { try { File.delete(partPath) } };
                            complete.(fifoWritten);
                        };
                    };
                } {
                    if (enqueued.not or: { fifoDone }) {
                        finished = true;
                        File.delete(partPath);
                        complete.(false);
                    };
                };
            };
        };
        if (usable.isNil) {
            // No handoff took place and the mover's state could not be read.
            try { File.delete(partPath) };
            complete.(false);
            ^this
        };
        if (usable and: {
            try { mover[\file].write(partPath ++ "\n" ++ path ++ "\n" ++ ackPath ++ "\n"); mover[\file].flush; true } { false }
        }) {
            enqueued = true;
            if (wav) { wavMoverPending = wavMoverPending + 1 };
            mover[\pending] = mover[\pending] + 1;
            started = Main.elapsedTime;
            SystemClock.sched(this.peaksMoverPollStep, {
                var result = this.moverResult(ackPath, failPath);
                case
                { (result == \written) or: { result == \failed } } {
                    var written = result == \written;
                    fifoWritten = written;
                    if (written.not and: { finished.not or: { failedFallback } }) { File.delete(partPath) };
                    try { File.delete(if (written) { ackPath } { failPath }) };
                    endPending.value;
                    if ((finished.not or: { failedFallback }) and: { mover[\freed].not }) { finished = true; complete.(written) };
                    nil
                }
                { (Main.elapsedTime - started) >= this.peaksMoverAnswerSeconds } {
                    // No answer within the bound, whatever the cause (a
                    // stopped or hung mover, markers it cannot inspect):
                    // the mover is given up, the credit released, and a
                    // rename no carrier settled ends once, failed unless its
                    // part is already consumed. The part goes first (by
                    // File.delete when the unlink answers blocked), so a
                    // mover that wakes finds none to install, unless the
                    // folder refused the delete and lets the rename through
                    // by then (or the part is a folder with something in
                    // it): a file then lands after the failed report, and
                    // nothing reports it (#2106)
                    this.areaCall(\giveUpPeaksMover, mover, ackPath, failPath);
                    if (delivered.not and: { mover[\freed].not }) {
                        var outcome = this.unlinkMoverPart(partPath);
                        finished = true;
                        if (outcome == \blocked) { try { File.delete(partPath) } };
                        complete.(outcome == \gone);
                    };
                    endPending.value;
                    nil
                }
                { mover[\freed] } {
                    if (mover[\exited]) { endPending.value; nil } { this.peaksMoverSlowPollStep }
                }
                { result == \inaccessible } { this.peaksMoverSlowPollStep }
                { mover[\exited] } {
                    // A killed shell can leave its mv child alive. On an
                    // ambiguous failure, retain the credit until revocation
                    // or the child's successful rename is observable. A part
                    // the unlink cannot remove (blocked: its line too long for
                    // systemCmd, the unlink refused, or no plain file or not
                    // inspectable) is watched for peaksMoverTimeout for the
                    // child's rename, then the part goes unless the folder
                    // refuses (File.delete has no line limit, and the result no
                    // longer hangs on telling a removal from a rename: no
                    // sweep reaches a part beside its destination, #2116) and
                    // the save fails (#2103); a surviving child may still
                    // rename it in between, after the watch
                    if (failedFallback and: { delivered.not }) {
                        var outcome = if (blockedAt.isNil) { this.unlinkMoverPart(partPath) } {
                            if (try { File.type(partPath) } == \not_found) { \gone } { \blocked }
                        };
                        if (outcome == \blocked) {
                            blockedAt = blockedAt ? Main.elapsedTime;
                            if ((Main.elapsedTime - blockedAt) >= this.peaksMoverTimeout) {
                                try { File.delete(partPath) };
                                complete.(false)
                            };
                        } { complete.(outcome == \gone) };
                    };
                    if (finished.not and: { try { File.type(partPath) } == \not_found }) { complete.(true) };
                    if (delivered) { endPending.value; nil } { bySubprocess.value; this.peaksMoverSlowPollStep }
                }
                { result == \malformed } { this.peaksMoverSlowPollStep }
                { finished } { this.peaksMoverSlowPollStep }  // renamed by subprocess: waiting for the acknowledgment
                { (Main.elapsedTime - started) >= this.peaksMoverTimeout } {
                    if (this.peaksMoverGone(mover)) { mover[\alive] = false };
                    bySubprocess.value;
                    this.peaksMoverSlowPollStep
                }
                { this.peaksMoverPollStep }
            });
        } {
            bySubprocess.value;
        };
    }

    // The subprocess reports only its own rename. Its caller also owns
    // the FIFO result and resolves competing carriers against their source.
    renameBySubprocess { arg partPath, path, finish;
        (this.moverCommand ++ " " ++ partPath.shellQuote ++ " " ++ path.shellQuote).unixCmd({ arg exitCode;
            finish.(exitCode == 0)
        }, false);
    }

    // What a slot's peaks file of `frames` would hold, but its generation:
    // the frames and rate lines, then the values as the file writes them
    // (three decimals), from sclang's copy of the overview, at rate (the
    // slot's own unless given). Two files with the same content draw the
    // same waveform
    peaksContent { arg index, frames, rate;
        var peaks = areaState[\waveform][\peaks][index].asArray.collect({ arg value; this.peakText(value, true) });
        ^["frames %\nrate %\n".format(frames.asInteger, (rate ? bufferSampleRates[index]).round.asInteger), "peaks " ++ peaks.join(" ")]
    }

    // true when the slot's peaks file is there and holds what one of
    // `frames` written now would (peaksContent): a loop recording's
    // refresh then writes nothing (#523)
    peaksUnchanged { arg index, frames;
        var written = areaState[\waveform][\written][index];
        ^written.notNil and: { written == this.peaksContent(index, frames) } and: { File.exists(this.peaksPath(index).standardizePath) }
    }

    // The peaks file's text (content: peaksContent), written to path; false
    // when it cannot be
    writePeaksFile { arg index, content, generation, path;
        var text = "strata-peaks 1\nslot %\n".format(index + 1) ++ content[0] ++ "generation %\n".format(generation)
            ++ content[1] ++ "\n";
        var file;
        try { File.mkdir(path.dirname) };
        ^try {
            file = File.new(path, "w");
            if (file.isOpen) { file.write(text); file.close; true } { false }
        } { false }
    }

    // Read a slot's peak buffer (one /b_getn of 64 floats) into sclang: its
    // first usedBins bins spread over waveformPoints, each new bin the
    // largest of the bins it covers, then run action. A spread (usedBins
    // under waveformPoints) also goes back into the peak buffer, so sclang
    // and the buffer keep one overview. A reply that arrives after something
    // changed the slot stores nothing (it belongs to audio the slot no
    // longer holds), and action runs either way. The read is bounded
    // (bufferValues, #1352): a give-up stores nothing, and action runs with
    // the overview sclang holds.
    readSlotPeaks { arg index, usedBins, action;
        var points = this.waveformPoints, change = slotChanges[index], used = usedBins.clip(1, points);
        this.bufferValues("buffer %'s overview".format(index + 1), "keeping the one it has",
            this.slotPeakBuffer(index), points, { arg values;
            if (values.notNil and: { slotChanges[index] == change }) {
                if (used < points) {
                    this.storeSlotPeaks(index, this.spreadPeaks(values, used));
                } {
                    areaState[\waveform][\peaks][index] = this.spreadPeaks(values, used);
                };
            };
            action.value;
        });
    }

    // The first usedBins of values spread over waveformPoints bins. Integers
    // throughout, so a bin edge never lands a rounding away from its place.
    spreadPeaks { arg values, usedBins;
        var points = this.waveformPoints, spread = FloatArray.newClear(points);
        points.do({ arg bin;
            var from = (bin * usedBins) div: points;
            var to = (((bin + 1) * usedBins) + points - 1) div: points;  // the first old bin past the new one
            var largest = 0;
            (to - from).do({ arg offset; largest = largest.max(values[from + offset]) });
            spread[bin] = largest;
        });
        ^spread
    }

    // The slot's overview of oldFrames put on a longer length of newFrames
    // (a playable recording that extends the slot, #313): read from the
    // peak buffer (a record synth canceled since the last read may have
    // written it), each new bin the largest of the old bins it covers,
    // zeros past the old audio, stored in sclang and the peak buffer; then
    // action, with the overview as it was (a FloatArray, which
    // storeSlotPeaks puts back). A reply that arrives after something
    // changed the slot stores nothing. The read is bounded (bufferValues,
    // #1352): a give-up puts sclang's own copy of the overview on the new
    // length instead, stored the same way (#1370: left as it was, the old
    // overview went out stretched over the new length, #313), and action
    // gets that copy as the overview as it was.
    shrinkSlotPeaks { arg index, oldFrames, newFrames, action;
        var points = this.waveformPoints, change = slotChanges[index];
        this.bufferValues("buffer %'s overview".format(index + 1), "putting the one it has on the new length",
            this.slotPeakBuffer(index), points, { arg values;
            var before = FloatArray.newFrom(values ?? { areaState[\waveform][\peaks][index] });
            if (slotChanges[index] == change) {
                this.storeSlotPeaks(index, this.shrunkPeaks(before, oldFrames, newFrames))
            };
            action.value(before);
        });
    }

    // values (waveformPoints bins over oldFrames) as bins over newFrames
    // (longer). Integers throughout, as spreadPeaks: new bin b covers the
    // old bins from floor(b * newFrames / oldFrames) up to, not including,
    // ceil((b + 1) * newFrames / oldFrames), and is 0 when the first of
    // them is past the last (the largest product, 65 x 14.4 million frames,
    // is under 2^31)
    shrunkPeaks { arg values, oldFrames, newFrames;
        var points = this.waveformPoints, shrunk = FloatArray.newClear(points);
        points.do({ arg bin;
            var from = (bin * newFrames) div: oldFrames;
            var to = ((((bin + 1) * newFrames) + oldFrames - 1) div: oldFrames).min(points);
            var largest = 0;
            if (from < points) { (to - from).do({ arg offset; largest = largest.max(values[from + offset]) }) };
            shrunk[bin] = largest;
        });
        ^shrunk
    }

    // Forget a slot's peaks: zeros, in sclang and the peak buffer. No file:
    // Lua draws nothing for an empty slot.
    clearSlotPeaks { arg index;
        areaState[\waveform][\peaks][index] = FloatArray.newClear(this.waveformPoints);
        this.slotPeakBuffer(index).zero;
    }
}
