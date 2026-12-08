// test/engine_check/files.scd
// Files: the scratch directory, decoding a file before it loads
// (fileDecodes), saveBuffer (stereo 16-bit WAV, clipping, back-to-back
// writes to one path, a full 16 s take, a write that fails), stale .part
// and temporary float files, which directories deleteStaleParts cleans, and
// a 60 s save on a high engine of its own (commands still get in meanwhile).
// Every completed save has one initial bufferSaveResult poll (#127) and a bounded replay (#1091).
{ arg h;
var engine = h.engine, server = h.server, context = h.context;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var awaitReply = { arg condition, timeout = 5; h.awaitReply(condition, timeout) };
var waitFor = { arg condition, timeout = 3; h.waitFor(condition, timeout) };
var synthNames = { arg group; h.synthNames(group) };
var getControl = { arg synth, control; h.getControl(synth, control) };
var bufferSample = { arg buffer, frame; h.bufferSample(buffer, frame) };
var pollMessages = h.pollMessages, scratchRoot = h.tempDir;
var stereoPath = h.stereoPath, longPath = h.longPath, textPath = h.textPath;
var before, savePath, file, frames, data, info, longWritePath, writeStart, writeSeconds, rampValue, rampPeriod, reports, lengthValue;

// bufferSaveResult reports received so far, each decoded as [slot index,
// the slot's save number, failed]: value = (save * 2 + failed) * numBuffers + slot index
var saveResults = {
    h.pollValues(\bufferSaveResult).collect({ arg value;
        var slots = engine.numBuffers, rest = value.asInteger div: slots;
        [value.asInteger % slots, rest div: 2, (rest % 2) == 1]
    })
};
// the reports after the first `count`
var saveReportsAfter = { arg count; saveResults.value.copyToEnd(count) };
// the saveBuffer commands slot `index` has received (nil before #127)
var savesSent = { arg index; engine.tryPerform(\bufferSaves) !? { arg saves; saves[index] } };

// The engine's temporary float files (strata-buf*) in the shared system
// temp dir and in the memory folder (#1404: they are staged there while it
// has room). Checks compare sets taken before and after their own writes, so
// files a killed earlier run left behind never count.
// Only this sclang's (the pid in the name): the memory folder is shared by
// every engine check of this user on the machine.
var tempFloatFiles = {
    ([Platform.defaultTempDir] ++ (engine.memoryScratchFolder !? { arg dir; [dir] } ? [])).collect({ arg dir;
        PathName(dir).files.select({ arg each; ("^strata-buf[0-9]+-" ++ thisProcess.pid ++ "-").matchRegexp(each.fileName) })
            .collect(_.fullPath)
    }).flatten.asSet
};
// A pattern's matches in the system temp dir and the memory folder (#1404)
var tempMatches = { arg target, name;
    ([Platform.defaultTempDir] ++ (target.memoryScratchFolder !? { arg dir; [dir] } ? [])).collect({ arg dir;
        (dir +/+ name).pathMatch }).flatten
};

// A take recorded above level 1 holds samples beyond ±1 (the buffers are
// float; a float file loads them too): saving clips them symmetrically to
// the int16 range and never wraps
var checkLoudSave = {
    var loudPath = scratchRoot +/+ "loud.wav", savePath, file, data;
    file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(2).sampleRate_(server.sampleRate);
    file.openWrite(loudPath);
    file.writeData(h.repeating(2 * 1000, [1.5, -1.7]));
    file.close;
    command.(\loadBuffer, 6, loudPath, 0); h.awaitLoad(6);
    check.(((bufferSample.(engine.buffersL[6], 10) - 1.5).abs < 0.001)
        and: { (bufferSample.(engine.buffersR[6], 10) + 1.7).abs < 0.001 }, "a slot holds samples beyond ±1 unclipped");
    savePath = scratchRoot +/+ "saved/loud.wav";
    command.(\saveBuffer, 6, savePath, 0, 1);
    check.(waitFor.({ File.exists(savePath) }), "a slot beyond ±1 is saved");
    0.5.wait;
    file = SoundFile.openRead(savePath);
    if (file.notNil) {
        data = FloatArray.newClear(2 * 1000);
        file.readData(data);
        file.close;
        check.(data.size == 2000 and: { data[0] > 0.999 } and: { (0..999).every({ arg frame;
                (data[frame * 2] == data[0]) and: { data[(frame * 2) + 1] == data[0].neg } }) },
            "saving clips beyond ±1 symmetrically to the int16 range, never wraps (read back % / %)".format(
                data[0], data[1]));
    } {
        check.(false, "the saved loud file can be read");
    };
    command.(\clearBuffer, 6); h.awaitSync;
};

// The temporary float files a crash left, writeSlot's
// (strata-buf<n>-<pid>-<instanceTag>-<gen>-<wavTag>-<side>.wav) and an
// onset pass's (strata-buf<n>-<pid>-<instanceTag>-onsets<count>-<side>.wav),
// in the system temp dir (here) or the memory folder (its sweep, which
// spares a live instance's files: checkMemoryOrphans) are deleted like
// stale .part files:
// only those older than stalePartAge, and no other file (#47). A .part file
// whose age cannot be read (its directory cannot be searched, so File.mtime
// fails while the file is still there) is left, posted and returned.
var checkStaleTempFiles = {
    var tag = "check" ++ Date.getDate.stamp, unreadable, result, readable, savedDir = engine.scratchDir, lines = List.new;
    var names = ["strata-buf3-%-1-L.wav", "strata-buf3-%-2-R.wav", "strata-buf%.wav"].collect({ arg name;
        Platform.defaultTempDir +/+ name.format(tag) });
    names.do({ arg path; File.use(path, "w", { arg text; text.write("float") }) });
    ("touch -t 202001010000 " ++ names[0].shellQuote ++ " " ++ names[2].shellQuote).systemCmd;  // a crash long ago
    engine.tryPerform(\deleteStaleParts);
    check.(File.exists(names[0]).not and: { File.exists(names[1]) } and: { File.exists(names[2]) },
        "deleteStaleParts deletes old temporary float files and keeps fresh ones and other files (left: %)".format(
            names.select({ arg path; File.exists(path) }).collect({ arg path; path.basename })));
    names.do({ arg path; File.delete(path) });
    unreadable = scratchRoot +/+ "unsearchable/";
    File.mkdir(unreadable);
    File.use(unreadable +/+ "buf4.wav.1-9-0123456789ABCDEF0123456789ABCDEF.part", "w", { arg text; text.write("stale") });
    ("chmod 644 " ++ unreadable.shellQuote).systemCmd;
    readable = try { File.mtime(unreadable +/+ "buf4.wav.1-9-0123456789ABCDEF0123456789ABCDEF.part"); true } { false };
    engine.scratchDir = unreadable;
    engine.postStaleFileLine = { arg line; lines.add(line) };
    result = engine.tryPerform(\deleteStaleParts);
    engine.postStaleFileLine = nil;
    engine.scratchDir = savedDir;
    ("chmod 755 " ++ unreadable.shellQuote).systemCmd;
    if (readable) {
        h.notMeasured("files: deleteStaleParts leaves, posts and returns a .part file whose age it cannot read: a directory without search permission is still searchable here, as root");
    } {
        check.(result.isKindOf(Array) and: { result.includesEqual(unreadable +/+ "buf4.wav.1-9-0123456789ABCDEF0123456789ABCDEF.part") }
            and: { File.exists(unreadable +/+ "buf4.wav.1-9-0123456789ABCDEF0123456789ABCDEF.part") },
            "deleteStaleParts leaves, posts and returns a .part file whose age it cannot read (got %)".format(result));
        check.(lines.asArray == [("strata: cannot read when " ++ unreadable ++ "buf4.wav.1-9-0123456789ABCDEF0123456789ABCDEF.part was last written; left in place")],
            "and posts one line naming it (got %)".format(lines));
    };
    File.delete(unreadable +/+ "buf4.wav.1-9-0123456789ABCDEF0123456789ABCDEF.part");
};

// Keep one real channel inside a nonempty directory at its temporary name,
// so unlink fails even when the tests run as root. Restore the regular
// WAV at the same name before yielding; only the cleanup timer removes it.
var checkAnsweredWriteCleanup = { arg cmd, memory, inRAM;
    var slot = 4, left = engine.buffersL[slot], right = engine.buffersR[slot], leftPath, blocked;
    var saved = scratchRoot +/+ "returned-channel.wav", output = scratchRoot +/+ "failed-cleanup.wav";
    var counter, seen, expected, held = memory[\held], credits = engine.tempWritesInUse, wav;
    var room = memory[\room], charge = if (inRAM) { engine.tempFloatBytes(engine.bufferFrames[slot]) } { 0 };
    var folder = if (inRAM) { engine.memoryScratchFolder } { Platform.defaultTempDir };
    counter = if (cmd == \saveBuffer) { { h.pollValues(\bufferSaveResult) } } { { h.pollValues(\bufferOnsets) } };
    seen = counter.value.size;
    engine.buffersL[slot] = (write: { arg self, path ... args; leftPath = path; left.write(path, *args) });
    engine.buffersR[slot] = (write: { arg self, path ... args;
        blocked = path;
        File.mkdir(blocked);
        right.write(blocked +/+ "channel.wav", *args);
        if (cmd == \saveBuffer) { Error("right channel submission interrupted").throw };
    });
    protect {
        // Container shm can be below the reserve while its folder is valid.
        // Exercise the small WAV in each admission path on every host.
        memory[\room] = if (inRAM) { held + charge } { 0 };
        if (cmd == \saveBuffer) {
            command.(cmd, slot, output, 0, 1);
            expected = ((savesSent.(slot) * 2 + 1) * engine.numBuffers) + slot;
        } {
            command.(cmd, slot);
            engine.slotChanged(slot);
            expected = engine.bufferOnsetsValue(slot, engine.areaState[\onsets][\analyses][slot], true);
        };
    } {
        engine.buffersL[slot] = left; engine.buffersR[slot] = right; memory[\room] = room;
    };
    waitFor.({ counter.value.size > seen });
    wav = SoundFile.openRead(blocked +/+ "channel.wav");
    check.(wav.notNil and: { wav.numFrames == engine.bufferFrames[slot] }
        and: { leftPath.dirname == folder.withoutTrailingSlash } and: { blocked.dirname == folder.withoutTrailingSlash }
        and: { File.type(leftPath) == \not_found } and: { memory[\held] == (held + charge) }
        and: { engine.tempWritesInUse == (credits + 1) } and: { counter.value.drop(seen) == [expected] },
        "files: % keeps a failed unlink charged after an answered write in % and reports once (#1609; path %, bytes %/%, credits %, receipts %)"
            .format(cmd, folder, blocked, memory[\held] - held, charge, engine.tempWritesInUse - credits, counter.value.drop(seen)));
    wav !? _.close;
    File.copy(blocked +/+ "channel.wav", saved); File.delete(blocked +/+ "channel.wav"); File.delete(blocked);
    File.copy(saved, blocked); File.delete(saved);
    check.(waitFor.({ File.type(blocked) == \not_found }, 2) and: { memory[\held] == held }
        and: { engine.tempWritesInUse == credits } and: { counter.value.drop(seen) == [expected] },
        "files: % retries the answered write's remaining channel in % and releases its charge exactly once (#1609)".format(cmd, folder));
    File.delete(blocked);
};
// A save's or an onset pass's temporaries whose sync gave up (#1404's
// review): a /b_write still queued may write them after the routine has
// deleted them, so their names stay known and their room held until the
// next claim finds them written and deletes them, or stalePartAge passes
var checkMemoryOrphans = {
    var memory = engine.areaState[\files][\memory], folder = engine.memoryScratchFolder, paths, held, reap;
    var expire = {
        memory[\orphans].do({ arg entry; entry[\since] = Main.elapsedTime - engine.stalePartAge - 1 });
        engine.reapMemoryOrphans
    };
    reap = { engine.memoryScratchClaim(0) !? { engine.memoryScratchRelease(0) } };
    engine.bufferOnsetsPoll.start;
    protect {
        var checkPlacement = { arg inRAM;
            [\saveBuffer, \analyzeBuffer].do({ arg cmd; checkAnsweredWriteCleanup.(cmd, memory, inRAM) });
        };
        checkPlacement.(false);
        if (folder.notNil) { checkPlacement.(true) } {
            h.notMeasured("files: answered writes keep the RAM charge through retry (#1609): no memory folder here");
        };
    } { engine.bufferOnsetsPoll.stop };
    if (folder.isNil) {
        h.notMeasured("files: a give-up's temporaries stay held until written and deleted (#1404): no memory folder here");
    } {
        {
            var path = scratchRoot +/+ "exhausted.wav", units, n, limit = 2 * (engine.wavWorkLimit + engine.numBuffers);
            var accepted = 0, normal = limit div: 2, staged, resumed, beforeCount = engine.areaState[\onsets][\analyses][4], onsetResult;
            // One ordinary workload is still live; one preceding it gave up.
            limit.do({ arg i;
                if (engine.reserveTempWrite) { accepted = accepted + 1 };
                if (i < normal) { engine.memoryScratchOrphan([path ++ i ++ "-L", path ++ i ++ "-R"], 0) }
            });
            n = saveResults.value.size;
            units = h.wireUnits({
                command.(\saveBuffer, 4, path, 0, 1);
                command.(\analyzeBuffer, 4);
            }).flatten(1);
            onsetResult = engine.bufferOnsetsValue(4, beforeCount + 1, true);
            staged = engine.openLoadSnapshot(0, 230, 1, 48000, false, 16);
            check.((accepted == limit) and: { units.any({ arg msg; msg[0].asString == "/b_write" }).not }
                and: { waitFor.({ saveReportsAfter.(n).includesEqual([4, savesSent.(4), true]) }) }
                and: { engine.bufferOnsetsPoll.value == onsetResult } and: { staged.notNil }
                and: { engine.areaState[\files][\memory][\orphans].size == normal },
                "files: exhausting late-write cleanup credits refuses a save and analysis before either server write, reports both, and admits a load (#1422)");
            staged !? { engine.closeLoadSnapshot(staged); engine.removeLoadSnapshot(staged[\path]) };
            normal.do({ engine.releaseTempWrite });
            expire.value;
            resumed = engine.reserveTempWrite;
            check.(resumed, "files: retiring an exhausted set of cleanup credits permits the next write (#1422)");
            if (resumed) { engine.releaseTempWrite };
            File.delete(path);
        }.value;
        [\saveBuffer, \analyzeBuffer].do({ arg cmd;
            var right = engine.buffersR[4], left = engine.buffersL[4], late, escaped = false, result;
            var dispatcher = OSCFunc.defaultDispatcher, path = scratchRoot +/+ "partial-failed.wav";
            var keeper = OSCFunc({}, '/strataCheckPartialWrite', server.addr), previousId = UniqueID.id, heldId;
            var filter = { arg msg, time, addr, port;
                if ((msg[0] == '/synced') and: { addr == server.addr } and: { msg[1] > previousId }
                    and: { heldId.isNil or: { msg[1] == heldId } }) { heldId = msg[1] } {
                    dispatcher.value(msg, time, addr, port)
                }
            };
            var beforeHeld = memory[\held], room = memory[\room], n = saveResults.value.size;
            var placeholder = (write: { arg self, filename; late = filename });
            protect {
                memory[\room] = 1000000;
                engine.syncGiveUpSeconds = 0.05;
                engine.buffersL[4] = placeholder; engine.buffersR[4] = nil;
                thisProcess.replaceOSCRecvFunc(dispatcher, filter);
                // Delay the first accepted write and make the second throw.
                try { if (cmd == \saveBuffer) { command.(cmd, 4, path, 0, 0.001) } { command.(cmd, 4) } } { escaped = true };
                result = if (cmd == \saveBuffer) {
                    { saveReportsAfter.(n).includesEqual([4, savesSent.(4), true]) }
                } {
                    { engine.bufferOnsetsPoll.value == engine.bufferOnsetsValue(4, engine.areaState[\onsets][\analyses][4], true) }
                };
                check.(escaped.not and: { waitFor.(result, 3) } and: { late.notNil }
                    and: { late.beginsWith(folder) } and: { memory[\held] > beforeHeld },
                    "files: a partial % submission followed by sync timeout reports failure and keeps its claim (#%)"
                        .format(cmd, if (cmd == \saveBuffer) { 1488 } { 1489 }));
                late !? {
                    File.use(late, "w", { arg f; f.write("late") });
                    engine.reapMemoryOrphans;
                    check.(File.exists(late).not, "files: the late first-channel file of a partial % is deleted (#%)"
                        .format(cmd, if (cmd == \saveBuffer) { 1488 } { 1489 }));
                };
            } {
                thisProcess.replaceOSCRecvFunc(filter, dispatcher); keeper.free;
                engine.buffersL[4] = left; engine.buffersR[4] = right;
                engine.syncGiveUpSeconds = nil;
                expire.value;
                late !? { File.delete(late) }; memory[\room] = room;
            };
        });
        {
            var count, attempted = false, escaped = false;
            var left = engine.buffersL[4], right = engine.buffersR[4], beforeHeld = memory[\held];
            engine.buffersL[4] = nil;
            engine.buffersR[4] = (write: { attempted = true });
            protect { try { command.(\analyzeBuffer, 4) } { escaped = true } } {
                engine.buffersL[4] = left; engine.buffersR[4] = right
            };
            count = engine.areaState[\onsets][\analyses][4];
            check.(escaped.not and: { attempted.not }
                and: { waitFor.({ engine.bufferOnsetsPoll.value == engine.bufferOnsetsValue(4, count, true) }) }
                and: { memory[\held] == beforeHeld } and: { engine.areaState[\files][\memory][\writes] == 0 },
                "files: a first onset send throwing skips the right channel, reports failure and restores both credits (#1489)");
        }.value;
        {
            var retired = h.startEngine, oldMemory = retired.areaState[\files][\memory], priorRoom = memory[\room];
            var token = "0123456789ABCDEF0123456789ABCDEF", base = "strata-buf1-%-%-3-%-".format(thisProcess.pid, retired.instanceTag, token);
            var oldPaths = ["L.wav","R.wav"].collect({ arg side; folder +/+ (base ++ side) });
            var sibling = folder +/+ "strata-buf1-%-%-4-%-L.wav".format(thisProcess.pid, engine.instanceTag, token);
            var admitted, since = Main.elapsedTime;
            oldMemory[\held] = 100000; retired.reserveTempWrite; retired.memoryScratchOrphan(oldPaths, 100000);
            h.freeEngine(retired);
            // A server can create these after the retired engine's free.
            File.use(oldPaths[0], "w", { arg f; f.write("late") });
            File.use(sibling, "w", { arg f; f.write("active") });
            ("touch -t 202001010000 " ++ sibling.shellQuote ++ " " ++ oldPaths[0].shellQuote).systemCmd;
            memory[\room] = 100100;
            admitted = engine.memoryScratchClaim(250);
            check.(admitted.isNil and: { oldMemory[\held] == 100000 }, "files: a new instance charges a retired instance's deferred writes until their bound (#1506)");
            admitted !? { engine.memoryScratchRelease(250) }; memory[\room] = priorRoom;
            engine.deleteStaleParts;
            check.(File.exists(oldPaths[0]).not and: { File.exists(sibling) }, "files: the same sclang reaps a retired engine's late write while preserving a live sibling's aged file (#1506)");
            retired.areaState[\files][\memory][\orphans].do({ arg entry; entry[\since] = since - engine.stalePartAge - 1 });
            engine.reapMemoryOrphans;
            check.(oldMemory[\held] == 0, "files: cleanup after the deadline returns the retired owner's credit (#1506)");
            // Even a file first created after the fallback is collectible.
            File.use(oldPaths[1], "w", { arg f; f.write("very late") });
            ("touch -t 202001010000 " ++ oldPaths[1].shellQuote).systemCmd;
            engine.deleteStaleParts;
            check.(File.exists(oldPaths[1]).not and: { File.exists(sibling) },
                "files: a later sweep distinguishes retired and live instances of the same PID (#1506)");
            (oldPaths ++ [sibling]).do({ arg file; File.delete(file) });
        }.value;
        held = memory[\held];
        paths = ["L", "R"].collect({ arg side; folder +/+ "strata-buf9-%-%-orphan-%.wav".format(thisProcess.pid, engine.instanceTag, side) });
        memory[\held] = held + 1000;   // the give-up's claim
        engine.reserveTempWrite;
        engine.memoryScratchOrphan(paths, 1000);
        reap.value;
        check.(memory[\held] == (held + 1000) and: { engine.areaState[\files][\memory][\orphans].size == 1 },
            "files: a give-up's temporaries stay known and their room held while a queued write may still make them (#1404; held %)".format(memory[\held] - held));
        {
            var writer;
            File.use(paths[0], "w", { arg f; f.write("done") });
            writer = File(paths[1], "w"); writer.write("header"); writer.flush;
            reap.value;
            writer.write(".".dup(2500).join); writer.flush;
            check.(paths.every({ arg path; File.exists(path).not }) and: { writer.pos > 2500 }
                and: { memory[\held] == (held + 1000) } and: { engine.areaState[\files][\memory][\orphans].size == 1 },
                "files: unlinking an open server file does not return its reservation while the writer can still allocate (#1507)");
            writer.close;
            engine.areaState[\files][\memory][\orphans].do({ arg entry; entry[\since] = Main.elapsedTime - engine.stalePartAge - 1 });
            reap.value;
            check.(memory[\held] == held and: { engine.areaState[\files][\memory][\orphans].isEmpty },
                "files: the bounded fallback returns an unlinked write's reservation (#1507)");
        }.value;
        {
            var count;
            memory[\held] = held + 1000; engine.reserveTempWrite; engine.memoryScratchOrphan(paths, 1000);
            command.(\analyzeBuffer, 4);
            count = engine.areaState[\onsets][\analyses][4];
            check.(waitFor.({ engine.bufferOnsetsPoll.value == engine.bufferOnsetsValue(4, count, false) })
                and: { memory[\held] == held } and: { memory[\orphans].isEmpty },
                "files: a later successful server fence ends an older give-up before its deadline (#1507)");
        }.value;
        {
            var obstacle = paths[0] +/+ "contents";
            memory[\held] = held + 1000; engine.reserveTempWrite; engine.memoryScratchOrphan(paths, 1000);
            File.mkdir(paths[0]); File.use(obstacle, "w", { arg f; f.write("block an unlink") });
            File.use(paths[1], "w", { arg f; f.write("right") });
            engine.areaState[\files][\memory][\orphans].last[\since] = Main.elapsedTime - engine.stalePartAge - 1;
            reap.value;
            check.(File.exists(obstacle) and: { memory[\held] == (held + 1000) },
                "files: a failed unlink keeps its cleanup credit even at the fallback deadline (#1505)");
            File.delete(obstacle); reap.value;
            check.(File.exists(paths[0]).not and: { memory[\held] == held },
                "files: retrying the failed unlink restores its credit only once the path is gone (#1505)");
        }.value;
        memory[\held] = held + 1000;
        engine.reserveTempWrite;
        engine.memoryScratchOrphan(paths, 1000);
        engine.areaState[\files][\memory][\orphans].last[\since] = Main.elapsedTime - engine.stalePartAge - 1;
        reap.value;
        check.(memory[\held] == held and: { engine.areaState[\files][\memory][\orphans].isEmpty },
            "files: a give-up's temporaries that never come are let go after stalePartAge (#1404; held %)".format(memory[\held] - held));
    };
};

// .part files a crash left in scratchDir (scratch takes) and its parent
// (saveBuffer's dated files) are deleted at alloc. alloc runs before the
// check can point scratchDir away from ~/dust, so the deletion is checked
// through deleteStaleParts (the check routine checks alloc calls it). Only
// .part files older than stalePartAge go: a fresh one may be a write still
// running in another engine instance (a script reload in the same sclang
// session runs alloc while the old engine writes).
// Only the names Strata's own writes give go there (#1928): a save's or
// scratch take's part and its mover acknowledgment and failure files, and a
// load snapshot; a player's own .part file in the audio folder (a partial
// download, or one named like a part without its 32-digit tag) stays,
// however old. Each name Strata writes there: <name>.<instanceTag>-
// <generation>-<wavTag>.part (a save's or take's), its .ack.part and
// .fail.part, a load snapshot's -L, -R and -LR parts.
var checkStaleParts = {
    var info, data, savePath, file, count, hex = "0123456789ABCDEF0123456789ABCDEF";
    var stale = ["buf2.wav.1-17-%.part", "buf2.wav.1-17-%.ack.part", "buf2.wav.1-18-%.fail.part"].collect(_.format(hex))
        ++ ["strata-load-9999999999-4.2-5-L.part", "strata-load-9999999999-4.2-5-R.part", "strata-load-9999999999-4.2-5-LR.part"];
    var foreign = ["x.part", "song.wav.part", "buf2.wav.17.part", "x.12-3.part", "mix.2024-05.part",
        "buf2.wav.1-17-%.part".format(hex.drop(1)), "strata-load-9999999999-4.2-5-LRX.part"];
    info = [engine.scratchDir, engine.scratchDir.withoutTrailingSlash.dirname];
    info.do({ arg dir;
        File.mkdir(dir);
        (stale ++ foreign).do({ arg name;
            File.use(dir +/+ name, "w", { arg text; text.write("stale") });
            ("touch -t 202001010000 " ++ (dir +/+ name).shellQuote).systemCmd;  // a crash long ago
        });
        File.use(dir +/+ "buf3.wav.1-5-%.part".format(hex), "w", { arg text; text.write("running") });
        File.use(dir +/+ "keep.txt", "w", { arg text; text.write("keep") });
    });
    engine.tryPerform(\deleteStaleParts);
    check.(info.every({ arg dir; stale.every({ arg name; File.exists(dir +/+ name).not }) and: { File.exists(dir +/+ "keep.txt") } }),
        "deleteStaleParts deletes old .part files in scratchDir and its parent, and nothing else");
    check.(info.every({ arg dir; foreign.every({ arg name; File.exists(dir +/+ name) }) }),
        "files: deleteStaleParts leaves a .part file Strata did not name in scratchDir and its parent, however old (#1928; left: %)".format(
            info.collect({ arg dir; foreign.select({ arg name; File.exists(dir +/+ name) }) })));
    check.(info.every({ arg dir; File.exists(dir +/+ "buf3.wav.1-5-%.part".format(hex)) }),
        "deleteStaleParts keeps a fresh .part file (a write that may still be running)");
    // the wavTag is asHexString's, uppercase only (#2057): a part name with
    // 32 lowercase digits is not Strata's and stays, however old
    {
        var upper = "buf4.wav.1-17-%.part".format(hex), lower = "buf4.wav.1-17-%.part".format(hex.toLower);
        info.do({ arg dir; [upper, lower].do({ arg name;
            File.use(dir +/+ name, "w", { arg text; text.write("stale") });
            ("touch -t 202001010000 " ++ (dir +/+ name).shellQuote).systemCmd;
        }) });
        engine.tryPerform(\deleteStaleParts);
        check.(info.every({ arg dir; File.exists(dir +/+ upper).not and: { File.exists(dir +/+ lower) } }),
            "files: deleteStaleParts deletes an old part with Strata's uppercase tag and keeps one with 32 lowercase digits in scratchDir and its parent (#2057; left: %)".format(
                info.collect({ arg dir; [upper, lower].select({ arg name; File.exists(dir +/+ name) }) })));
        info.do({ arg dir; [upper, lower].do({ arg name; File.delete(dir +/+ name) }) });
    }.value;
    // the parts 3.9.0's saves and scratch takes left, named before the
    // wavTag (#2058): <date>-<time>-buf<n>[-loop][-<count>].wav.<instanceTag>-
    // <generation>.part in the audio folder (buffer_save_path's names) and
    // buf<n>.wav.<instanceTag>-<generation>.part in scratchDir (a scratch
    // take's), and the empty acknowledgment and failure files 3.9.0's mover
    // left beside each (.ack.part, .fail.part, #2140). Old ones go; a
    // near-miss of each, a name of one folder in the other and a fresh one stay
    {
        var scratch = info[0], audio = info[1];
        var old = [[audio, "20251125-101500-buf2.wav.1-17.part"], [audio, "20251125-101500-buf3-loop-2.wav.12-4.part"],
            [audio, "20251125-101500-buf8-3.wav.1-5.part"], [scratch, "buf2.wav.1-17.part"],
            [audio, "20251125-101500-buf2.wav.1-17.ack.part"], [audio, "20251125-101500-buf3-loop-2.wav.12-4.fail.part"],
            [scratch, "buf2.wav.1-17.ack.part"], [scratch, "buf2.wav.1-17.fail.part"]];
        var near = [[audio, "20251125-1015-buf2.wav.1-17.part"], [audio, "20251125-101500-buf2.wav.17.part"],
            [audio, "20251125-101500-buf2-take.wav.1-17.part"], [audio, "buf2.wav.1-17.part"],
            [scratch, "buf2.wav.1-17-3.part"], [scratch, "buf.wav.1-17.part"], [scratch, "20251125-101500-buf2.wav.1-17.part"],
            [audio, "x.12-3.ack.part"], [audio, "20251125-101500-buf2.wav.1-17.done.part"], [scratch, "buf2.wav.1-17.ack.fail.part"],
            [scratch, "buf2.wav.1-17.ack"], [audio, "buf2.wav.1-17.ack.part"], [scratch, "20251125-101500-buf2.wav.1-17.fail.part"]];
        var fresh = [audio, "20251125-101500-buf5.wav.1-3.part"];
        (old ++ near).do({ arg pair;
            File.use(pair[0] +/+ pair[1], "w", { arg text; text.write("stale") });
            ("touch -t 202001010000 " ++ (pair[0] +/+ pair[1]).shellQuote).systemCmd;
        });
        File.use(fresh[0] +/+ fresh[1], "w", { arg text; text.write("running") });
        engine.tryPerform(\deleteStaleParts);
        check.(old.every({ arg pair; File.exists(pair[0] +/+ pair[1]).not }),
            "files: deleteStaleParts deletes 3.9.0's old save parts in the audio folder and scratch-take parts in scratchDir, and its mover's acknowledgment and failure files beside them (#2058, #2140; left: %)".format(
                old.select({ arg pair; File.exists(pair[0] +/+ pair[1]) }).collect(_.at(1))));
        check.(near.every({ arg pair; File.exists(pair[0] +/+ pair[1]) }) and: { File.exists(fresh[0] +/+ fresh[1]) },
            "files: deleteStaleParts keeps near-misses of 3.9.0's part names, each folder's name in the other and a fresh one (#2058; gone: %)".format(
                (near ++ [fresh]).reject({ arg pair; File.exists(pair[0] +/+ pair[1]) }).collect(_.at(1))));
        (old ++ near ++ [fresh]).do({ arg pair; File.delete(pair[0] +/+ pair[1]) });
    }.value;
    check.(engine.respondsTo(\stalePartAge) and: { engine.stalePartAge >= 60 },
        "stalePartAge is at least a minute (%)".format(engine.tryPerform(\stalePartAge)));
    info.do({ arg dir; (["keep.txt", "buf3.wav.1-5-%.part".format(hex)] ++ stale ++ foreign).do({ arg name; File.delete(dir +/+ name) }) });
    checkStaleTempFiles.value;
    checkMemoryOrphans.value;
    // A write still interleaving survives deleteStaleParts, and its .part
    // name carries this engine instance's tag, so two instances' writes
    // to one path never share a .part file
    engine.writeChunkWait = 0.02;          // the 16 s interleave now takes about 2 s
    savePath = engine.scratchDir +/+ "running.wav";
    count = saveResults.value.size;
    command.(\saveBuffer, 7, savePath, 0, 1);
    0.5.wait;
    data = PathName(engine.scratchDir).files.collect(_.fileName).select({ arg name; name.endsWith(".part") });
    check.(engine.respondsTo(\instanceTag) and: { data.size == 1 }
        and: { data[0].beginsWith("running.wav." ++ engine.instanceTag ++ "-") },
        "a .part name carries the engine instance's tag (got %)".format(data));
    engine.tryPerform(\deleteStaleParts);
    check.(waitFor.({ File.exists(savePath) }, 10), "a write in progress survives deleteStaleParts");
    // its report arrives a moment after the rename: wait, so no later window counts it
    waitFor.({ saveReportsAfter.(count).notEmpty });
    engine.writeChunkWait = 0.001;
    file = SoundFile.openRead(savePath);
    check.(file.notNil and: { file.numFrames == engine.bufferFrames[7] }, "and holds every frame");
    file !? { file.close };
    File.delete(savePath);
};

// fileDecodes accepts a header count up to loadShortfallFrames more than
// the frames that decode (asking a good file for more frames than it has
// stands in for such a header), and rejects anything beyond
var checkDecodeShortfall = { arg stereoPath, longPath;
    var decodes = { arg path, frames;
        var file = SoundFile.openRead(path), result = engine.fileDecodes(file, frames);
        file.close;
        result
    };
    check.(decodes.(stereoPath, 11025) and: { decodes.(longPath, 22050 * 16) },
        "fileDecodes accepts files that decode in full (one chunk and many)");
    check.(decodes.(stereoPath, 11025 + engine.loadShortfallFrames)
        and: { decodes.(stereoPath, 11025 + engine.loadShortfallFrames + 1).not },
        "fileDecodes tolerates a shortfall of loadShortfallFrames (%) and no more".format(engine.loadShortfallFrames));
};
// A 60 s slot on a high engine of its own (h.startEngine with a high
// setting of 60 s, a Pi 4 model and plenty of memory) saves 60 s of stereo
// 16-bit, every frame in place, and posts the time it took. Its chunk wait
// is set shorter than a chunk takes, so the interleave falls behind its
// clock: a message sent while it runs must still be handled before it ends.
// A confirmed write longer than a standard slot (a long save, scratch take
// or analysis) removes its two temporary float files in a child (#1828, as
// #1682 did for analyses): the call returns with the write's credit still
// held, and only the child's end releases it, once both names are gone. A
// standard slot's are removed in the call, and so are an unconfirmed
// write's, which still waits for its fence (held as an orphan).
var checkLongTempRemoval = {
    var rate = server.sampleRate.asInteger, standard = engine.standardBufferSeconds * rate;
    var paths = ["save left's.wav", "save right.wav"].collect({ arg name; scratchRoot +/+ name });
    var make = { paths.do({ arg path; File.use(path, "w", { arg f; f.write("test") }) }) };
    var before = engine.tempWritesInUse, children = engine.areaState[\files][\tempRemovals] ? 0, retained, shortGone;
    make.value;
    check.(engine.reserveTempWrite, "files: reserved a credit for the long removal check");
    if (engine.respondsTo(\removeLongTemps)) { engine.removeLongTemps(paths, 0) } { engine.finishTempWrite(paths, 0, true) };
    retained = engine.tempWritesInUse == (before + 1);
    waitFor.({ engine.tempWritesInUse == before });
    check.(retained and: { engine.tempWritesInUse == before } and: { paths.every({ arg path; File.exists(path).not }) }
        and: { (engine.areaState[\files][\tempRemovals] ? 0) == (children + 1) }
        and: { engine.tryPerform(\longTempWrite, true, standard + 1, rate) == true },
        "files: a long write's temporary removal relinquishes the command thread and holds its credit until both are gone (#1828; held at return %)".format(retained));
    make.value;
    engine.reserveTempWrite;
    engine.finishTempWrite(paths, 0, true);
    shortGone = (engine.tempWritesInUse == before) and: { paths.every({ arg path; File.exists(path).not }) };
    check.(shortGone and: { (engine.areaState[\files][\tempRemovals] ? 0) == (children + 1) }
        and: { engine.tryPerform(\longTempWrite, true, standard, rate) == false }
        and: { engine.tryPerform(\longTempWrite, false, standard + 1, rate) == false },
        "files: a standard slot's or an unconfirmed write's temporaries are removed in the call (#1828)");
};
var checkLongSave = {
    var root = scratchRoot +/+ "long-save", rate = server.sampleRate.asInteger, frames = 60 * rate;
    var write = { arg path, text; File.use(path, "w", { arg file; file.write(text) }) };
    var ramp = { arg frame; ((frame % 1000) / 1000 - 0.5) * 0.8 };
    var other, sourcePath = root +/+ "ramp.wav", savePath = root +/+ "saved/ramp.wav", file, data, start, seconds;
    var heard, ping, parts, partSeen, period = (0 .. 999).collect(ramp), children, credits;
    File.mkdir(root);
    write.(root +/+ "performance.data", "performance high\nbuffer_seconds 60\n");
    write.(root +/+ "model", "Raspberry Pi 4 Model B Rev 1.4");
    write.(root +/+ "meminfo", "MemTotal:        8000000 kB\nMemFree:         6000000 kB\nMemAvailable:    7000000 kB\n");
    // left the ramp, right its negative, a second at a time
    file = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16").numChannels_(2).sampleRate_(rate);
    file.openWrite(sourcePath);
    h.writePeriodicSeconds(file, period, 60, rate);
    file.close;
    other = h.startEngine((settingsDir: root, modelPath: root +/+ "model", meminfoPath: root +/+ "meminfo"));
    h.commandTo(other, \loadBuffer, 0, sourcePath, 0);
    check.(other.bufferSeconds == 60 and: { waitFor.({ other.bufferFrames[0] == frames }, 10) },
        "files: a 60 s file fills a high engine's 60 s slot (% frames)".format(other.bufferFrames[0]));
    // the ping goes out once the interleave has opened its .part file, and
    // its handler notes whether the save was still running (the .part there,
    // the file not yet in place)
    parts = { (savePath ++ ".*.part").pathMatch };
    ping = OSCFunc({ heard = parts.value.notEmpty and: { File.exists(savePath).not } }, '/strataCheckSavePing');
    other.writeChunkWait = 0.0001;
    reports = saveResults.value.size;
    start = Main.elapsedTime;
    children = other.areaState[\files][\tempRemovals] ? 0;
    credits = other.tempWritesInUse;
    h.commandTo(other, \saveBuffer, 0, savePath, 0, 1);
    while { parts.value.isEmpty and: { File.exists(savePath).not } and: { (Main.elapsedTime - start) < 30 } } { 0.001.wait };
    partSeen = parts.value.notEmpty;
    NetAddr.localAddr.sendMsg('/strataCheckSavePing');
    waitFor.({ File.exists(savePath) }, 120);
    seconds = Main.elapsedTime - start;
    0.2.wait;
    ping.free;
    check.(saveReportsAfter.(reports) == [[0, 1, false]],
        "files: a 60 s save is reported written once it is in place (got %)".format(saveReportsAfter.(reports)));
    check.(partSeen and: { heard == true },
        "files: a message sent while a long save interleaves is handled before it ends (.part seen %, heard during it %)".format(
            partSeen, heard));
    check.(waitFor.({ other.tempWritesInUse == credits }) and: { (other.areaState[\files][\tempRemovals] ? 0) == (children + 1) },
        "files: a 60 s save removes its temporary float files in a child, and its credit returns (#1828; children %)".format(
            (other.areaState[\files][\tempRemovals] ? 0) - children));
    file = SoundFile.openRead(savePath);
    // every frame equals the source's, read in chunks (never one 23 MB array)
    data = if (file.notNil) { h.sameFrames(file, sourcePath) } { [1, 0] };
    file !? { file.close };
    check.(file.notNil and: { file.numChannels == 2 } and: { file.numFrames == frames } and: { file.sampleFormat == "int16" }
        and: { file.sampleRate == rate } and: { data[0] == 0 } and: { data[1] == frames },
        "files: a 60 s save writes 60 s of stereo 16-bit, every frame in place (% frames in % s; largest error %)".format(
            file !? _.numFrames, seconds.round(0.01), data[0]));
    h.freeEngine(other);
    File.delete(sourcePath); File.delete(savePath);
};
// A short temporary file (the server's write ran out of disk) fails the
// save: simulated by asking for more frames than the slot's buffers hold,
// which the server's /b_write clips to the buffer's end. The file already
// at the path is kept, no .part is left, and the newest write's entry goes.
var checkShortWrite = { arg stereoPath;
    var dir = scratchRoot +/+ "short-write", savePath = dir +/+ "kept.wav", file, kept, count;
    File.mkdir(dir);
    File.copy(stereoPath, savePath);
    command.(\loadBuffer, 6, stereoPath, 0); h.awaitLoad(6);
    engine.bufferFrames[6] = engine.buffersL[6].numFrames + 100;
    count = saveResults.value.size;
    command.(\saveBuffer, 6, savePath, 0, 1);
    3.0.wait;
    check.(saveReportsAfter.(count) == [[6, savesSent.(6), true]],
        "files: a save whose temporary file is short is reported failed (got %)".format(saveReportsAfter.(count)));
    engine.bufferFrames[6] = 11025;
    file = SoundFile.openRead(savePath);
    kept = file.notNil and: { file.numFrames == 11025 } and: { file.sampleRate == 22050 };
    file !? { file.close };
    check.(kept and: { PathName(dir).files.collect(_.fileName) == ["kept.wav"] }
        and: { engine.writeGenerations[savePath.standardizePath].isNil },
        "files: a save whose temporary file is short keeps the old file and leaves no .part (left: %)".format(
            PathName(dir).files.collect(_.fileName)));
    command.(\clearBuffer, 6); h.awaitSync;
    File.delete(savePath);
};
// A memory folder that can no longer take a temporary file after the start
// (#1827: another program filled its file system) fails one save or one
// analysis, and every later save and analysis stages on storage and
// succeeds, even once nothing is held, until a fresh measurement (a claim
// after memoryScratchRetrySeconds asks the start's shell again) finds room.
// A folder of the check's own under /dev/shm: blocked by chmod 500, so the
// server cannot create a file in it (a tmpfs with no room or inodes left,
// where libsndfile cannot even write a header), whose shell's chmod 700 then
// unblocks it; short by a slot that claims more frames than its buffers hold
// (the server's /b_write clips to the buffer's end, as a full disk cuts it).
// Each attempt is [command, staged in the memory folder, succeeded].
var checkFullMemoryFolder = {
    var memory = engine.areaState[\files][\memory], slot = 5, uid = engine.processUid;
    var root = "/dev/shm/strata-check-full-" ++ thisProcess.pid, savedRoot = engine.areaState[\files][\memoryRoot];
    var left = engine.buffersL[slot], folder, held, staged, budget, attempt, remeasure, round, results = List.new(4), remeasured = List.new(4);
    if (uid.isNil or: { File.type("/dev/shm") != \directory }) {
        h.notMeasured("files: a memory folder that fills after the start stages later saves and analyses on storage (#1827): no /dev/shm here");
    } {
        File.mkdir(root);
        ("chmod 700 " ++ root.shellQuote).systemCmd;
        engine.bufferOnsetsPoll.start;
        protect {
            engine.areaState[\files][\memoryRoot] = root;
            engine.startMemoryScratch;
            waitFor.({ engine.memoryScratchFolder.notNil });
            folder = engine.memoryScratchFolder;
            held = memory[\held];
            // a /dev/shm under the reserve (Docker's default 64 MB, about 9 MB
            // free: buffers.scd's checkMemoryScratch; the runner's containers
            // have 128 MB, #1827): a budget for these files,
            // which a short round's claim must fit (a whole standard slot and
            // 4096 frames, two float channels: tempFloatBytes, 6.2 MB). Only
            // there does it take the folder back itself, since a measurement
            // of no room rightly leaves it short; the remeasure records the
            // flag before this (#1827's review)
            budget = {
                var need = engine.tempFloatBytes(left.numFrames + 4096) + 1048576;
                if (memory[\room] < need) {
                    memory[\room] = need;
                    memory[\short] = false;
                };
            };
            budget.value;
            command.(\loadBuffer, slot, stereoPath, 0); h.awaitLoad(slot);
            engine.buffersL[slot] = (write: { arg self, path ... args;
                staged = folder.notNil and: { path.dirname.withTrailingSlash == folder };
                left.write(path, *args)
            }, numFrames: left.numFrames, bufnum: left.bufnum);
            // succeeded: true for a report of success, false for one of
            // failure naming the command's number, nil for no such report
            attempt = { arg kind, short = false;
                var n, count, number, report, ok, frames = engine.bufferFrames[slot];
                staged = nil;
                if (short) { engine.bufferFrames[slot] = left.numFrames + 4096 };
                if (kind == \saveBuffer) {
                    n = saveResults.value.size;
                    command.(\saveBuffer, slot, scratchRoot +/+ "full-memory.wav", 0, 1);
                    number = savesSent.(slot);
                    engine.bufferFrames[slot] = frames;
                    waitFor.({ saveResults.value.size > n }, 5);
                    report = saveResults.value.copyToEnd(n);
                    ok = case { report == [[slot, number, false]] } { true } { report == [[slot, number, true]] } { false };
                } {
                    command.(\analyzeBuffer, slot);
                    engine.bufferFrames[slot] = frames;
                    count = engine.areaState[\onsets][\analyses][slot];
                    waitFor.({ [true, false].any({ arg failed; engine.bufferOnsetsPoll.value == engine.bufferOnsetsValue(slot, count, failed) }) }, 5);
                    ok = case { engine.bufferOnsetsPoll.value == engine.bufferOnsetsValue(slot, count, false) } { true }
                        { engine.bufferOnsetsPoll.value == engine.bufferOnsetsValue(slot, count, true) } { false };
                };
                [kind, staged, ok]
            };
            // a claim past the retry time asks the shell again (and stages on
            // storage itself); its answer takes the folder back when it finds
            // room, and leaves it short when it finds none (the flag read
            // before budget, which takes it back itself only then). Each
            // entry: [measured, the room it found > 0, short after it,
            // claimable again]
            remeasure = {
                var asked = memory[\measures], measured, found, short;
                memory[\retryAt] = 0;
                engine.memoryScratchClaim(0);
                measured = waitFor.({ memory[\measured] == (asked + 1) });
                found = memory[\room] > 0;
                short = memory[\short];
                budget.value;
                remeasured.add([measured, found, short,
                    engine.memoryScratchClaim(0) !? { engine.memoryScratchRelease(0); true } ? false]);
            };
            round = { arg first, second, blocked;
                var each;
                if (blocked) { ("chmod 500 " ++ folder.withoutTrailingSlash.shellQuote).systemCmd };
                each = [attempt.(first, blocked.not), attempt.(second), attempt.(first)];
                results.add(each);
                remeasure.value;
                each == [[first, true, false], [second, false, true], [first, false, true]]
            };
            check.([round.(\saveBuffer, \analyzeBuffer, true), round.(\analyzeBuffer, \saveBuffer, true),
                round.(\saveBuffer, \analyzeBuffer, false), round.(\analyzeBuffer, \saveBuffer, false)].every(_.value)
                and: { memory[\held] == held },
                "files: a memory folder that fills after the start fails one save or analysis, then stages on storage until a fresh measurement finds room (#1827; blocked, then short, each [command, in the memory folder, succeeded]: %; held % more)".format(
                    results.asArray, memory[\held] - held));
            // which case ran: the take-back only where a measurement finds
            // room (Docker's runs have a 128 MB /dev/shm for it; under 64 MB
            // it is short at every measurement, and only that is checked)
            check.(remeasured.size == 4 and: { remeasured.every({ arg each;
                    (each[0] == true) and: { each[2] == each[1].not } and: { each[3] == true } }) },
                "files: a claim after the retry time measures the memory folder again, and its answer takes it back when it finds room (#1827; %; each [measured, room found, short after, claimable]: %)".format(
                    if (remeasured.any({ arg each; each[1] == true })) {
                        "the take-back measured: room found in % of % measurements".format(remeasured.count({ arg each; each[1] == true }), remeasured.size)
                    } { "the take-back not measured: no room found here, only staying short checked" },
                    remeasured.asArray));
            // nothing of the attempts' left in the folder but its marker
            check.(waitFor.({ (folder +/+ "*").pathMatch.reject({ arg path; path == memory[\marker] }).isEmpty }, 3),
                "files: the attempts leave nothing in the memory folder but its marker (#1827; left %)".format(
                    (folder +/+ "*").pathMatch.reject({ arg path; path == memory[\marker] }).collect(_.basename)));
        } {
            engine.buffersL[slot] = left;
            engine.bufferOnsetsPoll.stop;
            folder !? { ("chmod 700 " ++ folder.withoutTrailingSlash.shellQuote).systemCmd };
            engine.areaState[\files][\memoryRoot] = savedRoot;
            engine.startMemoryScratch;
            command.(\clearBuffer, slot); h.awaitSync;
            File.delete(scratchRoot +/+ "full-memory.wav");
            folder !? { (folder +/+ "*").pathMatch.do({ arg path; File.delete(path) }); File.delete(folder.withoutTrailingSlash) };
            File.delete(root);
        };
    };
};
// An sclang error inside a write's routine (injected through
// interleaveFaultHook, which interleaveFiles calls with the output path, a
// stage and the sound files it has open: \start before it opens any, \open
// once the temporary files and the output are open) still ends the save: one
// failed report, its writeGenerations entry gone, no temporary float or .part
// file left, and every sound file it had opened closed. Slot 5 (index 4)
// holds the stereo file.
var checkWriteFault = { arg stage;
    var dir = scratchRoot +/+ "fault-" ++ stage, savePath = dir +/+ "broken.wav", count, temps = tempFloatFiles.value;
    var left, seen;
    File.mkdir(dir);
    count = saveResults.value.size;
    engine.tryPerform(\interleaveFaultHook_, { arg path, at, openFiles;
        if (at == stage) { seen = openFiles.copy; Error("injected write fault").throw };
    });
    command.(\saveBuffer, 4, savePath, 0, 1);
    1.0.wait;
    engine.tryPerform(\interleaveFaultHook_, nil);
    left = (tempFloatFiles.value - temps).asArray ++ PathName(dir).files.collect(_.fileName);
    check.(saveReportsAfter.(count) == [[4, savesSent.(4), true]],
        "files: a save whose routine throws (%) is reported failed, once (got %)".format(stage, saveReportsAfter.(count)));
    check.(engine.writeGenerations[savePath.standardizePath].isNil and: { left.isEmpty },
        "files: and leaves no writeGenerations entry, temporary or .part file (%; left: %)".format(stage, left));
    check.(seen.notNil and: { seen.size == (if (stage == \open) { 3 } { 0 }) } and: { seen.every({ arg file; file.isOpen.not }) },
        "files: and closes every sound file it had opened (%: % opened, open now: %)".format(
            stage, seen !? _.size, seen !? { seen.count(_.isOpen) }));
};
// A save onto a folder (mv -f would move the file into it) fails: one
// failed report, the folder and its contents unchanged, no .part beside it
var checkSaveOntoFolder = {
    var dir = scratchRoot +/+ "onto-folder", savePath = dir +/+ "taken.wav", count, inside, beside;
    File.mkdir(savePath);
    File.use(savePath +/+ "inside.txt", "w", { arg text; text.write("keep") });
    count = saveResults.value.size;
    command.(\saveBuffer, 4, savePath, 0, 1);
    1.0.wait;
    inside = PathName(savePath).files.collect(_.fileName);
    beside = PathName(dir).files.collect(_.fileName);
    check.(saveReportsAfter.(count) == [[4, savesSent.(4), true]],
        "files: a save onto a folder is reported failed (got %)".format(saveReportsAfter.(count)));
    check.(PathName(savePath).isFolder and: { inside == ["inside.txt"] } and: { beside.isEmpty }
        and: { engine.writeGenerations[savePath.standardizePath].isNil },
        "files: and leaves the folder as it was, with no .part beside it (inside %, beside %)".format(inside, beside));
    File.delete(savePath +/+ "inside.txt"); File.delete(savePath);
};
// sclang's systemCmd cuts its line at 1022 characters without an error
// (#2095): every engine systemCmd goes through boundedSystemCmd, which
// refuses a longer line before a shell sees it. A stale writer's receipt
// beside a save's destination makes the save, once interleaved, unlink that
// writer's part through it. libsndfile opens a path of at most 1024 bytes,
// so the save's own part stays under that and the apostrophes (each '\''
// in the quoted line) carry the unlink line past the limit. Such a save is
// refused (reported failed) and deletes nothing, with or without an
// apostrophe at the cut (where the cut line would unlink the truncated
// path: a decoy here). The same destination with no receipt saves.
var checkLongSavePaths = {
    var limit = engine.tryPerform(\systemCmdLimit) ? 1022, marker = scratchRoot +/+ "bounded-line-marker";
    var touch = { arg size; var line = "touch " ++ marker.shellQuote; line ++ " ".dup(size - line.size).join };
    var root = File.realpath(scratchRoot) +/+ "long-paths", dir = root, levels = List[root];
    // a crashed writer's token; the stem holds 20 apostrophes
    var token = "1000-7-0123456789ABCDEF0123456789ABCDEF", stem = "p'".dup(20).join ++ String.fill(80, $p);
    var decoy, line, count;
    var frames = { arg name; SoundFile.openRead(name) !? { arg sf; var n = sf.numFrames; sf.close; n } };
    var ran = { arg size; var answer;
        if (File.exists(marker)) { File.delete(marker) };
        answer = engine.tryPerform(\boundedSystemCmd, touch.(size));
        [answer, File.exists(marker)]
    };
    check.(engine.respondsTo(\boundedSystemCmd) and: { ran.(limit) == [0, true] } and: { ran.(limit + 1) == [nil, false] },
        "files: boundedSystemCmd runs a line of % characters and refuses one longer, running nothing (#2095; got % and %)".format(
            limit, ran.(limit), ran.(limit + 1)));
    if (File.exists(marker)) { File.delete(marker) };
    // the folder and stem take 951 bytes, 1011 quoted, so the unlink line's
    // first 1022 characters end just after the next apostrophe's '\'
    while { (951 - stem.size - 1 - dir.size) > 201 } { dir = dir +/+ String.fill(200, $d); levels.add(dir) };
    dir = dir +/+ String.fill(951 - stem.size - 1 - dir.size - 1, $e); levels.add(dir);
    File.mkdir(dir);
    decoy = dir +/+ stem ++ "'";
    File.use(decoy, "w", { arg f; f.write("decoy") });
    [["without an apostrophe at the cut", stem ++ "y.wav"], ["with an apostrophe at the cut", stem ++ "'.wav"]].do({ arg pair;
        var path = dir +/+ pair[1], receipt = engine.wavReceipt(path), part = path ++ "." ++ token ++ ".part", reports;
        line = "unlink " ++ part.shellQuote ++ " 2>/dev/null";
        File.copy(h.monoPath, path);
        File.mkdir(receipt.dirname);
        File.use(receipt, "w", { arg f; f.write(token) });
        File.use(part, "w", { arg f; f.write("stale") });
        count = saveResults.value.size;
        command.(\saveBuffer, 4, path, 0, 1);
        waitFor.({ saveReportsAfter.(count).notEmpty });
        0.3.wait;
        reports = saveReportsAfter.(count);
        check.((line.size > limit) and: { reports == [[4, savesSent.(4), true]] } and: { File.exists(part) }
            and: { File.exists(decoy) } and: { File.exists(receipt) } and: { frames.(path) == 4410 },
            "files: a save whose stale part's unlink line passes the limit (% characters, %; a % byte path) is refused, reported failed and deletes nothing (got %; part %, decoy %, receipt %, % frames)".format(
                line.size, pair[0], path.size, reports, File.exists(part), File.exists(decoy), File.exists(receipt), frames.(path)));
        [part, receipt, receipt.dirname, path].do({ arg name; if (File.exists(name)) { File.delete(name) } });
    });
    {
        var path = dir +/+ stem ++ "'.wav", reports;
        count = saveResults.value.size;
        command.(\saveBuffer, 4, path, 0, 1);
        waitFor.({ saveReportsAfter.(count).notEmpty });
        0.3.wait;
        reports = saveReportsAfter.(count);
        check.((reports == [[4, savesSent.(4), false]]) and: { frames.(path) == 11025 } and: { File.exists(decoy) },
            "files: a save to the same % byte path with no earlier writer is written and reported written (got %, % frames)".format(
                path.size, reports, frames.(path)));
        if (File.exists(path)) { File.delete(path) };
    }.value;
    File.delete(decoy);
    levels.reverse.do({ arg level; File.delete(level) });
};
// libsndfile keeps 1023 bytes of a path: given a 1024-byte part path it
// writes the part one byte short, and the rename, finding no part, took it
// for consumed and reported the save written with nothing in place. A save
// whose part path libsndfile would cut is refused before it writes,
// reported failed, and leaves no file; one byte shorter saves. Paths of
// eight lengths, so one part path takes 1024 bytes whatever the token's
// length (the fault hook names each part path at its interleave's start).
var checkSndfilePathLimit = {
    var root = File.realpath(scratchRoot) +/+ "sndfile-limit", dir = root, levels = List[root], seen = List.new, results = List.new;
    var limit = engine.tryPerform(\sndfilePathLimit) ? 1023;
    while { (975 - dir.size) > 230 } { dir = dir +/+ String.fill(200, $d); levels.add(dir) };
    File.mkdir(dir);
    engine.interleaveFaultHook = { arg part, stage; if (stage == \start) { seen.add(part.size) } };
    (975..982).do({ arg size;
        var path = dir +/+ String.fill(size - dir.size - 1, $f), count = saveResults.value.size, reports, left;
        command.(\saveBuffer, 4, path, 0, 1);
        waitFor.({ saveReportsAfter.(count).notEmpty });
        0.3.wait;
        reports = saveReportsAfter.(count);
        left = PathName(dir).files.collect(_.fileName).reject({ arg name; name == path.basename }).collect(_.size);
        results.add([size, seen.last, reports.collect(_.last), File.exists(path), left]);
        if (File.exists(path)) { File.delete(path) };
        PathName(dir).files.do({ arg each; File.delete(each.fullPath) });
    });
    engine.interleaveFaultHook = nil;
    levels.reverse.do({ arg level; File.delete(level) });
    // each [path bytes, part path bytes, failed, file in place, other names' lengths]
    check.(results.collect({ arg each; each[1] }).includes(limit + 1) and: {
        results.every({ arg each; var fits = each[1].notNil and: { each[1] <= limit };
            (each[2] == [fits.not]) and: { each[3] == fits } and: { each[4].isEmpty } })
    }, "files: a save whose part path libsndfile would cut (over % bytes) is refused and reported failed, leaving no file; a shorter one saves (got %)".format(
        limit, results));
};
// A save's mover markers sit beside its part, named from it: the
// acknowledgment 4 bytes longer, the failure file 5 (#2115). A part name of
// 251 bytes made a failure file's name the file system refuses (NAME_MAX,
// 255): its poll could never inspect it and the save was never reported;
// from 252 the mover could not make its acknowledgment and exited. Such a
// save is refused before the server writes, reported failed once, and the
// mover lives with nothing pending; a part name of 250 bytes saves. An
// engine of its own, as the refusal's absence kills the mover.
var checkMoverNameLimit = {
    var dir = File.realpath(scratchRoot) +/+ "mover-name-limit", noBoard = scratchRoot +/+ "no-board-model", other, mover;
    var limit = engine.tryPerform(\fileNameLimit) ? 255, results = List.new;
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = other.areaState[\waveform][\mover];
    h.commandTo(other, \loadBuffer, 0, stereoPath, 0); h.awaitLoad(0, other);
    0.2.wait; h.awaitSync;
    (250..255).do({ arg partName;
        // the part's suffix as this save's token will give it
        var suffix = ("." ++ other.wavPartToken(other.instVarAt(\writeCount) + 1) ++ ".part").size;
        var path = dir +/+ String.fill(partName - suffix, $n), count = saveResults.value.size, reports, left;
        h.commandTo(other, \saveBuffer, 0, path, 0, 1);
        waitFor.({ saveReportsAfter.(count).notEmpty }, 2);
        0.2.wait;
        reports = saveReportsAfter.(count);
        left = (path ++ ".*").pathMatch;
        results.add([partName, reports.collect(_.last), File.exists(path), mover[\alive] and: { mover[\exited].not }, mover[\pending], left.size]);
        ([path] ++ left).do({ arg name; if (File.exists(name)) { File.delete(name) } });
    });
    // each [part name bytes, failed per report, file in place, mover alive, pending, files left beside it]
    check.(results.every({ arg each; var fits = (each[0] + 5) <= limit;
        (each[1] == [fits.not]) and: { each[2] == fits } and: { each[3] } and: { each[4] == 0 } and: { each[5] == 0 }
    }), "files: a save whose part's failure-file name would pass % bytes is refused, reported failed once, the mover alive with nothing pending; a part name of 250 bytes saves (#2115; got %)".format(
        limit, results));
    // A rename handed a part of that length by another way (renameIntoPlace
    // itself) never goes to the mover, whose markers it could not name: it
    // renames by subprocess and reports once, and nothing waits on markers
    {
        var target = dir +/+ String.fill(251 - 9, $r), part = target ++ ".1-2.part", calls = List.new(2);
        File.copy(h.monoPath, part);
        other.renameIntoPlace(part, target, { arg written; calls.add(written) });
        waitFor.({ calls.notEmpty }, 2);
        0.2.wait;
        check.((calls.asArray == [true]) and: { File.exists(target) } and: { File.exists(part).not } and: { mover[\pending] == 0 }
            and: { mover[\alive] and: { mover[\exited].not } },
            "files: a rename whose part name (% bytes) leaves its mover markers no legal name goes by subprocess and reports once (#2115; got %, pending %, alive %)".format(
                part.basename.size, calls, mover[\pending], mover[\alive]));
        ([target, part] ++ (target ++ ".*").pathMatch).do({ arg name; if (File.exists(name)) { File.delete(name) } });
    }.value;
    h.freeEngine(other);
    File.delete(dir);
};
var tempFilesBefore = tempFloatFiles.value;

// The fixture runs with the old writer's first server port taken as it is
// chosen (STRATA_RESTART_TAKE_PORTS first), so every run exercises the
// retry on fresh ports (#1306), then once with every port it chooses taken
// by a socket answering /status (all): it gives up after three tries and
// exits 75, which reads as no free ports, never as a lost frame. A fixture
// still running at the deadline (no exit code) reads as that, too
if (thisProcess.platform.name == \linux) {
    var script = h.testDir +/+ "engine_check/fixtures/save-restart.py", portsUnavailable = 75, deadline = 105, grace = 30, status;
    // the program each fixture's session is started with (util-linux): the
    // area says so when it is missing, never runs the fixture without it
    // (its shell would exit 127, which reads as a lost frame)
    var setsid = "setsid";
    // Stop a fixture past its deadline with everything it started (#1342),
    // found from what its launch recorded, never by a name (other runs'
    // sclang and scsynth may share the machine). The fixture leads a
    // session of its own (setsid), so its pid, which its shell writes, is
    // also its session's id, kept by all it starts even once re-parented
    // away. SIGTERM goes to the fixture, while it is still that shell's
    // child, and its handler quits its writers as their subreaper. Once
    // the fixture has ended, or after `grace` s, every process left in the
    // session is killed, again until none runs (a fork in between, 5 s at
    // most), whether or not the fixture's end was already reported: a
    // process whose output is not the shell's (the writers log to files)
    // keeps nothing from reporting it (#1374). The result's left is true
    // when one still ran after those 5 s. Then its end is awaited (5 s)
    var stopFixture = { arg shell, pidFile, grace, result;
        var fixture = "p=$(cat " ++ pidFile.shellQuote ++ ") && case $p in ''|*[!0-9]*) false ;; esac";
        var session = "cat /proc/[0-9]*/stat 2>/dev/null | awk -v sid=\"$p\" '{ pid = $1; sub(/.*\\) /, \"\"); if ($4 == sid && $1 != \"Z\") print pid }'";
        var pid = if (File.exists(pidFile)) { File.readAllString(pidFile).stripWhiteSpace } { "" };
        (fixture ++ " && cat /proc/" ++ shell ++ "/task/*/children | tr ' ' '\\n' | grep -qx -- \"$p\" && kill -TERM \"$p\"").systemCmd;
        waitFor.({ result[\ended] or: { pid.isEmpty } or: { File.exists("/proc/" ++ pid).not } }, grace);
        result[\left] = ("{ " ++ fixture ++ "; } || exit 0; tries=0; while left=$(" ++ session ++ ") && [ -n \"$left\" ]; do "
            ++ "[ $tries -lt 50 ] || exit 1; kill -KILL $left 2>/dev/null; sleep 0.1; tries=$((tries + 1)); done").systemCmd != 0;
        if (result[\ended].not) { waitFor.({ result[\ended] }, 5) };
    };
    // Run `command` (it ends with the folder it writes in, which must not
    // exist yet) as a session's leader, through a shell of its own that
    // writes the command's pid and passes a signal of its own on to the
    // command's group (so the runner's timeout still reaches the fixture);
    // the result's exit is its status, or nil when it was still running at
    // `deadline` s and was stopped, and ended whether its end was reported
    var runFixture = { arg command, folder, deadline, grace;
        var result = (ended: false), pidFile = folder ++ ".pid", shell;
        shell = (setsid ++ " " ++ command ++ " " ++ folder.shellQuote ++ " & p=$!; echo $p > " ++ pidFile.shellQuote
            ++ "; trap 'kill -TERM -- -$p 2>/dev/null' INT TERM HUP; wait $p").unixCmd({ arg exit;
            result[\status] = exit; result[\ended] = true;
        });
        if (waitFor.({ result[\ended] }, deadline)) { result[\exit] = result[\status] } { stopFixture.(shell, pidFile, grace, result) };
        result
    };
    var fixture = { arg take, folder;
        var result = runFixture.("env STRATA_RESTART_TAKE_PORTS=" ++ take ++ " python3 " ++ script.shellQuote ++ " "
            ++ File.realpath("/proc/self/exe").shellQuote, scratchRoot +/+ folder, deadline, grace);
        if (result[\exit].isNil) {
            check.(false, "files: the save-restart fixture (%) did not finish within % s (the harness, not a lost frame)".format(take, deadline));
            if (result[\ended].not) {
                check.(false, "files: the save-restart fixture (%) was still running % s after it was stopped".format(take, grace + 5));
            };
            if (result[\left] == true) {
                check.(false, "files: the save-restart fixture (%) left a process in its session 5 s after the first SIGKILL (the harness, not a lost frame)".format(take));
            };
        };
        result[\exit]
    };
    // A fixture still running at its deadline is stopped before the area
    // goes on, with everything it started (#1342): a stub that notes
    // SIGTERM without obeying it, holds a UDP port and has a child and an
    // orphaned grandchild (re-parented away from it, holding its output).
    // Its run reads as unfinished, never as an exit status. Each of the
    // three ends by itself after `stubLife` s: a stop that fails, which the
    // check is there to catch, leaves no more than that of them (they
    // ignore or escape every SIGTERM the runner and the shell send)
    var stub = scratchRoot +/+ "stuck-fixture.py", stuck = scratchRoot +/+ "stuck", stubLife = 60, stubStarted, stubResult, pids, port;
    var obeying = scratchRoot +/+ "obeying-fixture.py", obeyed = scratchRoot +/+ "obeyed";
    // whether process `pid` runs (a zombie has ended)
    var running = { arg pid; ("grep -q '^State:[[:space:]]*[^Z]' /proc/" ++ pid.asInteger ++ "/status 2>/dev/null").systemCmd == 0 };
    if (("command -v " ++ setsid ++ " > /dev/null").systemCmd != 0) {
        check.(false, "files: the save-restart fixture needs % (util-linux) on PATH; without it neither fixture run was made (the harness, not a lost frame)".format(setsid));
    } {
        File.use(stub, "w", { arg file; file.write([
            "import os, signal, socket, subprocess, sys, time",
            "life = %".format(stubLife),
            "end = time.monotonic() + life",
            "folder = sys.argv[1]",
            "os.mkdir(folder)",
            "signal.signal(signal.SIGTERM, lambda signum, frame: open(os.path.join(folder, 'terminated'), 'w').close())",
            "udp = socket.socket(type=socket.SOCK_DGRAM)",
            "udp.bind(('127.0.0.1', 0))",
            "child = subprocess.Popen(['sleep', str(life)])",
            "subprocess.run(['sh', '-c', 'sleep \"$1\" & echo $! > \"$0/orphan\"', folder, str(life)])",
            "with open(os.path.join(folder, 'pids'), 'w') as pids:",
            "    pids.write(f'{udp.getsockname()[1]} {os.getpid()} {child.pid}\\n')",
            "while time.monotonic() < end:",
            "    time.sleep(1)",
            ""].join("\n")) });
        stubStarted = Main.elapsedTime;
        stubResult = runFixture.("python3 " ++ stub.shellQuote, stuck, 2, 1);
        pids = ["pids", "orphan"].collect({ arg name; var path = stuck +/+ name; if (File.exists(path)) { File.readAllString(path) } { "" } })
            .join(" ").split($ ).reject({ arg word; word.stripWhiteSpace.isEmpty }).collect(_.asInteger);
        port = if (pids.notEmpty) { pids.removeAt(0) } { 0 };
        check.(stubResult[\exit].isNil and: { File.exists(stuck +/+ "terminated") },
            "files: a fixture still running at its deadline reads as unfinished and gets SIGTERM itself, not only its shell (exit %)".format(stubResult[\exit]));
        check.(stubResult[\ended] and: { pids.size == 3 } and: { pids.every({ arg pid; running.(pid).not }) }
            and: { ("python3 -c \"import socket; socket.socket(type=socket.SOCK_DGRAM).bind(('127.0.0.1', " ++ port ++ "))\"").systemCmd == 0 }
            and: { Main.elapsedTime - stubStarted < 10 },
            "files: and, ignoring it, is killed with all it started (a child and an orphaned grandchild) before the area goes on, its port free and its end reported (pids %, still running %, % s)"
                .format(pids, pids.select(running), (Main.elapsedTime - stubStarted).round(0.1)));
        // A fixture that obeys SIGTERM but leaves a child whose output goes
        // to a file, as the real writers' logs do (#1374): its end is
        // reported at once, and the child must still be killed before the
        // area goes on. The child too ends by itself after `stubLife` s
        File.use(obeying, "w", { arg file; file.write([
            "import os, signal, subprocess, sys, time",
            "life = %".format(stubLife),
            "end = time.monotonic() + life",
            "folder = sys.argv[1]",
            "os.mkdir(folder)",
            "log = open(os.path.join(folder, 'child.log'), 'w')",
            "child = subprocess.Popen(['sleep', str(life)], stdout=log, stderr=log, stdin=subprocess.DEVNULL)",
            "open(os.path.join(folder, 'child'), 'w').write(str(child.pid))",
            "def term(signum, frame):",
            "    open(os.path.join(folder, 'terminated'), 'w').close()",
            "    os._exit(0)",
            "signal.signal(signal.SIGTERM, term)",
            "while time.monotonic() < end:",
            "    time.sleep(1)",
            ""].join("\n")) });
        stubStarted = Main.elapsedTime;
        stubResult = runFixture.("python3 " ++ obeying.shellQuote, obeyed, 2, 1);
        pids = if (File.exists(obeyed +/+ "child")) { [File.readAllString(obeyed +/+ "child").stripWhiteSpace.asInteger] } { [] };
        check.(stubResult[\exit].isNil and: { stubResult[\ended] } and: { File.exists(obeyed +/+ "terminated") }
            and: { pids.size == 1 } and: { pids.every({ arg pid; running.(pid).not }) } and: { stubResult[\left] != true }
            and: { Main.elapsedTime - stubStarted < 10 },
            "files: a fixture that obeys SIGTERM is stopped with the child it leaves, whose output is not the shell's, before the area goes on, though its end was already reported (#1374; ended %, child %, still running %, left %, % s)"
                .format(stubResult[\ended], pids, pids.select(running), stubResult[\left], (Main.elapsedTime - stubStarted).round(0.1)));
        pids.select(running).do({ arg pid; ("kill -KILL " ++ pid).systemCmd });
        status = fixture.("first", "restart");
        case
        { status.isNil } {}
        { status == portsUnavailable } {
            check.(false, "files: the save-restart fixture found no free ports for a writer in three tries (exit 75: the harness, not a lost frame)");
        } {
            check.(status == 0,
                "files: after an abrupt sclang restart, every stereo frame survives the old fallback's rename attempt");
        };
        status = fixture.("all", "restart-ports");
        if (status.notNil) {
            check.(status == portsUnavailable,
                "files: a writer whose every chosen port is taken ends the save-restart fixture as no free ports (exit 75), not a lost frame (exit %)".format(status));
        };
    };
};

check.(engine.tryPerform(\bufferSaveResultValue, 3, 2, true) == (((2 * 2) + 1) * engine.numBuffers + 3).asFloat
    and: { engine.tryPerform(\bufferSaveResultValue, 0, 1, false) == (2 * engine.numBuffers).asFloat },
    "bufferSaveResultValue is (save * 2 + failed) * numBuffers + slot index, a float");

check.(h.defaultScratchDir == (Platform.userHomeDir +/+ "dust/audio/strata/scratch/"),
    "scratch takes default to ~/dust/audio/strata/scratch/");
checkDecodeShortfall.(stereoPath, longPath);

// Slot 5 (index 4) holds the stereo file the saves below write
before = synthNames.(context.xg).size;
command.(\loadBuffer, 4, stereoPath, 0); h.awaitLoad(4);

// saveBuffer writes the valid region as a stereo 16-bit WAV
savePath = scratchRoot +/+ "saved/take-buf5.wav";
info = savesSent.(4); reports = saveResults.value.size;
command.(\saveBuffer, 4, savePath, 0, 1);
check.(waitFor.({ File.exists(savePath) }), "saveBuffer writes the file (creating its directory)");
1.0.wait;
check.(info.notNil and: { savesSent.(4) == (info + 1) }, "saveBuffer counts the slot's saves (% then %)".format(info, savesSent.(4)));
check.(saveReportsAfter.(reports) == [[4, savesSent.(4), false]],
    "a save that writes its file is reported once, written, with its slot and save number (got %)".format(
        saveReportsAfter.(reports)));
file = SoundFile.openRead(savePath);
check.(file.notNil and: { file.numChannels == 2 } and: { file.numFrames == 11025 }
    and: { file.sampleRate == 22050 } and: { file.sampleFormat == "int16" },
    "the saved file is stereo 16-bit at the content's rate, valid frames only");
if (file.notNil) {
    data = FloatArray.newClear(2 * 200);
    file.readData(data);
    file.close;
    check.(((data[200] - 0.5).abs < 0.001) and: { (data[201] + 0.25).abs < 0.001 },
        "the saved file interleaves left and right");
};
checkLoudSave.value;
// Two writes to one path back to back: the newer one wins, the file is never mixed
command.(\loadBuffer, 7, longPath, 0); h.awaitLoad(7);     // 16 s at 22050 Hz: a long interleave
savePath = scratchRoot +/+ "race/same.wav";
engine.writeChunkWait = 0.02;          // the long interleave now takes about 0.9 s
reports = saveResults.value.size;
command.(\saveBuffer, 7, savePath, 0, 1);
0.3.wait;                              // the first interleave is under way
command.(\saveBuffer, 4, savePath, 0, 1);                              // 11025 frames, 0.5 / -0.25
check.(waitFor.({ File.exists(savePath) }, 5), "back-to-back writes to one path produce the file");
2.0.wait;
check.(saveReportsAfter.(reports) == [[4, savesSent.(4), false]],
    "of two writes to one path only the newer is reported, written; the abandoned one reports nothing (got %)".format(
        saveReportsAfter.(reports)));
file = SoundFile.openRead(savePath);
check.(file.notNil and: { file.numChannels == 2 } and: { file.numFrames == 11025 } and: { file.sampleRate == 22050 },
    "an older write to the same path abandons: the file is the second write (got % frames)".format(file !? _.numFrames));
if (file.notNil) {
    data = FloatArray.newClear(2 * 11025);
    file.readData(data);
    file.close;
    check.(data.size == (2 * 11025) and: { (0..11024).every({ arg frame;
            ((data[frame * 2] - 0.5).abs < 0.001) and: { (data[(frame * 2) + 1] + 0.25).abs < 0.001 } }) },
        "the surviving file holds exactly the second write's samples");
};
// the other order: a short write then a long one; the long (newer) one wins
reports = saveResults.value.size;
command.(\saveBuffer, 4, savePath, 0, 1);
command.(\saveBuffer, 7, savePath, 0, 1);
3.0.wait;
check.(saveReportsAfter.(reports) == [[7, savesSent.(7), false]],
    "the newer long write is the one reported (got %)".format(saveReportsAfter.(reports)));
engine.writeChunkWait = 0.001;
file = SoundFile.openRead(savePath);
check.(file.notNil and: { file.numFrames == (22050 * 16) }, "a newer long write replaces an older short one");
file !? { file.close };
check.(PathName(savePath.dirname).files.collect(_.fileName) == [PathName(savePath).fileName],
    "no .part files are left beside the written file (got %)".format(PathName(savePath.dirname).files.collect(_.fileName)));
info = tempFloatFiles.value - tempFilesBefore;
check.(info.isEmpty, "no temporary float files are left behind (new: %)".format(info.asArray));

// A 16 s take at the server rate: the interleave finishes, every
// sample is in place (left ramp, right its negative) and the time is reported
rampValue = { arg frame; ((frame % 1000) / 1000 - 0.5) * 0.8 };
rampPeriod = (0 .. 999).collect(rampValue);
longWritePath = scratchRoot +/+ "long-server-rate.wav";
frames = (server.sampleRate * 16).asInteger;
file = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16").numChannels_(2).sampleRate_(server.sampleRate);
file.openWrite(longWritePath);
h.writePeriodicSeconds(file, rampPeriod, 16, server.sampleRate.asInteger);
file.close;
info = pollMessages.size;   // slot 8 reported 16 s before (at 22.05 kHz): only later reports count
command.(\loadBuffer, 7, longWritePath, 0); h.awaitLoad(7);
check.(engine.bufferFrames[7] == frames, "a 16 s file at the server rate fills slot 8");
// (its load number's thousands, #578: ((loads % 7) * 9 + 7) * 1000, then 16 s)
lengthValue = ((((engine.bufferLoads[7] % 7) * 9) + 7) * 1000) + 16;
check.(waitFor.({ pollMessages.copyToEnd(info).any({ arg msg; msg[2] == lengthValue }) }),
    "slot 8 holding 16 s reports % through bufferState".format(lengthValue));
savePath = scratchRoot +/+ "long/saved.wav";
reports = saveResults.value.size;
writeStart = Main.elapsedTime;
command.(\saveBuffer, 7, savePath, 0, 1);
info = waitFor.({ File.exists(savePath) }, 30);
writeSeconds = Main.elapsedTime - writeStart;
check.(info, "a 16 s write completes (% frames at % Hz in % s)".format(frames, server.sampleRate, writeSeconds.round(0.01)));
// its report is sent just after the rename and arrives as an OSC message a
// moment later: wait for it, so it never lands in a later check's window
check.(waitFor.({ saveReportsAfter.(reports).notEmpty }) and: { saveReportsAfter.(reports) == [[7, savesSent.(7), false]] },
    "the 16 s write is reported written (got %)".format(saveReportsAfter.(reports)));
file = SoundFile.openRead(savePath);
check.(file.notNil and: { file.numChannels == 2 } and: { file.numFrames == frames }, "the 16 s file holds every frame");
if (file.notNil) {
    data = h.sameFrames(file, longWritePath);
    file.close;
    check.((data[0] == 0) and: { data[1] == frames },
        "the 16 s file interleaves every frame in place, equal to the loaded file (chunk boundaries included; largest error %, % frames)".format(
            data[0], data[1]));
};
File.delete(longWritePath);

// A write that fails (its directory cannot be made: the parent is a
// file) forgets its generation and leaves no temporary files
savePath = textPath +/+ "sub/cannot.wav";
tempFilesBefore = tempFloatFiles.value;
reports = saveResults.value.size;
command.(\saveBuffer, 4, savePath, 0, 1); 1.0.wait;
check.(saveReportsAfter.(reports) == [[4, savesSent.(4), true]],
    "a save whose folder cannot be made is reported failed (got %)".format(saveReportsAfter.(reports)));
check.(engine.respondsTo(\writeGenerations) and: { engine.writeGenerations[savePath.standardizePath].isNil },
    "a failed newest write removes its writeGenerations entry");
info = tempFloatFiles.value - tempFilesBefore;
check.(info.isEmpty, "a failed write leaves no temporary float files (new: %)".format(info.asArray));
checkStaleParts.value;
// alloc runs every area's allocState: the files area's calls it, through
// areaCall as every hook does (#211)
file = Engine_Strata.findMethod(\strataAreaFiles);
data = File.readAllString(file.filenameSymbol.asString);
data = data.copyRange(file.charPos, data.find("\n    }", offset: file.charPos) ? (data.size - 1));
check.(data.contains("this.areaCall(\\deleteStaleParts)"), "alloc calls deleteStaleParts, through areaCall");
// A scratchDir with no directory part has no parent to clean: the
// working directory's .part files are left alone
info = [engine.scratchDir, File.getcwd +/+ ("strata-engine-check-" ++ Date.getDate.stamp ++ ".part")];
File.use(info[1], "w", { arg text; text.write("not stale") });
engine.scratchDir = "strata-engine-check-relative/";
engine.tryPerform(\deleteStaleParts);
check.(File.exists(info[1]), "deleteStaleParts with a relative scratchDir leaves the working directory (%) alone".format(File.getcwd));
File.delete(info[1]);
engine.scratchDir = info[0];
// Only absolute directories below the root are cleaned: an empty,
// relative or root scratchDir never globs the working directory or /
savePath = engine.scratchDir;
info = [["", []], ["/", []], [".", []], ["./", []], ["x/", []], ["//", []],
    ["/a/", ["/a"]], ["/a/b/", ["/a/b", "/a"]]].reject({ arg pair;
    engine.scratchDir = pair[0];
    // the settings folder (the performance area's, absolute) always follows
    engine.tryPerform(\stalePartDirs) == (pair[1] ++ [engine.allocSettingsDirectory.withoutTrailingSlash])
});
check.(info.isEmpty, "deleteStaleParts cleans only absolute directories below / (wrong for %)".format(info));
engine.scratchDir = savePath;

reports = saveResults.value.size;
command.(\saveBuffer, 6, scratchRoot +/+ "empty.wav", 0, 1); 0.5.wait;
check.(File.exists(scratchRoot +/+ "empty.wav").not, "saving an empty slot writes nothing");
check.(saveReportsAfter.(reports) == [[6, savesSent.(6), true]],
    "and is reported failed (got %)".format(saveReportsAfter.(reports)));
// a slot out of range is ignored: nothing counted, nothing reported
info = (0 .. engine.numBuffers - 1).collect({ arg index; savesSent.(index) });
reports = saveResults.value.size;
command.(\saveBuffer, engine.numBuffers, scratchRoot +/+ "out-of-range.wav", 0, 1); 0.3.wait;
check.(saveReportsAfter.(reports).isEmpty and: { (0 .. engine.numBuffers - 1).collect({ arg index; savesSent.(index) }) == info },
    "a save of a slot out of range counts and reports nothing");
check.(synthNames.(context.xg).size == before, "saving adds no nodes");
checkShortWrite.(stereoPath);
checkFullMemoryFolder.value;
checkWriteFault.(\start);
checkWriteFault.(\open);
checkSaveOntoFolder.value;
checkLongSavePaths.value;
checkSndfilePathLimit.value;
checkMoverNameLimit.value;
checkLongTempRemoval.value;
checkLongSave.value;

// saveBuffer with 0 and 1 writes what 3.2's saveBuffer wrote: the whole valid
// region, as a 16-bit stereo WAV equal to the int16 file it was loaded from
{
    var rate = server.sampleRate.asInteger, sourcePath = scratchRoot +/+ "files-region-source.wav";
    var path = scratchRoot +/+ "files-region-saved.wav", file, written, data;
    var period = Array.fill(1000, { arg i; sin(2pi * 3 * i / 1000) * 0.5 });
    file = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16").numChannels_(2).sampleRate_(rate);
    file.openWrite(sourcePath);
    h.writePeriodicSeconds(file, period, 2, rate);
    file.close;
    command.(\loadBuffer, 5, sourcePath, 0);
    h.waitFor({ engine.bufferFrames[5] == (rate * 2) });
    command.(\saveBuffer, 5, path, 0, 1);
    h.waitFor({ File.exists(path) }, 4);
    0.2.wait; h.awaitSync;
    written = SoundFile.openRead(path);
    data = if (written.notNil) { var result = h.sameFrames(written, sourcePath); written.close; result } { [1, 0] };
    command.(\clearBuffer, 5); h.awaitSync;
    check.((data[0] == 0) and: { data[1] == (rate * 2) },
        "files: saveBuffer with 0 and 1 writes what 3.2's saveBuffer wrote (difference %, % frames)".format(data[0], data[1]));
}.value;

// 3.3's region saves: a slot of four quarters of known levels
{
    var rate = server.sampleRate.asInteger, slot = 5, quarter = rate div: 4, frames = quarter * 4;
    var path = scratchRoot +/+ "files-quarters.wav", file;
    var regionPath = scratchRoot +/+ "files-quarter-region.wav", wholePath = scratchRoot +/+ "files-whole-region.wav", smallPath = scratchRoot +/+ "files-tiny-region.wav";
    var frameAt = { arg soundFile, frame;
        var data = FloatArray.newClear(2);
        soundFile.seek(frame, 0);
        soundFile.readData(data);
        data[0]
    };
    var save = { arg savePath, start, length;
        var reports = saveResults.value.size;
        command.(\saveBuffer, slot, savePath, start, length);
        waitFor.({ saveResults.value.size > reports }, 4);
        saveResults.value.last
    };
    var result, saved, count, first, last;
    file = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16").numChannels_(2).sampleRate_(rate);
    file.openWrite(path);
    [0.1, 0.2, 0.3, 0.4].do({ arg level; h.writeConstantFrames(file, quarter, [level, level.neg]) });
    file.close;
    command.(\loadBuffer, slot, path, 0);
    h.waitFor({ engine.bufferFrames[slot] == frames });
    0.1.wait; h.awaitSync;
    // [0.25, 0.75) of the valid region: the second and third quarters
    result = save.(regionPath, 0.25, 0.5);
    saved = SoundFile.openRead(regionPath);
    #count, first, last = if (saved.notNil) {
        var values = [saved.numFrames, frameAt.(saved, 0), frameAt.(saved, (quarter * 2) - 1)];
        saved.close;
        values
    } { [0, 0, 0] };
    check.((result[2] == false) and: { count == (quarter * 2) }
        and: { (first - 0.2).abs < 0.001 } and: { (last - 0.3).abs < 0.001 },
        "files: saveBuffer of a region writes those frames (% frames, first %, last %)".format(count, first, last));
    // 0, 1: the whole valid region
    result = save.(wholePath, 0, 1);
    saved = SoundFile.openRead(wholePath);
    count = saved !? { arg each; var value = each.numFrames; each.close; value } ? 0;
    check.((result[2] == false) and: { count == frames },
        "files: saveBuffer of 0, 1 writes the whole valid region (% of % frames)".format(count, frames));
    // less than one frame: nothing written, reported failed
    [[0.25, 0], [0.5, 0.25 / frames]].do({ arg region;
        result = save.(smallPath, region[0], region[1]);
        check.((result[2] == true) and: { File.exists(smallPath).not },
            "files: a region under one frame writes nothing and reports failed (start %, length %: failed %, file %)".format(
                region[0], region[1], result[2], File.exists(smallPath)));
    });
    command.(\clearBuffer, slot); h.awaitSync;
    [path, regionPath, wholePath].do({ arg each; if (File.exists(each)) { File.delete(each) } });
}.value;

// #217: a save's .part used to be renamed with a blocking systemCmd, which
// on norns' glibc 2.28 forks sclang (about 2.5 ms per 130 MB of it) and
// waits for mv, so every save or scratch take held sclang that long. The
// rename now goes to the mover (renameIntoPlace, docs/notes/engine/waveform.md).
// The check counts the renames each save hands the mover: h.engine's mover
// FIFO is replaced for the ten saves by a stand-in that passes every write
// on and counts the requests naming this check's folder. Ten saves, each
// written, must hand it exactly ten: a rename done on sclang's thread
// (unixCmd, systemCmd or a fork of any kind) hands it none, whatever the
// machine's load (#1930). A count, not a time: the gap a 1 ms SystemClock
// task sees while the file appears, which this check once held under 3 ms,
// moves with the load (it failed at load averages of 100 to 145 on
// unchanged code, and the fork it replaced cost only 2.2-2.7 ms on a
// faster machine with a smaller sclang, which passed). The gaps are still
// printed, as a measurement. The stopped-mover save below guards the same
// regression from the other side: only a save whose rename goes to the
// mover waits out peaksMoverTimeout there.
{
    var slot = 3, saves = 10, gapLimit = 0.003, dir = scratchRoot +/+ "rename-hold";
    var gaps = List.new(saves), late, sorted, written = 0, mover = engine.areaState[\waveform][\mover], real, requests = 0;
    command.(\loadBuffer, slot, stereoPath, 0); h.awaitLoad(slot);
    File.mkdir(dir);
    real = mover[\file];
    mover[\file] = (
        write: { arg self, text; if (text.asString.contains(dir)) { requests = requests + 1 }; real.write(text) },
        flush: { arg self; real.flush },
        close: { arg self; real.close });
    protect { saves.do({ arg n;
        var path = dir +/+ "save%.wav".format(n), last = Main.elapsedTime, gap, ticker, count = saveResults.value.size;
        ticker = Routine({ loop {
            var now = Main.elapsedTime;
            if (gap.isNil and: { File.exists(path) }) { gap = now - last };
            last = now;
            0.001.wait
        } }).play(SystemClock);
        command.(\saveBuffer, slot, path, 0, 1);
        waitFor.({ saveReportsAfter.(count).notEmpty and: { gap.notNil } }, 3);
        ticker.stop;
        gaps.add(gap ? inf);
        if (File.exists(path)) { written = written + 1; File.delete(path) };
    }) } {
        // the real FIFO back, unless the engine closed or replaced it meanwhile
        if (mover[\file].isKindOf(Event)) { mover[\file] = real };
    };
    late = gaps.count({ arg value; value >= gapLimit });
    sorted = gaps.copy.sort;
    check.((written == saves) and: { requests == saves },
        "files: a save's rename goes to the mover, never a fork on sclang's thread (% of % saves written, % renames handed to the mover; measured, not checked: % of % rename gaps of a 1 ms task over 3 ms, median % ms, longest % ms)".format(
            written, saves, requests, late, saves, (sorted[saves div: 2] * 1000).round(0.01), (sorted.last * 1000).round(0.01)));
    command.(\clearBuffer, slot); h.awaitSync;
}.value;

// The mover serves saves too: on an engine of its own (h.engine keeps its
// mover), a save while the mover is stopped renames by subprocess after
// peaksMoverTimeout and reports once, also after the mover catches up; a
// save after the mover is killed renames by subprocess at once and reports
// once. writeSlot's done is called directly, counting its calls.
{
    var dir = scratchRoot +/+ "files-mover/", other, mover, path = dir +/+ "saved.wav", noBoard = scratchRoot +/+ "no-board-model";
    var save = { arg index, target, timeout = 3;
        var result = (calls: 0, written: nil, start: Main.elapsedTime);
        target.writeSlot(index, path, { arg written; result[\calls] = result[\calls] + 1; result[\written] = written; result[\took] = Main.elapsedTime - result[\start] });
        waitFor.({ result[\calls] > 0 }, timeout);
        result
    };
    var framesAt = { var file = SoundFile.openRead(path); file !? { var count = file.numFrames; file.close; count } };
    var ran;
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = other.areaState[\waveform][\mover];
    h.commandTo(other, \loadBuffer, 0, stereoPath, 0);
    waitFor.({ other.bufferFrames[0] == 11025 });
    0.2.wait; h.awaitSync;
    ran = save.(0, other);
    check.((ran[\written] == true) and: { framesAt.value == 11025 } and: { mover[\pending] == 0 },
        "files: a save through the mover lands and reports once (% calls, % ms)".format(ran[\calls], ran[\took] !? { (ran[\took] * 1000).round(0.1) }));
    File.delete(path);
    ("kill -STOP " ++ mover[\pid]).systemCmd;
    ran = save.(0, other);
    check.((ran[\written] == true) and: { (ran[\took] ? 0) >= other.peaksMoverTimeout } and: { framesAt.value == 11025 } and: { mover[\pending] == 1 },
        "files: a save while the mover is stopped renames by subprocess after its timeout (% s, pending %)".format(ran[\took] !? { ran[\took].round(0.01) }, mover[\pending]));
    ("kill -CONT " ++ mover[\pid]).systemCmd;
    waitFor.({ mover[\pending] == 0 });
    0.2.wait;
    check.((ran[\calls] == 1) and: { mover[\pending] == 0 } and: { framesAt.value == 11025 } and: { (dir +/+ "*.part").pathMatch.isEmpty },
        "files: and reports once, also after the mover catches up (% calls, pending %, left %)".format(ran[\calls], mover[\pending], (dir +/+ "*.part").pathMatch));
    File.delete(path);
    ("kill -KILL " ++ mover[\pid]).systemCmd;
    waitFor.({ mover[\exited] == true });
    ran = save.(0, other);
    0.2.wait;
    check.((ran[\calls] == 1) and: { ran[\written] == true } and: { (ran[\took] ? inf) < other.peaksMoverTimeout } and: { framesAt.value == 11025 },
        "files: a save after the mover is killed renames by subprocess at once and reports once (% calls, % s)".format(ran[\calls], ran[\took] !? { ran[\took].round(0.01) }));
    h.freeEngine(other);
    if (File.exists(path)) { File.delete(path) };
}.value;

// A save's own part of 1002 to 1023 bytes makes its unlink line longer than
// systemCmd runs, so unlinkMoverPart answers blocked (#2103). Here the
// mover is stopped with the save queued, the destination becomes a folder
// (so the subprocess rename after the timeout fails: its blocked unlink
// leaves the result to the mover), and the mover is then killed: its exit
// reports the save failed with its number, once, releases the credit and
// removes the part (File.delete, which has no line limit: no sweep would
// reach it beside its destination, deleteStaleParts reading only
// scratchDir, its parent and the settings folder, #2116).
{
    var dir = File.realpath(scratchRoot) +/+ "files-blocked-unlink", noBoard = scratchRoot +/+ "no-board-model";
    var levels = List[dir], deep = dir, other, mover, path, part, n, save, reports, line;
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = other.areaState[\waveform][\mover];
    while { (964 - deep.size) > 230 } { deep = deep +/+ String.fill(200, $b); levels.add(deep) };
    File.mkdir(deep);
    path = deep +/+ String.fill(964 - deep.size - 1, $s);
    h.commandTo(other, \loadBuffer, 0, stereoPath, 0); h.awaitLoad(0, other);
    ("kill -STOP " ++ mover[\pid]).systemCmd;
    n = saveResults.value.size;
    h.commandTo(other, \saveBuffer, 0, path, 0, 1);
    save = other.bufferSaves[0];
    waitFor.({ mover[\pending] == 1 });
    part = (path ++ ".*.part").pathMatch.first ? "";
    line = "unlink " ++ part.shellQuote ++ " 2>/dev/null";
    File.mkdir(path);
    (other.peaksMoverTimeout + 1).wait;
    ("kill -KILL " ++ mover[\pid]).systemCmd;
    waitFor.({ mover[\exited] == true });
    waitFor.({ saveReportsAfter.(n).notEmpty }, 3);
    0.3.wait;
    reports = saveReportsAfter.(n);
    check.((line.size > other.systemCmdLimit) and: { part.size <= other.sndfilePathLimit } and: { reports == [[0, save, true]] }
        and: { mover[\pending] == 0 } and: { part.notEmpty } and: { File.exists(part).not } and: { PathName(path).isFolder },
        "files: a save whose own part cannot be unlinked (a % byte part, its unlink line % characters) after both renames fail is reported failed once when the mover exits, its credit released and its part removed (#2103, #2116; got %, pending %, part left %)".format(
            part.size, line.size, reports, mover[\pending], File.exists(part)));
    h.freeEngine(other);
    if (part.size > 0 and: { File.exists(part) }) { File.delete(part) };
    File.delete(path);
    levels.reverse.do({ arg level; File.delete(level) });
}.value;

// A mover that stays alive but never answers (#2106): stopped here by its
// own pid (the check's engine's, from its state), with a save queued that
// its fallback cannot settle (as above: the destination made a folder and
// the part's unlink line too long, so the fallback leaves the result to the
// mover). Within peaksMoverAnswerSeconds of the handoff the save is reported
// failed once with its number, its part removed and its credit released,
// and the mover is given up: a later save renames by subprocess at once.
// Woken after the bound, the mover's late answer reports nothing more, and
// it ends on its closed FIFO, the marker it made late removed. The check's
// own bound, the smallest that still lets the fallback try first. The mover
// is continued, and killed if it still runs, however the check ends.
{
    var dir = File.realpath(scratchRoot) +/+ "files-silent-mover", noBoard = scratchRoot +/+ "no-board-model";
    var levels = List[dir], deep = dir, other, mover, pid, path, later, part, n, save, laterSave, reports, start, took, laterTook, bound, stopped;
    var running = { pid.notNil and: { ("kill -0 " ++ pid ++ " 2>/dev/null").systemCmd == 0 } };
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    other.areaState[\waveform][\answerSeconds] = other.peaksMoverTimeout + 0.5;
    bound = other.tryPerform(\peaksMoverAnswerSeconds) ? (other.peaksMoverTimeout + 0.5);
    mover = other.areaState[\waveform][\mover];
    pid = mover[\pid];
    while { (964 - deep.size) > 230 } { deep = deep +/+ String.fill(200, $b); levels.add(deep) };
    File.mkdir(deep);
    path = deep +/+ String.fill(964 - deep.size - 1, $s);
    later = deep +/+ "later.wav";
    h.commandTo(other, \loadBuffer, 0, stereoPath, 0); h.awaitLoad(0, other);
    0.2.wait; h.awaitSync;
    protect {
        ("kill -STOP " ++ pid).systemCmd;
        n = saveResults.value.size;
        h.commandTo(other, \saveBuffer, 0, path, 0, 1);
        save = other.bufferSaves[0];
        waitFor.({ mover[\pending] == 1 });
        start = Main.elapsedTime;
        part = (path ++ ".*.part").pathMatch.first ? "";
        File.mkdir(path);
        waitFor.({ saveReportsAfter.(n).notEmpty }, bound + 2);
        took = Main.elapsedTime - start;
        0.2.wait;
        reports = saveReportsAfter.(n);
        stopped = running.value and: { mover[\exited].not };
        check.((reports == [[0, save, true]]) and: { took < (bound + 0.3) } and: { mover[\pending] == 0 } and: { part.notEmpty }
            and: { File.exists(part).not } and: { mover[\alive].not } and: { stopped },
            "files: a save queued to a mover that never answers is reported failed once within its bound, its part removed, its credit released and the mover given up (#2106; bound % s, got % after % s, pending %, part left %, mover alive %, still running stopped %)".format(
                bound, reports, took.round(0.01), mover[\pending], part.notEmpty and: { File.exists(part) }, mover[\alive], stopped));
        start = Main.elapsedTime;
        h.commandTo(other, \saveBuffer, 0, later, 0, 1);
        laterSave = other.bufferSaves[0];
        waitFor.({ saveReportsAfter.(n).size > 1 }, 3);
        laterTook = Main.elapsedTime - start;
        check.((saveReportsAfter.(n) == [[0, save, true], [0, laterSave, false]]) and: { laterTook < other.peaksMoverTimeout } and: { File.exists(later) }
            and: { mover[\pending] == 0 },
            "files: a save after the mover is given up renames by subprocess at once (% s, reports %)".format(laterTook.round(0.01), saveReportsAfter.(n)));
        ("kill -CONT " ++ pid).systemCmd;
        waitFor.({ mover[\exited] }, 3);
        0.3.wait;
        reports = saveReportsAfter.(n);
        check.((reports == [[0, save, true], [0, laterSave, false]]) and: { mover[\exited] } and: { running.value.not }
            and: { (path ++ ".*").pathMatch.isEmpty } and: { mover[\pending] == 0 },
            "files: the given-up mover woken late reports nothing more and ends, the marker it made late removed (#2106; reports %, exited %, left %)".format(
                reports, mover[\exited], (path ++ ".*").pathMatch));
    } {
        ("kill -CONT " ++ pid).systemCmd;
        if (running.value) { ("kill -KILL " ++ pid).systemCmd; waitFor.({ mover[\exited] }, 2) };
        h.freeEngine(other);
        ([later, part] ++ (path ++ ".*").pathMatch).do({ arg name; if (name.size > 0 and: { File.exists(name) }) { File.delete(name) } });
        File.delete(path);
        levels.reverse.do({ arg level; File.delete(level) });
    };
}.value;

// An engine freed with a save queued whose own part cannot be unlinked
// (its unlink line longer than systemCmd runs, as above, #2103) removes
// the part (File.delete, as the rename path does) and its receipt, so the
// next engine saves to that path (#2150). The mover is stopped with the
// save queued, the engine freed, and the mover then killed by its pid (so
// nothing renames the part); the next engine's save is called directly,
// counting its calls.
{
    var dir = File.realpath(scratchRoot) +/+ "files-freed-blocked", noBoard = scratchRoot +/+ "no-board-model";
    var levels = List[dir], deep = dir, first, next, mover, pid, path, part, receipt, line, held, partLeft, receiptLeft;
    var result = (calls: 0, written: nil);
    var running = { pid.notNil and: { ("kill -0 " ++ pid ++ " 2>/dev/null").systemCmd == 0 } };
    File.mkdir(dir);
    first = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = first.areaState[\waveform][\mover];
    pid = mover[\pid];
    while { (964 - deep.size) > 230 } { deep = deep +/+ String.fill(200, $b); levels.add(deep) };
    File.mkdir(deep);
    path = deep +/+ String.fill(964 - deep.size - 1, $s);
    receipt = first.wavReceipt(path);
    h.commandTo(first, \loadBuffer, 0, stereoPath, 0); h.awaitLoad(0, first);
    0.2.wait; h.awaitSync;
    protect {
        ("kill -STOP " ++ pid).systemCmd;
        h.commandTo(first, \saveBuffer, 0, path, 0, 1);
        waitFor.({ mover[\pending] == 1 });
        part = (path ++ ".*.part").pathMatch.first ? "";
        line = "unlink " ++ part.shellQuote ++ " 2>/dev/null";
        held = part.notEmpty and: { File.exists(receipt) };
        h.freeEngine(first);
        ("kill -KILL " ++ pid).systemCmd;
        waitFor.({ mover[\exited] == true }, 3);
        partLeft = part.notEmpty and: { File.exists(part) };
        receiptLeft = File.exists(receipt);
        next = h.startEngine((settingsDir: dir, modelPath: noBoard));
        h.commandTo(next, \loadBuffer, 0, stereoPath, 0); h.awaitLoad(0, next);
        0.2.wait; h.awaitSync;
        next.writeSlot(0, path, { arg written; result[\calls] = result[\calls] + 1; result[\written] = written });
        waitFor.({ result[\calls] > 0 }, 3);
        0.2.wait;
        check.((line.size > first.systemCmdLimit) and: { held } and: { partLeft.not } and: { receiptLeft.not }
            and: { result[\calls] == 1 } and: { result[\written] == true } and: { File.exists(path) },
            "files: an engine freed with a save queued whose part cannot be unlinked (its unlink line % characters) removes the part and its receipt, and the next engine saves to that path (#2150; part and receipt held before the free %, part left %, receipt left %, next save's calls % written %)".format(
                line.size, held, partLeft, receiptLeft, result[\calls], result[\written]));
    } {
        if (running.value) { ("kill -KILL " ++ pid).systemCmd; waitFor.({ mover[\exited] }, 2) };
        h.freeEngine(first);
        next !? { h.freeEngine(next) };
        ([path, receipt] ++ (path ++ ".*").pathMatch).do({ arg name; if (name.size > 0 and: { File.exists(name) }) { File.delete(name) } });
        File.delete(receipt.dirname);
        levels.reverse.do({ arg level; File.delete(level) });
    };
}.value;

// Renames to one path land in write order whatever carries them: an older
// save's rename waiting in a stopped mover, then the mover's backlog
// filled by peaks writes, so a newer save to the same path cannot use the
// mover. The newer one waits for the older one's rename before its own
// (never a subprocess rename the stopped mover would later overwrite), so
// the newer file stays, and each save reports once, written.
{
    var dir = scratchRoot +/+ "files-mover-order/", other, mover, path = dir +/+ "same.wav", noBoard = scratchRoot +/+ "no-board-model";
    var older = (calls: 0), newer = (calls: 0), frames;
    var done = { arg result; { arg written; result[\calls] = result[\calls] + 1; result[\written] = written } };
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = other.areaState[\waveform][\mover];
    h.commandTo(other, \loadBuffer, 0, stereoPath, 0);
    h.commandTo(other, \loadBuffer, 1, h.monoPath, 0);
    waitFor.({ (other.bufferFrames[0] == 11025) and: { other.bufferFrames[1] == 4410 } });
    0.2.wait; h.awaitSync;
    ("kill -STOP " ++ mover[\pid]).systemCmd;
    other.writeSlot(0, path, done.(older));
    waitFor.({ mover[\pending] == 1 });
    (other.peaksMoverBacklog - 1).do({ other.writeSlotPeaks(2, 100, nil) });
    other.writeSlot(1, path, done.(newer));
    0.5.wait;
    ("kill -CONT " ++ mover[\pid]).systemCmd;
    waitFor.({ (older[\calls] > 0) and: { newer[\calls] > 0 } and: { mover[\pending] == 0 } }, 4);
    0.3.wait;
    frames = SoundFile.openRead(path) !? { arg file; var count = file.numFrames; file.close; count };
    check.((frames == 4410) and: { older[\calls] == 1 } and: { newer[\calls] == 1 } and: { older[\written] == true } and: { newer[\written] == true }
        and: { (dir +/+ "*.part").pathMatch.isEmpty },
        "files: renames to one path land in write order, the newer save's file stays (% frames; reports % and %, left %)".format(
            frames, older[\calls], newer[\calls], (dir +/+ "*.part").pathMatch));
    h.freeEngine(other);
    if (File.exists(path)) { File.delete(path) };
}.value;

// A write waiting for an older write's rename stops waiting as soon as a
// newer write to the path supersedes it: its .part goes at once (not when
// the older rename ends, up to peaksMoverTimeout later), it reports
// nothing, and the newest write's file lands.
{
    var dir = scratchRoot +/+ "files-mover-superseded/", other, mover, path = (dir +/+ "same.wav").standardizePath, noBoard = scratchRoot +/+ "no-board-model";
    var older = (calls: 0), middle = (calls: 0), newest = (calls: 0), frames, middlePart, partLeft;
    var done = { arg result; { arg written; result[\calls] = result[\calls] + 1; result[\written] = written } };
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = other.areaState[\waveform][\mover];
    h.commandTo(other, \loadBuffer, 0, stereoPath, 0);
    h.commandTo(other, \loadBuffer, 1, h.monoPath, 0);
    waitFor.({ (other.bufferFrames[0] == 11025) and: { other.bufferFrames[1] == 4410 } });
    0.2.wait; h.awaitSync;
    ("kill -STOP " ++ mover[\pid]).systemCmd;
    other.writeSlot(0, path, done.(older));
    waitFor.({ mover[\pending] == 1 });
    other.writeSlot(1, path, done.(middle));
    middlePart = path ++ "." ++ other.wavPartToken(other.writeGenerations[path]) ++ ".part";
    // the middle write has interleaved and waits on the older rename
    0.3.wait;
    other.writeSlot(0, path, done.(newest));
    0.1.wait;
    partLeft = File.exists(middlePart);
    ("kill -CONT " ++ mover[\pid]).systemCmd;
    waitFor.({ (older[\calls] > 0) and: { newest[\calls] > 0 } and: { mover[\pending] == 0 } }, 5);
    0.3.wait;
    frames = SoundFile.openRead(path) !? { arg file; var count = file.numFrames; file.close; count };
    check.(partLeft.not and: { middle[\calls] == 0 } and: { older[\calls] == 1 } and: { newest[\calls] == 1 } and: { newest[\written] == true }
        and: { frames == 11025 } and: { (dir +/+ "*.part").pathMatch.isEmpty },
        "files: a write superseded while it waits for an older rename stops at once and reports nothing (.part left %, reports % % %, % frames)".format(
            partLeft, older[\calls], middle[\calls], newest[\calls], frames));
    h.freeEngine(other);
    if (File.exists(path)) { File.delete(path) };
}.value;

// An unreadable mover pending count ends the rename before handoff. The
// write reports failure once, deletes its .part and leaves no
// rename marked under way for the path (a later write would wait on it).
{
    var dir = scratchRoot +/+ "files-mover-throw/", other, mover, path = (dir +/+ "throw.wav").standardizePath, noBoard = scratchRoot +/+ "no-board-model";
    var result = (calls: 0);
    File.mkdir(dir);
    other = h.startEngine((settingsDir: dir, modelPath: noBoard));
    mover = other.areaState[\waveform][\mover];
    h.commandTo(other, \loadBuffer, 1, h.monoPath, 0);
    waitFor.({ other.bufferFrames[1] == 4410 });
    0.2.wait; h.awaitSync;
    other.areaState[\waveform][\mover] = (alive: true, pending: nil);
    other.writeSlot(1, path, { arg written; result[\calls] = result[\calls] + 1; result[\written] = written });
    waitFor.({ result[\calls] > 0 }, 2);
    0.2.wait;
    other.areaState[\waveform][\mover] = mover;
    check.((result[\calls] == 1) and: { result[\written] == false } and: { other.pathRenames[path].isNil }
        and: { File.exists(path).not } and: { (dir +/+ "*.part").pathMatch.isEmpty },
        "files: a rename that cannot start reports failed once and leaves nothing (% calls, written %, under way %, left %)".format(
            result[\calls], result[\written], other.pathRenames[path], (dir +/+ "*.part").pathMatch));
    h.freeEngine(other);
    if (File.exists(path)) { File.delete(path) };
}.value;
// Pin the actual OS rename and check the registered save's poll and every
// stereo sample after the older mover and/or fallback have both returned.
{
    var dir = scratchRoot +/+ "publication", bin = dir +/+ "bin", original = "PATH".getenv;
    var delayed, path, noBoard = dir +/+ "no-model";
    var read = { arg name;
        var sf = SoundFile.openRead(name), result;
        sf !? {
            var samples = Signal.newClear(sf.numFrames * sf.numChannels);
            sf.readData(samples); result = [sf.numFrames, samples]; sf.close
        };
        result
    };
    var run = { arg label, carriers = 1, reload = false;
        var first, second, expected, observed, seen, calls, n;
        var tagged = label == "late", token, receipt;
        var entered = { (path ++ ".barrier/in.*").pathMatch.size };
        var exited = { (path ++ ".barrier/out.*").pathMatch.size };
        path = dir +/+ ("held-" ++ label ++ ".wav");
        if (tagged) {
            token = delayed.areaState[\files][\wavTag].copyRange(0, 23);
            receipt = delayed.saveReceiptRoot +/+ ("strata-save-" ++ token);
            File.use(receipt, "wb", { arg f;
                f.write("strata-save-v1 " ++ token ++ "\n"); f.write(Int8Array.newClear(4 + (8 * 4 * 8)));
            });
            n = saveResults.value.size;
            h.commandTo(delayed, \bindSaveResults, token);
            waitFor.({ saveResults.value.size > n });
            File.delete(receipt);
        };
        n = saveResults.value.size;
        if (tagged) { h.commandTo(delayed, \saveBufferRequest, 0, path, 0, 1, 1, token) } {
            h.commandTo(delayed, \saveBuffer, 0, path, 0, 1)
        };
        first = delayed.bufferSaves[0];
        check.(waitFor.({ entered.value == carriers }, 3), "files: % reaches % real OS carriers".format(label, carriers));
        if (reload) {
            h.freeEngine(delayed);
            delayed = h.startEngine((settingsDir: dir, modelPath: noBoard));
            h.commandTo(delayed, \loadBuffer, 0, h.monoPath, 0); h.awaitLoad(0, delayed);
        };
        h.commandTo(delayed, \saveBuffer, 0, path, 0, if (reload) { 1 } { 0.5 });
        second = delayed.bufferSaves[0];
        if (label == "early") {
            0.1.wait
        } {
            check.(waitFor.({ saveReportsAfter.(n).includesEqual([0, second, false]) }, 5),
                "files: % publishes the successor while the old OS carrier is held".format(label));
        };
        File.use(path ++ ".release", "w", { arg file; file.write("release") });
        check.(waitFor.({ exited.value == carriers }, 3), "files: % releases every old carrier".format(label));
        waitFor.({ saveReportsAfter.(n).includesEqual([0, second, false]) });
        0.1.wait;
        observed = read.(path);
        expected = if (reload) { 4410 } { 5513 };
        seen = saveReportsAfter.(n);
        calls = if (["early", "ack"].includesEqual(label)) { [[0, first, false], [0, second, false]] } { [[0, second, false]] };
        if (tagged) { calls = [[0, first, true], [0, second, false]] };
        check.(observed.notNil and: { observed[0] == expected } and: {
            var reference = if (reload) { h.repeating(expected * 2, [0.4, 0.4]) } { h.repeating(expected * 2, [0.5, -0.25]) };
            (observed[1] - reference).peak < 0.00004
        } and: { seen == calls } and: { (dir +/+ "*.part").pathMatch.isEmpty },
            "files: % keeps % frames of selected stereo samples, reports exactly % (observed % frames, reports %) and retires its parts".format(
                label, expected, calls, observed !? { observed[0] }, seen));
    };
    File.mkdir(bin);
    File.copy(h.testDir +/+ "engine_check/fixtures/hold-wav-mv.sh", bin +/+ "mv");
    ("chmod 700 " ++ (bin +/+ "mv").shellQuote).systemCmd;
    "PATH".setenv(bin ++ ":" ++ original);
    delayed = h.startEngine((settingsDir: dir, modelPath: noBoard));
    h.commandTo(delayed, \loadBuffer, 0, h.stereoPath, 0); h.awaitLoad(0, delayed);
    // All directory components are validated before mkdir, including when
    // an existing parent is an alias for the server's temporary directory.
    {
        var names = ["unused.1000-2.ack.part", "unused.1000-2.fail.part",
            "strata-peaks-mover.1234.part", "unused.1000-2.part"];
        var alias = dir +/+ "temp-alias", serverName = "strata-buf1-%-2-L.wav".format(delayed.instanceTag), n, save;
        ("ln -s " ++ Platform.defaultTempDir.shellQuote ++ " " ++ alias.shellQuote).systemCmd;
        (names.collect({ arg name; dir +/+ name }) ++ [alias +/+ serverName]).do({ arg reserved;
            n = saveResults.value.size;
            h.commandTo(delayed, \saveBuffer, 0, reserved +/+ "new/out.wav", 0, 0.5);
            save = delayed.bufferSaves[0];
            check.(waitFor.({ saveReportsAfter.(n) == [[0, save, true]] }, 0.5) and: { File.exists(reserved).not },
                "files: a reserved parent is refused before creating directories (%)".format(reserved.basename));
            // Remove the test's own output from a failing run.
            File.delete(reserved +/+ "new/out.wav"); File.delete(reserved +/+ "new"); File.delete(reserved);
        });
        {
            var absent = dir +/+ "not-created", reserved = alias +/+ serverName;
            n = saveResults.value.size;
            h.commandTo(delayed, \saveBuffer, 0, absent +/+ "../temp-alias" +/+ serverName +/+ "new/out.wav", 0, 0.5);
            save = delayed.bufferSaves[0];
            check.(waitFor.({ saveReportsAfter.(n) == [[0, save, true]] }, 0.5)
                and: { File.exists(reserved).not } and: { File.exists(absent).not },
                "files: a missing directory followed by .. cannot hide an aliased private parent from validation");
            File.delete(reserved +/+ "new/out.wav"); File.delete(reserved +/+ "new"); File.delete(reserved); File.delete(absent);
            ("ln -s " ++ dir.shellQuote ++ " " ++ (dir +/+ "ordinary-alias").shellQuote).systemCmd;
            n = saveResults.value.size;
            h.commandTo(delayed, \saveBuffer, 0, absent +/+ "../ordinary-alias/ordinary.wav", 0, 0.5);
            save = delayed.bufferSaves[0];
            check.(waitFor.({ saveReportsAfter.(n) == [[0, save, false]] }) and: { read.(dir +/+ "ordinary.wav")[0] == 5513 },
                "files: the same missing directory followed by .. permits a save through an ordinary directory alias");
        }.value;
        File.delete(alias);
    }.value;
    {
        var ack = dir +/+ "marker-type", fail = dir +/+ "marker-type-failed";
        File.mkdir(ack);
        check.(delayed.moverResult(ack, fail) == \malformed,
            "files: a directory cannot acknowledge a queued rename");
        File.delete(ack); File.mkdir(fail);
        check.(delayed.moverResult(ack, fail) == \malformed,
            "files: a directory cannot report a failed rename");
        File.delete(fail);
    }.value;
    // An already enqueued rename still owns one real FIFO entry if starting
    // its fallback throws. A filename proxy injects that exception only at
    // shellQuote, before unixCmd starts, and serializes normally on the FIFO.
    {
        var dst = dir +/+ "held-launch-fault.wav", target = dst.asSymbol;
        var source = dst ++ ".1000-2.part", mover = delayed.areaState[\waveform][\mover];
        var calls = List.new(2), attempted = false;
        target.addUniqueMethod(\includes, { arg self, char; dst.includes(char) });
        target.addUniqueMethod(\shellQuote, { attempted = true; Error("injected fallback launch failure").throw });
        File.copy(h.monoPath, source);
        delayed.renameIntoPlace(source, target, { arg ok; calls.add(ok) }, true);
        waitFor.({ attempted }, 3);
        check.(attempted and: { calls.isEmpty } and: { mover[\pending] == 1 },
            "files: a fallback launch failure keeps the enqueued mover's result pending");
        File.use(dst ++ ".release", "w", { arg f; f.write("release") });
        check.(waitFor.({ mover[\pending] == 0 and: { calls.asArray == [true] } }, 1) and: { File.exists(dst) },
            "files: the genuine late FIFO result releases its credit and reports once after a fallback cannot start");
        target.removeUniqueMethods;
    }.value;
    // The first /b_write goes to a real server buffer. Removing only the
    // second sender makes its call throw before the first reply is known.
    {
        var n = saveResults.value.size, e = delayed, right = e.buffersR[0], save, generation;
        var target = dir +/+ "partial-send.wav", left, probe;
        e.buffersR[0] = nil;
        protect {
            h.commandTo(e, \saveBuffer, 0, target, 0, 1);
            save = e.bufferSaves[0];
            generation = e.writeGenerations[target];
        } { e.buffersR[0] = right };
        h.awaitSync;
        waitFor.({ saveReportsAfter.(n).notEmpty });
        probe = "strata-buf1-" ++ thisProcess.pid ++ "-" ++ e.instanceTag ++ "-*-" ++ e.areaState[\files][\wavTag] ++ "-L.wav";
        left = tempMatches.(e, probe);
        check.(generation.notNil and: { left.isEmpty } and: { saveReportsAfter.(n) == [[0, save, true]] }
            and: { File.exists(target).not }, "files: a second send throwing drains the accepted first write before releasing its preparation (left %)".format(left));
        left.do({ arg name; File.delete(name) }); // a failing regression run owns these files
    }.value;
    // The result files sit beside the WAV. Deny directory search only
    // after the mover has read the request, then restore it under two lifetimes.
    [false, true].do({ arg retire;
        var denied = dir +/+ "denied", e = delayed, mover = e.areaState[\waveform][\mover];
        var n = saveResults.value.size, save, source, ack, inaccessible, child;
        File.mkdir(denied);
        path = denied +/+ if (retire) { "held-retired.wav" } { "held-live.wav" };
        h.commandTo(e, \saveBuffer, 0, path, 0, 1);
        save = e.bufferSaves[0];
        check.(waitFor.({ (path ++ ".barrier/in.*").pathMatch.notEmpty }), "files: the FIFO handed off the permission test's rename");
        child = (path ++ ".barrier/in.*").pathMatch.first.basename.split($.).last.asInteger;
        source = File.readAllString(path ++ ".barrier/source").stripWhiteSpace;
        ack = e.peaksAckPath(source);
        check.(ack.dirname == denied and: { e.moverFailPath(source).dirname == denied }, "files: the restricted directory owns both result paths");
        ("chmod 000 " ++ denied.shellQuote).systemCmd;
        inaccessible = try { File.exists(ack); false } { true };
        0.12.wait; // the FIFO poll runs repeatedly while inspection is denied
        if (retire) {
            var right = e.buffersR[0], probe;
            e.buffersR[0] = nil;
            protect { h.commandTo(e, \saveBuffer, 0, dir +/+ "free-during-send.wav", 0, 1) } { e.buffersR[0] = right };
            h.freeEngine(e);
            h.teardownSync("free engine during a save's preparation");
            probe = "strata-buf1-" ++ thisProcess.pid ++ "-" ++ e.instanceTag ++ "-*-" ++ e.areaState[\files][\wavTag] ++ "-L.wav";
            check.(waitFor.({ tempMatches.(e, probe).isEmpty }) and: { saveReportsAfter.(n).isEmpty },
                "files: free drains a partially sent preparation without a retired result or float file");
            // The shell's exit action also waits for its child's output
            // descriptor. End both while the result directory is inaccessible.
            ("kill -KILL " ++ mover[\pid] ++ " " ++ child).systemCmd;
            check.(waitFor.({ mover[\exited] and: { mover[\pending] == 0 } }),
                "files: an exited retired mover releases its outstanding credit even with an inaccessible acknowledgment directory");
        };
        ("chmod 700 " ++ denied.shellQuote).systemCmd;
        if (retire) {
            delayed = h.startEngine((settingsDir: dir, modelPath: noBoard));
            h.commandTo(delayed, \loadBuffer, 0, h.stereoPath, 0); h.awaitLoad(0, delayed);
            h.commandTo(delayed, \saveBuffer, 0, path, 0, 0.5);
            save = delayed.bufferSaves[0];
            waitFor.({ saveReportsAfter.(n).includesEqual([0, save, false]) });
        };
        File.use(path ++ ".release", "w", { arg f; f.write("release") });
        check.(waitFor.({ (retire or: { (path ++ ".barrier/out.*").pathMatch.notEmpty }) and: { mover[\pending] == 0 }
            and: { saveReportsAfter.(n) == [[0, save, false]] } })
            and: { read.(path)[0] == if (retire) { 5513 } { 11025 } },
            "files: after search access returns, one real result and no pending credit (retired %, EACCES %)".format(retire, inaccessible));
    });
    // Commit the bytes, then make the mover's acknowledgment redirection
    // fail. Its exit and the consumed source settle the original save.
    {
        var folder = dir +/+ "ack-fault", dst = folder +/+ "held-ack.wav";
        var e = h.startEngine((settingsDir: folder, modelPath: noBoard)), mover = e.areaState[\waveform][\mover];
        var n, save, source, ack;
        h.commandTo(e, \loadBuffer, 0, h.stereoPath, 0); h.awaitLoad(0, e);
        n = saveResults.value.size;
        h.commandTo(e, \saveBuffer, 0, dst, 0, 0.5); save = e.bufferSaves[0];
        check.(waitFor.({ (dst ++ ".barrier/in.*").pathMatch.notEmpty }), "files: the mover commits before the acknowledgment fault");
        source = File.readAllString(dst ++ ".barrier/source").stripWhiteSpace;
        ack = e.peaksAckPath(source);
        File.mkdir(ack);
        File.use(dst ++ ".release", "w", { arg f; f.write("release") });
        check.(waitFor.({ mover[\pending] == 0 and: { saveReportsAfter.(n) == [[0, save, false]] } }, 3)
            and: { read.(dst)[0] == 5513 }, "files: a failed marker write drains the FIFO credit and reports committed bytes once");
        File.delete(ack);
        h.freeEngine(e);
    }.value;
    // The same shell also carries peaks. A failed marker write must
    // release its credit and the action that allows a load to finish.
    {
        var e = h.startEngine((settingsDir: dir +/+ "peaks-ack-fault", modelPath: noBoard));
        var mover = e.areaState[\waveform][\mover], dst = e.peaksPath(0), calls = 0, part, ack;
        ("kill -STOP " ++ mover[\pid]).systemCmd;
        protect {
            e.writeSlotPeaks(0, 123, { calls = calls + 1 });
            part = (dst ++ ".*.part").pathMatch.first;
            ack = e.peaksAckPath(part);
            File.mkdir(ack);
        } { ("kill -CONT " ++ mover[\pid]).systemCmd };
        check.(waitFor.({ mover[\pending] == 0 and: { calls == 1 } }) and: { e.peaksUnchanged(0, 123) },
            "files: a peaks rename whose shell cannot write its acknowledgment releases the credit and runs its action once");
        File.delete(ack); h.freeEngine(e);
    }.value;
    {
        var folder = dir +/+ "peaks-search-fault", e = h.startEngine((settingsDir: folder, modelPath: noBoard));
        var mover = e.areaState[\waveform][\mover], calls = 0, dst = e.peaksPath(0), content, searchable;
        ("chmod 000 " ++ folder.shellQuote).systemCmd;
        searchable = ("test -x " ++ folder.shellQuote).systemCmd == 0;
        ("chmod 700 " ++ folder.shellQuote).systemCmd;
        e.writeSlotPeaks(0, 123, { calls = calls + 1 });
        protect {
            if (searchable) {
                waitFor.({ calls == 1 });
                h.notMeasured("files: a peaks result stays pending while its exited mover's source and markers cannot be inspected: a directory without search permission is still searchable here, as root");
            } {
                check.(waitFor.({ mover[\exited] }), "files: the peaks mover exits after committing the file and losing directory search");
                0.15.wait;
                check.(calls == 0 and: { mover[\pending] == 1 } and: { ("test -x " ++ folder.shellQuote).systemCmd != 0 },
                    "files: a peaks result stays pending while its exited mover's source and markers cannot be inspected");
            };
        } { ("chmod 700 " ++ folder.shellQuote).systemCmd };
        waitFor.({ mover[\pending] == 0 and: { calls == 1 } });
        0.15.wait;
        content = File.readAllString(dst);
        check.(calls == 1 and: { mover[\pending] == 0 } and: { e.peaksUnchanged(0, 123) }
            and: { content.find("frames 123\n").notNil } and: { (folder +/+ "*.part").pathMatch.isEmpty },
            "files: restored search confirms the installed peaks, caches them and runs exactly one action");
        h.freeEngine(e);
    }.value;
    if (thisProcess.platform.name == \linux) {
        var dst = dir +/+ "held-directory.wav", n = saveResults.value.size, save;
        h.commandTo(delayed, \saveBuffer, 0, dst, 0, 1); save = delayed.bufferSaves[0];
        waitFor.({ (dst ++ ".barrier/in.*").pathMatch.notEmpty });
        File.mkdir(dst);
        File.use(dst ++ ".release", "w", { arg f; f.write("release") });
        check.(waitFor.({ saveReportsAfter.(n) == [[0, save, true]] }, 1) and: { PathName(dst).entries.isEmpty },
            "files: a directory installed after handoff stays empty and the rename reports failure");
    };
    run.("both", 2);
    delayed.stopPeaksMover;
    {
        var n = saveResults.value.size, old, source, ack, oldDir, decoy, token, temp, rejected;
        path = dir +/+ "held-names.wav";
        h.commandTo(delayed, \saveBuffer, 0, path, 0, 1);
        old = delayed.bufferSaves[0];
        check.(waitFor.({ (path ++ ".barrier/in.*").pathMatch.notEmpty }), "files: source token is handed off before checking its private names");
        source = File.readAllString(path ++ ".barrier/source").stripWhiteSpace;
        ack = delayed.peaksAckPath(source);
        token = source.drop(-5).basename.split($.).last;
        temp = Platform.defaultTempDir +/+ ("strata-buf1-" ++ thisProcess.pid ++ "-" ++ token ++ "-L.wav");
        decoy = path ++ ".1000-2-00000000000000000000000000000000.part";
        File.use(decoy, "w", { arg f; f.write("stale") });
        ("touch -t 202001010000 " ++ source.shellQuote ++ " " ++ decoy.shellQuote).systemCmd;
        oldDir = delayed.scratchDir; delayed.scratchDir = dir;
        delayed.deleteStaleParts; delayed.scratchDir = oldDir;
        check.(File.exists(source) and: { File.exists(decoy).not }, "files: the receipt protects its exact token and cleans another stale part of the same destination");
        // (#1404: a float file's name in the memory folder too)
        ([source, ack, delayed.moverFailPath(source), temp, delayed.wavReceipt(path).dirname +/+ "private/child.wav"]
            ++ (delayed.memoryScratchFolder !? { arg folder; [folder +/+ ("strata-buf1-" ++ thisProcess.pid ++ "-" ++ token ++ "-R.wav")] } ? [])).do({ arg internal;
            h.commandTo(delayed, \saveBuffer, 0, internal, 0, 0.5);
            rejected = delayed.bufferSaves[0];
            check.(waitFor.({ saveReportsAfter.(n).includesEqual([0, rejected, true]) }, 0.7),
                "files: save refuses an internal writer pathname (%)".format(internal.basename));
        });
        check.(read.(source)[0] == 11025 and: { File.exists(ack).not } and: { File.exists(temp).not }
            and: { File.exists(delayed.wavReceipt(path).dirname +/+ "private").not },
            "files: an arbitrary save path cannot replace a handed-off source or forge a result marker");
        File.use(path ++ ".release", "w", { arg f; f.write("release") });
        check.(waitFor.({ saveReportsAfter.(n).includesEqual([0, old, false]) }) and: { read.(path)[0] == 11025 },
            "files: the genuine held write still publishes its original samples");
        [decoy, ack, delayed.moverFailPath(source), temp].do({ arg file; File.delete(file) });
    }.value;
    run.("early");
    run.("late");
    run.("ack");
    {
        var n = saveResults.value.size, save;
        path = dir +/+ "held-failed.wav";
        File.copy(h.monoPath, path);
        h.commandTo(delayed, \saveBuffer, 0, path, 0, 1);
        save = delayed.bufferSaves[0];
        waitFor.({ (path ++ ".barrier/in.*").pathMatch.notEmpty });
        File.use(path ++ ".release", "w", { arg file; file.write("release") });
        check.(waitFor.({ saveReportsAfter.(n) == [[0, save, true]] })
            and: { read.(path)[0] == 4410 } and: { (dir +/+ "*.part").pathMatch.isEmpty },
            "files: the OS worker failing after handoff reports failed once and preserves the existing WAV");
    }.value;
    // A failed revocation cannot admit a successor. Make the old source
    // unremovable as a file, then restore it and let its real carrier finish.
    {
        var n = saveResults.value.size, source, old, rejected;
        path = dir +/+ "held-unremovable.wav";
        File.copy(h.monoPath, path);
        h.commandTo(delayed, \saveBuffer, 0, path, 0, 1);
        old = delayed.bufferSaves[0];
        waitFor.({ (path ++ ".barrier/in.*").pathMatch.notEmpty });
        source = File.readAllString(path ++ ".barrier/source").stripWhiteSpace;
        ("/bin/mv " ++ source.shellQuote ++ " " ++ (source ++ ".kept").shellQuote).systemCmd;
        File.mkdir(source);
        h.commandTo(delayed, \saveBuffer, 0, path, 0, 0.5);
        rejected = delayed.bufferSaves[0];
        check.(waitFor.({ saveReportsAfter.(n) == [[0, rejected, true]] }, 4)
            and: { read.(path)[0] == 4410 }, "files: failure to revoke preserves the destination and fails the replacement");
        File.delete(source);
        ("/bin/mv " ++ (source ++ ".kept").shellQuote ++ " " ++ source.shellQuote).systemCmd;
        File.use(path ++ ".release", "w", { arg file; file.write("release") });
        check.(waitFor.({ saveReportsAfter.(n) == [[0, rejected, true], [0, old, false]] })
            and: { read.(path)[0] == 11025 }, "files: the original writer still owns the failed revocation and reports once");
    }.value;
    {
        var target = dir +/+ "existing.wav", receipt = delayed.wavReceipt(target), n, save;
        var checkRefusal = { arg label;
            n = saveResults.value.size;
            h.commandTo(delayed, \saveBuffer, 0, target, 0, 1);
            save = delayed.bufferSaves[0];
            check.(waitFor.({ saveReportsAfter.(n) == [[0, save, true]] }) and: { read.(target)[0] == 4410 },
                "files: % refuses the save and preserves the existing WAV".format(label));
        };
        File.copy(h.monoPath, target);
        File.mkdir(receipt.dirname);
        File.use(receipt, "w", { arg f; f.write("1000-33-01234567890123456789012345678901\nextra") });
        checkRefusal.("a malformed receipt");
        ("chmod 000 " ++ receipt.dirname.shellQuote).systemCmd;
        if (try { File.mtime(receipt); false } { true }) { checkRefusal.("an unsearchable receipt directory") } {
            h.notMeasured("files: an unsearchable receipt directory refuses the save and preserves the existing WAV: a directory without search permission is still searchable here, as root");
        };
        ("chmod 700 " ++ receipt.dirname.shellQuote).systemCmd;
        File.delete(receipt);
        File.delete(receipt.dirname);
    }.value;
    // One stopped fallback per unrelated path. On exhaustion refuse a new
    // pathname without changing its contents; resuming returns all credits.
    {
        var limit = delayed.wavWorkLimit, paths = Array.fill(delayed.wavWorkLimit, { arg i;
            dir +/+ ("held-full" ++ i ++ ".wav")
        });
        var n = saveResults.value.size, rejected, target = dir +/+ "at-capacity.wav";
        File.copy(h.monoPath, target);
        paths.do({ arg name;
            h.commandTo(delayed, \saveBuffer, 0, name, 0, 1);
        });
        // No yield since the burst: all preparations still own their two
        // temporary floats. The excess request must never enter the queue.
        h.commandTo(delayed, \saveBuffer, 0, target, 0, 1);
        rejected = delayed.bufferSaves[0];
        check.(delayed.writeGenerations[target].isNil and: {
            waitFor.({ saveReportsAfter.(n) == [[0, rejected, true]] })
        } and: { read.(target)[0] == 4410 }, "files: the seventeenth simultaneous preparation stages no file and reports failed");
        n = saveResults.value.size;
        check.(waitFor.({ paths.every({ arg name; (name ++ ".barrier/in.*").pathMatch.notEmpty }) }, 4),
            "files: independent destinations can use the available WAV carriers");
        h.commandTo(delayed, \saveBuffer, 0, target, 0, 1);
        rejected = delayed.bufferSaves[0];
        check.(waitFor.({ saveReportsAfter.(n) == [[0, rejected, true]] }) and: { read.(target)[0] == 4410 },
            "files: a full fallback budget refuses the extra write and preserves its file");
        paths.do({ arg name; File.use(name ++ ".release", "w", { arg file; file.write("release") }) });
        check.(waitFor.({ saveReportsAfter.(n).size == (limit + 1) }) and: { (dir +/+ "*.part").pathMatch.isEmpty },
            "files: every accepted fallback finishes exactly once and clears its part");
        h.commandTo(delayed, \saveBuffer, 0, target, 0, 1);
        check.(waitFor.({ saveReportsAfter.(n).size == (limit + 2) }) and: { read.(target)[0] == 11025 },
            "files: capacity returns when the children exit");
    }.value;
    run.("reload", 1, true);
    h.freeEngine(delayed);
    "PATH".setenv(original);
}.value;
// #1091: the existing float wakes Lua; the session inode confirms what ended.
{
    var e = h.startEngine((settingsDir: scratchRoot +/+ "save-result-settings"));
    var token = e.areaState[\files][\wavTag].copyRange(0, 23);
    var root = e.saveReceiptRoot, alias = scratchRoot +/+ "shared-receipt-alias";
    var path = root +/+ ("strata-save-" ++ token), header = "strata-save-v1 " ++ token;
    var base = header.size + 5, reader, held, n, dst = scratchRoot +/+ "receipt-audio.wav";
    var emptyDst = scratchRoot +/+ "receipt-empty.wav", fixture, bytes;
    var nextRequest = 0;
    var save = { arg name, len;
        nextRequest = nextRequest + 1;
        h.commandTo(e, \saveBufferRequest, 0, name, 0, len, nextRequest, token)
    };
    var cell = { arg number;
        // sclang buffers input; force a new read like Lua's unbuffered handle.
        reader.seek(65536); reader.getInt8;
        reader.seek(base + (((number - 1) % 4) * 8));
        [reader.getInt32, reader.getInt32]
    };
    var ask = { arg slot, number; h.commandTo(e, \requestSaveResult, slot, number) };
    ("ln -s " ++ root.shellQuote ++ " " ++ alias.shellQuote).systemCmd;
    check.(e.saveReceiptRoot(alias) == root and: { e.wavPrivatePath(alias +/+ path.basename) },
        "files: the shared directory's symlink resolves to the same protected receipt root");
    File.delete(alias);
    File.use(path, "wb", { arg f; f.write("unrelated") });
    h.commandTo(e, \bindSaveResults, token);
    check.(File.readAllString(path) == "unrelated" and: { e.areaState[\files][\receipt].isNil },
        "files: a name with no session header is untouched");
    File.use(path, "wb", { arg f; f.write(header ++ "\n"); f.write(Int8Array.newClear(4 + (8 * 4 * 8))) });
    reader = File(path, "rb"); h.commandTo(e, \bindSaveResults, token);
    held = e.areaState[\files][\receipt];
    reader.seek(base - 4);
    check.(held.notNil and: { reader.getInt32 == 1 }, "files: current engine binds fixed-size session inode");
    File.delete(path);
    h.commandTo(e, \loadBuffer, 0, stereoPath, 0); waitFor.({ e.bufferFrames[0] > 0 });
    n = saveResults.value.size;
    save.(dst, 1);
    ask.(0, 1); ask.(1, 1); ask.(0, 99);
    h.commandTo(e, \saveBufferRequest, 7, emptyDst, 0, 1, 1, token);
    check.(waitFor.({ saveReportsAfter.(n).size == 2 })
        and: { saveReportsAfter.(n).includesEqual([0, 1, false]) }
        and: { saveReportsAfter.(n).includesEqual([7, 1, true]) }
        and: { File.exists(dst) and: { File.exists(emptyDst).not } },
        "files: pending/unknown queries stay silent; request 1 writes slot 0 and fails on empty slot 7");
    // The Lua buffers test settles both saves from this same byte image.
    // Each hex line is one slot's four cells, in file order after the header.
    fixture = File.readAllString(h.testDir +/+ "fixtures/save-receipt-slots.hex").reject(_.isSpace);
    reader.seek(65536); reader.getInt8; // discard the reader's input buffer
    reader.seek(base);
    bytes = Array.fill(256, { reader.getInt8.asHexString(2) }).join;
    check.(bytes == fixture, "files: both request-1 receipts occupy their own cells in the Lua fixture");
    n = saveResults.value.size; ask.(0, 1);
    check.(waitFor.({ saveReportsAfter.(n) == [[0, 1, false]] }), "files: a lost success can be requested by full number");
    n = saveResults.value.size;
    4.do({ save.(dst, 0) });
    check.(waitFor.({ saveReportsAfter.(n).size == 4 }) and: { cell.(5) == [11, 11] }
        and: { e.areaState[\files][\saveResults][0].size == 4 },
        "files: four terminal failures rotate the bounded ring with full numbers (%, %)".format(saveReportsAfter.(n), cell.(5)));
    n = saveResults.value.size; ask.(0, 1); ask.(1, 5); ask.(0, 5);
    check.(waitFor.({ saveReportsAfter.(n) == [[0, 5, true]] }),
        "files: only the retained failure replays, never the overwritten success or wrong slot");
    n = saveResults.value.size;
    save.(dst, 1);  // 6 waits for the writer
    4.do({ save.(dst ++ "-empty", 0) });
    check.(waitFor.({ saveReportsAfter.(n).size == 5 }) and: { cell.(10) == [21, 21] },
        "files: an over-window caller's late success 6 cannot overwrite failure 10 in the same cell");
    n = saveResults.value.size; ask.(0, 6); ask.(0, 10);
    check.(waitFor.({ saveReportsAfter.(n) == [[0, 10, true]] }),
        "files: replay after the late completion reports only the live full number");
    // Drop request 11 before it reaches SC. Two legacy callers use the
    // same requested path, so neither their path nor ordinal proves a Lua save.
    n = saveResults.value.size;
    h.commandTo(e, \saveBuffer, 0, dst, 0, 0);
    h.commandTo(e, \saveBuffer, 0, dst, 0, 0);
    nextRequest = 11; save.(dst, 1);
    check.(waitFor.({ saveReportsAfter.(n).size == 3 }) and: { cell.(11) != [23, 23] }
        and: { cell.(12) == [24, 24] } and: { e.bufferSaves[0] == 13 },
        "files: direct reports 11/12 cannot confirm dropped request 11; actual request 12 owns physical save 13");
    n = saveResults.value.size;
    h.commandTo(e, \saveBufferRequest, 0, dst, 0, 0, 13, token.reverse);
    h.commandTo(e, \saveBufferRequest, 0, dst, 0, 0, 12, token);
    ask.(0, 11); ask.(0, 12);
    check.(waitFor.({ saveReportsAfter.(n) == [[0, 13, false]] }) and: { e.bufferSaves[0] == 13 },
        "files: stale session and duplicate cannot write; exact request replays its true legacy report");
    // Both sends arrive before the first preparation's server sync returns.
    // The tagged caller must be able to retire request 13 while the legacy
    // caller keeps its full-length WAV at the shared destination.
    n = saveResults.value.size;
    save.(dst, 0.5);
    h.commandTo(e, \saveBuffer, 0, dst, 0, 1);
    3.do({ save.(dst ++ "-empty", 0) });
    check.(waitFor.({ cell.(13) == [27, 27] and: { saveReportsAfter.(n).size == 5 } })
        and: { saveReportsAfter.(n).count({ arg row; row == [0, 14, true] }) == 1 },
        "files: superseded tagged save has one failed receipt alongside the four other initial reports (#1243)");
    n = saveResults.value.size; ask.(0, 13);
    check.(waitFor.({ saveReportsAfter.(n) == [[0, 14, true]] }) and: { cell.(13) == [27, 27] },
        "files: superseded tagged failure replays by its exact request number (#1243)");
    save.(dst ++ "-next.wav", 1);
    check.(waitFor.({ cell.(17) == [34, 34] }) and: {
        var wav = SoundFile.openRead(dst), match;
        if (wav.notNil) { match = h.sameFrames(wav, stereoPath); wav.close };
        match == [0, e.bufferFrames[0]]
    }, "files: the fifth tagged request completes and the legacy winner keeps every source frame (#1243)");
    h.freeEngine(e);
    check.(held.isOpen.not and: { File.exists(path).not }, "files: teardown closes the engine's anonymous receipt");
    reader.close;
}.value;
}
