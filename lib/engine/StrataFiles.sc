// StrataFiles.sc
// The files area: checking a file decodes before a load, writing a slot
// to a WAV (saveBuffer, its bufferSaveResult poll, and the scratch takes)
// and deleting what an interrupted write left. See docs/notes/engine/files.md.

+ Engine_Strata {
    // The files area (order 50)
    strataAreaFiles {
        ^(
            order: 50,
            // per slot, the saveBuffer commands received (bufferSaves), the
            // renames under way (pathRenames); then the files a write
            // interrupted by a crash or power cut left
            allocState: {
                areaState[\files][\saves] = Array.fill(numBuffers, 0);
                areaState[\files][\saveResults] = Array.fill(numBuffers, { Array.newClear(4) });
                // the chunks fileDecodes has read since alloc (the check counts them)
                areaState[\files][\decodeChunks] = 0;
                // the long writes whose temporaries a child removed (removeLongTemps, #1828)
                areaState[\files][\tempRemovals] = 0;
                areaState[\files][\renames] = Dictionary.new;
                areaState[\files][\wavTag] = File.use("/dev/urandom", "rb", { arg entropy;
                    Array.fill(4, { entropy.getInt32.asHexString }).join
                });
                // the memory folder (#1404), before the stale sweep that covers it
                this.areaCall(\startMemoryScratch);
                this.areaCall(\deleteStaleParts)
            },
            addCommands: { this.areaCall(\addFileCommands) },
            // in stop, which runs without a yield: free reads the server's
            // replies between areas (#1387), and a save's reply read there
            // must find the writes retired; and again in free (a second
            // retire finds nothing left), for an alloc that raises before
            // this area's start, whose rollback runs no stop here
            stop: { this.areaCall(\retireWavWrites) },
            free: { this.areaCall(\retireWavWrites); this.areaCall(\freeMemoryScratch) }
        )
    }

    addFileCommands {
        // msg: slot index, path of the stereo 16-bit WAV to write, start and
        // length (fractions of the valid region; 0 and 1 write all of it)
        this.addCommand(\saveBuffer, "isff", { arg msg;
            this.areaCall(\saveSlot, msg[1], msg[2].asString, msg[3], msg[4]);
        });

        // Lua carries its own number and session atomically with the audio
        // request. Direct saveBuffer callers keep their original interface.
        this.addCommand(\saveBufferRequest, "isffis", { arg msg;
            this.areaCall(\saveSlot, msg[1], msg[2].asString, msg[3], msg[4], msg[5], msg[6].asString);
        });
        this.addCommand(\bindSaveResults, "s", { arg msg;
            this.areaCall(\bindSaveResults, msg[1].asString);
        });
        this.addCommand(\requestSaveResult, "ii", { arg msg;
            this.areaCall(\publishSaveResult, msg[1], msg[2]);
        });

        // How a save ended: one message per saveBuffer whose write ends,
        // written or failed (bufferSaveResultValue: the slot, that slot's save
        // number and failed), so Lua confirms a save only once its file is in
        // place and a late report never speaks for a newer save. A superseded
        // tagged request reports failure; a legacy save abandons silently.
        // A value request resends the last report (Lua ignores a repeat).
        areaState[\files][\saveResultPoll] = this.addPoll(\bufferSaveResult, {
            this.bufferSaveResultPoll.value ? 0.0
        }, false);
    }

    bufferSaveResultPoll { ^areaState[\files][\saveResultPoll] }

    // The memory folder (#1404). A load's snapshot and a save's or an onset
    // pass's temporary float files live seconds, and a long one on norns' SD
    // card passes the kernel's dirty-memory threshold (52.6 MB on a Pi 4's
    // 32-bit kernel; 115 MB for a 300 s load's snapshot): the card starts
    // writing it out, and sclang's delete of it then waits in the kernel for
    // the pages in flight (0.6-0.8 s at a 300 s load, up to 1.5 s when a
    // first load's decode reads queue behind the write-out). On tmpfs nothing
    // is written out, so such a file is staged in a folder of the engine's
    // own there, <memoryScratchRoot>/strata-<uid>/, while it has room, and
    // where it went before otherwise (a snapshot in scratchDir, the float
    // files in Platform.defaultTempDir). Whether the folder is this user's
    // own and how much room it has is asked once, at the engine's start, of
    // an asynchronous shell (measureMemoryScratch); a claim reads MemAvailable, checks the
    // folder and, near the RAM limit, measures its live files (#1422).
    // areaState[\files][\memory]: root, candidate (the folder's path),
    // folder (the path with a trailing slash once the shell found it this
    // user's own, else nil), room and held (bytes, Floats: the room the
    // last measurement found and what live files hold of it), measures (the
    // shell's runs) and measured (the last one answered), swept, short (a
    // temporary file there came out missing or short: every file stages on
    // storage until a fresh measurement finds room, #1827) and retryAt
    memoryScratchRoot { ^areaState[\files][\memoryRoot] ? "/dev/shm" }

    // Left free on the memory file system for others (JACK's segments, Lua's
    // save receipts)
    memoryScratchReserveBytes { ^16777216.0 }

    // How long the start waits for the shell's answer (s); a later answer
    // still takes effect, and loads stage on storage until it comes
    memoryScratchWait { ^1 }

    // After a temporary file in the memory folder came out missing or short
    // (memoryScratchShort), the least time before a claim asks the shell to
    // measure the folder again (s); every file stages on storage meanwhile
    memoryScratchRetrySeconds { ^60 }

    // The folder while it is this user's own (a trailing slash), else nil
    memoryScratchFolder { ^areaState[\files][\memory] !? { arg memory; memory[\folder] } }

    // The effective uid, from /proc/self/status (no shell); nil without one
    processUid {
        ^try {
            File.use("/proc/self/status", "r", { arg file;
                var line, uid;
                while { uid.isNil and: { (line = file.getLine(256)).notNil } } {
                    if (line.beginsWith("Uid:")) {
                        uid = line.drop(4).split($\t).collect(_.stripWhiteSpace).reject(_.isEmpty)[1];
                        if (uid.isNil or: { uid.every(_.isDecDigit).not }) { uid = false };
                    };
                };
                if (uid == false) { nil } { uid }
            })
        } { nil }
    }

    // At alloc (and again when the check points memoryRoot elsewhere): the
    // folder is <root>/strata-<uid>, used only once the shell has found it
    // a directory of this user's own (measureMemoryScratch)
    startMemoryScratch {
        var memory = areaState[\files][\memory] ?? {
            (held: 0.0, measures: 0, claims: Dictionary.new, writes: 0, orphans: List.new(this.tempWriteLimit),
                instance: instanceTag, tag: areaState[\files][\wavTag], retired: false)
        };
        var uid = this.processUid, root = this.memoryScratchRoot.asString.withoutTrailingSlash;
        if (scratchWork.isNil) { scratchWork = (owners: Dictionary.new, reaping: false) };
        scratchWork[\owners][instanceTag] = memory;
        areaState[\files][\memory] = memory;
        memory[\root] = root;
        memory[\folder] = nil;
        memory[\room] = 0.0;
        memory[\swept] = false;
        memory[\short] = false;
        memory[\retryAt] = nil;
        memory[\candidate] = if (uid.notNil and: { root.beginsWith("/") } and: { root.size > 1 }) { root +/+ ("strata-" ++ uid) };
        this.measureMemoryScratch(true);
    }

    // The one shell (unixCmd: asynchronous, never a blocking systemCmd) that
    // decides whether the folder is used: the root a directory that is
    // sticky (/dev/shm, so no other user can rename or replace an entry of
    // ours) or this user's; at the folder's name nothing but a directory of
    // this user's, decided by one lstat (stat without -L: owner and type
    // together, so a symlink, a file or another user's folder put there is
    // refused and left alone; one missing is made 0700), the same lstat
    // again after the chmod (mode 700 too: under a sticky root no other user
    // can swap the entry between the two); on tmpfs; an empty marker of a
    // name only this engine knows (its random wavTag: memoryScratchClaim
    // finds a folder another user made after ours vanished has none); and
    // the room it has (df), written to a file of its own in the folder for
    // finishMemoryMeasure. wait: in a routine (alloc), wait for the answer
    // up to memoryScratchWait
    measureMemoryScratch { arg wait = false;
        var memory = areaState[\files][\memory], folder = memory !? { memory[\candidate] }, number, roomPath, markerPath, started, answered = false;
        var script = "umask 077; r=$0; d=$1; o=$2; m=$3; u=$(id -u); "
            ++ "[ -d \"$r\" ] && { [ -k \"$r\" ] || [ -O \"$r\" ]; } || exit 2; "
            ++ "[ -e \"$d\" ] || [ -L \"$d\" ] || mkdir -m 700 -- \"$d\" 2>/dev/null; "
            ++ "[ \"$(stat -c %u:%F -- \"$d\" 2>/dev/null)\" = \"$u:directory\" ] || exit 4; "
            ++ "chmod 700 -- \"$d\" || exit 5; "
            ++ "[ \"$(stat -c %u:%F:%a -- \"$d\" 2>/dev/null)\" = \"$u:directory:700\" ] || exit 4; "
            ++ "[ \"$(stat -f -c %T -- \"$d\" 2>/dev/null)\" = tmpfs ] || exit 6; "
            ++ ": > \"$m\" || exit 8; "
            ++ "df -Pk -- \"$d\" 2>/dev/null | { read -r _ && read -r _ _ _ a _ && echo \"$a\"; } > \"$o\" || exit 7";
        if (folder.isNil) { ^this };
        memory[\measures] = memory[\measures] + 1;
        number = memory[\measures];
        roomPath = folder +/+ "strata-room-%-%-%.part".format(thisProcess.pid, instanceTag, number);
        markerPath = folder +/+ "strata-mark-%-%-%".format(thisProcess.pid, areaState[\files][\wavTag], number);
        ("exec sh -c " ++ script.shellQuote ++ " " ++ memory[\root].shellQuote ++ " " ++ folder.shellQuote ++ " "
            ++ roomPath.shellQuote ++ " " ++ markerPath.shellQuote).unixCmd({ arg code;
            answered = true;
            this.areaCall(\finishMemoryMeasure, number, code, roomPath, markerPath);
        }, false);
        if (wait and: { thisThread.isKindOf(Routine) }) {
            started = Main.elapsedTime;
            while { answered.not and: { (Main.elapsedTime - started) < this.memoryScratchWait } } { 0.002.wait };
        };
    }

    // The shell's answer: the folder's room is what its file system has
    // free less memoryScratchReserveBytes. Prior claims still count against that
    // room (RAM is capped at each claim instead: memoryScratchClaim). A refused
    // folder gives none (every file stages on storage). A later measure's
    // answer wins. The first answer that finds the folder sweeps it of what
    // a crash left (deleteStaleParts' rules). An answer that finds room
    // ends a short folder's storage fallback (memoryScratchShort, #1827);
    // one that finds none leaves it, so a later claim asks again
    finishMemoryMeasure { arg number, code, roomPath, markerPath;
        var memory = areaState[\files][\memory], text, kb, room;
        if (code == 0) { text = try { File.use(roomPath, "r", { arg file; file.getLine(64) }) } };
        try { File.delete(roomPath) };
        if ((number != memory[\measures]) or: { memory[\retired] }) { markerPath !? { try { File.delete(markerPath) } }; ^this };
        memory[\measured] = number;
        text = (text ? "").stripWhiteSpace;
        if (text.notEmpty and: { text.every(_.isDecDigit) }) { kb = text.asFloat };
        if (kb.isNil) {
            memory[\folder] = nil;
            memory[\room] = 0.0;
            if (code == 4) {
                postln("strata: " ++ memory[\candidate] ++ " is not a folder of this user's own; load snapshots and temporary files stay on storage");
            };
            ^this
        };
        room = (kb * 1024) - this.memoryScratchReserveBytes;
        memory[\room] = room.max(0);
        if (memory[\room] > 0) { memory[\short] = false };
        memory[\folder] = memory[\candidate].withTrailingSlash;
        memory[\marker] !? { arg old; if (old != markerPath) { try { File.delete(old) } } };
        memory[\marker] = markerPath;
        // the first sweep globs the folder (pathMatch follows a symlink):
        // an lstat first, so it never sweeps what replaced the folder since
        if (memory[\swept].not and: { try { File.type(memory[\candidate]) } == \directory }) {
            memory[\swept] = true;
            this.deleteStaleFiles(this.memoryStalePatterns);
        };
    }

    // Room for a file of `bytes` in the memory folder: the folder (and the
    // bytes counted held) when it is there, a directory (an lstat: logind
    // removes a user's /dev/shm files at the end of the user's last login
    // session on a norns that does not linger), the bytes fit the room the
    // start measured, and all the folder would then hold is at most half of
    // what RAM has without it: MemAvailable read now (a procfs file, no
    // shell) plus the sample files already written. An unwritten reservation
    // does not occupy a tmpfs page yet and earns no credit (#1422). Read at each claim, never once at the
    // start, when scsynth may still be zeroing the slots alloc just asked
    // for (922 MB at 300 s), so a restore of eight long files at the high
    // tier's edge never takes the RAM the slots leave. Else nil, and the
    // file stages where it did before #1404
    // The folder is still the one the shell accepted while it is a directory
    // and holds the shell's marker (a name only this engine knows, in a
    // folder only this user can list: one another user made after ours
    // vanished has none); else the folder is lost (memoryScratchLost) and
    // the file stages on storage while the shell is asked again. A give-up's
    // temporaries the server has written since are deleted first
    // (reapMemoryOrphans). After a temporary file there came out missing or
    // short (memoryScratchShort, #1827) every claim stages on storage, and
    // one past retryAt asks the shell to measure the folder again, whose
    // answer takes it back when it finds room (finishMemoryMeasure)
    memoryScratchClaim { arg bytes;
        var memory = areaState[\files][\memory], folder = memory !? { memory[\folder] }, available, needed, written, requested;
        this.reapMemoryOrphans;
        if (memory.notNil and: { memory[\short] == true }) {
            if (Main.elapsedTime >= (memory[\retryAt] ? 0)) {
                memory[\retryAt] = Main.elapsedTime + this.memoryScratchRetrySeconds;
                this.areaCall(\measureMemoryScratch);
            };
            ^nil
        };
        if (folder.isNil) { ^nil };
        requested = bytes + scratchWork[\owners].sum({ arg owner; owner[\held] });
        if (requested > memory[\room]) { ^nil };
        if ((try { File.type(folder.withoutTrailingSlash) } != \directory)
            or: { memory[\marker].isNil } or: { try { File.exists(memory[\marker]) } != true }) {
            this.memoryScratchLost;
            ^nil
        };
        available = this.readMemAvailableKB;
        if (available.notNil) {
            needed = (requested * 2) - (available * 1024.0);
            if (needed > 0) {
                written = this.memoryScratchWritten(needed);
                if (written < needed) { ^nil };
                // scsynth may have grown a file since the first sample.
                // Only add its observed size to a subsequent RAM reading.
                available = this.readMemAvailableKB;
                if (available.isNil or: { (requested * 2) > ((available * 1024.0) + written) }) { ^nil };
            };
        };
        memory[\held] = memory[\held] + bytes;
        ^folder
    }

    // Only a borderline admission needs file sizes. At most numBuffers
    // snapshots and tempWriteLimit server pairs are probed even across multiple
    // live engines; further files earn no credit for this admission. Count only the
    // bytes currently in each claim's files, up to its reservation. Stop as
    // soon as enough are accounted for; missing and unreadable files earn 0.
    memoryScratchWritten { arg needed;
        var total = 0.0, remaining = (3 * numBuffers) + (2 * this.tempWriteLimit);
        scratchWork[\owners].do({ arg owner;
            owner[\claims].do({ arg claim;
                var onDisk = 0.0;
                claim[1].do({ arg path;
                    if (remaining == 0) { ^total + onDisk.min(claim[0]) };
                    remaining = remaining - 1;
                    onDisk = onDisk + (try { File.fileSize(path) } ? 0).max(0);
                });
                total = total + onDisk.min(claim[0]);
                if (total >= needed) { ^total };
            });
        });
        ^total
    }

    rememberMemoryFiles { arg key, bytes, paths;
        areaState[\files][\memory][\claims][key] = [bytes, paths];
    }

    // The folder vanished or is no longer the one the shell accepted
    // (logind's RemoveIPC removes a user's /dev/shm files when the user's
    // last login session ends on a norns that does not linger): switched off
    // at once, every file stages on storage, and the start's shell is asked
    // again (asynchronous: it makes the folder anew when it can, and its
    // answer switches it back on). Live claims stay held until their files
    // are gone
    memoryScratchLost {
        var memory = areaState[\files][\memory];
        if (memory.isNil or: { memory[\folder].isNil }) { ^this };
        postln("strata: the memory folder " ++ memory[\folder] ++ " is gone or not the one accepted; staging on storage while it is checked again");
        memory[\folder] = nil;
        memory[\room] = 0.0;
        this.areaCall(\measureMemoryScratch);
    }

    // Enough for a full set of saves and one analysis per slot while that
    // many preceding writes still await cleanup (#1422). An accepted write
    // owns a credit before either /b_write, through cleanup or its give-up.
    tempWriteLimit { ^2 * (this.wavWorkLimit + numBuffers) }

    tempWritesInUse {
        ^scratchWork[\owners].sum({ arg owner; owner[\writes] + owner[\orphans].size })
    }

    reserveTempWrite {
        var memory = areaState[\files][\memory];
        if (this.tempWritesInUse >= this.tempWriteLimit) {
            this.reapMemoryOrphans;
            if (this.tempWritesInUse >= this.tempWriteLimit) { ^false };
        };
        memory[\writes] = memory[\writes] + 1;
        ^true
    }

    releaseTempWrite {
        var memory = areaState[\files][\memory];
        memory[\writes] = memory[\writes] - 1;
        this.forgetRetiredScratch(memory);
    }

    forgetRetiredScratch { arg owner;
        if (owner[\retired] and: { owner[\writes] == 0 } and: { owner[\orphans].isEmpty }) {
            scratchWork[\owners].removeAt(owner[\instance])
        };
    }

    // A server write may still be queued, or open and growing even after
    // unlink. Transfer its credit to the same owner across script reloads.
    memoryScratchOrphan { arg paths, bytes, confirmed = false, claim;
        var memory = areaState[\files][\memory];
        memory[\orphans].add((paths: paths, bytes: bytes, claim: claim ? paths[0],
            confirmed: confirmed, since: Main.elapsedTime, server: context.server));
        this.releaseTempWrite;
        this.areaCall(\scheduleOrphanCleanup);
    }

    // Paths still owed after one cleanup attempt. An answered fence rules
    // out later writes, so each confirmed path drops out once it is gone.
    remainingTempFiles { arg paths;
        ^paths.reject({ arg path;
            try { (File.type(path) == \not_found) or: { File.delete(path) } } == true
        })
    }

    // Whether a write's temporaries go to a child (removeLongTemps): its
    // server writes confirmed (synced) and longer than a standard slot
    // (frames at rate: a long save, scratch take or analysis, #1828). A
    // standard slot's, and an unconfirmed write's (which still needs its
    // fence), are settled in the call (finishTempWrite)
    longTempWrite { arg synced, frames, rate;
        ^(synced == true) and: { frames > (this.standardBufferSeconds * rate) }
    }

    // A long write's two confirmed temporaries removed in a child rm, never
    // on sclang's thread: unlinking two 57.6 MB files can hold it 9-11 ms on
    // a Pi 4 (#1682, #1828). The child's end settles them (finishTempWrite):
    // the write's credit and RAM claim stay held until both names are gone,
    // and a failed unlink takes the residual-file path. tempRemovals counts
    // the children, for the check
    removeLongTemps { arg paths, bytes;
        var pid, finished = false, settle = {
            if (finished.not) {
                finished = true;
                this.finishTempWrite(paths, bytes, true);
            };
        };
        areaState[\files][\tempRemovals] = (areaState[\files][\tempRemovals] ? 0) + 1;
        pid = try {
            ("exec rm -f -- " ++ paths.collect({ arg path; path.shellQuote }).join(" ")).unixCmd(settle, false)
        };
        if (pid.isNumber.not or: { pid <= 0 }) { settle.value };
    }

    finishTempWrite { arg paths, bytes, synced;
        var remaining = this.remainingTempFiles(paths);
        if (synced == true) {
            if (remaining.isEmpty) {
                if (bytes > 0) { this.memoryScratchRelease(bytes, paths[0]) };
                this.releaseTempWrite;
            } {
                this.memoryScratchOrphan(remaining, bytes, true, paths[0]);
            };
        } {
            // A queued write may still create either name after unlink.
            this.memoryScratchOrphan(paths, bytes);
        };
    }

    // No OSC polling. One timer per sclang collects late files even after
    // teardown and even when no more commands arrive.
    scheduleOrphanCleanup {
        if (scratchWork[\reaping]) { ^this };
        scratchWork[\reaping] = true;
        SystemClock.sched(1, {
            this.reapMemoryOrphans;
            if (scratchWork[\owners].any({ arg owner; owner[\orphans].notEmpty })) { 1 } {
                scratchWork[\reaping] = false; nil
            }
        });
    }

    // Only the writes already pending before this server's next /sync can
    // be confirmed when that fence returns. A late timeout never confirms.
    pendingTempWrites {
        var pending;
        if (scratchWork[\reaping].not) { ^nil };
        scratchWork[\owners].do({ arg owner;
            owner[\orphans].do({ arg orphan;
                if (orphan[\server] === context.server) {
                    if (pending.isNil) { pending = List.new(this.tempWriteLimit) };
                    pending.add(orphan);
                };
            });
        });
        ^pending
    }

    confirmTempWrites { arg pending;
        if (pending.notNil) {
            pending.do({ arg orphan; orphan[\confirmed] = true });
            this.reapMemoryOrphans;
        };
    }

    // Unlink whatever is present, but retain the charge until a later
    // server fence confirms completion or stalePartAge elapses. Failed
    // unlinks remain charged and retryable even past that deadline.
    reapMemoryOrphans {
        if (scratchWork.isNil) { ^this };
        scratchWork[\owners].values.do({ arg owner;
            owner[\orphans].copy.do({ arg orphan;
                var remaining = this.remainingTempFiles(orphan[\paths]);
                if (orphan[\confirmed]) { orphan[\paths] = remaining };
                if (remaining.isEmpty and: { (orphan[\confirmed] == true) or: { (Main.elapsedTime - orphan[\since]) >= stalePartAge } }) {
                    owner[\orphans].remove(orphan);
                    if (orphan[\bytes] > 0) { this.memoryScratchRelease(orphan[\bytes], orphan[\claim], owner) };
                };
            });
            this.forgetRetiredScratch(owner);
        });
    }

    freeMemoryScratch {
        var memory = areaState[\files][\memory];
        if (memory.notNil) {
            memory[\retired] = true;
            memory[\marker] !? { arg marker; try { File.delete(marker) } };
            this.reapMemoryOrphans;
        };
    }

    // A claim's files are gone: its bytes are free again
    memoryScratchRelease { arg bytes, key, owner;
        var memory = owner ? areaState[\files][\memory];
        if (memory.notNil) {
            key !? { memory[\claims].removeAt(key) };
            memory[\held] = (memory[\held] - bytes).max(0);
        };
    }

    // A file in the memory folder came out missing or short, or could not
    // be made: the memory file system has less room than measured (another
    // program filled it after the start). Every later file stages on
    // storage, whatever is held or released, until a claim past retryAt has
    // the shell measure the folder again and its answer finds room
    // (memoryScratchClaim, finishMemoryMeasure, #1827); before, the room came
    // back once nothing was held, and every later save and analysis failed
    // there again. The file itself fails its load, save or analysis as on
    // storage
    memoryScratchShort {
        var memory = areaState[\files][\memory];
        if (memory.notNil and: { memory[\folder].notNil }) {
            if (memory[\short] != true) {
                postln("strata: the memory folder " ++ memory[\folder] ++ " has less room than measured; staging on storage until it is measured again");
            };
            memory[\short] = true;
            memory[\retryAt] = Main.elapsedTime + this.memoryScratchRetrySeconds;
        };
    }

    // Whether a save's or an onset pass's temporary float files, all in the
    // memory folder, came out missing (the server could not create one: a
    // file system with no room or inodes left) or short (an empty or partial
    // header, or fewer than `frames` frames): then the folder is short
    // (memoryScratchShort). Something else at a name (a directory) tells
    // nothing of its room. Files elsewhere are never asked about
    memoryTempFilesShort { arg paths, frames;
        var folder = this.memoryScratchFolder, short;
        if (folder.isNil or: { paths.every({ arg path; path.beginsWith(folder) }).not }) { ^false };
        short = paths.any({ arg path;
            var type = try { File.type(path) };
            (type == \not_found) or: { (type == \regular) and: {
                (SoundFile.openRead(path) !? { arg file; var count = file.numFrames; file.close; count } ? -1) < frames } }
        });
        if (short) { this.memoryScratchShort };
        ^short
    }

    // The bytes a save's or an onset pass's two temporary float files of
    // `frames` take (a header each, rounded up)
    tempFloatBytes { arg frames; ^(frames.asFloat * 8) + 16384 }

    // Where a crash's leftovers in the memory folder are swept (only
    // Strata's names: its snapshots, the shell's room files, the float files)
    memoryStalePatterns {
        ^this.memoryScratchFolder !? { arg folder; [folder +/+ "strata-*.part", folder +/+ "strata-buf*-*.wav", folder +/+ "strata-mark-*-*-*"] } ? []
    }

    // Per slot: the save commands received, counted from 1 (this
    // includes both Lua requests and direct callers), named in bufferSaveResult
    bufferSaves { ^areaState[\files][\saves] }

    // Per path: the active WAV publication, or the count of an onsets rename.
    pathRenames { ^areaState[\files][\renames] }

    // Separate sclang-wide budgets for preparations, queued WAV mover
    // requests and fallback children. Retired engines use credits until done.
    wavWorkLimit { ^16 }
    reserveWavFallback {
        if (wavFallbacks >= this.wavWorkLimit) { ^false };
        wavFallbacks = wavFallbacks + 1;
        ^true
    }
    releaseWavFallback { wavFallbacks = wavFallbacks - 1 }

    wavPartToken { arg generation;
        ^instanceTag.asString ++ "-" ++ generation ++ "-" ++ areaState[\files][\wavTag]
    }

    // Only the token is stored, never a caller-supplied path. A directory
    // distinct from the output files keeps ordinary WAV names available.
    wavReceipt { arg path; ^path.dirname +/+ ".strata-wav-writers" +/+ path.basename }

    // Save destinations may be arbitrary paths. Reserve the actual engine
    // filename grammars, including result markers and server staging WAVs.
    wavPrivatePath { arg path;
        var temp;
        if ("^strata-save-[A-Za-z0-9]{24}$".matchRegexp(path.basename)
            and: { File.realpath(path.dirname) == this.saveReceiptRoot }) { ^true };
        if (path.toLower.split($/).includesEqual(".strata-wav-writers")) { ^true };
        if ("(\\.[0-9]+-[0-9]+(-[0-9A-F]{32})?(\\.(ack|fail))?|(^|/)strata-peaks-mover\\.[0-9]+)\\.part(/|$)".matchRegexp(path)) { ^true };
        // the system temp dir and the memory folder (#1404) hold them
        ^[Platform.defaultTempDir, this.memoryScratchFolder].any({ arg dir;
            temp = dir !? { try { File.realpath(dir) } } !? { arg real; real.withTrailingSlash };
            temp.notNil and: { path.beginsWith(temp) } and: {
                // (the pid since #1404's review; names before it had none)
                "^strata-buf[0-9]+-([0-9]+-)?[0-9]+-(onsets[0-9]+|[0-9]+(-[0-9A-F]{32})?)-[LR]\\.wav(/|$)".matchRegexp(path.drop(temp.size))
            }
        })
    }

    // Walk before mkdir: a missing directory followed by .. may lead
    // back to an existing symlink, including one into the server temp dir.
    wavParent { arg dir;
        var resolved = "/", kind;
        dir.absolutePath.split($/).do({ arg name;
            if (name == "..") { resolved = resolved.dirname } {
                if (name.notEmpty and: { name != "." }) {
                    resolved = resolved +/+ name;
                    kind = File.type(resolved);
                    if (kind == \symlink) {
                        resolved = File.realpath(resolved);
                        if (resolved.isNil) { ^nil };
                        kind = File.type(resolved);
                    };
                    if ((kind != \directory) and: { kind != \not_found }) { ^nil };
                    if (this.wavPrivatePath(resolved)) { ^nil };
                };
            };
        });
        if (File.type(resolved) == \not_found) { File.mkdir(resolved) };
        ^File.realpath(resolved)
    }

    wavReceiptToken { arg receipt;
        ^File.use(receipt, "r", { arg file;
            var length = file.length, token;
            if (length > 0 and: { length < 128 }) { token = file.getLine(128) };
            if (token.notNil and: { token.size == length } and: {
                "^[0-9]+-[0-9]+-[0-9A-F]{32}$".matchRegexp(token)
            }) { token }
        })
    }

    // sclang's systemCmd copies its line into a 1024-byte buffer and cuts it
    // at 1022 characters without an error (prString_System, 3.13 and
    // 3.14.1): a cut line can run another command, such as an unlink of a
    // truncated path (#2095). Every engine systemCmd goes through here: a
    // longer line is refused before a shell sees it, with one console line,
    // and answers nil, which no caller takes for an exit status of 0.
    systemCmdLimit { ^1022 }
    boundedSystemCmd { arg line;
        if (line.size > this.systemCmdLimit) {
            postln("strata: a shell line of % characters refused (systemCmd runs at most %): %".format(
                line.size, this.systemCmdLimit, line.keep(60)));
            ^nil
        };
        ^line.systemCmd
    }

    // Only a successful rename removes a live mover source outside this
    // method. A missing source after a failed unlink means the rename won.
    // An unlink line too long for systemCmd is refused: the part stays, so
    // the replacement is blocked and its save reports failed.
    unlinkMoverPart { arg part;
        var type = try { File.type(part) };
        if (type == \regular and: { this.boundedSystemCmd("unlink " ++ part.shellQuote ++ " 2>/dev/null") == 0 }) { ^\removed };
        if (try { File.type(part) } == \not_found) { ^\gone };
        ^\blocked
    }

    // Exactly one live sclang owns the norns engine. After a crash its OS
    // carriers may still run. The receipt names their only rename source.
    // At most one exceptional fork: unlink(1), unlike SC's File.delete,
    // distinguishes removal from ENOENT when the rename races it. At free,
    // where no result hangs on that, a part the unlink cannot remove
    // (blocked) goes by File.delete, which has no line limit (#2150); one
    // still there (its folder refuses) keeps its receipt, and refuses the
    // next engine's saves to the path while its unlink answers blocked.
    retireWavPublication { arg path;
        var receipt = this.wavReceipt(path), record = this.pathRenames[path], type, token, part, outcome;
        type = File.type(receipt);
        if (type == \not_found) { ^record.isNil };
        if (type != \regular) { ^false };
        token = this.wavReceiptToken(receipt);
        if (token.isNil) { ^false };
        if (record.notNil and: { record[\token] != token }) { ^false };
        part = path ++ "." ++ token ++ ".part";
        outcome = this.unlinkMoverPart(part);
        if ((outcome == \blocked) and: { areaState[\files][\retired] == true }) {
            try { File.delete(part) };
            if (try { File.type(part) } == \not_found) { outcome = \removed };
        };
        if (outcome == \blocked) { ^false };
        if (record.notNil) {
            this.pathRenames.removeAt(path);
            if (areaState[\files][\retired] != true) {
                if (outcome == \gone) { record[\finish].value(true) } { record[\superseded].value };
            };
        };
        ^File.delete(receipt)
    }

    // Install an exclusive receipt before either OS carrier can see the
    // part. An unreadable or unremovable old receipt refuses the new write.
    claimWavPublication { arg path, token, finish;
        var receipt = this.wavReceipt(path), file, record;
        if (File.type(receipt.dirname) == \not_found) { File.mkdir(receipt.dirname) };
        if (File.type(receipt.dirname) != \directory) { ^nil };
        if (this.retireWavPublication(path).not) { ^nil };
        file = File(receipt, "wx");
        if (file.isOpen.not) { ^nil };
        protect { file.write(token) } { file.close };
        if (this.wavReceiptToken(receipt) != token) { File.delete(receipt); ^nil };
        record = (token: token, finish: finish);
        this.pathRenames[path] = record;
        ^record
    }

    finishWavPublication { arg path, record, written;
        if (this.pathRenames[path] === record) {
            var receipt = this.wavReceipt(path), token = try { this.wavReceiptToken(receipt) };
            this.pathRenames.removeAt(path);
            if (token == record[\token]) {
                File.delete(receipt);
                // The parent may still serve a different output.
                File.delete(receipt.dirname);
            };
            if (areaState[\files][\retired] != true) { record[\finish].value(written) };
        };
    }

    // An analysis sidecar has no yielding preparation. Its part uses the
    // same serial as WAVs, including a save aimed at the sidecar itself.
    // A superseded pass has its own completion rule; free suppresses both.
    publishAnalysisPart { arg path, prepare, finish, superseded;
        var part, generation, token, record, preparing;
        if (areaState[\files][\retired] == true) { ^this };
        writeCount = writeCount + 1;
        generation = writeCount;
        token = this.wavPartToken(generation);
        record = try {
            if (File.type(path.dirname) == \not_found) { File.mkdir(path.dirname) };
            path = File.realpath(path.dirname) +/+ path.basename;
            part = path ++ "." ++ token ++ ".part";
            if (prepare.value(part) and: { PathName(path).isFolder.not }) {
                this.claimWavPublication(path, token, finish)
            }
        } { nil };
        if (record.isNil) {
            if (part.notNil) { try { File.delete(part) } };
            finish.value(false);
            ^this
        };
        // A WAV may still be interleaving for this same destination. Losing
        // its generation stops it before it can acquire a carrier.
        preparing = writeGenerations[path];
        if (preparing.notNil and: { preparing < generation }) { writeGenerations.removeAt(path) };
        record[\superseded] = superseded;
        this.renameIntoPlace(part, path, { arg moved;
            this.areaCall(\finishWavPublication, path, record, moved)
        }, true);
    }

    retireWavWrites {
        areaState[\files][\retired] = true;
        areaState[\files][\receipt] !? { arg file; file.close };
        areaState[\files][\receipt] = nil;
        writeGenerations !? { writeGenerations.clear };
        this.pathRenames !? {
            this.pathRenames.keys.asArray.do({ arg path;
                if (this.pathRenames[path].isKindOf(Event)) {
                    try { this.retireWavPublication(path) };
                    // One it cannot retire (a part neither the unlink nor
                    // File.delete removes, or a receipt it cannot read)
                    // keeps its receipt on disk for the next engine.
                    this.pathRenames.removeAt(path);
                    File.delete(this.wavReceipt(path).dirname);
                };
            });
        };
    }

    // One float, as bufferLoadFailed (matron's /poll/value is typed "if"):
    // (save * 2 + failed) * numBuffers + slot index, where save is the slot's
    // save number (counted from 1) and failed is 1 when the engine wrote
    // nothing, 0 when the file is in place. Exact for the first 2^20 saves of
    // a slot (a float32 holds integers exactly up to 2^24).
    bufferSaveResultValue { arg index, save, failed;
        ^((((save * 2) + failed.binaryValue) * numBuffers) + index).asFloat
    }

    // Match the shell's test -d even when /dev/shm or /tmp is a symlink.
    saveReceiptRoot { arg shared = "/dev/shm", fallback = "/tmp";
        var root = File.realpath(shared);
        if (root.notNil and: { File.type(root) == \directory }) { ^root };
        ^File.realpath(fallback)
    }

    // Lua owns this mktemp name and unlinks it once both handles are open.
    // Check the basename, type, entire header and fixed length before writing.
    bindSaveResults { arg token;
        var state = areaState[\files], root, path, header, file, bound = false;
        if (state[\retired] == true) { ^this };
        if (state[\receipt].notNil) {
            if (state[\receiptToken] == token) { this.confirmSaveReceipt };
            ^this
        };
        if (token.size != 24 or: { "^[A-Za-z0-9]{24}$".matchRegexp(token).not }) { ^this };
        root = this.saveReceiptRoot;
        if (root.isNil) { ^this };
        path = root +/+ ("strata-save-" ++ token);
        header = "strata-save-v1 " ++ token;
        if (File.type(path) != \regular) { ^this };
        try {
            file = File(path, "rb+");
            if (file.isOpen and: { file.length == (header.size + 5 + (numBuffers * 4 * 8)) }
                and: { file.getLine == header } and: { file.getInt32 == 0 }) {
                state[\receiptStart] = header.size + 5;
                state[\receipt] = file;
                state[\receiptToken] = token;
                bound = true;
                this.confirmSaveReceipt;
            };
        } { arg error; ("strata: cannot bind save results: " ++ error).postln };
        if (bound.not and: { file.notNil and: { file.isOpen } }) { file.close };
    }

    confirmSaveReceipt {
        var state = areaState[\files], file = state[\receipt];
        try {
            file.seek(state[\receiptStart] - 4);
            file.putInt32(1); file.flush;
            this.bufferSaveResultPoll.update(0.0);
        } { arg error; ("strata: cannot confirm save receipt: " ++ error).postln };
    }

    // A poll is only a hint: matron routes an already posted number through
    // the latest poll registry. The full number twice in this session's
    // preallocated inode also lets Lua reject a short/partial record.
    publishSaveResult { arg index, number;
        var state = areaState[\files], record, encoded, file;
        if (state[\retired] == true or: { this.validBuffer(index).not } or: { number <= 0 }) { ^this };
        record = state[\saveResults][index][(number - 1) % 4];
        if (record.isNil or: { record[0] != number } or: { record[1].isNil }) { ^this };
        file = state[\receipt];
        if (file.notNil) {
            encoded = number * 2 + record[1].binaryValue;
            try {
                file.seek(state[\receiptStart] + (((index * 4) + ((number - 1) % 4)) * 8));
                file.putInt32(encoded); file.putInt32(encoded); file.flush;
            } { arg error; ("strata: cannot publish save result: " ++ error).postln };
        };
        this.bufferSaveResultPoll.update(this.bufferSaveResultValue(index, record[2], record[1]));
    }

    // saveBuffer: count the save and write the slot, reporting how the write
    // ended on bufferSaveResult (a superseded tagged request reports failure)
    saveSlot { arg index, path, start = 0, length = 1, request, token;
        var state = areaState[\files], save, entry, cell, previous;
        if (this.validBuffer(index).not or: { state[\retired] == true }) { ^this };
        if (request.notNil) {
            if (request <= 0 or: { state[\receipt].isNil } or: { state[\receiptToken] != token }) { ^this };
            cell = (request - 1) % 4;
            previous = state[\saveResults][index][cell];
            if (previous.notNil and: { previous[0] >= request }) { ^this };
        };
        save = this.bufferSaves[index] + 1;
        this.bufferSaves[index] = save;
        if (request.notNil) {
            entry = [request, nil, save]; // request, terminal failure flag, legacy report number
            state[\saveResults][index][cell] = entry;
        };
        this.writeSlot(index, path, { arg written;
            if (state[\retired] != true) {
                if (entry.notNil and: { state[\saveResults][index][cell] === entry }) {
                    entry[1] = written.not;
                    this.publishSaveResult(index, request);
                } {
                    this.bufferSaveResultPoll.update(this.bufferSaveResultValue(index, save, written.not));
                };
            };
        }, start, length, request.notNil);
    }


    // true when libsndfile decodes the first `frames` frames of the open
    // file, or all but loadShortfallFrames of them. A damaged compressed file
    // (a corrupt or truncated FLAC) has a sound header but stops decoding
    // early, and the server's read then fills the rest with silence without
    // reporting anything, so loadSlot decodes the frames itself first (16 s
    // of 48 kHz stereo: about 2 ms for a WAV, 9 ms for a FLAC on a desktop;
    // the file is then in the page cache for the server's read). The
    // shortfall allowed is one default FLAC block (4096 frames, 85 ms at
    // 48 kHz), more than an MP3's encoder delay and padding (under 2 x 1152
    // frames), so a header count that overshoots by a codec's padding still
    // loads, while damage before the last block is caught. Each read gets a
    // fresh chunk array: see freshReadArray.
    // yielding: called inside a routine, which yields after every chunk
    // (yieldToCommands), so a long file (a 300 s FLAC takes seconds on a Pi)
    // never holds up the commands meanwhile. keepGoing (nil, or a function
    // answering whether the check is still wanted) is asked after each of
    // those yields: false stops the check there and returns false, so a
    // load that something superseded reads no further (#375).
    // peaks (a FloatArray of waveformPoints, or nil): filled with the
    // largest absolute sample of each bin across the played channels, clipped to 1.
    // The reads are bin-aligned: at most loadCheckFrames, ending at the next
    // bin boundary, so no chunk spans two bins. A bin's peak is Signal's
    // peak, a C primitive: no array and no sclang function per sample
    // (maxItem and minItem call a function for every sample, #131).
    fileDecodes { arg file, frames, yielding = false, peaks, keepGoing, snapshot;
        var channels = file.numChannels, done = 0, bin = 0, binEnd, wanted, chunk, decoded;
        peaks = peaks ?? { FloatArray.newClear(this.waveformPoints) };
        while { done < frames } {
            // a file shorter than the bins leaves some of them empty: skipped, never read
            binEnd = this.peakBinEnd(bin, frames);
            while { binEnd <= done } { bin = bin + 1; binEnd = this.peakBinEnd(bin, frames) };
            wanted = loadCheckFrames.min(binEnd - done);
            chunk = this.freshReadArray(wanted * channels);
            file.readData(chunk);  // shrinks chunk to the samples decoded
            // counted for the check: a superseded check stops at its next chunk (#375)
            areaState[\files][\decodeChunks] = (areaState[\files][\decodeChunks] ? 0) + 1;
            decoded = chunk.size div: channels;
            if (decoded > 0) {
                chunk = this.playedLoadChunk(chunk, channels, decoded);
                peaks[bin] = peaks[bin].max(chunk.peak.min(1.0));
                if (snapshot.notNil) { this.writeLoadSnapshot(snapshot, chunk, decoded) };
            };
            done = done + decoded;
            if ((decoded < wanted) and: { done < frames }) {
                if ((frames - done) > loadShortfallFrames) { ^false };
                if (snapshot.notNil) {
                    this.writeLoadSnapshot(snapshot, Signal.newClear((frames - done) * snapshot[\files].size), frames - done);
                };
                ^true
            };
            if (yielding and: { done < frames }) {
                this.yieldToCommands(0);
                if (keepGoing.notNil and: { keepGoing.value.not }) { ^false };
            };
        };
        ^true
    }

    // The two channels played from a multichannel file, interleaved for the
    // snapshot and measured with Signal.peak on the very same samples.
    playedLoadChunk { arg chunk, channels, frames;
        var stereo, last;
        if ((channels <= 2) or: { frames == 0 }) { ^chunk };
        stereo = Signal.newClear(frames * 2);
        last = (frames - 1) * channels;
        stereo.putEach((0, 2 .. stereo.size - 2), chunk.at((0, channels .. last)));
        stereo.putEach((1, 3 .. stereo.size - 1), chunk.at((1, channels + 1 .. last + 1)));
        ^stereo
    }

    // One played chunk of `frames` frames (playedLoadChunk's: mono, or
    // stereo interleaved) written to a load's snapshot (openLoadSnapshot):
    // a mono chunk to its one file; a stereo one as it is to an interleaved
    // snapshot's stage (one write; split after the command,
    // splitLoadSnapshot, which passes split), or split into the two mono
    // files (#1388) by copySeries, a C primitive that copies every second
    // sample into a new Signal (no index Array, no function per sample).
    // It answers nothing about the write: SoundFile's writeData never says
    // whether its frames landed (its primitive, _SFWrite, drops libsndfile's
    // count and answers the SoundFile, in 3.13 and 3.14 alike), so a write
    // the file system refuses (a full disk or tmpfs) is caught only by the
    // readback of the closed files' frames (checkedLoadSnapshot,
    // checkedLoadFiles: "load snapshot is missing or short", #1825)
    writeLoadSnapshot { arg snapshot, chunk, frames, split = false;
        var files = snapshot[\files], last = (frames * 2) - 1;
        if (split.not and: { snapshot[\stage].notNil }) { snapshot[\stage].writeData(chunk); ^this };
        if (files.size < 2) { files[0].writeData(chunk); ^this };
        files[0].writeData(chunk.copySeries(0, 2, last - 1));
        files[1].writeData(chunk.copySeries(1, 3, last));
    }

    // The first frame after a load's bin (integers, so every frame is in
    // exactly one bin). Bin waveformPoints - 1 ends at `frames`.
    peakBinEnd { arg bin, frames;
        ^((bin + 1) * frames) div: this.waveformPoints
    }

    // A new Signal (a FloatArray) of `size` for one SoundFile readData.
    // Every readData reads into a fresh array, never one an earlier read
    // filled: reusing one across reads makes sclang 3.13 (norns' version)
    // abort a while later in its garbage collector (a count assertion). On
    // 3.13 the engine check's buffers, files and effects areas crashed 11 of
    // 12 runs with the arrays reused and 1 of 8 with fresh ones (#131). A
    // structure test checks every readData in the engine reads into one. A
    // Signal, so the interleave can clip a chunk and the peak scan measure
    // one with C primitives.
    freshReadArray { arg size;
        ^Signal.newClear(size)
    }

    // The indices interleaveChunk needs for a chunk of `size` frames, each
    // an Array the series primitive fills: the left channel's samples in
    // the stereo chunk (0, 2, ...), the right's (1, 3, ...) and a mono
    // chunk's frames (0 .. size - 1)
    interleaveKeys { arg size;
        ^[(0, 2 .. (size * 2) - 2), (1, 3 .. (size * 2) - 1), (0 .. size - 1)]
    }

    // One interleaved chunk of a left and a right chunk (Signals, as
    // freshReadArray makes them; a right one shorter than the left is
    // padded with silence), each clipped to ±peak, using C primitives only:
    // no sclang function runs per sample, which on sclang 3.13 piles up
    // garbage-collector work (#131). The Signal clip, at with an index
    // Array (which returns an Array of Floats) and putEach (which reads
    // its keys and values as Arrays: never pass it a FloatArray or Signal,
    // whose samples it would misread). keys: the interleaveKeys of
    // left.size. Byte for byte what a per-frame loop wrote.
    interleaveChunk { arg left, right, keys, peak;
        var size = left.size, interleaved = FloatArray.newClear(size * 2);
        if (right.size < size) { right = right.extend(size, 0.0) };
        interleaved.putEach(keys[0], left.clip(peak.neg, peak).at(keys[2]));
        interleaved.putEach(keys[1], right.clip(peak.neg, peak).at(keys[2]));
        ^interleaved
    }

    // Inside a routine: wait `wait` seconds, and at least until commandGap
    // seconds of real time from now. A routine whose chunks take longer than
    // its waits falls behind its logical time, so a plain wait reschedules
    // it in the past: SystemClock runs it again at once without ever
    // releasing the language lock, and every OSC message (matron's commands,
    // server replies) waits until the routine ends. Waking in the real
    // future lets them in after every chunk. A routine on time waits just
    // `wait`, as a plain wait would.
    yieldToCommands { arg wait;
        wait.max((Main.elapsedTime - thisThread.seconds) + this.commandGap).wait
    }

    // The least real time a yielding chunk loop waits (s): long enough for a
    // waiting OSC message to take the language lock, short enough to add
    // little to a long loop (0.18 s over a 300 s save's 1758 chunks)
    commandGap { ^0.0002 }

    scratchPath { arg index;
        ^scratchDir +/+ ("buf" ++ (index + 1) ++ ".wav")
    }

    // Delete the files a write interrupted by a crash or power cut left: the
    // .part files in scratchDir (scratch takes), its parent (saveBuffer's
    // <date>-buf<n>.wav, in _path.audio/strata/ on norns) and the settings
    // folder (performance_active.data, performance.data), and the temporary
    // float files of writeSlot (strata-buf<n>-<pid>-<instanceTag>-<gen>-
    // <wavTag>-<side>.wav) and of an onset pass (strata-buf<n>-<pid>-
    // <instanceTag>-onsets<count>-<side>.wav), in the memory folder (its
    // own rules, memoryStalePatterns: a live instance's files are spared) or in
    // Platform.defaultTempDir; only files older than stalePartAge. alloc
    // calls this: after a script reload in the same sclang session the
    // previous engine instance may still be writing, and a running write
    // touches its .part with every chunk, so a fresh one is never deleted
    // (its float files are written just before the interleave opens them,
    // and deleting an open file does not stop it being read). A file whose
    // age cannot be read is left, with a line in maiden (one gone since
    // pathMatch is skipped silently). Returns those files' paths.
    // The memory folder (#1404) is swept too, of Strata's names alone
    // (memoryStalePatterns): a crash leaves its snapshots there until a
    // reboot otherwise.
    // In scratchDir and its parent (the player's audio folder) only the
    // names Strata's writes give (strataAudioPart, #1928), and those 3.9.0's
    // gave (strataOldPart, #2058): a player's own .part file there is never
    // deleted.
    deleteStaleParts {
        var audio = this.staleAudioDirs, scratch = this.staleAudioDirs(false).first;
        ^this.deleteStaleFiles(this.stalePartDirs.collect({ arg dir; dir +/+ "*.part" })
            ++ [Platform.defaultTempDir +/+ "strata-buf*-*.wav"] ++ this.memoryStalePatterns, { arg path;
                audio.includesEqual(path.dirname).not or: { this.strataAudioPart(path.basename, path.dirname == scratch) }
            })
    }

    // The .part names Strata gives in the audio folder and its scratch
    // folder: a save's or scratch take's part, <name>.<instanceTag>-
    // <generation>-<wavTag>.part (wavPartToken: the wavTag is always its 32
    // hexadecimal digits, asHexString's, uppercase only, so a player's
    // x.12-3.part never matches, #1928, nor one with lowercase digits, #2057),
    // and its mover acknowledgment and failure files (.ack.part,
    // .fail.part), and a load snapshot staged in scratchDir,
    // strata-load-<pid>-<instanceTag>.<slot>-<load>-L|R|LR.part. The peaks,
    // onsets and performance parts go to the settings folder. inScratch: the
    // name is in scratchDir, not its parent (strataOldPart)
    strataAudioPart { arg name, inScratch = false;
        ^"^.+\\.[0-9]+-[0-9]+-[0-9A-F]{32}(\\.(ack|fail))?\\.part$".matchRegexp(name)
            or: { "^strata-load-[0-9]+-[0-9]+\\.[0-9]+-[0-9]+-(L|R|LR)\\.part$".matchRegexp(name) }
            or: { this.strataOldPart(name, inScratch) }
    }

    // The part names 3.9.0's writes gave, before the wavTag (#2058): a
    // save's in the audio folder, buffer_save_path's <date>-<time>-buf<n>
    // [-loop][-<count>].wav then .<instanceTag>-<generation>.part, and a
    // scratch take's in scratchDir, buf<n>.wav.<instanceTag>-
    // <generation>.part, and the empty acknowledgment and failure files
    // 3.9.0's mover left beside each (.ack.part, .fail.part, #2140); each
    // only in its own folder, so a player's x.12-3.part still never matches
    strataOldPart { arg name, inScratch;
        ^if (inScratch) { "^buf[0-9]+\\.wav\\.[0-9]+-[0-9]+(\\.(ack|fail))?\\.part$".matchRegexp(name) } {
            "^[0-9]{8}-[0-9]{6}-buf[0-9]+(-loop)?(-[0-9]+)?\\.wav\\.[0-9]+-[0-9]+(\\.(ack|fail))?\\.part$".matchRegexp(name)
        }
    }

    // deleteStaleParts' rules over the files the patterns match; owned (nil,
    // or a function of a path) answers whether a match is a name of
    // Strata's, asked before anything else
    deleteStaleFiles { arg patterns, owned;
        var oldest = Date.getDate.rawSeconds - stalePartAge, unreadable = List.new;
        patterns.do({ arg pattern;
            pattern.pathMatch.select({ arg path; owned.isNil or: { owned.value(path) } }).do({ arg path;
                var modified = try { File.mtime(path) } {
                    // gone since pathMatch, or not (File.exists fails too
                    // when the directory cannot be searched)
                    if (try { File.exists(path) } { true }) { unreadable.add(path) };
                    nil
                };
                if (modified.notNil and: { modified < oldest }
                    and: { pattern.endsWith("strata-mark-*-*-*").not or: { this.isMemoryMarker(path.basename) } }
                    and: { this.wavPartIsClaimed(path).not }
                    and: { this.staleFileOwnerLives(path).not }) { File.delete(path) };
            });
        });
        unreadable.do({ arg path;
            var line = "strata: cannot read when " ++ path ++ " was last written; left in place";
            if (postStaleFileLine.notNil) { postStaleFileLine.value(line) } { line.postln };
        });
        ^unreadable.asArray
    }

    isMemoryMarker { arg name;
        ^"^strata-mark-[0-9]+-[0-9A-F]{32}-[0-9]+$".matchRegexp(name)
    }

    // Keep a live process's files, including this sclang's: another engine
    // instance can still be using them. Before #1404 a float filename had
    // an instance tag where the pid now is; distinguish by the whole suffix.
    staleFileOwnerLives { arg path;
        var name = path.basename, parts = name.split($-), pid;
        if (name.beginsWith("strata-load-") or: { name.beginsWith("strata-room-") } or: { this.isMemoryMarker(name) }
            or: { "^strata-buf[0-9]+-[0-9]+-[0-9]+-(onsets[0-9]+|[0-9]+-[0-9A-F]{32})-[LR]\\.wav$".matchRegexp(name) }) {
            pid = parts[2];
        };
        if (pid.isNil or: { pid.isEmpty } or: { pid.every(_.isDecDigit).not } or: { pid.size > 9 }) { ^false };
        if (pid.asInteger == thisProcess.pid) {
            if (this.isMemoryMarker(name)) {
                ^scratchWork[\owners].any({ arg owner; owner[\retired].not and: { owner[\tag] == parts[3] } })
            };
            ^scratchWork[\owners][parts[3].split($.)[0].asInteger] !? { arg owner; owner[\retired].not } ? false
        };
        ^try { File.exists("/proc/" ++ pid) } { false }
    }

    // An OS carrier may have been suspended longer than stalePartAge.
    // Keep its part for the recorded owner, even after an sclang restart.
    wavPartIsClaimed { arg part;
        var token, path, receipt;
        if (part.endsWith(".part").not) { ^false };
        token = part.drop(-5).basename.split($.).last;
        if ("^[0-9]+-[0-9]+-[0-9A-F]{32}$".matchRegexp(token).not) { ^false };
        path = part.drop((token.size + 6).neg);
        receipt = this.wavReceipt(path);
        ^try {
            var type = File.type(receipt);
            type != \not_found and: {
                type != \regular or: { (this.wavReceiptToken(receipt) ? token) == token }
            }
        } { true }
    }

    // scratchDir and its parent, then the settings folder the performance
    // area used at alloc (settingsDir, or ~/dust/data/strata/), keeping only
    // absolute directories below the root: an empty or relative scratchDir
    // ("", ".", "scratch/", whose dirname is ".") or settingsDir would glob
    // the working directory, and "" or "/" the root. "~" is expanded; other
    // paths are not standardized, since standardizePath turns "." into the
    // working directory. A folder is listed once.
    stalePartDirs {
        var dirs = this.staleAudioDirs(false), settings;
        settings = this.allocSettingsDirectory.asString;
        if (settings.beginsWith("~")) { settings = settings.standardizePath };
        settings = settings.withoutTrailingSlash;
        if (dirs.includesEqual(settings).not) { dirs = dirs.add(settings) };
        ^dirs.select({ arg each;
            each.beginsWith("/") and: { each.withoutTrailingSlash.size > 1 }
        })
    }

    // scratchDir and its parent, the player's audio folder (with "~"
    // expanded and no trailing slash), where the sweep deletes only
    // Strata's names (deleteStaleParts); kept: only the absolute ones below
    // the root, as stalePartDirs keeps
    staleAudioDirs { arg kept = true;
        var dir = scratchDir.asString;
        if (dir.beginsWith("~")) { dir = dir.standardizePath };
        dir = dir.withoutTrailingSlash;
        ^[dir, dir.dirname].select({ arg each;
            kept.not or: { each.beginsWith("/") and: { each.withoutTrailingSlash.size > 1 } }
        })
    }

    // Write a slot's valid region to path as a stereo 16-bit WAV at the
    // content's sample rate, creating the directory. The server writes each
    // mono buffer to a temporary float file; sclang then interleaves them in
    // chunks (yielding between chunks from the real time, so a 300 s save
    // never holds up the commands) into a per-write
    // path.<writer token>.part file and renames it into place, so a
    // reader never sees a half-written file. The rename goes to the mover
    // (renameIntoPlace, the waveform area's: no fork of sclang, #217), after
    // any older write's rename to the path has ended, so renames land in
    // write order. Each write to a path gets a new
    // generation number: an older write still interleaving when a newer one
    // starts abandons (deleting its .part), so the newest write always wins
    // and two writes never mix. instanceTag keeps another engine instance's
    // files apart. Samples beyond ±1 (a take recorded at a level above 1)
    // are clipped symmetrically to ±int16Peak, never wrapped. Temporary
    // files are deleted in every case. Creates no synth nodes. done (nil, or
    // a function of written, a Boolean) is called once when the write ends:
    // true once the file is in place, false when nothing was written (an
    // empty slot, at once; a folder that cannot be made, a short write or a
    // failed rename). A superseded tagged request reports false too, so its
    // bounded receipt window can advance. Legacy writes abandon silently.
    // start and length are fractions of the valid region (V frames): the
    // write takes frames [start * V, (start + length) * V). A region of less
    // than one frame writes nothing, posts why and calls done with false.
    writeSlot { arg index, path, done, start = 0, length = 1, reportSuperseded = false;
        var valid = bufferFrames[index];
        var sampleRate = bufferSampleRates[index];
        var firstFrame, frames, generation, token, tempPaths, partPath, parent, sent, tempBytes, tempDir;
        if (valid < 1) {
            postln("strata: buffer " ++ (index + 1) ++ " is empty; nothing written to " ++ path);
            done.value(false);
            ^this
        };
        firstFrame = (start.clip(0, 1) * valid).round.asInteger;
        frames = ((start + length).clip(0, 1) * valid).round.asInteger - firstFrame;
        if ((frames < 1) or: { (length * valid) < 1 }) {
            postln("strata: the region of buffer " ++ (index + 1) ++ " is under one frame; nothing written to " ++ path);
            done.value(false);
            ^this
        };
        path = path.standardizePath;
        if ((wavPreparations >= this.wavWorkLimit) or: { this.wavPrivatePath(path) }) { done.value(false); ^this };
        // the part's mover markers (moverFailPath, the longest) need legal
        // names, or no poll could read the rename's result (#2115): the
        // token this write will get, before any server write
        if (this.moverNamesFit(path ++ "." ++ this.wavPartToken(writeCount + 1) ++ ".part").not) {
            postln("strata: cannot write % (its name leaves its part's files no name of at most % bytes)".format(path, this.fileNameLimit));
            done.value(false);
            ^this
        };
        if (this.reserveTempWrite.not) { done.value(false); ^this };
        parent = try { this.wavParent(path.dirname) };
        if (parent.isNil) { this.releaseTempWrite; done.value(false); ^this };
        path = parent +/+ path.basename;
        if (this.wavPrivatePath(path)) { this.releaseTempWrite; done.value(false); ^this };
        wavPreparations = wavPreparations + 1;
        writeCount = writeCount + 1;
        generation = writeCount;
        writeGenerations[path] = generation;
        token = this.wavPartToken(generation);
        // in the memory folder while it has room (#1404): the server writes
        // them, the interleave reads them and they are deleted within
        // seconds, so on an SD card a long save's (115 MB at 300 s) would be
        // written out and its delete wait for it. Released when the routine ends
        tempBytes = this.tempFloatBytes(frames);
        tempDir = this.memoryScratchClaim(tempBytes);
        tempPaths = ["L", "R"].collect({ arg side;
            // the pid as a snapshot has it: every engine of the user shares
            // the memory folder, and its stale sweep spares a live pid's files
            (tempDir ? Platform.defaultTempDir) +/+ "strata-buf%-%-%-%.wav".format(index + 1, thisProcess.pid, token, side)
        });
        if (tempDir.notNil) { this.rememberMemoryFiles(tempPaths[0], tempBytes, tempPaths) } { tempBytes = 0 };
        partPath = path ++ "." ++ token ++ ".part";
        sent = try {
            buffersL[index].write(tempPaths[0], "wav", "float", frames, firstFrame);
            buffersR[index].write(tempPaths[1], "wav", "float", frames, firstFrame);
            true
        } { false };
        // Even a partial send owns its temporaries and credit until the
        // server has processed any /b_write accepted before the exception.
        fork({
            var current = { writeGenerations[path] == generation };
            // done runs at most once, whatever happens below
            var reported = false, finish = { arg ok; if (reported.not) { reported = true; done.value(ok) } };
            var deleteIfThere = { arg file; try { if (File.exists(file)) { File.delete(file) } } };
            // every SoundFile the interleave opens, so an error can close them
            var openFiles = List.new;
            // handedOff: the .part belongs to its rename (renameIntoPlace),
            // which reports; never deleted or reported here after that.
            // newest: it passed the newest-write check, so it reports even
            // after its writeGenerations entry has gone
            var pending = this.pendingTempWrites, written, folder, handedOff = false, record, newest = false, waitStart, synced;
            var cleaned = false, cleanChannels = {
                if (cleaned.not) {
                    // a long one's in a child (#1828), its credit held until both are gone
                    if (this.longTempWrite(synced, frames, sampleRate)) {
                        this.areaCall(\removeLongTemps, tempPaths, tempBytes);
                    } {
                        this.finishTempWrite(tempPaths, tempBytes, synced);
                    };
                    cleaned = true;
                };
            };
            try {
                // the server's temporary writes done; a give-up fails the
                // write (#1352): its temporaries may still be half written
                synced = this.areaCall(\strataSync, "the save of buffer % to %".format(index + 1, path), "the save fails",
                    this.fileSyncSeconds(frames, sampleRate));
                if (synced) { this.confirmTempWrites(pending) };
                written = sent and: { synced } and: { current.value } and: {
                    this.interleaveFiles(tempPaths, partPath, sampleRate, current, frames, openFiles)
                };
                cleanChannels.value;
                // an older write's rename to this path still under way (the
                // mover's, or a subprocess's): wait for it, so renames land in
                // write order whatever carries them (a newer one by subprocess
                // could land before an older one the mover still holds). At
                // most twice peaksMoverTimeout; then claimWavPublication must
                // establish that the earlier source can no longer rename. Polled as
                // often as the mover's acknowledgment (peaksMoverPollStep).
                waitStart = Main.elapsedTime;
                // A write a newer one supersedes stops waiting at once.
                while { written and: { this.pathRenames[path].notNil } and: { current.value }
                    and: { (Main.elapsedTime - waitStart) < (this.peaksMoverTimeout * 2) } } {
                    this.yieldToCommands(this.peaksMoverPollStep)
                };
                // no yield between this check and the rename's start. The
                // newest write forgets its generation whether it succeeded or
                // failed, and reports how it ended (finish); an abandoned one
                // leaves the newer write's entry alone. A folder at the
                // path fails the write: mv -f would move the
                // file into it. The rename goes to the mover (no fork of
                // sclang, #217) and finish runs once it has ended.
                if (current.value) {
                    newest = true;
                    folder = written and: { PathName(path).isFolder };
                    if (folder) { postln("strata: cannot write " ++ path ++ " (a folder is in the way)") };
                    writeGenerations.removeAt(path);
                    if (written and: { folder.not }) {
                        record = this.claimWavPublication(path, token, finish);
                        if (record.notNil) {
                            if (reportSuperseded) { record[\superseded] = { finish.(false) } };
                            this.areaCall(\renameIntoPlace, partPath, path, { arg moved;
                                this.areaCall(\finishWavPublication, path, record, moved);
                            }, true);
                            handedOff = true;
                        } {
                            finish.(false);
                        };
                    } {
                        finish.(false);
                    };
                };
                if (handedOff.not and: { File.exists(partPath) }) { File.delete(partPath) };
            } { arg error;
                // an sclang error inside the write (a read, a delete, the
                // interleave) still ends it: its sound files closed, nothing
                // left behind, and the newest write still reports, failed.
                // Each close is its own try, so one that fails skips nothing.
                // Never posted with the word the engine check fails on: the
                // check injects this.
                postln("strata: cannot write % (%)".format(path, error.class.name));
                openFiles.do({ arg file; try { if (file.notNil and: { file.isOpen }) { file.close } } });
                // no rename scheduled: nothing else will report
                if (handedOff.not) {
                    deleteIfThere.(partPath);
                    if (current.value) { writeGenerations.removeAt(path); newest = true };
                    if (record.notNil) { this.areaCall(\finishWavPublication, path, record, false) } {
                        if (newest) { finish.(false) };
                    };
                };
            };
            wavPreparations = wavPreparations - 1;
            cleanChannels.value; // also after an error that preceded cleanup
            // The successor invalidated this generation before handoff.
            // Its own WAV and publication record belong to it exclusively.
            if (reportSuperseded and: { newest.not }) { finish.(false) };
        }, SystemClock);
    }

    // A test hook (nil on norns): a function interleaveFiles calls with the
    // output path, a stage and its open sound files (openFiles): \start before
    // it opens any, \open once the temporary files and the output are open,
    // so the engine check can throw inside a write's routine at either point
    interleaveFaultHook { ^areaState[\files][\interleaveFaultHook] }
    interleaveFaultHook_ { arg hook; areaState[\files][\interleaveFaultHook] = hook }

    // The longest path libsndfile opens whole: it copies a path into a
    // 1024-byte buffer and opens a longer one cut to 1023 bytes, or refuses it
    sndfilePathLimit { ^1023 }

    // The longest file name (bytes) the file systems a norns writes take
    // (NAME_MAX: ext4, tmpfs, FAT's long names): a longer one cannot be made,
    // and sclang's File.type throws on it (#2115)
    fileNameLimit { ^255 }

    // Called inside a routine. Returns false (and writes nothing more) as
    // soon as keepGoing is false, i.e. a newer write to the same path began,
    // or when the output cannot be written. frames is the length written (of
    // the region): a temporary file holding fewer (the server's write ran out of
    // disk: a 300 s save needs about 115 MB of them) or an output that ends
    // short is a failed write, posted as one, so writeSlot never renames a
    // truncated file over the old one. openFiles (a List, from writeSlot)
    // gets every SoundFile it opens, so the caller can close them if an error
    // ends the routine; on any normal return they are closed here.
    interleaveFiles { arg sourcePaths, path, sampleRate, keepGoing, frames, openFiles;
        var chunkFrames = 8192, sources;
        var output, left, right, finished = true, written;
        var keys = this.interleaveKeys(chunkFrames);
        var opened = { arg file; if (file.notNil) { openFiles.add(file) }; file };

        openFiles = openFiles ?? { List.new };
        this.interleaveFaultHook.value(path, \start, openFiles);  // the engine check's fault, before any file opens
        // libsndfile keeps sndfilePathLimit bytes of a path: a longer part
        // would be written under a cut name, its rename find no part and
        // take it for consumed, and the save report written with nothing in place
        if (path.size > this.sndfilePathLimit) {
            postln("strata: cannot write % (its path passes the % bytes a sound file can be opened at)".format(path, this.sndfilePathLimit));
            ^false
        };
        sources = sourcePaths.collect({ arg sourcePath; opened.(SoundFile.openRead(sourcePath)) });
        if (sources.includes(nil) or: { sources.any({ arg source; source.numFrames < frames }) }) {
            if (sources.includes(nil)) {
                postln("strata: cannot write " ++ path ++ " (a temporary file is missing or unreadable: is the disk full?)");
            } {
                postln("strata: cannot write " ++ path ++ " (a temporary file holds % of % frames: is the disk full?)".format(
                    sources.collect(_.numFrames).minItem, frames));
            };
            sources.do({ arg source; if (source.notNil) { source.close } });
            // in the memory folder (#1404): it has less room than measured,
            // and the next files stage on storage (#1827)
            this.memoryTempFilesShort(sourcePaths, frames);
            ^false
        };
        // File.mkdir throws when the directory cannot be made; openWrite then fails below
        try { File.mkdir(path.dirname) };
        output = opened.(SoundFile.openWrite(path, "WAV", "int16", 2, sampleRate));
        if (output.isNil) {
            postln("strata: cannot write " ++ path);
            sources.do({ arg source; source.close });
            ^false
        };
        this.interleaveFaultHook.value(path, \open, openFiles);  // the engine check's fault, with every file open

        while { finished and: { left = this.freshReadArray(chunkFrames); sources[0].readData(left); left.size > 0 } } {
            right = this.freshReadArray(chunkFrames);
            sources[1].readData(right);
            // the last chunk is shorter: its own keys
            if (left.size != keys[0].size) { keys = this.interleaveKeys(left.size) };
            output.writeData(this.interleaveChunk(left, right, keys, int16Peak));
            // from the real time: a long save's chunks outlast a 1 ms wait
            this.yieldToCommands(writeChunkWait);
            finished = keepGoing.value;
        };
        output.close;
        sources.do({ arg source; source.close });
        if (finished.not) { ^false };
        // the output read back: a write that ran out of disk ends short
        written = opened.(SoundFile.openRead(path));
        written = written !? { arg file; var count = file.numFrames; file.close; count };
        if (written != frames) {
            postln("strata: cannot write " ++ path ++ " (% of % frames written: is the disk full?)".format(written, frames));
            ^false
        };
        ^true
    }
}
