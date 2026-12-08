// test/engine_check/record.scd
// The record area (lib/engine/StrataRecord.sc): its buses, the record sources
// and the tap group, the writing (feedback, loop, fades), arming by level and
// by delay, playable recordings, the head guard, the recordState reports and
// the end of a take. See docs/notes/engine/record.md.
//
// Audio comparisons run on the server (one number back to sclang, #131). A
// take and the same source captured by a check synth start from one
// timestamp, so they are compared sample for sample (the check's \in
// control tells the rest: a replace take's fades differ only in the first
// and last 5 ms).
{ arg h;
var engine = h.engine, server = h.server, context = h.context;
var check = { arg condition, message; h.check(condition, message) };
var state = engine.areaState[\record];
var sampleRate = server.sampleRate, blockSize = server.options.blockSize;
var fadeFrames = (0.005 * sampleRate).round.asInteger;
var seconds = 0.2, tone, frames;
var inputSynth = engine.inputSynth;
var settle = { arg time = 0.05; time.wait; h.awaitSync };
// bufferState (#578): the slot index a value names, ((loads % bufferStateLoads)
// * (numBuffers + 1) + slot index) being its thousands, and a slot's
// thousands now, which its reports carry until its next load
var stateSlot = { arg value; (value.abs / engine.bufferStateStride).floor.asInteger % (engine.numBuffers + 1) };
var stateBase = { arg slot;
    (((engine.bufferLoads[slot] % engine.bufferStateLoads) * (engine.numBuffers + 1)) + slot) * engine.bufferStateStride };
var record = { arg slot, duration, level = 1.0, feedback = 0, source = 0, threshold = 0, loop = 0, delay = 0;
    h.command(\recordBuffer, slot, duration, level, feedback, source, threshold, loop, delay)
};
var isRecording = { arg slot; engine.recordSynths[slot].notNil };
// the record synth has freed and the take has ended (its peaks file, which
// is written asynchronously, then its length) or been canceled: h.awaitTake,
// which fails the check by area and slot when it has not within limit (#718)
var waitDone = { arg slot, limit = 5; h.awaitTake(slot, nil, limit) };
var reset = { arg slot; h.command(\clearBuffer, slot); h.awaitSync };
// states of the slot's reports since `start` (an index into the poll's values)
var reportsFor = { arg slot, start = 0;
    h.pollValues(\recordState).drop(start).collect({ arg value;
        var whole = value.round.asInteger, stride = engine.numBuffers;
        var slotIndex = whole % stride, code = whole div: stride;
        [slotIndex, code div: 4, code % 4]
    }).select({ arg report; report[0] == slot })
};
var nowReports = { h.pollValues(\recordState).size };
// every poll message so far (an index into them for the walk's reports)
var nowMessages = { h.pollMessages.size };
// A peaks file's frames line, or nil when there is no file
var peaksFileFrames = { arg path;
    var frames;
    if (File.exists(path)) {
        File.readAllString(path).split($\n).do({ arg line;
            var words = line.split($ );
            if (words[0] == "frames") { frames = words[1].asInteger };
        });
    };
    frames
};
// A peaks file's 64 values (Floats), or nil when there is no file
var peaksFileValues = { arg path;
    var values;
    if (File.exists(path)) {
        File.readAllString(path).split($\n).do({ arg line;
            var words = line.split($ );
            if (words[0] == "peaks") { values = words.drop(1).collect(_.asFloat) };
        });
    };
    values
};
// A slot's peak buffer, its 64 bins as the server holds them now
var peakBufferValues = { arg slot;
    var condition = Condition(false), result;
    engine.slotPeakBuffer(slot).getn(0, engine.waveformPoints, { arg array; result = array; condition.test = true; condition.signal });
    h.awaitReply(condition);
    result
};
// The refresh counters: writes with an action (a length to report), the
// refreshes that wrote, those that found the overview unchanged and those
// that held a changed one back (written at most every peakWriteSeconds);
// a count the engine does not keep reads 0
var peakCount = { arg key; (state[\peakWrites] ?? { () })[key] ? 0 };
var peakCountsNow = { (reports: peakCount.(\reports), refreshes: peakCount.(\refreshes), unchanged: peakCount.(\unchanged), held: peakCount.(\held)) };
var peakCountSince = { arg before, key; peakCount.(key) - before[key] };
var noiseSource = { Synth(\strataCheckNoiseSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore) };
// wait (at most limit s) until the slot has reported state since start: a
// take's end comes after its peaks file is written, which is asynchronous
var waitReported = { arg slot, start, state, limit = 3;
    h.waitFor({ reportsFor.(slot, start).any({ arg report; report[2] == state }) }, limit)
};
var writeLevelFile = { arg name, duration, level;
    var path = h.tempDir +/+ name;
    h.writeTestFile(path, sampleRate, (duration * sampleRate).round.asInteger, [level, level]);
    path
};
// A check synth on one control bus: run it for `time` seconds and read the bus
var measured = { arg defName, args, time, target;
    var bus = Bus.control(server, 2), synth, values;
    target = target ?? { state[\tapGroup] ?? { engine.processGroup } };
    bus.setn([0, 0]);
    h.awaitSync;
    synth = Synth(defName, args ++ [\out, bus.index], target, \addToTail);
    (time + 0.03).wait;
    h.awaitSync;
    values = h.readBus(bus);
    synth.free; h.awaitSync; bus.free;
    values
};
// [largest |a - b| over `count` frames from `first`, largest |a|]
var compareBuffers = { arg bufA, bufB, first, count, offsetB = 0;
    measured.(\strataCheckRecDiff, [\bufA, bufA.bufnum, \bufB, bufB.bufnum, \first, first, \count, count, \offsetB, offsetB],
        count / sampleRate)
};
// largest |buffer - value| over `count` frames from `first`
var deviationFrom = { arg buffer, first, count, value;
    measured.(\strataCheckRecValue, [\buf, buffer.bufnum, \first, first, \count, count, \value, value], count / sampleRate)[0]
};
var firstFrameAbove = { arg buffer, count, threshold;
    measured.(\strataCheckRecFirstAbove, [\buf, buffer.bufnum, \count, count, \threshold, threshold], count / sampleRate)[0]
};
var stepPeak = { arg buffer, count;
    measured.(\strataCheckRecSteps, [\buf, buffer.bufnum, \count, count], count / sampleRate)[0]
};
// A slot's take equals a capture of the bus, started from one timestamp
var sourceMatches = { arg slot, source, busNumber, label, duration = 0.25, prepare, during;
    var delay = 0.35, count = (duration * sampleRate).round.asInteger;
    var capture = Buffer.alloc(server, count + (blockSize * 2), 1), id = server.nextNodeID, comparison;
    h.awaitSync;
    prepare.value;
    record.(slot, duration, 1.0, 0, source, 0, 0, delay);
    server.sendBundle(delay, ['/s_new', \strataCheckCapture, id, 1, (state[\tapGroup] ?? { context.xg }).nodeID,
        \in, busNumber.asControlInput, \buf, capture.bufnum]);
    during !? { (delay + (duration * 0.5)).wait; during.value };
    waitDone.(slot, delay + duration + 1);
    settle.(0.1);
    comparison = compareBuffers.(engine.buffersL[slot], capture, fadeFrames + 8, count - (2 * fadeFrames) - 16);
    capture.free; h.awaitSync;
    reset.(slot);
    check.((comparison[0] < 1e-5) and: { comparison[1] > 0.001 } and: { engine.recordSynths[slot].isNil },
        "% (difference %, level %)".format(label, comparison[0], comparison[1]));
};
// voice playing slot (engine index) at 0.1 s grains, density 20
var startVoiceOn = { arg voice, slot, grainSize = 0.1, density = 20, pitch = 1;
    h.command(\setGrainSource, voice, slot + 1);
    h.awaitSync;
    h.command(\voiceOn, voice, 110.0, 0.5, 0.0, grainSize, density, pitch);
    h.awaitSync;
};
var voiceBufFrames = { arg voice; h.getControl(engine.synths[engine.grainKey(voice)], \bufFrames) };
var numBuffersReset = {
    h.stopAllVoices;
    engine.numBuffers.do({ arg slot; h.command(\clearBuffer, slot) });
    h.teardownSync("reset recording slots");
};
// One check of a test: an exception fails it, not the whole area
var test = { arg name, body;
    try { body.value } { arg error;
        check.(false, name ++ " (threw " ++ error.errorString ++ ")");
    };
    numBuffersReset.value;
};
// The head guard, called directly: frame and its bounds are fixed, the head
// bus set by the check. Returns the frame it left (0.1 s after the head is set)
var guardBus = Bus.control(server, 2);
var guardFrame = { arg frame, rate, durFrames, head, length, lowest = 0, highest = 1e7;
    guardBus.setn([head, length]);
    h.awaitSync;
    measured.(\strataCheckGuard, [\frame, frame, \rate, rate, \durFrames, durFrames, \recHead, guardBus.index,
        \lowest, lowest, \highest, highest], 0.05, engine.processGroup)[0]
};
var margin = { engine.recordGuardFrames };
// voice 1 is engine.voice index 0

SynthDef(\strataCheckRecDiff, { arg bufA, bufB, first, count, offsetB = 0, out;
    var phase = Sweep.ar(0, SampleRate.ir).min(count.max(1) - 1);
    var x = BufRd.ar(1, bufA, phase + first, 0, 1), y = BufRd.ar(1, bufB, phase + first + offsetB, 0, 1);
    Out.kr(out, [A2K.kr(Peak.ar((x - y).abs)), A2K.kr(Peak.ar(x.abs))]);
}).add;
SynthDef(\strataCheckRecValue, { arg buf, first, count, value, out;
    var phase = Sweep.ar(0, SampleRate.ir).min(count.max(1) - 1);
    Out.kr(out, A2K.kr(Peak.ar((BufRd.ar(1, buf, phase + first, 0, 1) - value).abs)));
}).add;
SynthDef(\strataCheckRecFirstAbove, { arg buf, count, threshold, out;
    var phase = Sweep.ar(0, SampleRate.ir).min(count.max(1) - 1);
    var hit = BufRd.ar(1, buf, phase, 0, 1).abs > threshold;
    Out.kr(out, A2K.kr(Latch.ar(phase, hit)));
}).add;
SynthDef(\strataCheckRecSteps, { arg buf, count, out;
    var phase = Sweep.ar(0, SampleRate.ir).min(count.max(1) - 1);
    var x = BufRd.ar(1, buf, phase, 0, 1);
    // (from the second frame: Delay1 starts from 0, not from the first frame)
    Out.kr(out, A2K.kr(Peak.ar((x - Delay1.ar(x)).abs * (phase > 0.5))));
}).add;
SynthDef(\strataCheckLevelSource, { arg out, level = 0.5; Out.ar(out, K2A.ar(level) ! 2) }).add;
// noise whose peak bins differ in every pass (a loop's overview that keeps changing)
SynthDef(\strataCheckNoiseSource, { arg out, level = 0.5; Out.ar(out, WhiteNoise.ar(level ! 2)) }).add;
// value = seconds since the synth started: its first sample is 0
SynthDef(\strataCheckTimecode, { arg out; Out.ar(out, Sweep.ar(0, 1) ! 2) }).add;
SynthDef(\strataCheckMarked, { arg out;
    Out.ar(out, [Phasor.ar(0, 1, 0, 2 ** 24) / (2 ** 24), LFDNoise0.ar(8000) * 0.3]);
}).add;
SynthDef(\strataCheckCapture, { arg in, buf;
    RecordBuf.ar(In.ar(in, 2)[0], buf, loop: 0, doneAction: 2);
}).add;
// a copy of a slot's peak buffer (64 frames) taken in one block, the block
// the take's head (the slot's head bus, -1 before arming) first reaches
// frame `at` in a pass it was seen to begin (below half of `at`: a head a
// take left on the bus never counts), so the check reads the bins as they
// were at that point of the recording, whenever sclang gets to it, and
// however late the take started (#1930)
SynthDef(\strataCheckCopyPeaks, { arg from, to, headIn, at;
    var head = In.kr(headIn, 1);
    var begun = SetResetFF.kr((head >= 0) * (head < (at * 0.5)), 0);
    var go = SetResetFF.kr(begun * (head >= at), 0);
    RecordBuf.ar(PlayBuf.ar(1, from, 1, go, 0, 0), to, run: go, loop: 0, doneAction: 2);
}).add;
SynthDef(\strataCheckGuard, { arg frame, lowest, highest, rate, durFrames, recHead, out;
    var moved = engine.slotHeadGuard(K2A.ar(frame), lowest, highest, rate, durFrames, recHead);
    Out.kr(out, A2K.kr(moved));
}).add;
// the record head's timecode: frame / the slot's length on the left, 0.5 on the right
SynthDef(\strataCheckRecTimecode, { arg out, frames, scale;
    Out.ar(out, [Phasor.ar(0, 1, 0, frames) * scale, DC.ar(0.5)]);
}).add;
// a voice's read positions from a timecode slot (left / right x 0.5,
// where the right is above 0.01), its peak and any bad value
SynthDef(\strataCheckReadPositions, { arg in, out;
    var sig = In.ar(in, 2), valid = sig[1] > 0.01;
    var position = (sig[0] / sig[1].max(0.01)) * 0.5;
    var codes = CheckBadValues.ar(sig, 0, 0);
    Out.kr(out, [A2K.kr(Peak.ar(position * valid)), A2K.kr(Peak.ar((1 - position) * valid)),
        A2K.kr(Peak.ar(sig.abs.sum)), A2K.kr(Peak.ar(((codes > 0.5) * (codes < 2.5)).sum))]);
}).add;
SynthDef(\strataCheckMasterSum, { arg in, delayIn, reverbIn, out;
    Out.ar(out, engine.masterSum(in, delayIn, reverbIn));
}).add;
// The three buses summed times 0.7, written out (3.8 design section 7.1)
SynthDef(\strataCheckPlainSum, { arg a, b, c, out;
    Out.ar(out, (In.ar(a, 2) + In.ar(b, 2) + In.ar(c, 2)) * 0.7);
}).add;
// One sign of the old audio and the other of the new one: any two samples
// of a grain 8 samples apart that disagree come from both sides of the head
SynthDef(\strataCheckRecSeam, { arg in, out;
    var x = In.ar(in, 2)[0];
    Out.kr(out, A2K.kr(Peak.ar((x * DelayN.ar(x, 0.01, 8 / SampleRate.ir)).neg.max(0))));
}).add;
// the server's own rate scale of a buffer (what GrainBuf multiplies by)
SynthDef(\strataCheckRateScale, { arg buf, out; Out.kr(out, BufRateScale.kr(buf) ! 2) }).add;
SynthDef(\strataCheckAlternating, { arg out, period;
    Out.ar(out, (((Sweep.ar(0, 1 / period) % 2) < 1) * -1 + ((Sweep.ar(0, 1 / period) % 2) >= 1)) * 0.5 ! 2);
}).add;
h.awaitSync;

check.((state[\headBuses].size == 8)
    and: { state[\headBuses].every({ arg bus; (bus.numChannels == 2) and: { bus.rate == \control } and: { h.readBus(bus) == [-1.0, 0.0] } }) }
    and: { h.readBus(state[\idleHead]) == [-1.0, 0.0] }
    and: { state[\voiceTaps].size == 7 }
    and: { state[\voiceTaps].every({ arg bus; (bus.numChannels == 2) and: { bus.rate == \audio } }) }
    and: { state[\tapSink].numChannels == 2 },
    "record: eight head buses read -1 and 0 and seven stereo voice taps exist");

engine.recordStatePoll.start;
engine.takeWriteFailedPoll.start;
check.(h.formatOf(\recordBuffer) == "ifffififf", "record: recordBuffer takes nine arguments (format ifffififf)");
tone = Synth(\strataCheckTone, [\out, engine.inputBus], inputSynth, \addBefore);
h.awaitSync;
h.command(\loadBuffer, 0, h.stereoPath, 0);
h.waitFor({ engine.bufferFrames[0] > 0 });
record.(0, seconds);
frames = (seconds * server.sampleRate).round.asInteger;
check.((engine.bufferFrames[0] == 0) and: { engine.recordSynths[0].notNil },
    "record: recordBuffer takes nine arguments and records the input as a replace take (the slot reads empty)");
h.awaitTake(0, nil, seconds + 5);
check.((engine.bufferFrames[0] == frames) and: { engine.recordSynths[0].isNil }
    and: { h.bufferSample(engine.buffersL[0], 500).abs > 0.001 },
    "record: recordBuffer takes nine arguments and records the input as a replace take (frames %, a sample %)".format(
        engine.bufferFrames[0], h.bufferSample(engine.buffersL[0], 500)));
tone.free; h.awaitSync;
check.(CronePollRegistry.getPollFromName(\recordState).notNil, "record: the recordState poll exists");
h.command(\clearBuffer, 0); h.awaitSync;

// ---- the record sources ------------------------------------------------
test.("record: a legacy cancellation and a numbered start may use the same number", {
    var slot=5, begin=nowReports.value, number=state[\recordCounts][slot]+1, states, legacy, tagged;
    record.(slot, 0.4, 1, 0, 0, 0.9);
    h.command(\recordBufferRequest, slot, 0.4, 1, 0, 0, 0.8, 0, 0, -1, number);
    record.(slot, 0.4, 1, 0, 0, 0.9);
    h.command(\clearBuffer, slot);
    h.waitFor({ h.pollValues(\recordState).size >= (begin+6) }, 2);
    states = h.pollValues(\recordState).drop(begin);
    legacy = { arg n, code; ((n*4+code)*engine.numBuffers)+slot };
    tagged = { arg n, code; legacy.(n,code).neg };
    check.(states == [legacy.(number,0),legacy.(number,3),tagged.(number,0),tagged.(number,3),
        legacy.(number+1,0),legacy.(number+1,3)], "record: each caller owns its arm and its real superseded cancellation, got %".format(states));
});

test.("record: the engine preserves the sender's request number across a missed take", {
    var slot = 6, begin = nowReports.value, other = state[\recordCounts][7], number = engine.maxRecordNumber;
    h.command(\recordBufferRequest, slot, 0.045, 1, 0, 0, 0, 0, 0, -1, number);
    waitDone.(slot);
    check.(h.pollValues(\recordState).drop(begin) == [1, 2].collect({ arg code; (((number*4+code)*engine.numBuffers)+slot).neg }),
        "record: crossing and completion echo the largest exact sender ID");
    begin = nowReports.value;
    record.(slot, 0.045);
    waitDone.(slot);
    check.(reportsFor.(slot, begin).collect({ arg row; row.copyRange(1, 2) }) == [[1, 1], [1, 2]]
        and: { state[\recordCounts][7] == other }, "record: a legacy caller wraps without changing another slot");
    [0, number + 1].do({ arg invalid;
        h.command(\recordBufferRequest, slot, 0.045, 1, 0, 0, 0, 0, 0, -1, invalid);
    });
    check.(state[\recordCounts][slot] == 1 and: { state[\takes][slot].isNil },
        "record: invalid request IDs leave the slot alone");
    reset.(slot);
});

test.("record: failed load or overdub just after an actual end", {
    var slot = 0, node, drop, lostArm, ended, source, dispatcher = OSCFunc.defaultDispatcher;
    var filter = { arg msg, time, addr, port;
        var ours = (addr == server.addr) and: { msg[1] == node };
        if (ours and: { msg[0] == '/n_end' }) { ended = true };
        if ((ours and: { (drop and: { msg[0] == '/n_end' }) or: { lostArm and: { msg[0] == '/strataRecord' } } }).not) {
            dispatcher.value(msg, time, addr, port);
        };
    };
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect {
        [\natural, \lostArm, \stopped, \stoppedLoop, \thresholdStop].do({ arg mode;
            var stopped = [\stopped, \stoppedLoop, \thresholdStop].includes(mode), looping = mode == \stoppedLoop;
            var threshold = if (mode == \thresholdStop) { 0.1 } { 0 };
            [false, true].do({ arg blackout;
                [false, true].do({ arg overdub;
                    var before = nowReports.value, take, states, value, count;
                    ended = false; drop = blackout; lostArm = mode == \lostArm;
                    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
                    h.awaitSync;
                    record.(slot, if (stopped) { 2 } { 0.12 }, 1, if (looping) { 1 } { 0 }, 0, threshold, looping.binaryValue);
                    take = state[\takes][slot]; node = take[\synth].nodeID;
                    if (stopped) {
                        h.waitFor({ take[\started] }, 1); 0.08.wait; h.command(\stopRecord, slot);
                    };
                    h.waitFor({ ended }, 2);
                    if (overdub) { record.(slot, 0.03, 0, 1) } { h.command(\loadBuffer, slot, h.tempDir +/+ "missing.wav", 0) };
                    h.waitFor({ state[\takes][slot].isNil }, 2);
                    (engine.recordCheckWait + 0.15).wait; h.awaitSync;
                    count = engine.bufferFrames[slot];
                    states = reportsFor.(slot, before).select({ arg row; row[1] == take[\number] }).collect(_[2]);
                    value = h.bufferSample(engine.buffersL[slot], 1500);
                    check.(ended and: { if (stopped and: { looping.not }) { (count > 1500) and: { count < take[\frames] } } { count == take[\frames] } } and: { states == if (threshold > 0) { [0, 1, 2] } { [1, 2] } } and: { (value - 0.5).abs < 0.001 },
                        "actual % end before command, drop %, overdub %, end %, first states %, valid %, expect %, sample %"
                            .format(mode, drop, overdub, ended, states, count, take[\frames], value));
                    source.free; source = nil; reset.(slot);
                });
            });
        });
    } { thisProcess.replaceOSCRecvFunc(filter, dispatcher); source !? { source.free } };
});

test.("record: an interfering command still cancels a genuinely live replace take", {
    var slot = 0;
    [false, true].do({ arg overdub;
        var mark = nowReports.value, take, rows;
        record.(slot, 0.4);
        take = state[\takes][slot];
        h.waitFor({ take[\started] }, 1);
        if (overdub) { record.(slot, 0.03, 0, 1) } {
            h.command(\loadBuffer, slot, h.tempDir +/+ "missing-live.wav", 0);
        };
        h.waitFor({ state[\takes][slot].isNil }, 2);
        waitReported.(slot, mark, 3);
        rows = reportsFor.(slot, mark).select({ arg row; row[1] == take[\number] }).collect(_[2]);
        check.(rows == [1, 3] and: { engine.bufferFrames[slot] == if (overdub) { (0.03 * sampleRate).round } { 0 } },
            "record: live recorder superseded, overdub %, original states %, final frames %".format(overdub, rows, engine.bufferFrames[slot]));
        reset.(slot);
    });
});
// #1810: a judgment that finds the tree's waiting room full (askTree) is
// answered at once with nothing asked, which says nothing about the record
// synth. A rejected load or an overdub meeting a one-shot in its last
// moments (takeMayHaveEnded) with the room full has the free room's
// outcome: the live take is canceled (or replaced), never freed early and
// kept short. And the check after a one-shot's expected end, with the room
// full, ends nothing until a tree answers
test.("record: a full tree waiting room ends no take (#1810)", {
    var slot = 0, tree = engine.treeState, room = engine.treeWaiterRoom;
    var fill = {
        var saved = [tree[\running], tree[\next]];
        tree[\running] = true;
        tree[\next] = List.new(room);
        room.do({ engine.askTree({}) });
        saved
    };
    var restore = { arg saved; tree[\running] = saved[0]; tree[\next] = saved[1] };
    [false, true].do({ arg overdub;
        var mark = nowReports.value, take, rows, onServer, saved, after;
        record.(slot, 0.4);
        take = state[\takes][slot];
        h.waitFor({ take[\started] and: { engine.takeMayHaveEnded(slot) } }, 2);
        onServer = h.synthTree(state[\tapGroup]).any({ arg node; node.id == take[\synth].nodeID });
        saved = fill.value;
        protect {
            if (overdub) { record.(slot, 0.03, 0, 1) } {
                h.command(\loadBuffer, slot, h.tempDir +/+ "missing-full-room.wav", 0);
            };
            after = [engine.recordSynths[slot] === take[\synth], take[\stopping]];
        } { restore.(saved) };
        waitDone.(slot);
        waitReported.(slot, mark, 3);
        rows = reportsFor.(slot, mark).select({ arg row; row[1] == take[\number] }).collect(_[2]);
        check.(onServer and: { after == [true, false] } and: { rows == [1, 3] }
            and: { engine.bufferFrames[slot] == if (overdub) { (0.03 * sampleRate).round } { 0 } },
            "record: a full waiting room as % meets a live one-shot in its last moments leaves it to be canceled (#1810; on the server %, held and stopping right after %, states %, frames %)".format(
                if (overdub) { "an overdub" } { "a rejected load" }, onServer, after, rows, engine.bufferFrames[slot]));
        reset.(slot);
    });
    // a slot change while the room stays full ends the asking: the rejected
    // load's failure is reported at once, not when the room empties
    {
        var take, saved, mark, load, expected, reported;
        record.(slot, 0.4);
        take = state[\takes][slot];
        h.waitFor({ take[\started] and: { engine.takeMayHaveEnded(slot) } }, 2);
        saved = fill.value;
        protect {
            mark = h.pollValues(\bufferLoadFailed).size;
            h.command(\loadBuffer, slot, h.tempDir +/+ "missing-full-room.wav", 0);
            load = engine.bufferLoads[slot];
            expected = engine.bufferLoadFailedValue(slot, load, false);
            h.command(\clearBuffer, slot);
            reported = h.waitFor({ h.pollValues(\bufferLoadFailed).drop(mark).any({ arg value; value.round == expected }) }, 0.5);
        } { restore.(saved) };
        waitDone.(slot);
        check.(reported, "record: a slot change while the waiting room stays full ends the tree's asking for the take: the rejected load reports its failure at once (#1810; reported %)".format(reported));
        reset.(slot);
    }.value;
    {
        var mark = nowReports.value, take, node, held, rows, saved, dropped = 0, dispatcher = OSCFunc.defaultDispatcher;
        var timer, pending, ranInRoom;
        var filter = { arg msg, time, addr, port;
            if ((addr == server.addr) and: { msg[0] == '/n_end' } and: { msg[1] == node }) { dropped = dropped + 1 } {
                dispatcher.value(msg, time, addr, port);
            };
        };
        thisProcess.replaceOSCRecvFunc(dispatcher, filter);
        protect {
            // its end lost, the one-shot's check (0.5 s after its end) asks the
            // tree. The room fills once the take may have ended, while its
            // check is still to run (pending), and stays full until the check
            // has run (ranInRoom) and 0.2 s of its re-asks more: a check that
            // ran before the room filled, or once it emptied, never met the
            // full room, which fixed waits allowed under load (a silent pass)
            record.(slot, 0.1);
            take = state[\takes][slot];
            node = take[\synth].nodeID;
            h.waitFor({ take[\started] and: { engine.takeMayHaveEnded(slot) } }, 2);
            timer = take[\check];
            saved = fill.value;
            // read once the room is full: the same check, not yet run
            pending = timer.notNil and: { take[\check] === timer };
            protect {
                ranInRoom = pending and: { h.waitFor({ take[\check] !== timer }, 2) };
                0.2.wait;
                held = [engine.recordSynths[slot] === take[\synth], take[\stopping], dropped];
            } { restore.(saved) };
            waitDone.(slot);
        } { thisProcess.replaceOSCRecvFunc(filter, dispatcher) };
        waitReported.(slot, mark, 2);
        rows = reportsFor.(slot, mark).select({ arg row; row[1] == take[\number] }).collect(_[2]);
        check.(pending and: { ranInRoom } and: { held == [true, false, 1] } and: { rows == [1, 2] } and: { engine.bufferFrames[slot] == take[\frames] },
            "record: the check after a one-shot's lost end waits through a full waiting room for a tree, then keeps the take (#1810; its check still to run when the room filled %, run while it was full %; held, stopping and ends dropped during the room %, states %, frames %)".format(
                pending, ranInRoom, held, rows, engine.bufferFrames[slot]));
        reset.(slot);
    }.value;
});

test.("record: a prior rejected load cannot cancel a newer take with an equal number", {
    var slot = 3;
    [false, true].do({ arg sameNumber;
        var first, number, mark = nowReports.value, states;
        record.(slot, 0.4);
        first = state[\takes][slot];
        number = first[\number];
        h.waitFor({ first[\started] and: { engine.takeMayHaveEnded(slot) } });
        h.command(\loadBuffer, slot, h.tempDir +/+ "missing-race.wav", 0);
        h.command(\recordBufferRequest, slot, 0.15, 1, 0, 0, 0, 0, 0, -1, if (sameNumber) { number } { number+1 });
        waitDone.(slot);
        h.waitFor({ h.pollValues(\recordState).drop(mark).count({ arg v; v < 0 }) >= 2 });
        states = h.pollValues(\recordState).drop(mark).select({ arg v; v < 0 }).collect({ arg v;
            (v.abs.round.asInteger div: engine.numBuffers) % 4
        });
        check.(states == [1, 2] and: { engine.bufferFrames[slot] == (0.15 * sampleRate).round },
            "record: pending rejected load leaves later numbered take alone, same number %, states %".format(sameNumber, states));
        reset.(slot);
    });
});

test.("record: overdub followed by stop, clear or a bad load retains the command order", {
    var slot = 4;
    [false, true].do({ arg late;
        [\stopRecord, \clearBuffer, \loadBuffer].do({ arg nextCommand;
            var before = nowReports.value, take, source, rows, first, next;
            record.(slot, 0.6, 1, 0, 0, 0.1);
            take = state[\takes][slot];
            if (late) { 0.65.wait } { h.waitFor({ take[\sent] == true }) };
            source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
            h.waitFor({ take[\started] });
            record.(slot, 0.2, 1, 1);
            if (nextCommand == \loadBuffer) { h.command(nextCommand, slot, h.tempDir +/+ "missing-ordered.wav", 0) } {
                h.command(nextCommand, slot);
            };
            h.waitFor({ state[\takes][slot].isNil }); h.awaitSync;
            h.waitFor({ reportsFor.(slot, before).size >= 4 });
            rows = reportsFor.(slot, before);
            first = rows.select({ arg row; row[1] == take[\number] }).collect(_[2]);
            next = rows.select({ arg row; row[1] == (take[\number] + 1) }).collect(_[2]);
            check.(first == [0, 1, 3] and: { next == [3] } and: { engine.bufferFrames[slot] == 0 },
                "record: overdub then %, late crossing %, first %, next %, frames %".format(nextCommand, late, first, next, engine.bufferFrames[slot]));
            source.free; reset.(slot);
        });
    });
});

test.("record: input records the input bus", {
    var marked = Synth(\strataCheckMarked, [\out, engine.inputBus], inputSynth, \addBefore);
    h.awaitSync;
    sourceMatches.(0, 0, engine.inputBus, "record: input records the input bus");
    marked.free; h.awaitSync;
});
test.("record: a voice source records its grain output, through a source switch", {
    h.command(\loadBuffer, 5, h.stereoPath, 0);
    h.command(\loadBuffer, 6, h.stereoPath, 0);
    h.waitFor({ engine.bufferFrames[5] > 0 and: { engine.bufferFrames[6] > 0 } });
    startVoiceOn.(0, 5, 0.1, 40);
    settle.(0.2);
    sourceMatches.(3, 3, state[\voiceTaps][0], "record: a voice source records its grain output, through a source switch", 0.4,
        nil, { h.command(\setGrainSource, 0, 7) });
});
test.("record: pre-master equals masterSum, with the delay and reverb bypassed and not", {
    var sumBus = Bus.audio(server, 2), diffBus = Bus.control(server, 2), sum, probe, diff = Array.newClear(2);
    var label = "record: pre-master equals masterSum, with the delay and reverb bypassed and not";
    h.command(\setDelay, 0.05, 0.3, 0.5, 0);
    h.command(\setReverb, 0.5, 0.5, 0.5, 1);
    h.command(\voiceOn, 2, 220.0, 0.5, 0.0, 0.1, 20.0, 1.0);
    settle.(0.2);
    sum = Synth(\strataCheckMasterSum, [\in, engine.filterBus, \delayIn, engine.delayBus, \reverbIn, engine.reverbBus,
        \out, sumBus], state[\tapGroup] ?? { context.xg }, \addToTail);
    probe = Synth(\strataCheckBusDiff, [\a, state[\preMasterBus] ?? { sumBus }, \b, sumBus, \out, diffBus], sum, \addAfter);
    h.awaitSync;
    diff[0] = h.measure(probe, diffBus, 0.3);
    h.command(\setBypass, 0, 1); h.command(\setBypass, 1, 1);
    0.2.wait; h.awaitSync;
    diff[1] = h.measure(probe, diffBus, 0.2);
    h.command(\setBypass, 0, 0); h.command(\setBypass, 1, 0);
    h.command(\voiceOff, 2);
    probe.free; sum.free; h.awaitSync; sumBus.free; diffBus.free;
    check.(state[\preMasterBus].notNil and: { diff.every({ arg each; (each[0] < 1e-5) and: { each[1] > 0.001 } }) },
        "% (differences %)".format(label, diff.collect(_.round(1e-6))));
    h.command(\setDelay, 0.01, 0, 0, 0);
    h.command(\setReverb, 0, 0.5, 0.5, 1);
});
// 3.8's plain sends: the master's sum, which the pre-master tap reads, is
// 0.7 of the dry bus and the two returns (design section 7.1)
test.("record: pre-master is 0.7 of the three buses' sum", {
    var sumBus = Bus.audio(server, 2), diffBus = Bus.control(server, 2), sum, probe, diff;
    h.command(\setDelay, 0.05, 0.3, 0.5, 0);
    h.command(\setReverb, 0.5, 0.5, 0.5, 1);
    h.command(\voiceOn, 2, 220.0, 0.5, 0.0, 0.1, 20.0, 1.0);
    settle.(0.2);
    sum = Synth(\strataCheckPlainSum, [\a, engine.filterBus, \b, engine.delayBus, \c, engine.reverbBus, \out, sumBus],
        state[\tapGroup] ?? { context.xg }, \addToTail);
    probe = Synth(\strataCheckBusDiff, [\a, state[\preMasterBus] ?? { sumBus }, \b, sumBus, \out, diffBus], sum, \addAfter);
    h.awaitSync;
    diff = h.measure(probe, diffBus, 0.3);
    h.command(\voiceOff, 2);
    probe.free; sum.free; h.awaitSync; sumBus.free; diffBus.free;
    check.(state[\preMasterBus].notNil and: { diff[0] < 1e-5 } and: { diff[1] > 0.001 },
        "record: pre-master is 0.7 of the three buses' sum (difference %, level %)".format(diff[0], diff[1]));
    h.command(\setDelay, 0.01, 0, 0, 0);
    h.command(\setReverb, 0, 0.5, 0.5, 1);
});
test.("record: post-master equals the master's output", {
    h.command(\voiceOn, 2, 220.0, 0.5, 0.0, 0.1, 20.0, 1.0);
    settle.(0.2);
    sourceMatches.(1, 2, context.out_b, "record: post-master equals the master's output");
    h.command(\voiceOff, 2);
});
test.("record: a source outside 0-9 records the input", {
    var read;
    record.(1, 0.2, 1.0, 0, 12);
    settle.(0.05);
    read = engine.recordSynths[1] !? { arg synth; h.getControl(synth, \in) };
    waitDone.(1);
    check.(read == engine.inputBus.index, "record: a source outside 0-9 records the input (in = %, inputBus = %)".format(read, engine.inputBus.index));
});
test.("record: the tap group runs after the master with strataTapPreMaster first", {
    var names, master, group = state[\tapGroup], inside;
    record.(1, 0.2);
    settle.(0.05);
    names = h.synthNames(context.xg);
    inside = group !? { h.synthNames(group) } ? [];
    master = names.indexOf(\strataMaster);
    waitDone.(1);
    check.(group.notNil and: { inside.size >= 2 } and: { inside[0] == \strataTapPreMaster } and: { inside.includes(\strataRecord) }
        and: { names.indexOf(\strataTapPreMaster).notNil } and: { master < names.indexOf(\strataTapPreMaster) }
        and: { names.last == \strataRecord or: { names[names.size - 2] == \strataRecord } },
        "record: the tap group runs after the master with strataTapPreMaster first (tree: %, tap group: %)".format(names.keep(-4), inside));
});

// ---- writing --------------------------------------------------------------
test.("record: the peak buffer follows a loop recording, each bin min(1, old peak x keep + new peak)", {
    var loopSeconds = 4.0, path = writeLevelFile.("half-loop.wav", loopSeconds, 0.25), source, values, delay = 0.3;
    var copy = Buffer.alloc(server, engine.waveformPoints, 1), id = server.nextNodeID, ended = false, endWatch;
    h.command(\loadBuffer, 2, path, 0);
    h.waitFor({ engine.bufferFrames[2] > 0 });
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    engine.slotPeakBuffer(2).fill(0, engine.waveformPoints, 0.25);
    h.awaitSync;
    // the copy is taken on the server halfway through the last bin of the
    // first pass (one bin is 62 ms of 4 s), whenever sclang reads it (#379:
    // a read by sclang had 53 ms between the head reaching the bin and its
    // wrap). The take's head starts it, never a timestamp: a take that
    // started late against the check's own clock (a loaded machine) had the
    // copy taken before its head reached the last bin, which still read the
    // fill's 0.25 (#1930). It is placed after the record synth, at the tail
    // of the tap group, and the check waits for its end
    endWatch = OSCFunc({ ended = true }, '/n_end', server.addr, argTemplate: [id]).oneShot;
    record.(2, loopSeconds, 1.0, 0.5, 0, 0, 1, delay);
    server.sendMsg('/s_new', \strataCheckCopyPeaks, id, 1, state[\tapGroup].nodeID,
        \from, engine.slotPeakBuffer(2).bufnum, \to, copy.bufnum, \headIn, engine.slotHeadBus(2).index,
        \at, 63.5 / 64 * loopSeconds * server.sampleRate);
    (delay + loopSeconds + 0.1).wait; h.awaitSync;
    h.waitFor({ ended }, 5);
    endWatch.free;
    values = { var condition = Condition(false), result;
        copy.getn(0, engine.waveformPoints, { arg array; result = array; condition.test = true; condition.signal });
        h.awaitReply(condition); result }.value;
    h.command(\stopRecord, 2);
    source.free;
    waitDone.(2);
    copy.free; h.awaitSync;
    check.(ended and: { values.notNil } and: { values.size == 64 } and: { values.every({ arg each; (each - 0.625).abs < 1e-3 }) },
        "record: the peak buffer follows a loop recording, each bin min(1, old peak x keep + new peak) (copied at the head's last bin %; values % ... %)".format(
            ended, values !? { values.keep(2) }, values !? { values.keep(-2) }));
});
test.("record: a second pass keeps old x feedback + new within 1e-4", {
    var loopSeconds = 1.0, path = writeLevelFile.("quarter.wav", loopSeconds, 0.25);
    var source, wraps = 0, last = -1, deviation, count = (loopSeconds * sampleRate).round.asInteger;
    h.command(\loadBuffer, 2, path, 0);
    h.waitFor({ engine.bufferFrames[2] > 0 });
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    h.awaitSync;
    record.(2, loopSeconds, 1.0, 0.5, 0, 0, 1);
    h.waitFor({ var head = h.readBus(state[\headBuses][2])[0];
        if (head >= 0 and: { head < last }) { wraps = wraps + 1 };
        if (head >= 0) { last = head };
        wraps >= 2 }, loopSeconds * 4);
    // frames from 0.5 D to 0.9 D have had exactly two passes (the head is early in its third)
    deviation = deviationFrom.(engine.buffersL[2], (count * 0.5).asInteger, (count * 0.4).asInteger, 0.8125);
    h.command(\stopRecord, 2);
    source.free;
    waitDone.(2);
    check.((wraps >= 2) and: { deviation < 1e-4 },
        "record: a second pass keeps old x feedback + new within 1e-4 (% wraps, deviation %)".format(wraps, deviation));
});
test.("record: loop mode wraps at D and keeps going until stopRecord", {
    var loopSeconds = 0.25, count = (loopSeconds * sampleRate).round.asInteger, wrapped = false, last = 0, heads = List.new;
    var running, beyond, path = writeLevelFile.("past-d.wav", 1.0, 0.7);
    h.command(\loadBuffer, 2, path, 0);
    h.waitFor({ engine.bufferFrames[2] > 0 });
    record.(2, loopSeconds, 1.0, 0, 0, 0, 1);
    20.do({ var head = h.readBus(state[\headBuses][2])[0];
        if (head >= 0) { heads.add(head); if (head < last) { wrapped = true }; last = head };
        0.05.wait });
    running = engine.recordSynths[2].notNil and: { h.readBus(state[\headBuses][2])[1] == count };
    h.command(\stopRecord, 2);
    waitDone.(2);
    beyond = h.bufferSample(engine.buffersL[2], count + 2000);
    check.(wrapped and: { running } and: { heads.every({ arg head; head < count }) } and: { engine.bufferFrames[2] == (1.0 * sampleRate).round.asInteger } and: { engine.recordSynths[2].isNil } and: { (beyond - 0.7).abs < 1e-3 },
        "record: loop mode wraps at D and keeps going until stopRecord (wrapped %, running %, head max %, frames %, past D %)".format(
            wrapped, running, heads.maxItem, engine.bufferFrames[2], beyond));
});
test.("record: the 5 ms fades leave no step over 0.01 on a constant signal", {
    var source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    var count = (0.2 * sampleRate).round.asInteger, peak;
    h.awaitSync;
    record.(3, 0.2);
    waitDone.(3);
    source.free; h.awaitSync;
    peak = stepPeak.(engine.buffersL[3], count);
    check.(peak < 0.01, "record: the 5 ms fades leave no step over 0.01 on a constant signal (largest step %)".format(peak));
});
test.("record: a replace take without threshold or delay equals 3.2's except its first and last 5 ms", {
    var duration = 0.5, count = (duration * sampleRate).round.asInteger;
    var framesBus = Bus.control(server, 1), input, starts, offset, later, earlier, comparison;
    input = Synth(\strataCheckMarked, [\out, engine.inputBus], inputSynth, \addBefore);
    h.awaitSync;
    Synth(h.def32[\record], [\in, engine.inputBus, \bufnumL, engine.buffersL[1].bufnum, \bufnumR, engine.buffersR[1].bufnum,
        \level, 1.0, \duration, duration, \framesOut, framesBus.index], inputSynth, \addAfter);
    record.(0, duration);
    (duration + 0.3).wait;
    h.waitFor({ engine.bufferFrames[0] == count }, 2);
    input.free; h.awaitSync;
    // the sample each take recorded just after its fade (frame 0 is faded)
    starts = [0, 1].collect({ arg slot; (h.bufferSample(engine.buffersL[slot], fadeFrames + 8) * (2 ** 24)).round.asInteger - (fadeFrames + 8) });
    offset = (starts[0] - starts[1]).abs;
    later = if (starts[0] >= starts[1]) { 0 } { 1 };
    earlier = 1 - later;
    comparison = compareBuffers.(engine.buffersL[later], engine.buffersL[earlier], fadeFrames + 8,
        count - offset - (2 * fadeFrames) - 16, offset);
    framesBus.free;
    check.(((offset % blockSize) == 0) and: { (comparison[0] < 1e-6) and: { comparison[1] > 0.001 } },
        "record: a replace take without threshold or delay equals 3.2's except its first and last 5 ms (offset %, difference %)".format(
            offset, comparison[0]));
});
// #1369: the sync after a replace take's zeroing (prepareTake) gives up
// while the server's asynchronous queue is still behind it (three /b_gen
// of a 25M-frame buffer queued ahead of the zeroing, the bound shortened
// to 0.3 s). The /s_new of a record synth is not queued behind a /b_zero,
// so the take must wait for the zeroing to be done: started at the
// give-up, the queued zeroing wiped what it recorded, and the take was
// kept with its length and silence
test.("record: a take whose zeroing sync gives up while the server is behind holds what it recorded (#1369)", {
    var big = Buffer.alloc(server, 25000000, 1), source, lostBefore, values, ended, lost;
    var lostNow = { engine.areaState[\lostReplies] ? (count: 0, line: "") };
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    h.awaitSync;
    reset.(1);
    lostBefore = lostNow.value[\count];
    protect {
        engine.syncGiveUpSeconds_(0.3);
        3.do({ server.sendMsg('/b_gen', big.bufnum, "sine1", 0, 1, 1, 1, 1, 1, 1) });
        record.(1, 0.5);
        ended = waitDone.(1, 20);
    } { engine.syncGiveUpSeconds_(nil) };
    source.free;
    big.free;
    h.awaitSync;
    lost = lostNow.value;
    values = [0.05, 0.25, 0.45].collect({ arg time; h.bufferSample(engine.buffersL[1], (time * sampleRate).round.asInteger) });
    check.(ended and: { lost[\count] > lostBefore } and: { lost[\line].beginsWith("strata: buffer 2's recording") }
        and: { engine.bufferFrames[1] == (0.5 * sampleRate).round.asInteger }
        and: { values.every({ arg each; (each - 0.5).abs < 1e-3 }) },
        "record: a take whose zeroing sync gives up while the server is behind holds what it recorded (#1369; ended %, give-ups % -> %, % frames, samples at 0.05/0.25/0.45 s %, last line: %)".format(
            ended, lostBefore, lost[\count], engine.bufferFrames[1], values, lost[\line]));
    reset.(1);
});
// #1830: a progress read (readTakeProgress: a bounded /sync, then the frame
// bus) that gives up behind the same busy queue is no answer: the take
// keeps running and is asked again. Before, the give-up canceled a take
// waiting for its level, and one that had armed with its arming reply
// held in the queue (sent at once, stopped meanwhile, or ended with its
// arming reply lost) was reported canceled with its audio in the slot
test.("record: a progress read that gives up behind a busy server cancels no take (#1830)", {
    var big = Buffer.alloc(server, 25000000, 1), source, held, rows, sample;
    var levelPath = writeLevelFile.("stalled-progress.wav", 0.5, 0.3), dispatcher = OSCFunc.defaultDispatcher;
    var stall = { 3.do({ server.sendMsg('/b_gen', big.bufnum, "sine1", 0, 1, 1, 1, 1, 1, 1) }) };
    var states = { arg slot, start; reportsFor.(slot, start).collect(_[2]) };
    // the give-ups so far (each case needs one, or it proves nothing)
    var lostCount = { (engine.areaState[\lostReplies] ? (count: 0))[\count] }, lost;
    h.awaitSync;
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0], inputSynth, \addBefore);
    h.awaitSync;
    protect {
        var mark = nowReports.value;
        engine.syncGiveUpSeconds_(0.3);
        // a take armed by level, waiting below it through the stall
        record.(2, 0.2, 1.0, 0, 0, 0.25);
        1.2.wait;
        lost = lostCount.value;
        stall.value;
        3.5.wait;
        h.awaitSync;
        held = [state[\takes][2].notNil, engine.recordSynths[2].notNil, states.(2, mark)];
        lost = lostCount.value - lost;
        source.set(\level, 0.5);
        waitDone.(2, 5);
        rows = states.(2, mark);
        check.((lost > 0) and: { held == [true, true, [0]] } and: { rows == [0, 1, 2] }
            and: { engine.bufferFrames[2] == (0.2 * sampleRate).round.asInteger },
            "record: a take waiting for its level through a progress read that gives up is kept and records at its level (#1830; give-ups %, held, synth held, states %, then states %, frames %)".format(
                lost, held, rows, engine.bufferFrames[2]));
        // a playable take into a slot of 0.5 s at 0.3, sent at once with
        // the queue held (its arming reply behind it), and stopped
        // 0.6 s in: it overdubs (0.3 x 0.5 + 0.5) and keeps its 1 s
        [false, true].do({ arg stop;
            h.command(\loadBuffer, 1, levelPath, 0);
            h.awaitLoad(1);
            mark = nowReports.value;
            lost = lostCount.value;
            stall.value;
            record.(1, 1.0, 1.0, 0.5);
            if (stop) { 0.6.wait; h.command(\stopRecord, 1) };
            waitDone.(1, 20);
            lost = lostCount.value - lost;
            rows = states.(1, mark);
            sample = h.bufferSample(engine.buffersL[1], (0.05 * sampleRate).round.asInteger);
            check.((lost > 0) and: { rows == [1, 2] } and: { engine.bufferFrames[1] == sampleRate.round.asInteger } and: { (sample - 0.65).abs < 1e-3 },
                "record: a playable take % while its arming reply waits behind a busy server is kept (#1830; give-ups %, states %, frames %, sample at 0.05 s %)".format(
                    if (stop) { "stopped" } { "sent" }, lost, rows, engine.bufferFrames[1], sample));
            reset.(1);
        });
        // a replace one-shot whose arming reply is lost and whose /n_end
        // comes with the queue held: its own end proves it armed
        {
            var node, stalled = false, filter = { arg msg, time, addr, port;
                var ours = (addr == server.addr) and: { msg[1] == node };
                case
                { ours and: { msg[0] == '/strataRecord' } } { nil }
                { ours and: { msg[0] == '/n_end' } and: { stalled.not } } {
                    stalled = true;
                    stall.value;
                    dispatcher.value(msg, time, addr, port);
                }
                { dispatcher.value(msg, time, addr, port) };
            };
            mark = nowReports.value;
            lost = lostCount.value;
            thisProcess.replaceOSCRecvFunc(dispatcher, filter);
            protect {
                record.(3, 0.15);
                node = state[\takes][3] !? { arg take; take[\synth].nodeID };
                h.waitFor({ stalled }, 3);
                waitDone.(3, 20);
            } { thisProcess.replaceOSCRecvFunc(filter, dispatcher) };
            lost = lostCount.value - lost;
            rows = states.(3, mark);
            sample = h.bufferSample(engine.buffersL[3], (0.05 * sampleRate).round.asInteger);
            check.(stalled and: { lost > 0 } and: { rows == [1, 2] } and: { engine.bufferFrames[3] == (0.15 * sampleRate).round.asInteger }
                and: { (sample - 0.5).abs < 1e-3 },
                "record: a one-shot that ended with its arming reply lost and its frame count behind a busy server is kept (#1830; stalled %, give-ups %, states %, frames %, sample at 0.05 s %)".format(
                    stalled, lost, rows, engine.bufferFrames[3], sample));
        }.value;
    } { engine.syncGiveUpSeconds_(nil); source.free };
    h.awaitSync;
    big.free;
    h.awaitSync;
});

// ---- arming -------------------------------------------------------------
test.("record: the threshold arms at the crossing and the take starts 10 ms before it", {
    var count = (0.2 * sampleRate).round.asInteger, source, armedBefore, marker;
    record.(0, 0.2, 1.0, 0, 0, 0.25);
    settle.(0.1);
    armedBefore = h.readBus(state[\headBuses][0])[0];
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    waitDone.(0, 2);
    source.free; h.awaitSync;
    marker = firstFrameAbove.(engine.buffersL[0], count, 0.2);
    check.((armedBefore == -1) and: { engine.bufferFrames[0] == count } and: { marker.inclusivelyBetween(464, 640) },
        "record: the threshold arms at the crossing and the take starts 10 ms before it (head before % , the crossing at frame %)".format(armedBefore, marker));
});
// Drop only this node's notifications, through scsynth's actual end. A
// short one-shot can end before sclang discovers the threshold crossing.
test.("record: missing record notifications", {
    var slot = 0, source, node, dropEnd = true, replies = [0, 0], dispatcher = OSCFunc.defaultDispatcher;
    var filter = { arg msg, time, addr, port;
        var kind = ['/strataRecord', '/n_end'].indexOf(msg[0]);
        if ((addr == server.addr) and: { msg[1] == node } and: { kind.notNil } and: { kind == 0 or: { dropEnd } }) {
            replies[kind] = replies[kind] + 1
        } { dispatcher.value(msg, time, addr, port) };
    };
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect {
        [false, true].do({ arg loop;
            var start = nowReports.value, states, ended, before = replies.copy, recorded;
            record.(slot, 0.15, 1, loop.binaryValue, 0, 0.25, loop.binaryValue);
            node = engine.recordSynths[slot].nodeID;
            0.6.wait; // the armed take has had time to examine real silence
            check.(reportsFor.(slot, start).collect(_[2]) == [0],
                "record: silence leaves the take waiting with its arm reply withheld");
            source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
            recorded = waitReported.(slot, start, 1, 2);
            if (loop) { h.command(\stopRecord, slot) };
            ended = waitReported.(slot, start, 2, 2);
            states = reportsFor.(slot, start).collect(_[2]);
            check.(recorded and: { ended } and: { states == [0, 1, 2] }
                and: { engine.bufferFrames[slot] == (0.15 * sampleRate).round.asInteger }
                and: { engine.recordSynths[slot].isNil } and: { (replies - before) == [1, 1] },
                "record: with arming and end withheld a % reports and keeps its take (#1364; states %, dropped %)"
                    .format(if (loop) { "stopped loop" } { "one-shot" }, states, replies - before));
            source.free; source = nil; reset.(slot);
        });
        // The ordinary /n_end reaches sclang before the first probe in
        // both cases. Its retained count decides the stop and natural end.
        [false, true].do({ arg stop;
            var start = nowReports.value, states, before = replies.copy, take;
            source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
            record.(slot, if (stop) { 2 } { 0.08 }, 1, 0, 0, 0.25);
            take = state[\takes][slot];
            node = take[\synth].nodeID;
            dropEnd = false;
            if (stop) {
                h.waitFor({ replies[0] > before[0] });
                h.command(\stopRecord, slot);
            };
            waitReported.(slot, start, 2);
            states = reportsFor.(slot, start).collect(_[2]);
            check.((states == [0, 1, 2]) and: { (replies - before) == [1, 0] }
                and: { engine.bufferFrames[slot].inclusivelyBetween(1, if (stop) { sampleRate } { take[\frames] }) },
                "record: the % before the first progress probe keeps an unreported crossing (#1364; states %, frames %)"
                    .format(if (stop) { "stop" } { "end" }, states, engine.bufferFrames[slot]));
            source.free; source = nil; reset.(slot);
        });
    } {
        thisProcess.replaceOSCRecvFunc(filter, dispatcher);
        source !? { source.free };
    };
});
// The node has actually ended, but its arm was lost and the frame reply
// has not arrived. An overdub queued here must see the replace take's
// samples. A later stop cancels just the queued overdub.
test.("record: a finished take awaiting its frame count owns the slot", {
    var slot = 0, node, held, armed, source, dispatcher = OSCFunc.defaultDispatcher;
    var filter = { arg msg, time, addr, port;
        case
        { (addr == server.addr) and: { msg[0] == '/strataRecord' } and: { msg[1] == node } } { armed = armed + 1 }
        { (addr == server.addr) and: { msg[0] == '/c_set' } and: { msg[1] == engine.recordFrameBuses[slot].index }
            and: { held.isNil } } { held = [msg, time, addr, port] }
        { dispatcher.value(msg, time, addr, port) };
    };
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect {
        [false, true].do({ arg cancelQueued;
            var first, next, before = nowReports.value, sample, done, queued, states;
            source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
            h.awaitSync;
            held = nil; armed = 0;
            record.(slot, 0.08);
            first = state[\takes][slot]; node = first[\synth].nodeID;
            h.waitFor({ first[\synth].isPlaying.not and: { held.notNil } }, 2);
            record.(slot, 0.04, 0, 1);
            next = state[\recordCounts][slot];
            queued = first[\queued].notNil;
            if (cancelQueued) { h.command(\stopRecord, slot) };
            held !? { dispatcher.value(*held) };
            done = h.waitFor({ state[\takes][slot].isNil }, 3);
            sample = h.bufferSample(engine.buffersL[slot], 1000);
            states = reportsFor.(slot, before).select({ arg row; row[1] == next }).collect(_[2]);
            check.(queued and: { done } and: { armed == 1 } and: { held.notNil } and: { (sample - 0.5).abs < 0.001 }
                and: { engine.bufferFrames[slot] == first[\frames] } and: { states == if (cancelQueued) { [3] } { [1, 2] } },
                "record: a queued overdub % while end confirmation waits preserves the finished audio (#1503; queued %, states %, sample %)"
                    .format(if (cancelQueued) { "canceled" } { "kept" }, queued, states, sample));
            source.free; source = nil; reset.(slot);
        });
    } { thisProcess.replaceOSCRecvFunc(filter, dispatcher); source !? { source.free } };
});
test.("record: a source below the threshold never starts", {
    var source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.1], inputSynth, \addBefore);
    var start = nowReports.value, head, states;
    h.awaitSync;
    record.(0, 0.2, 1.0, 0, 0, 0.25);
    0.4.wait; h.awaitSync;
    head = h.readBus(state[\headBuses][0])[0];
    h.command(\stopRecord, 0);
    settle.(0.05);
    source.free; h.awaitSync;
    states = reportsFor.(0, start).collect(_[2]);
    check.((head == -1) and: { states.includes(1).not } and: { engine.recordSynths[0].isNil },
        "record: a source below the threshold never starts (head %, states %)".format(head, states));
});
test.("record: delay starts the take within one block of its timestamp, also after a replace take's fade and zeroing", {
    var delay = 0.4, frame = 2000, value, error, id = server.nextNodeID;
    var path = writeLevelFile.("playing.wav", 1, 0.3);
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] > 0 });
    startVoiceOn.(1, 4);
    settle.(0.05);
    // a timestamped timecode: the take must hear its value 0 on its first frame
    record.(4, 0.3, 1.0, 0, 0, 0, 0, delay);
    server.sendBundle(delay, ['/s_new', \strataCheckTimecode, id, 2, inputSynth.nodeID, \out, engine.inputBus.index]);
    waitDone.(4, delay + 1);
    server.sendBundle(nil, ['/n_free', id]);
    h.awaitSync;
    value = h.bufferSample(engine.buffersL[4], frame);
    error = (value - (frame / sampleRate)).abs * sampleRate;
    check.(error <= (blockSize + 1),
        "record: delay starts the take within one block of its timestamp, also after a replace take's fade and zeroing (off by % frames)".format(error.round(1)));
});
// #376, #565: matron's command reaches sclang by OSC, and sclang may be busy
// when it arrives (a file's check, a chunk of a write): the command carries
// Lua's wall clock at the send (sent, modulo 1000 s), and the delay runs
// from the send, not from when sclang gets to it. h.command calls the
// command's function directly, so here the command goes by OSC, as matron
// sends it, and the check holds sclang for 100 ms before it can be read.
test.("record: a synced take's delay runs from the command's send, not from when sclang reads it", {
    var delay = 0.4, hold = 0.1, frame = 2000, value, error, id = server.nextNodeID, until, path = writeLevelFile.("arrival.wav", 1, 0.3);
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] > 0 });
    // the timecode starts `delay` after the message is sent (now, in real
    // time: the check routine's logical time is when it last woke)
    NetAddr.localAddr.sendMsg('/command/recordBuffer', 4, 0.3, 1.0, 0.0, 0, 0.0, 0, delay, Date.getDate.rawSeconds % 1000);
    server.sendBundle(delay + (Main.elapsedTime - thisThread.seconds),
        ['/s_new', \strataCheckTimecode, id, 2, inputSynth.nodeID, \out, engine.inputBus.index]);
    until = Main.elapsedTime + hold;
    while { Main.elapsedTime < until } { };
    0.05.wait;
    h.awaitTake(4, nil, delay + 5);
    server.sendBundle(nil, ['/n_free', id]);
    h.awaitSync;
    value = h.bufferSample(engine.buffersL[4], frame);
    error = (value - (frame / sampleRate)).abs * sampleRate;
    // (10 ms: well inside the 100 ms sclang was held)
    check.(engine.bufferFrames[4] == (0.3 * sampleRate).round.asInteger and: { error <= (0.01 * sampleRate) },
        "record: a synced take's delay runs from the command's send, not from when sclang reads it (off by % frames, % frames kept)".format(
            error.round(1), engine.bufferFrames[4]));
});
// Review focus 1: with sclang free the wait is about 0, so the take starts
// delay after the send, as before #565. Two things are judged apart
// (#1017): the decision, the take's startAt (read once the command is
// handled) against the check's own elapsed time at the send plus delay,
// under a loose backstop only (decisionBackstop, 50 ms: the scheduling
// between the check's send and the engine's read of its clocks; measured
// 0.02 to 0.06 ms, ten 3.13 runs at once in Docker and two 3.14.1 runs at
// once); and the start itself on the server's clock: a timecode
// timestamped at that startAt reads 0 on the take's first frame, to 2
// frames (3.13 read 1 in every run, 3.14.1 0; one block late is 64
// frames, the check server's block). Before #1017 the timecode was
// timestamped from the check routine's own clock, and a check thread held
// by the OS between its send and that read took the take for late
test.("record: an idle engine's synced take starts delay after its send", {
    var delay = 0.5, frame = 2000, value, error, id = server.nextNodeID, decisionBackstop = 0.05;
    var counted, sentAt, take, startAt, decided, steps = 0;
    reset.(4);
    counted = state[\recordCounts][4];
    sentAt = Main.elapsedTime;
    NetAddr.localAddr.sendMsg('/command/recordBuffer', 4, 0.3, 1.0, 0.0, 0, 0.0, 0, delay, Date.getDate.rawSeconds % 1000);
    // (1 ms steps, 2 s at most: the command handled, its take made)
    while { (state[\recordCounts][4] == counted) and: { steps < 2000 } } { 0.001.wait; steps = steps + 1 };
    take = state[\takes][4];
    startAt = take !? { take[\startAt] };
    decided = startAt !? { startAt - (sentAt + delay) };
    startAt !? { server.sendBundle(startAt - thisThread.seconds,
        ['/s_new', \strataCheckTimecode, id, 2, inputSynth.nodeID, \out, engine.inputBus.index]) };
    h.awaitTake(4, nil, delay + 5);
    server.sendBundle(nil, ['/n_free', id]);
    h.awaitSync;
    value = h.bufferSample(engine.buffersL[4], frame);
    error = (value - (frame / sampleRate)).abs * sampleRate;
    check.(decided.notNil and: { decided.abs < decisionBackstop } and: { engine.bufferFrames[4] == (0.3 * sampleRate).round.asInteger } and: { error <= 2 },
        "record: an idle engine's synced take starts delay after its send (#1017; the take's start % ms from the send plus delay (under % ms); on the server off by % frames from its timestamp, % frames kept)".format(
            decided !? { arg each; (each * 1000).round(0.001) }, decisionBackstop * 1000, error.round(1), engine.bufferFrames[4]));
});
// #981: a synced take is sent paused with a timestamped /n_run 1. A run the
// server takes late, in the callback that makes the node, is performed
// before the node's first calculation, and scsynth's Node_SetRun ignores it
// (the paused node's calc function is not yet Node_NullCalc): the take
// stayed sent and paused. The engine sends the run again at the node's
// /n_go, which comes after that calculation. Synced takes on an idle
// engine (a 0.5 s file loaded, as the issue's sequence) with delays from
// 30 to 90 ms, so the wait sendTake sees (read here when the take is
// marked sent, to 1 ms) runs from below 0 to past the check servers'
// period (1024 frames, 21.3 ms at 48 kHz; the server's lead): each starts
// and keeps its frames
test.("record: synced takes sent with waits across the server's period all start (#981)", {
    var slot = 3, takeFrames = (0.05 * sampleRate).round.asInteger, period = 1024 / sampleRate;
    var path = writeLevelFile.("synced-lead.wav", 0.5, 0.5), results = List.new(16);
    (30, 36 .. 90).do({ arg milliseconds;
        var start, take, wait, ended, states;
        h.command(\loadBuffer, slot, path, 0);
        h.awaitLoad(slot);
        start = nowReports.value;
        record.(slot, 0.05, 1.0, 0, 0, 0, 0, milliseconds / 1000);
        take = state[\takes][slot];
        // (1 ms steps: the wait sendTake computes, to within a step)
        while { take.notNil and: { take[\sent] != true } and: { state[\takes][slot] === take } } { 0.001.wait };
        wait = take !? { take[\startAt] - Main.elapsedTime };
        ended = h.waitFor({ engine.recordSynths[slot].isNil and: { state[\takes][slot].isNil } }, 1);
        states = reportsFor.(slot, start).collect(_[2]);
        results.add((delay: milliseconds, wait: wait, started: states.includes(1), frames: engine.bufferFrames[slot], ended: ended));
        reset.(slot);
    });
    check.(results.every({ arg each; each[\started] and: { each[\ended] } and: { each[\frames] == takeFrames } })
        and: { results.any({ arg each; each[\wait].notNil and: { each[\wait] > 0 } and: { each[\wait] < period } }) }
        and: { results.any({ arg each; each[\wait].notNil and: { each[\wait] > period } }) },
        "record: synced takes sent with waits across the server's period all start (#981; delay ms, wait ms, started, frames: %)".format(
            results.collect({ arg each; [each[\delay], each[\wait] !? { arg value; (value * 1000).round(0.1) }, each[\started], each[\frames]] }).asArray));
});
// Leave the delayed node genuinely paused, as when the server ignores a
// too-early run, and lose its /n_go. Only the frame-bus check can run it.
test.("record: a delayed take whose start notification is lost", {
    var slot = 3, real = server.addr, dispatcher = OSCFunc.defaultDispatcher, dropped, scheduled, retries, take;
    var filter = { arg msg, time, addr, port;
        if ((addr == real) and: { msg[0] == '/n_go' } and: { take.notNil } and: { msg[1] == take[\synth].nodeID }) {
            dropped = dropped + 1
        } { dispatcher.value(msg, time, addr, port) };
    };
    var send = { arg self, time ... msgs;
        var run = msgs.detect({ arg m; (m[0] == 12) and: { m[2] == 1 } }); // Node.runMsg
        if (time.notNil and: { run.notNil }) { scheduled = scheduled + 1 } {
            if (run.notNil and: { take.notNil } and: { run[1] == take[\synth].nodeID }) { retries = retries + 1 };
            real.sendBundle(time, *msgs)
        };
    };
    var path = writeLevelFile.("lost-take-start.wav", 0.5, 0.5);
    thisProcess.replaceOSCRecvFunc(dispatcher, filter);
    protect {
        [false, true].do({ arg replace;
            var start, ended, states;
            h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
            start = nowReports.value; take = nil; dropped = 0; scheduled = 0; retries = 0;
            server.addr = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
                hasBundle: false, sendMsg: { arg self ... msg; real.sendMsg(*msg) },
                sendBundle: send, sendClumpedBundles: send, sendRaw: { arg self, raw; real.sendRaw(raw) });
            record.(slot, 0.05, 1, 1, 0, 0, 0, 0.1);
            take = state[\takes][slot];
            if (replace) {
                h.waitFor({ dropped == 1 });
                record.(slot, 0.05, 0, 1);
            };
            ended = waitReported.(slot, start, 2, 2);
            if (replace) { (engine.recordCheckWait + 0.15).wait }; // past the replaced take's retry
            server.addr = real;
            states = reportsFor.(slot, start).select({ arg row; row[1] == take[\number] }).collect(_[2]);
            check.(ended and: { scheduled == 1 } and: { dropped == 1 } and: { retries == if (replace) { 0 } { 1 } }
                and: { states == if (replace) { [0, 3] } { [0, 1, 2] } },
                "record: with /n_go withheld the paused take % (#1504; timestamped runs %, lost starts %, retries %, states %)"
                    .format(if (replace) { "receives no retry after replacement" } { "receives one corrective run" }, scheduled, dropped, retries, states));
        });
    } { server.addr = real; thisProcess.replaceOSCRecvFunc(filter, dispatcher) };
});
// ... and the run sent again at /n_go is sent only while the slot and the
// take are what sendTake left: a stop between the take's send and its
// /n_go (from a responder of the check's own, which runs before the
// engine's, made later) sends nothing, so no run reaches the stopped take's
// node, which the stop's sync then frees: the take is canceled, with no
// state change after the stop (no recording, no ended). That is what the
// check proves; a run reaching a freed node would print nothing it could
// see, as sendToSynth wraps it in /error -1
test.("record: a stop between a synced take's send and its /n_go sends it no run (#981)", {
    var slot = 3, path = writeLevelFile.("synced-stop.wav", 0.5, 0.5), start, stopped = false, responder, states, ended;
    h.command(\loadBuffer, slot, path, 0);
    h.awaitLoad(slot);
    responder = OSCFunc({ arg msg;
        var synth = engine.recordSynths[slot];
        if (stopped.not and: { synth.notNil } and: { msg[1] == synth.nodeID }) { stopped = true; h.command(\stopRecord, slot) };
    }, '/n_go', server.addr);
    start = nowReports.value;
    // (50 ms: the issue's delay, whose wait falls inside the server's lead)
    record.(slot, 0.05, 1.0, 0, 0, 0, 0, 0.05);
    ended = h.waitFor({ engine.recordSynths[slot].isNil and: { state[\takes][slot].isNil } }, 1);
    responder.free;
    0.1.wait;
    states = reportsFor.(slot, start).collect(_[2]);
    check.(stopped and: { ended } and: { states == [0, 3] } and: { engine.recordSynths[slot].isNil },
        "record: a stop between a synced take's send and its /n_go sends it no run (#981; stopped %, ended %, states % (0 armed, 1 recording, 2 ended, 3 canceled))".format(
            stopped, ended, states));
    reset.(slot);
});
// ... and a stop leaves no responder behind: the take's second-run
// responder (take[\startWatch]) is freed by the stop itself, before any
// /n_go, not by a timer or the /n_go. The stop is sent as soon as the take
// is marked sent (1 ms steps), while its responder is still waiting; a try
// whose /n_go came first is tried again, five at most
test.("record: a stop frees a synced take's second-run responder at once (#981)", {
    var slot = 3, path = writeLevelFile.("synced-free.wav", 0.5, 0.5), tries = 0, watch, take, freed, waiting = false;
    while { waiting.not and: { tries < 5 } } {
        tries = tries + 1;
        h.command(\loadBuffer, slot, path, 0);
        h.awaitLoad(slot);
        record.(slot, 0.05, 1.0, 0, 0, 0, 0, 0.3);
        take = state[\takes][slot];
        while { take.notNil and: { take[\sent] != true } and: { state[\takes][slot] === take } } { 0.001.wait };
        watch = take !? { take[\startWatch] };
        waiting = watch.notNil;
        h.command(\stopRecord, slot);
        freed = waiting and: { watch.enabled.not } and: { take[\startWatch].isNil };
        h.waitFor({ engine.recordSynths[slot].isNil and: { state[\takes][slot].isNil } }, 1);
        reset.(slot);
    };
    check.(waiting and: { freed },
        "record: a stop frees a synced take's second-run responder at once (#981; waiting at the stop %, freed %, tries %)".format(waiting, freed, tries));
});
// #565: of the messages that arrive while sclang is held, sclang stamps only
// the first with its arrival and reads the later ones when the hold ends.
// The check thread cannot send while it holds sclang, so a sender outside
// it does: a python3 script the check writes to its folder. Once the check
// creates the go file and starts holding sclang, the sender sends two
// synced takes 0.1 s and 0.25 s later, each with its own wall clock as
// sent, and 0.5 s after go writes their send times (the wall clock in
// full); sclang is held until that file is there (5 s at most), so both
// commands queue behind the hold whatever the scheduling. Both takes start
// delay after their own send, measured on the server: each records a
// timecode started just after the hold. The sender is killed at the end,
// so a late one never sends into a later check; it also exits by itself
// after 10 s without the go file, so a check that died before creating it
// leaves no sender waiting
test.("record: a synced take queued behind a busy sclang starts delay after its send (#565)", {
    var delay = 0.8, holdLimit = 5, frame = 2000, slots = #[4, 5], timecode = server.nextNodeID;
    var script = h.tempDir +/+ "send-565.py", go = h.tempDir +/+ "send-565.go", sentPath = h.tempDir +/+ "send-565.sent";
    var sender = [
        "import os, socket, struct, sys, time",
        "port, go, out, release, specs = int(sys.argv[1]), sys.argv[2], sys.argv[3], float(sys.argv[4]), sys.argv[5:]",
        "def pad(data):",
        "    return data + bytes(4 - len(data) % 4)",
        "sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)",
        "giveup = time.time() + 10",
        "while not os.path.exists(go):",
        "    if time.time() > giveup:",
        "        sys.exit(1)",
        "    time.sleep(0.001)",
        "start, sent = time.time(), []",
        "for at in range(0, len(specs), 3):",
        "    wait, slot, delay = float(specs[at]), int(specs[at + 1]), float(specs[at + 2])",
        "    time.sleep(max(0.0, start + wait - time.time()))",
        "    now = time.time()",
        "    args = struct.pack('>ifffififf', slot, 0.3, 1.0, 0.0, 0, 0.0, 0, delay, now % 1000)",
        "    sock.sendto(pad(b'/command/recordBuffer') + pad(b',ifffififf') + args, ('127.0.0.1', port))",
        "    sent.append(repr(now))",
        "time.sleep(max(0.0, start + release - time.time()))",
        "with open(out + '.part', 'w') as file:",
        "    file.write(chr(10).join(sent) + chr(10))",
        "os.rename(out + '.part', out)"
    ].join("\n") ++ "\n";
    var offset, holdFrom, holdUntil, limit, sends = [], starts, errors, timecodeAt, kept, pid;
    slots.do({ arg slot; reset.(slot) });
    [go, sentPath].do({ arg path; if (File.exists(path)) { File.delete(path) } });
    File.use(script, "w", { arg file; file.write(sender) });
    // exec: the pid is the sender's own, not a shell's
    pid = ("exec python3" + script.shellQuote + NetAddr.langPort + go.shellQuote + sentPath.shellQuote + "0.5"
        + "0.1" + slots[0] + delay + "0.25" + slots[1] + delay).unixCmd(nil, false);
    File.use(go, "w", { });
    // the wall clock less the elapsed time, read together: turns the
    // sender's send times into sclang's
    offset = Date.getDate.rawSeconds - Main.elapsedTime;
    holdFrom = Main.elapsedTime;
    limit = holdFrom + holdLimit;
    while { File.exists(sentPath).not and: { Main.elapsedTime < limit } } { };
    holdUntil = Main.elapsedTime;
    timecodeAt = Main.elapsedTime + 0.05;
    server.sendBundle(timecodeAt - thisThread.seconds,
        ['/s_new', \strataCheckTimecode, timecode, 2, inputSynth.nodeID, \out, engine.inputBus.index]);
    // sclang reads the queued commands once the check yields
    0.1.wait;
    if (File.exists(sentPath)) {
        sends = File.readAllString(sentPath).split($\n).reject(_.isEmpty).collect({ arg line; line.asFloat - offset });
    };
    slots.do({ arg slot; waitDone.(slot, delay + 2) });
    server.sendBundle(nil, ['/n_free', timecode]);
    h.awaitSync;
    kept = slots.collect({ arg slot; engine.bufferFrames[slot] });
    starts = slots.collect({ arg slot; timecodeAt + h.bufferSample(engine.buffersL[slot], frame) - (frame / sampleRate) });
    errors = if (sends.size == 2) { [starts, sends].flop.collect({ arg pair; ((pair[0] - (pair[1] + delay)) * 1000).round(0.01) }) } { [] };
    check.((sends.size == 2) and: { sends.every({ arg at; (at > holdFrom) and: { at < holdUntil } }) }
        and: { kept.every({ arg frames; frames == (0.3 * sampleRate).round.asInteger }) }
        and: { errors.every({ arg milliseconds; milliseconds.abs <= 10 }) },
        "record: a synced take queued behind a busy sclang starts delay after its send (#565) (sent % s into a % s hold, started % ms off, % frames kept)".format(
            sends.collect({ arg at; (at - holdFrom).round(0.001) }), (holdUntil - holdFrom).round(0.001), errors, kept));
    ("kill " ++ pid ++ " 2>/dev/null").systemCmd;
    [script, go, sentPath].do({ arg path; if (File.exists(path)) { File.delete(path) } });
});
// Review focus 2: sent is modulo 1000 s, so the wait wraps there; a sent up
// to 1 ms ahead of sclang's clock (float32 rounding) is just sent, and with
// no sent (negative, NaN, or past 1000 or infinite: never one Lua sends) or
// a wait over 10 s, which a working system never produces, the wait is
// unknown (nil)
test.("record: a send time wraps at 1000 s: sent 999.99 read at 0.01 waited 0.02 s", {
    var cases = [
        [999.99, 0.01, 0.02], [999.99, 1794412000.01, 0.02], [500, 500.25, 0.25], [12.5, 12.5, 0],
        [100.0005, 100, 0], [100, 109.5, 9.5], [100, 115, nil], [-1, 500, nil],
        [0.0 / 0.0, 500, nil], [inf, 500, nil], [1234.5, 500, nil]
    ];
    var results = cases.collect({ arg each; engine.recordSendWait(each[0], each[1]) });
    check.([cases, results].flop.every({ arg pair;
            var wanted = pair[0][2], got = pair[1];
            if (wanted.isNil) { got.isNil } { got.notNil and: { (got - wanted).abs < 1e-6 } }
        }),
        "record: a send time wraps at 1000 s: sent 999.99 read at 0.01 waited 0.02 s (waits %)".format(results));
});
// A send time over 10 s old is posted and its delay runs from when sclang
// handles the command, as does one with no send time (negative, or none:
// h.command's eight arguments)
test.("record: a send time over 10 s old is posted and the delay runs from sclang's handling", {
    var delay = 0.5, take, line, lineAfter, fromNow, unknown;
    state[\lastSendLine] = nil;
    // (slot index 4 is buffer 5)
    h.command(\recordBuffer, 4, 0.3, 1.0, 0, 0, 0, 0, delay, (Date.getDate.rawSeconds - 15) % 1000);
    take = state[\takes][4];
    line = state[\lastSendLine];
    fromNow = take !? { (take[\startAt] - (thisThread.seconds + delay)).abs };
    h.command(\recordBuffer, 5, 0.3, 1.0, 0, 0, 0, 0, delay, -1);
    lineAfter = state[\lastSendLine];
    unknown = state[\takes][5] !? { arg each; (each[\startAt] - (thisThread.seconds + delay)).abs };
    check.(fromNow.notNil and: { fromNow < 1e-6 } and: { unknown.notNil } and: { unknown < 1e-6 }
        and: { line.notNil } and: { line.contains("buffer 5 ") } and: { lineAfter == line },
        "record: a send time over 10 s old is posted and the delay runs from sclang's handling (line %, then %, off by % and %)".format(
            line, lineAfter, fromNow, unknown));
    [4, 5].do({ arg slot; h.command(\stopRecord, slot) });
    h.awaitSync;
});
test.("record: a synced replace take keeps its slot playing until bufferFadeWait + recordPrepMargin before the take", {
    // (#379: each read half a second or more from the preparation, which
    // is at 1.79 s, and from the take's end, at 3 s and its peaks)
    var delay = 2.0, before, after, duringPlay, path = writeLevelFile.("slot.wav", 1, 0.3);
    var prepareAt = delay - (engine.bufferFadeWait + engine.recordPrepMargin);
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] > 0 });
    startVoiceOn.(1, 4);
    record.(4, 1.0, 1.0, 0, 0, 0, 0, delay);
    (prepareAt - 0.5).wait; h.awaitSync;
    before = engine.bufferFrames[4]; duringPlay = voiceBufFrames.(1);
    ((delay + 0.5) - (prepareAt - 0.5)).wait; h.awaitSync;
    after = engine.bufferFrames[4];
    waitDone.(4, 3);
    check.((before > 0) and: { duringPlay == before } and: { after == 0 },
        "record: a synced replace take keeps its slot playing until bufferFadeWait + recordPrepMargin before the take (before %, voice %, after %)".format(before, duringPlay, after));
});
// ---- the state table, row by row (#944) ------------------------------------
// docs/notes/engine/record.md's state table, walked. Each entry of walkRows
// is one of its rows (the row's number, the state the command arrives in,
// the command), with the slot's reports in order from the command on and
// its frames once everything has ended, both written from the table. One
// function, walkRow, runs every entry on one slot: it clears the slot,
// reaches the entry's state from there (walkStates: the commands that get
// there, and the phase the engine must then be in, read from its own
// records by walkPhase, never kept by the check), sends the command, waits
// until no take, record synth, rename or load is left, and compares. A
// report is written as the poll gives it, with its numbers counted from the
// command: a recordState's state and its record number less the slot's
// count before the command (0 the take the state holds, 1 the command's),
// 'length <seconds>' for a bufferState, and a bufferLoadFailed's load less
// the slot's loads before the command (1 the command's) and its emptied
// bit. 'length F' is any length above 0 that the slot holds when the row
// ends (a stopped take's frame count). Rows 5 and 16 need a long file's
// check, which only a high engine runs: they run after the walk, on a high
// engine of its own, through the same marks (#982). Row 4's failed server
// read needs a file that vanishes between the check and the read: it is
// not walked. An entry whose behavior is an open
// issue's carries known: <issue>, asserting what the engine does today
{
    var slot = 4, levelFrames = (0.5 * sampleRate).round.asInteger, takeFrames = (0.05 * sampleRate).round.asInteger;
    var monoFrames = 4410, tableRows = (1 .. 18), notWalked = [5, 16];
    var audioPath = writeLevelFile.("walk-audio.wav", 0.5, 0.5), otherPath = h.tempDir +/+ "walk-other-rate.wav";
    var missingPath = h.tempDir +/+ "walk-missing.wav", mover = engine.areaState[\waveform][\mover];
    // the mark a row sends where its command begins: a /poll/value of a
    // poll that does not exist, to the address the polls send to (the
    // check's own), so every report sent before the command arrives before
    // it and every report the command causes after it
    var markIndex = -1, marks = 0, poll = engine.bufferStatePoll, period = poll.period, periodic;
    var gains = engine.areaState[\buffers][\gains], heldGain = 4;
    var holdMover = { ("kill -STOP " ++ mover[\pid]).systemCmd };
    var freeMover = { ("kill -CONT " ++ mover[\pid]).systemCmd };
    // The slot's recording phase, from the engine's records: no take; a
    // take waiting for its preparation or preparing (not sent); sent and
    // not started (paused until its timestamp, or unarmed below its
    // level); recording; in its stop fade; ending (its synth freed, its
    // frame count or peaks file awaited); orphan, a record synth with no
    // take (never legal)
    var walkPhase = { arg index;
        var take = state[\takes][index], synth = engine.recordSynths[index];
        case
        { take.isNil } { if (synth.isNil) { \none } { \orphan } }
        { synth.isNil } { \ending }
        { take[\started] } { if (take[\stopping]) { \stopping } { \recording } }
        { take[\sent] == true } { \sent }
        { \waiting }
    };
    // a wait for a condition in 5 ms steps (h.waitFor's 50 ms would add
    // tens of ms to each step of each row)
    var soon = { arg condition, limit = 3;
        var waited = 0;
        while { condition.value.not and: { waited < limit } } { 0.005.wait; waited = waited + 0.005 };
        condition.value
    };
    // a load in place: its frames and its number taken effect (h.awaitLoad's test)
    var loaded = { (engine.loadsSuperseded(slot) >= engine.bufferLoads[slot]) and: { engine.bufferFrames[slot] > 0 } };
    var load = { arg path; h.command(\loadBuffer, slot, path, 0); soon.(loaded) };
    var reachPhase = { arg phase; soon.({ walkPhase.(slot) == phase }, 2) };
    // the commands of the rows
    var badLoad = { h.command(\loadBuffer, slot, missingPath, 0) };
    var goodLoad = { h.command(\loadBuffer, slot, h.monoPath, 0) };
    var clearSlot = { h.command(\clearBuffer, slot) };
    var stopTake = { h.command(\stopRecord, slot) };
    var replaceTake = { record.(slot, 0.05) };
    var syncedTake = { record.(slot, 0.05, 1.0, 0, 0, 0, 0, 0.3) };
    var playableTake = { record.(slot, 0.05, 1.0, 0.5) };
    // Each state: the phase it is in, what the table calls it, and reach,
    // which gets there from an empty slot and calls fire (the command) once
    // it is there; release runs after the command (a held mover let go).
    // Where the phase cannot tell the state from its neighbor, holds says
    // how (read when fire runs): a load's reads pending or its peaks file
    // held (the mover's pending count), a take not yet prepared (the slot's
    // gain still heldGain: a preparation sets it to 1), a stopped take's
    // frame count awaited (stopReplies). reached: the reports from reach's
    // begin (a mark of its own) to the command, record numbers counted from
    // before the state's take (1 that take): a held take reports armed.
    // freedAtOnce: no record synth is left right after the command (a take
    // in its stop fade is freed at once, never left to fade). The audio is
    // walk-audio.wav, 0.5 s of 0.5 at the server's rate; the other rate's,
    // 0.5 s of 0.25 at 44.1 kHz
    var walkStates = (
        noTake: (phase: \none, about: "no take, the slot's audio at the server's rate", reach: { arg fire;
            load.(audioPath); fire.value }),
        noTakeEmpty: (phase: \none, about: "no take, the slot empty", reach: { arg fire; fire.value }),
        noTakeOtherRate: (phase: \none, about: "no take, the slot's audio at another rate", reach: { arg fire;
            load.(otherPath); fire.value }),
        loadReading: (phase: \none, about: "a load taking effect over audio at another rate, its reads pending", reach: { arg fire;
            load.(otherPath); h.command(\loadBuffer, slot, audioPath, 0); fire.value },
            holds: { (engine.bufferFrames[slot] == 0) and: { mover[\pending] == 0 } }),
        loadPeaks: (phase: \none, about: "a load of a 44.1 kHz file taking effect, its peaks file held", reach: { arg fire;
            holdMover.value;
            h.command(\loadBuffer, slot, otherPath, 0);
            soon.({ mover[\pending] > 0 }, 0.8);
            fire.value }, release: freeMover,
            holds: { (engine.bufferFrames[slot] == 0) and: { mover[\pending] > 0 } }),
        waitingReplace: (phase: \waiting, about: "a replace take waiting, unprepared", reach: { arg fire, begin;
            load.(audioPath); h.command(\setSlotGain, slot, heldGain); begin.value;
            record.(slot, 0.2, 1.0, 0, 0, 0, 0, 0.3); fire.value },
            holds: { gains[slot] == heldGain }, reached: ['armed 1']),
        waitingPlayable: (phase: \waiting, about: "a playable recording waiting, unprepared", reach: { arg fire, begin;
            load.(audioPath); h.command(\setSlotGain, slot, heldGain); begin.value;
            record.(slot, 0.2, 1.0, 0.5, 0, 0, 0, 0.3); fire.value },
            holds: { gains[slot] == heldGain }, reached: ['armed 1']),
        sentReplace: (phase: \sent, about: "a replace take prepared, not started (below its level)", reach: { arg fire, begin;
            load.(audioPath); begin.value; record.(slot, 0.3, 1.0, 0, 0, 0.9); reachPhase.(\sent); fire.value },
            reached: ['armed 1', 'length 0.0']),
        sentPlayable: (phase: \sent, about: "a playable recording prepared, not started (below its level)", reach: { arg fire, begin;
            load.(audioPath); begin.value; record.(slot, 0.3, 1.0, 0.5, 0, 0.9); reachPhase.(\sent); fire.value },
            reached: ['armed 1']),
        recordingReplace: (phase: \recording, about: "a replace take recording", reach: { arg fire;
            record.(slot, 1.0); reachPhase.(\recording); fire.value }),
        recordingPlayable: (phase: \recording, about: "a playable recording recording, shorter than the slot's audio", reach: { arg fire;
            load.(audioPath); record.(slot, 0.3, 1.0, 0.5); reachPhase.(\recording); fire.value }),
        stoppingReplace: (phase: \stopping, about: "a replace take in its stop fade", reach: { arg fire;
            record.(slot, 1.0); reachPhase.(\recording); stopTake.value; fire.value }, freedAtOnce: true),
        // (the peaks mover, stopped, holds the take's end open)
        endingReplace: (phase: \ending, about: "a replace take ending, its peaks file held", reach: { arg fire;
            holdMover.value; replaceTake.value; reachPhase.(\ending); fire.value }, release: freeMover),
        endingPlayable: (phase: \ending, about: "a playable recording ending, its peaks file held", reach: { arg fire;
            load.(audioPath); holdMover.value; playableTake.value; reachPhase.(\ending); fire.value }, release: freeMover),
        // (#966: the recording waits for the take's end, kept in the
        // take's queued; the ending take's record number reads -1, the
        // queued recording's 0)
        endingQueued: (phase: \ending, about: "a replace take ending, its peaks file held, a playable recording queued behind it", reach: { arg fire, begin;
            holdMover.value; replaceTake.value; reachPhase.(\ending); begin.value; playableTake.value; fire.value }, release: freeMover,
            holds: { state[\takes][slot] !? { arg take; take[\queued].notNil } ? false }, reached: []),
        // (the command sent from a /n_end responder that runs after the
        // engine's own, which has asked for the frame count)
        endingStopped: (phase: \ending, about: "a stopped replace take, its frame count awaited", reach: { arg fire;
            var node, fired = false, responder;
            record.(slot, 1.0);
            reachPhase.(\recording);
            node = engine.recordSynths[slot] !? { arg synth; synth.nodeID };
            responder = OSCFunc({ arg msg; if ((msg[1] == node) and: { fired.not }) { fired = true; fire.value } }, '/n_end', server.addr);
            stopTake.value;
            soon.({ fired }, 2);
            responder.free }, holds: { engine.stopReplies[slot].notNil }),
        // (#966 behind the other kind of ending replace take: recorded
        // 0.15 s, longer than the queued recording, so the slot keeps the
        // take's length; the recording queued and the command sent from
        // the same /n_end responder, while the frame count is awaited)
        endingStoppedQueued: (phase: \ending, about: "a stopped replace take, its frame count awaited, a playable recording queued behind it", reach: { arg fire, begin;
            var node, fired = false, responder;
            record.(slot, 1.0);
            reachPhase.(\recording);
            0.15.wait;
            node = engine.recordSynths[slot] !? { arg synth; synth.nodeID };
            responder = OSCFunc({ arg msg;
                if ((msg[1] == node) and: { fired.not }) { fired = true; begin.value; playableTake.value; fire.value } }, '/n_end', server.addr);
            stopTake.value;
            soon.({ fired }, 2);
            responder.free },
            holds: { engine.stopReplies[slot].notNil and: { state[\takes][slot] !? { arg take; take[\queued].notNil } ? false } }, reached: [])
    );
    var walkRows = [
        (row: 1, state: \noTake, does: "recordBuffer, feedback 0 and loop 0", command: replaceTake,
            events: ['length 0.0', 'recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 1, state: \noTake, does: "recordBuffer, feedback 0 and loop 0, delayed", command: syncedTake,
            events: ['armed 1', 'length 0.0', 'recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 2, state: \noTake, does: "recordBuffer, feedback > 0, shorter than the audio", command: playableTake,
            events: ['recording 1', 'ended 1'], frames: levelFrames),
        (row: 2, state: \noTakeEmpty, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 3, state: \noTakeOtherRate, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['length 0.0', 'recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 4, state: \loadReading, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 4, state: \loadReading, does: "recordBuffer, feedback 0 and loop 0", command: replaceTake,
            events: ['length 0.0', 'recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 4, state: \loadPeaks, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        // (held past the dropped preparation, 0.09 s after the take's command)
        (row: 6, state: \waitingReplace, does: "stopRecord", command: stopTake,
            events: ['canceled 0', 'length 0.5'], frames: levelFrames, kept: 0.5, hold: 0.15),
        (row: 6, state: \waitingPlayable, does: "stopRecord", command: stopTake,
            events: ['canceled 0', 'length 0.5'], frames: levelFrames, kept: 0.5, hold: 0.15),
        (row: 7, state: \sentReplace, does: "stopRecord", command: stopTake,
            events: ['canceled 0', 'length 0.0'], frames: 0),
        (row: 7, state: \sentPlayable, does: "stopRecord", command: stopTake,
            events: ['canceled 0', 'length 0.5'], frames: levelFrames, kept: 0.5),
        (row: 8, state: \recordingReplace, does: "stopRecord", command: stopTake,
            events: ['length F', 'ended 0'], frames: \held),
        (row: 8, state: \recordingPlayable, does: "stopRecord", command: stopTake,
            events: ['ended 0'], frames: levelFrames),
        (row: 9, state: \waitingReplace, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.5', 'loadFailed 1 0'], frames: levelFrames, kept: 0.5, hold: 0.15),
        (row: 10, state: \sentReplace, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.0', 'loadFailed 1 0'], frames: 0),
        (row: 10, state: \recordingReplace, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.0', 'loadFailed 1 0'], frames: 0),
        (row: 10, state: \stoppingReplace, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.0', 'loadFailed 1 0'], frames: 0),
        (row: 11, state: \waitingPlayable, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.5', 'loadFailed 1 0'], frames: levelFrames, kept: 0.5, hold: 0.15),
        (row: 11, state: \sentPlayable, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.5', 'loadFailed 1 0'], frames: levelFrames, kept: 0.5),
        (row: 11, state: \recordingPlayable, does: "loadBuffer of a bad file", command: badLoad,
            events: ['canceled 0', 'length 0.5', 'loadFailed 1 0'], frames: levelFrames),
        (row: 12, state: \waitingReplace, does: "loadBuffer of a good file", command: goodLoad,
            events: ['canceled 0', 'length 0.0', 'length 0.1'], frames: monoFrames, load: true, hold: 0.15),
        (row: 12, state: \recordingReplace, does: "loadBuffer of a good file", command: goodLoad,
            events: ['canceled 0', 'length 0.0', 'length 0.1'], frames: monoFrames, load: true),
        (row: 12, state: \stoppingReplace, does: "loadBuffer of a good file", command: goodLoad,
            events: ['canceled 0', 'length 0.0', 'length 0.1'], frames: monoFrames, load: true),
        (row: 12, state: \recordingPlayable, does: "loadBuffer of a good file", command: goodLoad,
            events: ['canceled 0', 'length 0.0', 'length 0.1'], frames: monoFrames, load: true),
        (row: 13, state: \sentReplace, does: "clearBuffer", command: clearSlot,
            events: ['canceled 0', 'length 0.0'], frames: 0),
        (row: 13, state: \stoppingReplace, does: "clearBuffer", command: clearSlot,
            events: ['canceled 0', 'length 0.0'], frames: 0),
        (row: 13, state: \recordingPlayable, does: "clearBuffer", command: clearSlot,
            events: ['canceled 0', 'length 0.0'], frames: 0),
        (row: 14, state: \endingReplace, does: "loadBuffer of a bad file", command: badLoad,
            events: ['loadFailed 1 0', 'length 0.05', 'ended 0'], frames: takeFrames),
        (row: 14, state: \endingPlayable, does: "loadBuffer of a bad file", command: badLoad,
            events: ['loadFailed 1 0', 'ended 0'], frames: levelFrames),
        (row: 14, state: \endingStopped, does: "loadBuffer of a bad file", command: badLoad,
            events: ['loadFailed 1 0', 'length F', 'ended 0'], frames: \held),
        (row: 15, state: \endingReplace, does: "loadBuffer of a short good file", command: goodLoad,
            events: ['ended 0', 'length 0.0', 'length 0.1'], frames: monoFrames, load: true),
        (row: 15, state: \endingReplace, does: "clearBuffer", command: clearSlot,
            events: ['ended 0', 'length 0.0'], frames: 0),
        (row: 15, state: \endingReplace, does: "recordBuffer, feedback 0 and loop 0", command: replaceTake,
            events: ['ended 0', 'length 0.0', 'recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        // #966: the playable recording waits for the replace take's end
        // and is judged on its frames (Lua cannot send this today)
        (row: 15, state: \endingReplace, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['length 0.05', 'ended 0', 'recording 1', 'ended 1'], frames: takeFrames),
        (row: 15, state: \endingQueued, does: "clearBuffer", command: clearSlot,
            events: ['ended -1', 'canceled 0', 'length 0.0'], frames: 0),
        (row: 15, state: \endingQueued, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['canceled 0', 'length 0.05', 'ended -1', 'recording 1', 'ended 1'], frames: takeFrames),
        (row: 14, state: \endingQueued, does: "loadBuffer of a bad file", command: badLoad,
            events: ['loadFailed 1 0', 'length 0.05', 'ended -1', 'recording 0', 'ended 0'], frames: takeFrames),
        (row: 17, state: \endingQueued, does: "stopRecord", command: stopTake,
            events: ['canceled 0', 'length 0.0', 'length 0.05', 'ended -1'], frames: takeFrames),
        (row: 15, state: \endingStoppedQueued, does: "clearBuffer", command: clearSlot,
            events: ['ended -1', 'canceled 0', 'length 0.0'], frames: 0),
        (row: 15, state: \endingStoppedQueued, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['canceled 0', 'length F', 'ended -1', 'recording 1', 'ended 1'], frames: \held),
        (row: 14, state: \endingStoppedQueued, does: "loadBuffer of a bad file", command: badLoad,
            events: ['loadFailed 1 0', 'length F', 'ended -1', 'recording 0', 'ended 0'], frames: \held),
        (row: 17, state: \endingStoppedQueued, does: "stopRecord", command: stopTake,
            events: ['canceled 0', 'length 0.0', 'length F', 'ended -1'], frames: \held),
        (row: 15, state: \endingPlayable, does: "clearBuffer", command: clearSlot,
            events: ['ended 0', 'length 0.0'], frames: 0),
        (row: 15, state: \endingStopped, does: "clearBuffer", command: clearSlot,
            events: ['ended 0', 'length 0.0'], frames: 0),
        (row: 17, state: \endingReplace, does: "stopRecord", command: stopTake,
            events: ['length 0.05', 'ended 0'], frames: takeFrames),
        (row: 17, state: \endingStopped, does: "stopRecord", command: stopTake,
            events: ['length F', 'ended 0'], frames: \held),
        (row: 18, state: \stoppingReplace, does: "recordBuffer, feedback 0 and loop 0", command: replaceTake,
            events: ['canceled 0', 'length 0.0', 'recording 1', 'length 0.05', 'ended 1'], frames: takeFrames),
        (row: 18, state: \recordingPlayable, does: "recordBuffer, feedback > 0", command: playableTake,
            events: ['canceled 0', 'recording 1', 'ended 1'], frames: levelFrames)
    ];
    // The slot's reports after a mark (up to the mark until, when given),
    // as the rows write them (nil when either mark has not arrived: the row
    // then fails, naming its missing mark)
    var markAt = { arg mark; h.pollMessages.array.detectIndex({ arg msg; (msg[1] == markIndex) and: { msg[2] == mark } }) };
    var walkEvents = { arg mark, records, loads, until;
        var start = markAt.(mark), stop = if (until.isNil) { h.pollMessages.size } { markAt.(until) };
        var stride = engine.numBuffers, lengthStride = engine.bufferStateStride, events = List.new(64);
        var stateIndex = CronePollRegistry.getPollFromName(\recordState).index;
        var lengthIndex = CronePollRegistry.getPollFromName(\bufferState).index;
        var failedIndex = CronePollRegistry.getPollFromName(\bufferLoadFailed).index;
        if (start.isNil or: { stop.isNil }) { start = h.pollMessages.size; stop = start; events = nil };
        h.pollMessages.array.copyRange(start + 1, stop - 1).do({ arg msg;
            var value = msg[2], whole = value.round.asInteger, code = whole div: stride;
            case
            { (msg[1] == stateIndex) and: { (whole % stride) == slot } } {
                events.add((#[armed, recording, ended, canceled][code % 4].asString ++ " " ++ ((code div: 4) - records)).asSymbol) }
            { (msg[1] == lengthIndex) and: { stateSlot.(value) == slot } } {
                events.add(("length " ++ (value.abs % lengthStride).round(0.01)).asSymbol) }
            { (msg[1] == failedIndex) and: { (whole % stride) == slot } } {
                events.add(("loadFailed " ++ ((code div: 2) - loads) ++ " " ++ (code % 2)).asSymbol) };
        });
        events !? { events.asArray }
    };
    // 'length F' matches a length above 0 that the slot holds now
    var walkMatches = { arg events, expected;
        var held = { arg event; event.asString.beginsWith("length ")
            and: { (event.asString.drop(7).asFloat - engine.bufferStateSeconds(slot)).abs < 0.005 } and: { engine.bufferFrames[slot] > 0 } };
        events.notNil and: { events.size == expected.size } and: { expected.every({ arg each, index;
            (events[index] == each) or: { (each == 'length F') and: { held.(events[index]) } } }) }
    };
    var walkRow = { arg row;
        var entry = walkStates[row[\state]], phase, mark, records, loads, quiet, events, frames, sample, left, passed;
        var held, reachMark, reachRecords, reachLoads, reachedEvents, fading, reachedState, unmarked;
        var begin = {
            marks = marks + 1;
            reachMark = marks;
            NetAddr.localAddr.sendMsg('/poll/value', markIndex, reachMark);
            reachRecords = state[\recordCounts][slot];
            reachLoads = engine.bufferLoads[slot];
        };
        var fire = {
            phase = walkPhase.(slot);
            held = entry[\holds].isNil or: { entry[\holds].value };
            marks = marks + 1;
            mark = marks;
            NetAddr.localAddr.sendMsg('/poll/value', markIndex, mark);
            records = state[\recordCounts][slot];
            loads = engine.bufferLoads[slot];
            row[\command].value;
        };
        clearSlot.value;
        soon.({ mover[\pending] == 0 });
        entry[\reach].value(fire, begin);
        // (asked at once: a synth left to its 5 ms fade is still there)
        if (entry[\freedAtOnce] == true) { fading = h.synthNames(state[\tapGroup]).count({ arg name; name == \strataRecord }) };
        entry[\release].value;
        quiet = soon.({ engine.recordSynths[slot].isNil and: { state[\takes][slot].isNil } and: { mover[\pending] == 0 }
            and: { row[\load].isNil or: { loaded.value } } });
        (row[\hold] ? 0.05).wait;
        // (the tree query answers after every message sent before it)
        left = h.synthNames(state[\tapGroup]).includes(\strataRecord) or: { engine.stopReplies[slot].notNil } or: { engine.slotRecording(slot) };
        events = mark !? { walkEvents.(mark, records, loads) };
        reachedEvents = reachMark !? { walkEvents.(reachMark, reachRecords, reachLoads, mark) };
        // a mark that never arrived fails the row by name
        unmarked = case
        { mark.isNil } { "the command was never sent; " }
        { markAt.(mark).isNil } { "the command's mark % never arrived; ".format(mark) }
        { reachMark.notNil and: { markAt.(reachMark).isNil } } { "the state's mark % never arrived; ".format(reachMark) };
        reachedState = (phase == entry[\phase]) and: { held == true }
            and: { entry[\reached].isNil or: { reachedEvents == entry[\reached] } };
        frames = engine.bufferFrames[slot];
        sample = row[\kept] !? { h.bufferSample(engine.buffersL[slot], 100) };
        passed = unmarked.isNil and: { reachedState } and: { (fading ? 0) == 0 } and: { quiet } and: { left.not } and: { walkMatches.(events, row[\events]) }
            and: { if (row[\frames] == \held) { frames > 0 } { frames == row[\frames] } }
            and: { row[\kept].isNil or: { (sample - row[\kept]).abs < 1e-4 } };
        check.(passed, "record: the state table's row % (%; %)%: %, % frames% (%%phase %, reports %, % frames, sample %%%)".format(
            row[\row], entry[\about], row[\does], row[\known] !? { arg issue; " (known, #%)".format(issue) } ? "",
            row[\events].join(", "), row[\frames], row[\kept] !? { arg level; ", the audio kept" } ? "", unmarked ? "",
            if (reachedState) { reachedEvents !? { arg each; "reached with %; ".format(each) } ? "" } { "the state not reached: % held %, its reports %; ".format(entry[\about], held, reachedEvents) },
            phase, events, frames, sample ? "not read", if (quiet and: { left.not }) { "" } { ", a take or a rename left" },
            fading !? { arg count; ", % record synths right after the command".format(count) } ? ""));
    };
    h.writeTestFile(otherPath, 44100, 22050, [0.25, 0.25]);
    check.(tableRows.every({ arg number; walkRows.any({ arg each; each[\row] == number }) or: { notWalked.includes(number) } }),
        "record: the walk has an entry for every row of the state table but rows % (rows %)".format(notWalked,
            walkRows.collect({ arg each; each[\row] }).asSet.asArray.sort));
    // The periodic bufferState repeats (a slot every 0.25 s in turn) are not
    // the table's: held off while the walk runs. The poll's task sends its
    // next one at most 0.25 s on, then waits the long period; it is started
    // again after the walk (from its clock's next beat)
    poll.setTime(10000);
    periodic = h.pollValues(\bufferState).size;
    soon.({ h.pollValues(\bufferState).size > periodic }, 0.5);
    walkRows.do({ arg row;
        // (a row that throws never leaves the mover stopped)
        try { walkRow.(row) } { arg error;
            freeMover.value;
            check.(false, "record: the state table's row % (threw %)".format(row[\row], error.errorString)) };
    });
    // #966: row 15's playable recording keeps the replace take's audio.
    // The take records a level of 0.5 (the stopped peaks mover holding its
    // end open), the input then falls silent, and a playable recording of
    // feedback 1 sent while the take ends keeps the old audio whole: the
    // take's frames are there once both have settled, its reports first
    test.("record: a playable recording sent while a replace take is ending leaves the take's audio (#966)", {
        var source, mark, records, events, sample, phase;
        clearSlot.value;
        soon.({ mover[\pending] == 0 });
        source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
        h.awaitSync;
        holdMover.value;
        protect {
            replaceTake.value;
            reachPhase.(\ending);
            phase = walkPhase.(slot);
            source.free;
            h.awaitSync;
            marks = marks + 1;
            mark = marks;
            NetAddr.localAddr.sendMsg('/poll/value', markIndex, mark);
            records = state[\recordCounts][slot];
            record.(slot, 0.05, 1.0, 1.0);
        } { freeMover.value };
        soon.({ engine.recordSynths[slot].isNil and: { state[\takes][slot].isNil } and: { mover[\pending] == 0 } });
        0.05.wait;
        events = walkEvents.(mark, records, engine.bufferLoads[slot]);
        sample = h.bufferSample(engine.buffersL[slot], (takeFrames / 2).asInteger);
        check.((phase == \ending) and: { events == ['length 0.05', 'ended 0', 'recording 1', 'ended 1'] }
            and: { engine.bufferFrames[slot] == takeFrames } and: { (sample - 0.5).abs < 1e-4 },
            "record: a playable recording sent while a replace take is ending leaves the take's audio (#966; phase %, reports %, % frames, sample %)".format(
                phase, events, engine.bufferFrames[slot], sample));
        clearSlot.value;
        h.awaitSync;
    });
    // Rows 5 and 16, a long file's check (#982): only a high engine checks
    // a file in a routine (one longer than standardBufferSeconds at the
    // server's rate), so they run on a high engine of the walk's own (60 s
    // slots) with a 17 s file. Its reports reach the same polls, so they
    // arrive among the walk's, after the same marks, and are read as the
    // walk reads them. Row 16 both ways: the take completing during the
    // check (the check's routine held, through loadCheckFaultHook, until
    // the take has ended) and the load taking effect while the take still
    // ends (the stopped peaks mover holding the take's end open); row 5
    // with a replace take and a playable recording sent in the same tick as
    // the long load, over the slot's audio
    test.("record: the state table's rows 5 and 16 on a high engine (#982)", {
        var root = h.tempDir +/+ "walk-high", longPath = h.tempDir +/+ "walk-long.wav", other, otherMover, results = List.new(4);
        var write = { arg path, text; File.use(path, "w", { arg file; file.write(text) }) };
        var longFrames = (17 * sampleRate).round.asInteger;
        var otherState, otherPhase, otherQuiet, otherLoaded, longRow;
        File.mkdir(root);
        write.(root +/+ "performance.data", "performance high\nbuffer_seconds 60\n");
        write.(root +/+ "model", "Raspberry Pi 4 Model B Rev 1.4");
        write.(root +/+ "meminfo", "MemTotal:        8000000 kB\nMemFree:         6000000 kB\nMemAvailable:    7000000 kB\n");
        h.writeTestFile(longPath, sampleRate, longFrames, [0.3, 0.3]);
        other = h.startEngine((settingsDir: root, modelPath: root +/+ "model", meminfoPath: root +/+ "meminfo"));
        otherState = other.areaState[\record];
        otherMover = other.areaState[\waveform][\mover];
        otherPhase = {
            var take = otherState[\takes][slot], synth = other.recordSynths[slot];
            case { take.isNil } { if (synth.isNil) { \none } { \orphan } } { synth.isNil } { \ending } { \taking }
        };
        otherQuiet = { other.recordSynths[slot].isNil and: { otherState[\takes][slot].isNil } and: { otherMover[\pending] == 0 } };
        otherLoaded = { (other.loadsSuperseded(slot) >= other.bufferLoads[slot]) and: { other.bufferFrames[slot] > 0 } };
        // one row: reach runs from a cleared slot and returns the phase
        // before the command, which fire sends after a mark; settle waits
        // for the row's end; the reports and frames are compared as the
        // walk compares them
        longRow = { arg number, about, phaseWanted, events, frames, reach, fire, settle;
            var phase, mark, records, loads, got, quiet;
            h.commandTo(other, \clearBuffer, slot);
            soon.({ otherMover[\pending] == 0 });
            phase = reach.value;
            marks = marks + 1;
            mark = marks;
            NetAddr.localAddr.sendMsg('/poll/value', markIndex, mark);
            records = otherState[\recordCounts][slot];
            loads = other.bufferLoads[slot];
            fire.value;
            settle.value;
            quiet = soon.({ otherQuiet.value });
            0.05.wait;
            got = walkEvents.(mark, records, loads);
            check.((phase == phaseWanted) and: { quiet } and: { walkMatches.(got, events) } and: { other.bufferFrames[slot] == frames },
                "record: the state table's row % on a high engine (%): %, % frames (phase %, reports %, % frames%)".format(
                    number, about, events.join(", "), frames, phase, got, other.bufferFrames[slot], if (quiet) { "" } { ", a take or a rename left" }));
            results.add(number);
        };
        protect {
            // A file whose initial header is usable can still fail during
            // its yielding check. Lose only the preceding recorder's end.
            {
                var take, ended = false, source, dispatcher = OSCFunc.defaultDispatcher;
                var filter = { arg msg, time, addr, port;
                    if ((addr == server.addr) and: { msg[0] == '/n_end' } and: { take.notNil }
                        and: { msg[1] == take[\synth].nodeID }) {
                        ended = true;
                    } { dispatcher.value(msg, time, addr, port) };
                };
                thisProcess.replaceOSCRecvFunc(dispatcher, filter);
                protect {
                    source = Synth(\strataCheckLevelSource, [\out, other.inputBus, \level, 0.5], other.inputSynth, \addBefore);
                    h.awaitSync;
                    h.commandTo(other, \recordBuffer, slot, 0.12, 1, 0, 0, 0, 0, 0);
                    take = otherState[\takes][slot];
                    h.waitFor({ ended });
                    other.loadCheckFaultHook = { Error("injected long-file read failure").throw };
                    h.commandTo(other, \loadBuffer, slot, longPath, 0);
                    h.waitFor({ otherState[\takes][slot].isNil and: { other.areaState[\buffers][\checks][slot].isEmpty } });
                    check.(other.bufferFrames[slot] == take[\frames] and: { (h.bufferSample(other.buffersL[slot], 1500)-0.5).abs < 0.001 },
                        "record: a rejected long load preserves the length and samples of a take with a lost end");
                } {
                    thisProcess.replaceOSCRecvFunc(filter, dispatcher);
                    other.loadCheckFaultHook = nil;
                    source !? { source.free };
                };
            }.value;
            [false, true].do({ arg late;
                var take, source, sample;
                h.commandTo(other, \clearBuffer, slot);
                h.commandTo(other, \recordBuffer, slot, 0.6, 1, 0, 0, 0.1, 0, 0);
                take = otherState[\takes][slot];
                if (late) { 0.65.wait } { soon.({ take[\sent] == true }) };
                source = Synth(\strataCheckLevelSource, [\out, other.inputBus, \level, 0.5], other.inputSynth, \addBefore);
                soon.({ take[\started] });
                h.commandTo(other, \recordBuffer, slot, 0.2, 1, 1, 0, 0, 0, 0);
                h.commandTo(other, \loadBuffer, slot, longPath, 0);
                soon.({ other.bufferFrames[slot] == longFrames });
                sample = h.bufferSample(other.buffersL[slot], 1500);
                check.(other.bufferFrames[slot] == longFrames and: { (sample - 0.3).abs < 0.001 },
                    "record: long file after queued overdub, late crossing %, frames %, sample %".format(late, other.bufferFrames[slot], sample));
                source.free;
            });
            {
                var take, queued, crossed, source, sample;
                h.commandTo(other, \clearBuffer, slot);
                source = Synth(\strataCheckLevelSource, [\out, other.inputBus, \level, 0.5], other.inputSynth, \addBefore);
                h.awaitSync;
                ("kill -STOP " ++ otherMover[\pid]).systemCmd;
                h.commandTo(other, \recordBuffer, slot, 0.12, 1, 0, 0, 0, 0, 0);
                take = otherState[\takes][slot];
                soon.({ other.takeEnding(slot) });
                h.commandTo(other, \recordBuffer, slot, 0.7, 1, 1, 0, 0, 0, 0);
                queued = take[\queued];
                other.loadCheckFaultHook = {
                    ("kill -CONT " ++ otherMover[\pid]).systemCmd;
                    crossed = soon.({
                        var next = otherState[\takes][slot];
                        next.notNil and: { next[\number] == queued[\number] } and: { next[\started] }
                    });
                    Error("injected damaged long file after queued take started").throw;
                };
                h.commandTo(other, \loadBuffer, slot, longPath, 0);
                soon.({ other.areaState[\buffers][\checks][slot].isEmpty and: { otherQuiet.value } });
                sample = h.bufferSample(other.buffersL[slot], 28000);
                check.(crossed and: { ((other.recordStatePoll.value.round.asInteger div: other.numBuffers) % 4) == 2 }
                    and: { (sample - 0.5).abs < 0.001 },
                    "record: delayed rejection keeps the previously queued overdub, started %, late sample %".format(crossed, sample));
                other.loadCheckFaultHook = nil; source.free;
            }.value;
            longRow.(16, "a replace take ending; a long good file, the take completing during the check", \ending,
                ['length 0.05', 'ended 0', 'length 0.0', 'length 17.0'], longFrames,
                {
                    other.loadCheckFaultHook = { arg index; if (index == slot) { soon.({ other.takeEnding(slot).not }) } };
                    ("kill -STOP " ++ otherMover[\pid]).systemCmd;
                    h.commandTo(other, \recordBuffer, slot, 0.05, 1.0, 0, 0, 0, 0, 0);
                    soon.({ otherPhase.value == \ending });
                    otherPhase.value
                },
                { h.commandTo(other, \loadBuffer, slot, longPath, 0); ("kill -CONT " ++ otherMover[\pid]).systemCmd },
                { soon.({ otherLoaded.value }); other.loadCheckFaultHook = nil });
            longRow.(16, "a replace take ending; a long good file taking effect while the take still ends", \ending,
                ['ended 0', 'length 0.0', 'length 17.0'], longFrames,
                {
                    ("kill -STOP " ++ otherMover[\pid]).systemCmd;
                    h.commandTo(other, \recordBuffer, slot, 0.05, 1.0, 0, 0, 0, 0, 0);
                    soon.({ otherPhase.value == \ending });
                    otherPhase.value
                },
                { h.commandTo(other, \loadBuffer, slot, longPath, 0) },
                {
                    // the load takes effect (its stopRecording forgets the take) before the mover goes on
                    soon.({ otherState[\takes][slot].isNil });
                    ("kill -CONT " ++ otherMover[\pid]).systemCmd;
                    soon.({ otherLoaded.value });
                });
            longRow.(5, "a long load being checked; recordBuffer, feedback 0 and loop 0", \none,
                ['length 0.0', 'recording 1', 'length 0.05', 'ended 1'], takeFrames,
                { h.commandTo(other, \loadBuffer, slot, audioPath, 0); soon.({ otherLoaded.value }); otherPhase.value },
                { h.commandTo(other, \loadBuffer, slot, longPath, 0); h.commandTo(other, \recordBuffer, slot, 0.05, 1.0, 0, 0, 0, 0, 0) },
                { 0.1.wait });
            longRow.(5, "a long load being checked; recordBuffer, feedback > 0", \none,
                ['recording 1', 'ended 1'], levelFrames,
                { h.commandTo(other, \loadBuffer, slot, audioPath, 0); soon.({ otherLoaded.value }); otherPhase.value },
                { h.commandTo(other, \loadBuffer, slot, longPath, 0); h.commandTo(other, \recordBuffer, slot, 0.05, 1.0, 0.5, 0, 0, 0, 0) },
                { 0.1.wait });
            {
                var held, active = false, dispatcher = OSCFunc.defaultDispatcher, before, after, waiting;
                var countFDs = {
                    ("ls -l /proc/" ++ thisProcess.pid ++ "/fd").unixCmdGetStdOut.split(Char.nl).count({ arg line; line.contains(longPath) })
                };
                var filter = { arg msg, time, addr, port;
                    if (active and: { held.isNil } and: { addr == server.addr } and: {
                        msg[0] == '/g_queryTree.reply' and: { msg[2] == other.context.xg.nodeID }
                    }) { held = [msg, time, addr, port] } { dispatcher.value(msg, time, addr, port) };
                };
                h.commandTo(other, \clearBuffer, slot);
                h.commandTo(other, \recordBuffer, slot, 0.12, 1, 0, 0, 0.9, 0, 0);
                soon.({ other.takeMayHaveEnded(slot) });
                thisProcess.replaceOSCRecvFunc(dispatcher, filter);
                protect {
                    active = true; other.askTree({});
                    soon.({ held.notNil });
                    h.commandTo(other, \loadBuffer, slot, longPath, 0);
                    before = if (File.exists("/proc/self/fd")) { countFDs.value };
                    waiting = other.treeState[\next].notEmpty and: { other.areaState[\buffers][\checks][slot].notEmpty };
                    h.freeEngine(other); active = false;
                    held !? { dispatcher.value(*held) };
                    after = if (before.notNil) { countFDs.value };
                    check.(waiting and: { other.areaState[\buffers][\checks][slot].isEmpty } and: { before.isNil or: { before > 0 and: { after == 0 } } },
                        "record: free retires a long check awaiting the next tree, waiting %, input descriptors % -> %".format(waiting, before, after));
                } { thisProcess.replaceOSCRecvFunc(filter, dispatcher) };
            }.value;
        } {
            other.loadCheckFaultHook = nil;
            if (other.pastStop.not) { ("kill -CONT " ++ otherMover[\pid]).systemCmd };
            h.freeEngine(other);
            File.delete(longPath);
        };
        check.(results.asArray == [16, 16, 5, 5],
            "record: the high engine's long rows all ran (rows %)".format(results.asArray));
    });
    poll.stop; poll.setTime(period); poll.start;
    // Not a row of the table, but row 4's first guard (#374): a load that
    // takes effect puts the slot at the server's rate at once, over audio
    // at another rate (applyLoad), so a recording sent while its reads are
    // pending is judged on an empty slot at the server's rate
    test.("record: a load that takes effect over a 44.1 kHz slot puts it at the server's rate at once", {
        var before, rate, frames;
        load.(otherPath);
        before = engine.bufferSampleRates[slot];
        h.command(\loadBuffer, slot, audioPath, 0);
        rate = engine.bufferSampleRates[slot];
        frames = engine.bufferFrames[slot];
        soon.(loaded);
        check.((before == 44100) and: { rate == sampleRate } and: { frames == 0 },
            "record: a load that takes effect over a 44.1 kHz slot puts it at the server's rate at once (rate % before, % at the command, % frames)".format(
                before, rate, frames));
    });
    reset.(slot);
}.value;
test.("record: with a delay and a threshold, arming begins at the delay and the level starts the take", {
    var delay = 0.3, count = (0.15 * sampleRate).round.asInteger, source, head, marker, written;
    // above the threshold before the delay: nothing is written until the delay is over
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    h.awaitSync;
    record.(0, 0.15, 1.0, 0, 0, 0.25, 0, delay);
    (delay * 0.5).wait; h.awaitSync;
    head = h.readBus(state[\headBuses][0])[0];
    written = h.bufferSample(engine.buffersL[0], 100);
    source.free; h.awaitSync;
    h.command(\stopRecord, 0); settle.(0.05);
    reset.(0);
    // silent past the delay: arming begins at the delay, the level starts the take
    record.(0, 0.15, 1.0, 0, 0, 0.25, 0, delay);
    (delay + 0.1).wait;
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    waitDone.(0, 2);
    source.free; h.awaitSync;
    marker = firstFrameAbove.(engine.buffersL[0], count, 0.2);
    check.((head == -1) and: { written == 0 } and: { engine.bufferFrames[0] == count } and: { marker.inclusivelyBetween(464, 640) },
        "record: with a delay and a threshold, arming begins at the delay and the level starts the take (head during the wait %, sample %, crossing at frame %)".format(head, written, marker));
});
test.("threshold ignores a signal which ends before its synced start", {
    var slot = 2, path = writeLevelFile.("threshold.wav", 0.5, 0.3);
    [-12, -36].do({ arg db;
        [false, true].do({ arg preSignal;
            var source, start = nowReports.value, take, waiting, before, after, lead, early, value, captured;
            h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
            if (preSignal) {
                source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.9], inputSynth, \addBefore);
            };
            h.awaitSync;
            record.(slot, 0.15, 1, 0.5, 0, db.dbamp, 0, 0.5);
            take = state[\takes][slot];
            h.waitFor({ take[\sent] == true }, 1);
            h.awaitSync; 0.015.wait;
            source !? { source.free }; h.awaitSync;
            lead = take[\startAt] - thisThread.seconds;
            (lead + 0.04).max(0).wait;
            early = [take[\started], h.readBusValue(engine.recordFrameBuses[slot]), h.readBus(state[\headBuses][slot])];
            (take[\startAt] - thisThread.seconds + 0.75).max(0).wait;
            waiting = (state[\takes][slot] === take) and: { take[\started].not };
            before = reportsFor.(slot, start).collect(_[2]);
            value = h.bufferSample(engine.buffersL[slot], 1000);
            source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.9], inputSynth, \addBefore);
            h.waitFor({ state[\takes][slot].isNil }, 2); 0.02.wait;
            captured = h.bufferSample(engine.buffersL[slot], 1000);
            after = reportsFor.(slot, start).collect(_[2]);
            check.(waiting and: { before == [0] } and: { after == [0, 1, 2] } and: { lead > 0.05 } and: { (value - 0.3).abs < 0.001 } and: { (captured - 1.05).abs < 0.002 },
                "threshold %dB, early signal %, ended %s before beat: early %, pre-crossing states %, sample %, crossed sample %, final %"
                .format(db, preSignal, lead, early, before, value, captured, after));
            source.free; reset.(slot);
        });
    });
});

test.("record: a delay shorter than the preparation starts the take when it is done and posts how late", {
    var path = writeLevelFile.("playing.wav", 1, 0.3), start, states;
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] > 0 });
    startVoiceOn.(1, 4);
    settle.(0.05);
    start = nowReports.value;
    record.(4, 0.2, 1.0, 0, 0, 0, 0, 0.02);
    waitDone.(4, 2);
    waitReported.(4, start, 2);
    states = reportsFor.(4, start).collect(_[2]);
    check.(state[\lastLateLine].notNil and: { state[\lastLateLine].contains("strata: buffer 5 recording started") }
        and: { state[\lastLateLine].contains("ms late") } and: { states.includes(1) } and: { engine.bufferFrames[4] > 0 },
        "record: a delay shorter than the preparation starts the take when it is done and posts how late (line %, states %)".format(state[\lastLateLine], states));
});

// ---- playable recordings ---------------------------------------------------
test.("record: a playable recording keeps the slot playing and sets its length to max(V, D) at its start", {
    var path = writeLevelFile.("value.wav", 0.5, 0.3), v = (0.5 * sampleRate).round.asInteger;
    var seconds = 4.0, d = (seconds * sampleRate).round.asInteger, atCommand, atStart, atGrain, runningAtGrain, source;
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] == v });
    startVoiceOn.(1, 4);
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    h.awaitSync;
    record.(4, seconds, 1.0, 0.5);
    atCommand = engine.bufferFrames[4];
    settle.(0.2);
    atStart = engine.bufferFrames[4];
    // The voice gets the length once the new length's peaks file is in
    // place (writeRecordPeaks): waited for, never a time (#718). The wait's
    // bound counts only its 0.05 s sleeps (3 s of them), not the server
    // round trip each read takes, so it can run past the 4 s take; what
    // catches a length that reached the voice only at the take's end is
    // the "still recording" assertion, read with the voice's length
    h.waitFor({ voiceBufFrames.(1) == d }, seconds - 1);
    atGrain = voiceBufFrames.(1);
    runningAtGrain = isRecording.(4) and: { state[\takes][4].notNil };
    h.command(\stopRecord, 4);
    h.awaitTake(4);
    source.free; h.awaitSync;
    check.((atCommand == v) and: { atStart == d } and: { atGrain == d } and: { runningAtGrain } and: { engine.bufferFrames[4] == d },
        "record: a playable recording keeps the slot playing and sets its length to max(V, D) at its start (at the command %, at the start %, voice % while recording %, at the end %)".format(
            atCommand, atStart, atGrain, runningAtGrain, engine.bufferFrames[4]));
});
test.("record: a playable recording into an empty slot zeroes it after the fade", {
    var stain = (1.5 * sampleRate).round.asInteger, inside, after, count = (0.3 * sampleRate).round.asInteger;
    h.command(\setGrainSource, 1, 5);
    h.command(\voiceOn, 1, 110.0, 0.5, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync;
    engine.bufferFadeWait = 0.3;
    engine.buffersL[4].set(stain, 0.7);
    h.awaitSync;
    record.(4, 0.3, 1.0, 0.5);
    0.15.wait; h.awaitSync;
    inside = h.bufferSample(engine.buffersL[4], stain);
    0.3.wait; h.awaitSync;
    after = h.bufferSample(engine.buffersL[4], stain);
    engine.bufferFadeWait = 0.06;
    waitDone.(4);
    check.(((inside - 0.7).abs < 1e-3) and: { after == 0 } and: { engine.bufferFrames[4] == count },
        "record: a playable recording into an empty slot zeroes it after the fade (during the fade %, after %, % frames)".format(inside, after, engine.bufferFrames[4]));
});
test.("record: a playable recording into a 44.1 kHz slot becomes a replace take and leaves the slot at the server rate", {
    var path = h.tempDir +/+ "cd-rate.wav", during, take = (0.2 * sampleRate).round.asInteger;
    h.writeTestFile(path, 44100, 22050, [0.25, 0.25]);
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] > 0 });
    record.(4, 0.2, 1.0, 0.5, 0, 0, 1);
    during = engine.bufferFrames[4];
    settle.(0.1);
    waitDone.(4, 2);
    check.((during == 0) and: { engine.bufferSampleRates[4] == sampleRate } and: { engine.bufferFrames[4] == take },
        "record: a playable recording into a 44.1 kHz slot becomes a replace take and leaves the slot at the server rate (during %, rate %, frames %)".format(
            during, engine.bufferSampleRates[4], engine.bufferFrames[4]));
});
// #313: a playable recording longer than the slot's audio puts the old
// overview where that audio lies in the new length (the first V / D of the
// bins, zeros after) before its record synth runs, writes the peaks file
// of the new length before it reports that length, and gives the old
// overview back if it never arms. A 1 s file of 0.25, a 4 s loop of
// silence at feedback 1: bins 0-15 hold the old audio, 16-63 nothing
test.("record: a recording longer than the slot's audio puts the old overview in its part of the new length", {
    var path = writeLevelFile.("quarter-second.wav", 1, 0.25), v = sampleRate.round.asInteger, d = (4 * sampleRate).round.asInteger;
    var buffer, stored, fileFrames, fileValues, bins = [0, 15, 16, 40, 63], expected = [0.25, 0.25, 0, 0, 0];
    var near = { arg values; values.notNil and: { (bins.collect({ arg bin; values[bin] }) - expected).abs.maxItem < 0.001 } };
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] == v });
    record.(4, 4.0, 1.0, 1.0, 0, 0, 1);
    0.7.wait; h.awaitSync;
    h.command(\stopRecord, 4);
    waitDone.(4);
    settle.(0.1);
    buffer = peakBufferValues.(4);
    stored = engine.areaState[\waveform][\peaks][4];
    fileFrames = peaksFileFrames.(engine.peaksPath(4).standardizePath);
    fileValues = peaksFileValues.(engine.peaksPath(4).standardizePath);
    check.(near.(buffer) and: { near.(stored) } and: { near.(fileValues) } and: { fileFrames == d } and: { engine.bufferFrames[4] == d },
        "record: a recording longer than the slot's audio puts the old overview in its part of the new length (buffer %, sclang %, file % of % frames)".format(
            buffer !? { bins.collect({ arg bin; buffer[bin] }) }, stored !? { bins.collect({ arg bin; stored[bin] }) },
            fileValues !? { bins.collect({ arg bin; fileValues[bin] }) }, fileFrames));
});
test.("record: the peaks file of the new length is in place when it is reported", {
    var path = writeLevelFile.("quarter-second.wav", 1, 0.25), v = sampleRate.round.asInteger, d = (4 * sampleRate).round.asInteger;
    var lengthIndex = CronePollRegistry.getPollFromName(\bufferState).index, watcher, atReport, peaksPath = engine.peaksPath(4).standardizePath, base;
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] == v });
    0.1.wait; h.awaitSync;
    base = stateBase.(4);
    watcher = OSCFunc({ arg msg;
        if ((msg[1] == lengthIndex) and: { (msg[2] - (base + 4)).abs < 0.005 } and: { atReport.isNil }) { atReport = peaksFileFrames.(peaksPath) };
    }, '/poll/value');
    record.(4, 4.0, 1.0, 1.0, 0, 0, 1);
    h.waitFor({ atReport.notNil }, 2);
    watcher.free;
    h.command(\stopRecord, 4);
    waitDone.(4);
    check.(atReport == d, "record: the peaks file of the new length is in place when it is reported (frames % at the report of 4 s)".format(atReport));
});
// ... and the periodic bufferState never announces it earlier: an arming
// takes the slot's new length at once (bufferFrames), but the poll reports
// what bufferChanged last announced, which follows the peaks file. With
// the peaks mover stopped the write stays open (peaksMoverTimeout, then a
// subprocess rename); a whole periodic cycle stepped meanwhile
// (requestValue runs the poll's function) reports slot 4 at its old 1 s,
// then at 4 s once the file of 4 s is in place. The announcement is the
// write's action, a step after the file appears: it waits for the mover's
// acknowledgment, which a slow mover holds until peaksMoverTimeout's
// fallback ends the wait, so the second reading waits for it, bounded,
// never a fixed time (#1330)
test.("record: the periodic bufferState never announces an arming's length before its peaks file", {
    var path = writeLevelFile.("quarter-second.wav", 1, 0.25), v = sampleRate.round.asInteger, d = (4 * sampleRate).round.asInteger;
    var mover = engine.areaState[\waveform][\mover], poll = engine.bufferStatePoll, peaksPath = engine.peaksPath(4).standardizePath;
    var cycle = { (engine.numBuffers + 1).collect({ poll.requestValue; poll.value }) };
    var slotValue = { arg values; values.detect({ arg value; stateSlot.(value) == 4 }) };
    var during, fileDuring, armed, after, fileAfter, base;
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] == v });
    0.1.wait; h.awaitSync;
    base = stateBase.(4);
    ("kill -STOP " ++ mover[\pid]).systemCmd;
    record.(4, 4.0, 1.0, 1.0, 0, 0, 1);
    armed = h.waitFor({ engine.bufferFrames[4] == d }, 0.8);
    during = slotValue.(cycle.value);
    fileDuring = peaksFileFrames.(peaksPath);
    ("kill -CONT " ++ mover[\pid]).systemCmd;
    h.waitFor({ peaksFileFrames.(peaksPath) == d }, 3);
    h.waitFor({ slotValue.(cycle.value) !? { arg value; (value - (base + 4)).abs < 0.005 } ? false }, 3);
    after = slotValue.(cycle.value);
    fileAfter = peaksFileFrames.(peaksPath);
    h.command(\stopRecord, 4);
    waitDone.(4);
    h.waitFor({ mover[\pending] == 0 }, 3);
    check.((engine.bufferFrames[4] == d) and: { fileDuring != d } and: { during.notNil } and: { (during - (base + 1)).abs < 0.005 }
        and: { fileAfter == d } and: { after.notNil } and: { (after - (base + 4)).abs < 0.005 },
        "record: the periodic bufferState never announces an arming's length before its peaks file (armed %; while the file held % frames: %; once it held %: %)".format(
            armed, fileDuring, during, fileAfter, after));
});
test.("record: a recording that never arms gives the overview back", {
    var path = writeLevelFile.("quarter-second.wav", 1, 0.25), v = sampleRate.round.asInteger, armed, after, stored;
    h.command(\loadBuffer, 4, path, 0);
    h.waitFor({ engine.bufferFrames[4] == v });
    0.1.wait; h.awaitSync;
    record.(4, 4.0, 1.0, 1.0, 0, 0.9, 1);
    settle.(0.2);
    armed = peakBufferValues.(4);
    h.command(\stopRecord, 4);
    waitDone.(4);
    settle.(0.1);
    after = peakBufferValues.(4);
    stored = engine.areaState[\waveform][\peaks][4];
    check.(armed.notNil and: { armed[40] == 0 } and: { (armed[0] - 0.25).abs < 0.001 } and: { engine.bufferFrames[4] == v }
        and: { after.notNil } and: { [16, 40, 63].every({ arg bin; ((after[bin] - 0.25).abs < 0.001) and: { (stored[bin] - 0.25).abs < 0.001 } }) },
        "record: a recording that never arms gives the overview back (armed: bins 0 and 40 %, after: buffer %, sclang %, % frames)".format(
            armed !? { [armed[0], armed[40]] }, after !? { [16, 40, 63].collect({ arg bin; after[bin] }) },
            [16, 40, 63].collect({ arg bin; stored[bin] }), engine.bufferFrames[4]));
});

// ---- the head guard ----------------------------------------------------------
test.("record: no grain reads across the head at rates -4, -1, 0.5, 1 and 4 with 0.5 s grains", {
    // (6 s: with 2 s of reverse read at rate -4 a shorter loop leaves head positions with no safe start)
    var loopSeconds = 6.0, oldLevel = 0.5, voices = 4;
    var path = writeLevelFile.("guard.wav", loopSeconds, oldLevel), results = List.new;
    var rates = [[4, 0], [1, 0], [0.5, 0], [4, 1], [1, 1]];   // [|rate|, reverse probability]
    rates.do({ arg pair;
        var rate = pair[0], reverse = pair[1], delay = 0.3, source, probes, buses, id = server.nextNodeID;
        var group;
        // the old audio afresh for each rate: the last rate's recording
        // stopped part way, and its stop fade would be a seam the head is
        // not at (a grain reading across it flips sign too)
        h.command(\loadBuffer, 2, path, 0);
        h.waitFor({ engine.bufferFrames[2] > 0 }, 3);
        settle.(0.1);
        group = Group.tail(context.xg);
        buses = voices.collect({ Bus.control(server, 2) });
        probes = voices.collect({ arg voice;
            Synth(\strataCheckRecSeam, [\in, state[\voiceTaps][voice], \out, buses[voice]], group);
        });
        // pass n writes (-1)^(n + 1) x 0.5: the head always separates the two signs
        record.(2, loopSeconds, 1.0, 0, 0, 0, 1, delay);
        server.sendBundle(delay, ['/s_new', \strataCheckAlternating, id, 2, inputSynth.nodeID,
            \out, engine.inputBus.index, \period, loopSeconds]);
        // the voices start once the head runs (grains already playing when
        // a recording starts are not moved: design 3.3 section 1.5)
        (delay + 0.1).wait; h.awaitSync;
        voices.do({ arg voice;
            h.command(\setGrainSource, voice, 3);
            h.command(\voiceOn, voice, 110.0, 0.5, 0.0, 0.5, 1.9, rate);
            h.command(\setGrainParam, voice, \reverseProb, reverse);
            h.command(\setGrainParam, voice, \panJitter, 0);
            h.command(\setGrainParam, voice, \sizeJitter, 0);
            h.command(\setGrainParam, voice, \bufPos, voice / voices);
            h.command(\setGrainParam, voice, \posSpread, 1);
        });
        h.awaitSync;
        2.2.wait; h.awaitSync;
        results.add([rate, reverse, buses.collect({ arg bus; h.readBus(bus)[0] })]);
        h.command(\stopRecord, 2);
        waitDone.(2);
        server.sendBundle(nil, ['/n_free', id]);
        voices.do({ arg voice; h.command(\voiceOff, voice) });
        group.free; h.awaitSync; buses.do(_.free);
        h.stopAllVoices;
    });
    // (with the guard disabled, measured 3.14.1: 0.019 at rate 4, 0.031 at
    // -1, 0.032 at -4; with it, 0 at every rate once each rate starts from
    // fresh old audio)
    check.(results.every({ arg each; each[2].every({ arg value; value < 1e-3 }) }),
        "record: no grain reads across the head at rates -4, -1, 0.5, 1 and 4 with 0.5 s grains (% , largest sign-flip product per voice)".format(
            results.collect({ arg each; [each[0], each[1], each[2].maxItem.round(1e-5)] })));
});
test.("record: no grain reads across the head in a slot whose buffer keeps another file's rate", {
    // The server keeps a buffer's sample rate from the last file read into
    // it, through a replace take: the slot's audio is then at the server's
    // rate and its BufRateScale is not. [file, its rate, the voices' rate]:
    // 22.05 kHz at half speed, 96 kHz an octave up
    var loopSeconds = 6.0, voices = 4, results = List.new;
    var fastPath = h.tempDir +/+ "guard-96k.wav";
    h.writeTestFile(fastPath, 96000, 48000, [0.25, 0.25]);
    [[h.stereoPath, 22050, 0.5], [fastPath, 96000, 2]].do({ arg fileCase;
        var rate = fileCase[2], delay = 0.3, source, probes, buses, group, scale, id = server.nextNodeID;
        h.command(\loadBuffer, 2, fileCase[0], 0);
        h.waitFor({ engine.bufferFrames[2] > 0 }, 3);
        settle.(0.1);
        // the old audio: a replace take of 0.5 over the file
        source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
        record.(2, loopSeconds, 1.0, 0, 0);
        waitDone.(2, loopSeconds + 3);
        source.free; settle.(0.1);
        scale = measured.(\strataCheckRateScale, [\buf, engine.buffersL[2].bufnum], 0.05, engine.processGroup)[0];
        group = Group.tail(context.xg);
        buses = voices.collect({ Bus.control(server, 2) });
        probes = voices.collect({ arg voice;
            Synth(\strataCheckRecSeam, [\in, state[\voiceTaps][voice], \out, buses[voice]], group);
        });
        // as the check above: pass n writes (-1)^(n + 1) x 0.5, the voices
        // start once the head runs
        record.(2, loopSeconds, 1.0, 0, 0, 0, 1, delay);
        server.sendBundle(delay, ['/s_new', \strataCheckAlternating, id, 2, inputSynth.nodeID,
            \out, engine.inputBus.index, \period, loopSeconds]);
        (delay + 0.1).wait; h.awaitSync;
        voices.do({ arg voice;
            h.command(\setGrainSource, voice, 3);
            h.command(\voiceOn, voice, 110.0, 0.5, 0.0, 0.5, 1.9, rate);
            [[\reverseProb, 0], [\panJitter, 0], [\sizeJitter, 0], [\bufPos, voice / voices], [\posSpread, 1]].do({ arg pair;
                h.command(\setGrainParam, voice, *pair) });
        });
        h.awaitSync;
        2.2.wait; h.awaitSync;
        results.add([fileCase[1], rate, engine.bufferSampleRates[2], scale, buses.collect({ arg bus; h.readBus(bus)[0] })]);
        h.command(\stopRecord, 2);
        waitDone.(2);
        server.sendBundle(nil, ['/n_free', id]);
        voices.do({ arg voice; h.command(\voiceOff, voice) });
        group.free; h.awaitSync; buses.do(_.free);
        h.stopAllVoices;
    });
    File.delete(fastPath);
    // (before the fix, 3.14.1: 0.025 after the 22.05 kHz file at half speed,
    // 0.027 after the 96 kHz file an octave up; a 48 kHz file reads 0)
    check.(results.every({ arg each; (each[2] == sampleRate) and: { (each[3] - 1).abs > 0.05 }
            and: { each[4].every({ arg value; value < 1e-3 }) } }),
        "record: no grain reads across the head in a slot whose buffer keeps another file's rate (% , [file rate, voices' rate, slot rate, server's BufRateScale, largest sign-flip product])".format(
            results.collect({ arg each; [each[0], each[1], each[2], each[3].round(1e-4), each[4].maxItem.round(1e-5)] })));
});
test.("record: the guard's zone follows the grain's life in output frames, at rates 4 and 0.5", {
    var head = 5 * sampleRate, d = 12 * sampleRate, m = margin.value;
    // rate 4, a 2 s grain's frames: life 0.5 s, below = m + 3 x 0.5 s = m + 1.5 s
    var at4InZone = guardFrame.(head - m - sampleRate, 4, 2 * sampleRate, head, d);
    var at4Outside = guardFrame.(head - m - (2 * sampleRate), 4, 2 * sampleRate, head, d);
    // rate 0.5, 0.25 s of frames: life 0.5 s, above = m + 0.5 x 0.5 s = m + 0.25 s
    var atHalfInZone = guardFrame.(head + m + (0.2 * sampleRate), 0.5, 0.25 * sampleRate, head, d);
    var atHalfOutside = guardFrame.(head + m + (0.3 * sampleRate), 0.5, 0.25 * sampleRate, head, d);
    var expectLow4 = head - m - (1.5 * sampleRate);
    var expectLowHalf = head - m;
    check.(((at4InZone - expectLow4).abs < 2) and: { (at4Outside - (head - m - (2 * sampleRate))).abs < 2 }
        and: { (atHalfInZone - expectLowHalf).abs < 2 } and: { (atHalfOutside - (head + m + (0.3 * sampleRate))).abs < 2 },
        "record: the guard's zone follows the grain's life in output frames, at rates 4 and 0.5 (rate 4: % -> %, % -> %; rate 0.5: % -> %, % -> %)".format(
            head - m - sampleRate, at4InZone.round(1), head - m - (2 * sampleRate), at4Outside.round(1),
            head + m + (0.2 * sampleRate), atHalfInZone.round(1), head + m + (0.3 * sampleRate), atHalfOutside.round(1)));
});
test.("record: the head guard is a no-op with the head bus at -1", {
    var frame = 1000, value = guardFrame.(frame, 4, 2 * sampleRate, -1, 0);
    check.((value - frame).abs < 1e-3, "record: the head guard is a no-op with the head bus at -1 (frame % -> %)".format(frame, value));
});
test.("record: the head bus reads -1 after the record synth frees", {
    var during, after;
    record.(1, 0.2, 1.0, 0, 0, 0, 1);
    settle.(0.1);
    during = h.readBus(state[\headBuses][1]);
    h.command(\stopRecord, 1);
    waitDone.(1);
    settle.(0.05);
    after = h.readBus(state[\headBuses][1]);
    check.((during[0] >= 0) and: { during[1] > 0 } and: { after == [-1.0, 0.0] },
        "record: the head bus reads -1 after the record synth frees (during %, after %)".format(during, after));
});
test.("record: a loop shorter than the guard zone keeps its grains sounding inside the valid region", {
    // The slot holds a timecode (left: frame / V, right 0.5): a grain's
    // left over its right is its read position, whatever its window, while
    // grains do not overlap (density 1.9 with 0.5 s grains; overlapping
    // grains would average their positions). Past V the buffers read 2 and
    // 0.5 (position 2), so a read outside the valid region shows. The loop
    // recording writes the same timecode into the first D, started on the
    // take's own block (a timestamp), so the slot stays one.
    var loopSeconds = 0.25, v = 4.0, frames = (v * sampleRate).round.asInteger, d = (loopSeconds * sampleRate).round.asInteger;
    var path = h.tempDir +/+ "timecode.wav", file, ramp, delay = 0.3, id = server.nextNodeID, group, busesOut, values;
    var durFrames = 0.5 * 4 * sampleRate, highest = (frames - engine.grainEndMargin - durFrames).max(0);
    ramp = h.rampSignal(frames) / frames;
    file = SoundFile.new.headerFormat_("WAV").sampleFormat_("float").numChannels_(2).sampleRate_(sampleRate);
    file.openWrite(path);
    file.writeData(h.stereoOf(ramp, h.repeating(frames, [0.5])));
    file.close;
    h.command(\loadBuffer, 2, path, 0);
    h.waitFor({ engine.bufferFrames[2] == frames }, 3);
    engine.buffersL[2].fill(frames, engine.buffersL[2].numFrames - frames, 2.0);
    engine.buffersR[2].fill(frames, engine.buffersR[2].numFrames - frames, 0.5);
    h.awaitSync;
    record.(2, loopSeconds, 1.0, 0, 0, 0, 1, delay);
    server.sendBundle(delay, ['/s_new', \strataCheckRecTimecode, id, 2, inputSynth.nodeID,
        \out, engine.inputBus.index, \frames, d, \scale, 1 / frames]);
    (delay + 0.05).wait;
    h.command(\setGrainSource, 0, 3);
    h.command(\voiceOn, 0, 110.0, 0.5, 0.0, 0.5, 1.9, 4.0);
    [[\loopStart, 0], [\loopLength, loopSeconds / v], [\posSpread, 1], [\panSpread, 0], [\panJitter, 0]].do({ arg pair;
        h.command(\setGrainParam, 0, pair[0], pair[1]) });
    busesOut = Bus.control(server, 5);
    group = Group.tail(context.xg);
    Synth(\strataCheckReadPositions, [\in, state[\voiceTaps][0], \out, busesOut], group);
    h.awaitSync;
    2.5.wait;
    values = h.readBus(busesOut);
    h.command(\stopRecord, 2);
    h.command(\voiceOff, 0);
    waitDone.(2);
    server.sendBundle(nil, ['/n_free', id]);
    group.free; h.awaitSync; busesOut.free;
    // values: [largest position, largest of 1 - position, peak, bad values]
    check.((values[0] <= ((highest + durFrames) / frames + 1e-3)) and: { (1 - values[1]) >= -1e-3 }
        and: { values[2] > 0.0316 } and: { values[3] < 0.5 },
        "record: a loop shorter than the guard zone keeps its grains sounding inside the valid region (read positions % to % of the slot, last legal %, peak %, bad %)".format(
            (1 - values[1]).round(1e-4), values[0].round(1e-4), ((highest + durFrames) / frames).round(1e-4), values[2], values[3]));
});

test.("record: a retake's wait leaves the head bus at -1", {
    var during, wait, path = writeLevelFile.("retake.wav", 1.0, 0.3);
    h.command(\loadBuffer, 2, path, 0);
    h.waitFor({ engine.bufferFrames[2] > 0 });
    record.(2, 0.5, 1.0, 0.5, 0, 0, 1);
    settle.(0.2);
    during = h.readBus(state[\headBuses][2]);
    // a synced playable retake replaces it: the old head must not linger
    record.(2, 0.5, 1.0, 0.5, 0, 0, 1, 1.0);
    settle.(0.5);
    wait = h.readBus(state[\headBuses][2]);
    h.command(\stopRecord, 2);
    waitDone.(2, 2);
    check.((during[0] >= 0) and: { wait == [-1.0, 0.0] },
        "record: a retake's wait leaves the head bus at -1 (running %, during the retake's wait %)".format(during, wait));
});
test.("record: the frames bus counts from arming, past a one-shot's last block", {
    // a record synth of its own (private buffers and buses), gated off 32
    // frames before its length: its release runs past frames, where the
    // head wraps; the count must not
    var frames = (0.3 * sampleRate).round.asInteger, bufs = 2.collect({ Buffer.alloc(server, sampleRate, 1) });
    var peaks = Buffer.alloc(server, engine.waveformPoints, 1), framesBus = Bus.control(server, 1), headBus = Bus.control(server, 2);
    var id = server.nextNodeID, counted;
    h.awaitSync;
    server.sendBundle(0.1, ['/s_new', \strataRecord, id, 1, (state[\tapGroup] ?? { context.xg }).nodeID,
        \in, engine.inputBus.index, \bufnumL, bufs[0].bufnum, \bufnumR, bufs[1].bufnum, \frames, frames, \peakFrames, frames,
        \peakBuf, peaks.bufnum, \framesOut, framesBus.index, \headOut, headBus.index, \replyID, 99]);
    server.sendBundle(0.1 + ((frames - 32) / sampleRate), ['/error', -1], ['/n_set', id, \gate, 0]);
    (0.1 + 0.3 + 0.2).wait; h.awaitSync;
    counted = h.readBusValue(framesBus) + blockSize;
    server.sendBundle(nil, ['/error', -1], ['/n_free', id]);
    h.awaitSync;
    bufs.do(_.free); peaks.free; framesBus.free; headBus.free;
    check.(counted >= frames,
        "record: the frames bus counts from arming, past a one-shot's last block (% counted for a % frame take)".format(counted, frames));
});
test.("record: a threshold take's peak bins follow the written audio, after its pre-roll", {
    // D 0.32 s: 5 ms bins, so the pre-roll moves a burst at the crossing
    // to bins 2-3 (from frame 480); the source itself has it in bin 0
    var values, id = server.nextNodeID;
    record.(0, 0.32, 1.0, 0, 0, 0.25);
    settle.(0.1);
    // a 5 ms burst, timestamped (two plain messages could land in one block)
    server.sendBundle(0.05, ['/s_new', \strataCheckLevelSource, id, 2, inputSynth.nodeID, \out, engine.inputBus.index, \level, 0.5]);
    server.sendBundle(0.055, ['/n_free', id]);
    waitDone.(0, 2);
    values = { var condition = Condition(false), result;
        engine.slotPeakBuffer(0).getn(0, engine.waveformPoints, { arg array; result = array; condition.test = true; condition.signal });
        h.awaitReply(condition); result }.value;
    check.(values.notNil and: { values[0] < 0.1 } and: { values.copyRange(1, 4).maxItem > 0.3 },
        "record: a threshold take's peak bins follow the written audio, after its pre-roll (bins %)".format(values !? { values.keep(5) }));
});
// Give a paused node its gate before its first running block. The closed
// gate must leave the old samples unchanged, including frame zero. With
// the gate open the same source overdubs at its usual level.
test.("record: the first block of a paused recorder honors its gate", {
    var slot = 2, source, path = writeLevelFile.("first-block-gate.wav", 0.5, 0.3);
    var frameBus = Bus.control(server, 1), headBus = Bus.control(server, 2);
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    [0, 1].do({ arg gate;
        var id = server.nextNodeID, first, second, steady, count, head;
        h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
        server.sendBundle(nil, ['/s_new', \strataRecord, id, 1, state[\tapGroup].nodeID,
            \in, engine.inputBus.index, \bufnumL, engine.buffersL[slot].bufnum, \bufnumR, engine.buffersR[slot].bufnum,
            \feedback, 0.5, \frames, engine.bufferFrames[slot], \peakFrames, engine.bufferFrames[slot],
            \peakBuf, engine.slotPeakBuffer(slot).bufnum, \framesOut, frameBus.index, \headOut, headBus.index, \replyID, 99],
            ['/n_run', id, 0]);
        h.awaitSync;
        server.sendBundle(nil, ['/n_set', id, \gate, gate], ['/n_run', id, 1]);
        0.06.wait;
        first = h.bufferSample(engine.buffersL[slot], 0);
        second = h.bufferSample(engine.buffersL[slot], 1);
        steady = h.bufferSample(engine.buffersL[slot], 1000);
        count = h.readBusValue(frameBus); head = h.readBus(headBus);
        engine.sendToSynth(['/n_free', id]); h.awaitSync;
        check.(if (gate == 0) {
            ((first - 0.3).abs < 0.001) and: { first == second } and: { first == steady }
            and: { count == engine.recordWaiting } and: { head == [-1, 0] }
        } {
            ((steady - 0.65).abs < 0.001) and: { count > 1000 } and: { head[0] >= 0 }
        }, "record: gate % before the first block records only when armed (#1509; samples %, %, %, count %, head %)"
            .format(gate, first, second, steady, count, head));
    });
    source.free; frameBus.free; headBus.free;
});
test.("record: a stop as the recording arms fades it out and keeps what it wrote", {
    var path = writeLevelFile.("arming.wav", 1.0, 0.3), source, delay = 0.3, peak, start = nowReports.value, states;
    h.command(\loadBuffer, 2, path, 0);
    h.waitFor({ engine.bufferFrames[2] > 0 });
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    h.awaitSync;
    record.(2, 0.5, 1.0, 0.5, 0, 0, 0, delay);
    // 5 ms before its timestamp: the server computes ahead of the clock
    // (its latency, a JACK period here), so it may well have armed and
    // written already, its reply not yet in. Kept (faded out) or canceled
    // (nothing written), never cut off part way through its fade in
    (delay - 0.005).wait;
    h.command(\stopRecord, 2);
    waitDone.(2, 2);
    source.free; h.awaitSync;
    peak = stepPeak.(engine.buffersL[2], (0.2 * sampleRate).round.asInteger);
    states = reportsFor.(2, start).collect(_[2]);
    check.((peak < 0.01) and: { engine.bufferFrames[2] == (1.0 * sampleRate).round.asInteger }
        and: { [2, 3].includes(states.last) },
        "record: a stop as the recording arms fades it out and keeps what it wrote (largest step %, states %)".format(peak, states));
});

test.("record: rapid record, load, clear and stop leave at most one record synth and drop every late step", {
    var running, slot = 3, path = writeLevelFile.("value.wav", 0.5, 0.3);
    h.command(\loadBuffer, slot, path, 0);
    h.waitFor({ engine.bufferFrames[slot] > 0 });
    startVoiceOn.(1, slot);
    settle.(0.05);
    record.(slot, 0.5);
    record.(slot, 0.4, 1.0, 0.5);
    h.command(\clearBuffer, slot);
    record.(slot, 0.3, 1.0, 0, 0, 0, 0, 0.1);
    h.command(\loadBuffer, slot, h.monoPath, 0);
    record.(slot, 0.2);
    h.command(\stopRecord, slot);
    record.(slot, 0.2);
    settle.(0.15);
    running = h.synthNames(context.xg).count({ arg name; name == \strataRecord });
    waitDone.(slot, 2);
    settle.(0.2);
    check.((running <= 1) and: { engine.recordSynths[slot].isNil } and: { engine.bufferFrames[slot] == (0.2 * sampleRate).round.asInteger }
        and: { h.synthNames(context.xg).includes(\strataRecord).not },
        "record: rapid record, load, clear and stop leave at most one record synth and drop every late step (running %, % frames)".format(running, engine.bufferFrames[slot]));
});
test.("record: a stopped recording's frame count is read in onFree and includes its fade", {
    var atStop, kept, slot = 1, source, inFade, past;
    source = Synth(\strataCheckLevelSource, [\out, engine.inputBus, \level, 0.5], inputSynth, \addBefore);
    h.awaitSync;
    record.(slot, 0.8);
    settle.(0.25);
    atStop = h.readBusValue(engine.recordFrameBuses[slot]);
    h.command(\stopRecord, slot);
    waitDone.(slot, 2);
    settle.(0.1);
    kept = engine.bufferFrames[slot];
    source.free; h.awaitSync;
    // within the frames kept the signal is still fading (the count includes
    // the 5 ms fade), just past them nothing was written
    inFade = h.bufferSample(engine.buffersL[slot], kept - (fadeFrames / 2).asInteger - blockSize);
    past = h.bufferSample(engine.buffersL[slot], kept + 2);
    check.(kept.inclusivelyBetween(atStop + fadeFrames - blockSize, atStop + fadeFrames + 2048 + (4 * blockSize))
        and: { inFade.abs > 0.05 } and: { past == 0 } and: { engine.stopReplies[slot].isNil },
        "record: a stopped recording's frame count is read in onFree and includes its fade (% frames at the stop, % kept, % in the fade, % past it)".format(
            atStop, kept, inFade, past));
});
test.("record: a bad load after an armed take was stopped cancels nothing", {
    var changes, start;
    reset.(1);
    record.(1, 0.3, 1.0, 0, 0, 0.9);
    settle.(0.1);
    h.command(\stopRecord, 1);
    settle.(0.1);
    changes = engine.slotChanges[1];
    start = nowReports.value;
    h.command(\loadBuffer, 1, h.tempDir +/+ "no-such-file-261.wav", 0);
    settle.(0.1);
    check.((engine.slotChanges[1] == changes) and: { reportsFor.(1, start).isEmpty },
        "record: a bad load after an armed take was stopped cancels nothing (changes % -> %, reports %)".format(changes, engine.slotChanges[1], reportsFor.(1, start)));
});
test.("record: a second stopRecord on an armed take changes nothing", {
    var changes;
    reset.(1);
    record.(1, 0.3, 1.0, 0, 0, 0.9);
    settle.(0.1);
    changes = engine.slotChanges[1];
    h.command(\stopRecord, 1);
    h.command(\stopRecord, 1);
    settle.(0.1);
    check.((engine.slotChanges[1] == (changes + 1)) and: { engine.stopReplies[1].isNil }
        and: { engine.recordSynths[1].isNil } and: { engine.bufferFrames[1] == 0 },
        "record: a second stopRecord on an armed take changes nothing (changes % -> %, stopReplies %)".format(changes, engine.slotChanges[1], engine.stopReplies[1]));
});

// ---- the end of a take -----------------------------------------------------
// Seen from outside, as Lua sees it (#378): when the take's length report
// arrives the peaks file names that length, "ended" comes after it, and the
// scratch take is not in place until after "ended". The poll's message
// arrives within a fraction of a millisecond, a rename by the mover and the
// scratch take's server writes take longer, so a report sent before either
// would find it missing.
test.("record: a take's peaks file is in place when its length is reported, then it reports ended, then its scratch take lands", {
    var slot = 1, frames = (0.1 * sampleRate).round.asInteger, order = List.new(4), watcher, peaksFrames, scratchAtEnded;
    var peaksPath = engine.peaksPath(slot).standardizePath, takePath = engine.scratchPath(slot).standardizePath, stride = engine.numBuffers;
    var lengthIndex = CronePollRegistry.getPollFromName(\bufferState).index;
    var stateIndex = CronePollRegistry.getPollFromName(\recordState).index;
    [peaksPath, takePath].do({ arg path; if (File.exists(path)) { File.delete(path) } });
    watcher = OSCFunc({ arg msg;
        var value = msg[2], whole = value.round.asInteger;
        if ((msg[1] == lengthIndex) and: { stateSlot.(value) == slot } and: { (value.abs % 1000) > 0.005 }
            and: { order.includes(\length).not }) {
            order.add(\length);
            peaksFrames = peaksFileFrames.(peaksPath);
        };
        if ((msg[1] == stateIndex) and: { (whole % stride) == slot } and: { ((whole div: stride) % 4) == 2 }) {
            order.add(\ended);
            scratchAtEnded = File.exists(takePath);
        };
    }, '/poll/value');
    record.(slot, 0.1);
    waitDone.(slot, 2);
    h.waitFor({ File.exists(takePath) }, 3);
    watcher.free;
    check.((order.asArray == [\length, \ended]) and: { peaksFrames == frames } and: { scratchAtEnded == false }
        and: { File.exists(takePath) },
        "record: a take's peaks file is in place when its length is reported, then it reports ended, then its scratch take lands (order %, peaks file frames % of %, scratch take at ended %)".format(
            order.asArray, peaksFrames, frames, scratchAtEnded));
});
// #312: a scratch take the engine cannot write (a full card, a folder it
// cannot make) is reported on takeWriteFailed with its record number
// (record number * numBuffers + slot index), once its write has ended; a
// take that is written reports nothing
test.("record: numbered scratch failure and cancellation retain the last float32 slot and state bits", {
    var slot = engine.numBuffers-1, number = engine.maxRecordNumber, saved = engine.scratchDir;
    var failures = { h.pollValues(\takeWriteFailed) }, start = failures.value.size, mark;
    protect {
        engine.scratchDir = h.textPath +/+ "scratch/";
        h.command(\recordBufferRequest, slot, 0.05, 1, 0, 0, 0, 0, 0, -1, number);
        waitDone.(slot);
        h.waitFor({ failures.value.size > start }, 3);
        check.(failures.value.drop(start) == [((number*engine.numBuffers)+slot).neg],
            "record: numbered scratch failure has the sender's ID and slot in the signed poll");
        mark = nowReports.value;
        h.command(\recordBufferRequest, slot, 0.1, 1, 0, 0, 1, 0, 0.3, -1, number);
        h.command(\clearBuffer, slot);
        h.waitFor({ h.pollValues(\recordState).size >= (mark+2) });
        check.(h.pollValues(\recordState).drop(mark).last == -16777215,
            "record: ID 524287 cancellation on slot eight is exactly -16777215");
    } { engine.scratchDir = saved; reset.(slot) };
});

test.("record: a scratch take that cannot be written is reported with its record number", {
    var slot = 2, frames = (0.2 * sampleRate).round.asInteger, saved = engine.scratchDir, start, number, first, second, takePath, written;
    var failures = { h.pollValues(\takeWriteFailed) };
    protect {
        // below a plain file: the folder cannot be made
        engine.scratchDir = h.textPath +/+ "scratch/";
        takePath = engine.scratchPath(slot).standardizePath;
        start = failures.value.size;
        record.(slot, 0.2);
        number = state[\recordCounts][slot];
        waitDone.(slot, 2);
        h.waitFor({ failures.value.size > start }, 3);
        first = failures.value.drop(start);
        written = File.exists(takePath);
        // with the folder back the next take is written and reports nothing
        engine.scratchDir = saved;
        start = failures.value.size;
        record.(slot, 0.2);
        waitDone.(slot, 2);
        h.waitFor({ File.exists(engine.scratchPath(slot).standardizePath) }, 3);
        0.3.wait; h.awaitSync;
        second = failures.value.drop(start);
    } { engine.scratchDir = saved };
    check.((first == [((number * engine.numBuffers) + slot).asFloat]) and: { written.not } and: { engine.bufferFrames[slot] == frames }
        and: { second.isEmpty } and: { File.exists(engine.scratchPath(slot).standardizePath) },
        "record: a scratch take that cannot be written is reported with its record number (reports % for record %, file written %, % frames; then %)".format(
            first, number, written, engine.bufferFrames[slot], second));
});
test.("record: a loop recording's peaks file refreshes every peakRefreshSeconds without a bufferState report", {
    var loopSeconds = 0.25, before, framesBefore, refreshes, reportsAfter, slot = 2, source;
    // counted from 0.1 s after the command (after the arming's write of the
    // new length): the refreshes come peakRefreshSeconds apart from
    // arming, so the read 1.7 s after it sees 3, or 4 if sclang was held
    // past the fourth (#379). Each refresh writes, finds its overview
    // unchanged, or holds a changed one back (#523): all three count
    source = noiseSource.value;
    h.awaitSync;
    record.(slot, loopSeconds, 1.0, 0, 0, 0, 1);
    settle.(0.1);
    before = peakCountsNow.value;
    framesBefore = engine.bufferFrames[slot];
    1.6.wait; h.awaitSync;
    refreshes = [\refreshes, \unchanged, \held].sum({ arg key; peakCountSince.(before, key) });
    reportsAfter = peakCountSince.(before, \reports);
    h.command(\stopRecord, slot);
    waitDone.(slot, 2);
    source.free; h.awaitSync;
    check.([3, 4].includes(refreshes) and: { reportsAfter == 0 } and: { engine.bufferFrames[slot] == framesBefore },
        "record: a loop recording's peaks file refreshes every peakRefreshSeconds without a bufferState report (% refreshes, % reports, frames %)".format(
            refreshes, reportsAfter, engine.bufferFrames[slot]));
});
// #523: a refresh writes the card only when the overview it would write
// differs from the slot's file (a loop left recording silence, or one
// whose bins have saturated, writes nothing), a changing overview at most
// every peakWriteSeconds (2 s: a live loop's bins change every pass), and
// the take's end always writes. A loop of silence for 1.6 s: 3 or 4
// refreshes, none written; then noise for 6 s: 12 refreshes, written at
// most once per 2 s (2 or 3 in the window), the rest held back
test.("record: a loop recording's refresh writes its peaks file only when the overview changed, at most every 2 s", {
    var slot = 3, before, silentWrites, silentSkips, noisyWrites, noisySkips, noisyHeld, endWrites, source, peaksPath = engine.peaksPath(3).standardizePath;
    record.(slot, 0.25, 1.0, 0, 0, 0, 1);
    settle.(0.1);
    before = peakCountsNow.value;
    1.6.wait; h.awaitSync;
    silentWrites = peakCountSince.(before, \refreshes);
    silentSkips = peakCountSince.(before, \unchanged);
    source = noiseSource.value;
    h.awaitSync;
    before = peakCountsNow.value;
    6.wait; h.awaitSync;
    noisyWrites = peakCountSince.(before, \refreshes);
    noisySkips = peakCountSince.(before, \unchanged);
    noisyHeld = peakCountSince.(before, \held);
    before = peakCountsNow.value;
    h.command(\stopRecord, slot);
    waitDone.(slot, 2);
    endWrites = peakCountSince.(before, \reports);
    source.free; h.awaitSync;
    check.((silentWrites == 0) and: { [3, 4].includes(silentSkips) } and: { [2, 3].includes(noisyWrites) } and: { noisySkips == 0 }
        and: { noisyHeld >= 8 } and: { endWrites == 1 } and: { File.exists(peaksPath) },
        "record: a loop recording's refresh writes its peaks file only when the overview changed, at most every 2 s (silence: % written, % unchanged; noise over 6 s: % written, % held, % unchanged; the end: % written)".format(
            silentWrites, silentSkips, noisyWrites, noisyHeld, noisySkips, endWrites));
});

// #210: a refresh used to rename its .part through a subprocess of its own,
// whose fork held sclang for 4-6 ms here (2.5 ms per 130 MB of sclang, so
// more on a Pi), and a command arriving then waited for it. A refresh now
// hands its rename to the mover and goes on, so a command sent as a
// refresh's write starts is handled once that one refresh's step is done,
// with its rename still the mover's. Counted, not timed, so a loaded
// machine cannot fail it (#964): ten rounds, each with the mover held
// (kill -STOP, so no rename it holds can end), a ping sent and then one
// refresh (writeRecordPeaks, the refresh's own write, on a slot a take
// filled with noise: every write changes its file, #523); at the ping's
// handling the refresh's rename is still in the mover. What catches a
// refresh that holds sclang for its rename is that pair: the mover's
// pending count one more (a refresh renaming by a subprocess of its own,
// unixCmd or systemCmd, never adds to it) and the refresh's .part still
// there (a rename done inside the refresh's step, systemCmd, has moved
// it). The refreshes and generations counted since the send are printed
// only: writeRecordPeaks counts its refresh before the check's routine
// yields, so they are 1 whatever the refresh does. No take records during
// the rounds, so no refresh of the engine's own comes between a ping and
// its handling.
test.("record: a command sent during a peaks refresh is handled with the refresh's rename still under way (#210, #964)", {
    var slot = 2, rounds = 10, counters = state[\peakWrites], mover = engine.areaState[\waveform][\mover];
    var results = List.new(rounds), ping, usable, source = noiseSource.value, good, round;
    var path = File.realpath(engine.peaksPath(slot).dirname) +/+ engine.peaksPath(slot).basename;
    h.awaitSync;
    record.(slot, 0.25, 1.0);
    waitDone.(slot, 2);
    source.free; h.awaitSync;
    // the take's scratch write ended, so no rename of its own comes in a round
    h.waitFor({ engine.writeGenerations.isEmpty and: { engine.pathRenames.isEmpty } });
    usable = mover.notNil and: { mover[\alive] };
    ping = OSCFunc({ arg msg;
        var each = results[msg[1].asInteger];
        if (each.notNil and: { each[\heard].isNil }) {
            each[\heard] = true;
            each[\refreshes] = counters[\refreshes] - each[\refreshesBefore];
            each[\pending] = mover[\pending] - each[\pendingBefore];
            each[\partThere] = engine.pathRenames[path].notNil and: { File.exists(path ++ "." ++ engine.pathRenames[path][\token] ++ ".part") };
            each[\generation] = engine.areaState[\waveform][\generation] - each[\generationBefore];
        };
    }, '/strataCheckRefreshPing');
    if (usable) {
        rounds.do({ arg number;
            h.waitFor({ mover[\pending] == 0 });
            ("kill -STOP " ++ mover[\pid]).systemCmd;
            protect {
                round = (refreshesBefore: counters[\refreshes], pendingBefore: mover[\pending], generationBefore: engine.areaState[\waveform][\generation]);
                results.add(round);
                NetAddr.localAddr.sendMsg('/strataCheckRefreshPing', number);
                engine.writeRecordPeaks(slot, engine.bufferFrames[slot], nil);
                h.waitFor({ round[\heard].notNil }, 0.5);
            } { ("kill -CONT " ++ mover[\pid]).systemCmd };
        });
        h.waitFor({ mover[\pending] == 0 });
    };
    ping.free;
    good = results.count({ arg each;
        (each[\heard] == true) and: { each[\pending] == 1 } and: { each[\partThere] == true }
    });
    check.(usable and: { results.size == rounds } and: { good == rounds },
        "record: a command sent during a peaks refresh is handled with the refresh's rename still under way (#210, #964; mover %, % of % rounds: heard %, refreshes since the send %, generations since the send %, renames in the mover %, .part there %)".format(
            usable, good, rounds, results.collect({ arg each; each[\heard] ? false }).asArray, results.collect({ arg each; each[\refreshes] }).asArray,
            results.collect({ arg each; each[\generation] }).asArray, results.collect({ arg each; each[\pending] }).asArray,
            results.collect({ arg each; each[\partThere] }).asArray));
    reset.(slot);
});

// 3.7's slot gain (design §4.4): every kind of recording sets its slot's
// gain back to 1 where its take is prepared (prepareTake), before its
// record synth can write, and a live reader of the slot gets it at once: a
// replace take, an overdub (feedback), a loop recording and an armed take
// (its record synth is sent at once and writes a pre-roll from before its
// crossing) at the command; a synced take only at its preparation, just
// before its start, so a normalized slot keeps its gain through the wait
// (the final review's engine Minor 2), and a synced take stopped before
// then leaves the gain alone
{
    var slot = 3, voice = 4, gains = engine.areaState[\buffers][\gains], results = List.new, synced = List.new;
    var path = h.tempDir +/+ "record-gain.wav";
    var liveGain = { engine.synths[engine.grainKey(voice)] !? { arg synth; h.getControl(synth, \slotGain) } };
    // audio at the server's rate, so an overdub and a loop recording are playable
    h.writeTestFile(path, sampleRate, (sampleRate * 0.5).round.asInteger, [0.1, 0.1]);
    h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
    h.command(\setGrainSource, voice, slot + 1);
    h.command(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync;
    [[\replace, 0, 0, 0, 0], [\overdub, 0.5, 0, 0, 0], [\loop, 0, 1, 0, 0], [\armed, 0, 0, 0.5, 0]].do({ arg kind;
        var kept, live;
        h.command(\setSlotGain, slot, 4.0);
        h.awaitSync;
        record.(slot, 0.2, 1.0, kind[1], 0, kind[3], kind[2], kind[4]);
        kept = gains[slot];
        h.awaitSync;
        live = liveGain.value;
        results.add([kind[0], kept, live]);
        h.command(\stopRecord, slot);
        waitDone.(slot, 2);
    });
    check.(results.every({ arg each; (each[1] == 1) and: { each[2] == 1 } }),
        "record: a recording with no delay sets the slot's gain to 1 at its command ([kind, kept, live]: %)".format(results.asArray));
    // a synced overdub and a synced replace take, 1 s ahead: still 4 during
    // the wait, 1 once prepared; then a synced take stopped in its wait
    [[\overdub, 0.5], [\replace, 0]].do({ arg kind;
        var waiting, waitingLive, prepared, preparedLive;
        h.command(\setSlotGain, slot, 4.0);
        h.awaitSync;
        record.(slot, 0.2, 1.0, kind[1], 0, 0, 0, 1.0);
        0.4.wait;
        h.awaitSync;
        waiting = gains[slot];
        waitingLive = liveGain.value;
        1.0.wait;
        h.awaitSync;
        prepared = gains[slot];
        preparedLive = liveGain.value;
        synced.add([kind[0], waiting, waitingLive, prepared, preparedLive]);
        h.command(\stopRecord, slot);
        waitDone.(slot, 2);
    });
    h.command(\loadBuffer, slot, path, 0); h.awaitLoad(slot);
    h.command(\setSlotGain, slot, 4.0);
    h.awaitSync;
    record.(slot, 0.2, 1.0, 0.5, 0, 0, 0, 1.0);
    0.2.wait;
    h.command(\stopRecord, slot);
    1.2.wait;
    h.awaitSync;
    synced.add([\stopped, gains[slot], liveGain.value]);
    check.(synced[0 .. 1].every({ arg each; (each[1] == 4) and: { each[2] == 4 } and: { each[3] == 1 } and: { each[4] == 1 } })
        and: { synced[2][1] == 4 } and: { synced[2][2] == 4 },
        "record: a synced recording keeps the slot's gain through its wait and sets it to 1 at its preparation, and one stopped before then leaves it ([kind, waiting, live, prepared, live]: %)".format(synced.asArray));
    h.command(\voiceOff, voice);
    h.stopAllVoices;
    h.command(\setGrainSource, voice, 0);
    reset.(slot);
    File.delete(path);
}.value;

guardBus.free;
engine.recordStatePoll.stop;
engine.takeWriteFailedPoll.stop;
h.stopAllVoices;
engine.numBuffers.do({ arg slot; h.command(\clearBuffer, slot) });
h.teardownSync("clear recording slots after area");
}
