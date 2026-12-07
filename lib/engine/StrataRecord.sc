// StrataRecord.sc
// The record area: the recording synth and commands, the tap group (every
// recording, and the persistent pre-master tap, run after the master), the
// record heads the grain synths read and steer around (slotHeadGuard), the
// voice tap buses and the recordState and takeWriteFailed polls. Replace takes behave as 3.2's
// (the slot fades, empties and reads 0 s until the take ends); every other
// recording is playable (feedback, loop, armed by level or delay; the slot
// keeps playing while it records). See docs/notes/engine/record.md.

+ Engine_Strata {
    // The record area (order 130)
    strataAreaRecord {
        ^(
            order: 130,
            allocState: { this.areaCall(\allocRecordState) },
            addDefs: { this.areaCall(\addRecordDefs); [] },
            addCommands: { this.areaCall(\addRecordCommands) },
            start: { this.areaCall(\startRecordTaps) },
            stop: { this.areaCall(\stopRecords) },
            free: { this.areaCall(\freeRecordState) },
            effectKeys: [\tapPreMaster]
        )
    }

    // A record synth's fade at each end of a recording (seconds)
    recordFadeSeconds { ^0.005 }
    // How far before a level crossing a take armed by level starts (seconds; a fixed DelayN)
    recordPrerollSeconds { ^0.01 }
    // Frames around the head a grain may not start in: the 5 ms fade plus
    // one block, for the block-rate head (slotHeadGuard)
    recordGuardFrames { ^(this.recordFadeSeconds * context.server.sampleRate).round.asInteger + context.server.options.blockSize }
    // How much before a synced take its slot is prepared (faded, emptied),
    // beside the fade itself: covers zeroing a 300 s slot on a Pi 4
    recordPrepMargin { ^0.15 }
    // The longest a recordBuffer can have waited for sclang (s) before its
    // send time counts as unknown: a working system never comes near it
    recordSendWaitLimit { ^10 }
    // How far ahead of sclang's wall clock a send time can read and count
    // as just sent (s): a float32 rounds sent by up to 31 us at 1000 s
    recordSendLead { ^0.001 }
    // Grace after a record notification is due. Also the probe interval
    // while a threshold legitimately waits for its first crossing.
    recordCheckWait { ^0.5 }
    // The frame bus distinguishes a paused/uncreated node from one that
    // has calculated but still waits for its threshold. Zero is a real
    // count (the first armed block).
    recordNotRunning { ^ -2 }
    recordWaiting { ^ -1 }
    // How often a playable recording's overview is read, to rewrite its
    // peaks file when it changed
    peakRefreshSeconds { ^0.5 }
    // The least time between two of those writes (s): a loop recording a
    // live source changes its overview every pass, and the card is written
    // at most this often (#523); Lua rereads as often (WAVEFORMS)
    peakWriteSeconds { ^2 }

    allocRecordState {
        var state = areaState[\record], server = context.server;
        var headBus = { Bus.control(server, 2).setn([-1, 0]) };
        recordSynths = Array.newClear(numBuffers);
        recordFrameBuses = Array.fill(numBuffers, { Bus.control(server, 1) });
        stopReplies = Array.newClear(numBuffers);
        state[\recordCounts] = Array.fill(numBuffers, 0);
        // Per slot: the head frame and the record length D (slotHeadGuard
        // reads them through recHeadBus), -1 and 0 while idle; and one
        // head that always reads -1 and 0, the grain defs' default
        state[\headBuses] = Array.fill(numBuffers, headBus);
        state[\idleHead] = headBus.value;
        // Per voice: the voice's whole output before the sends, written by
        // the mix stage (0c), never a grain synth; the sink is the default
        // of its tapOut control, so no tap ever writes audio bus 0
        state[\voiceTaps] = Array.fill(numVoices, { Bus.audio(server, 2) });
        state[\tapSink] = Bus.audio(server, 2);
        // No writer: a paused threshold recorder must initialize its
        // follower and pre-roll with silence before the scheduled start.
        state[\silentInput] = Bus.audio(server, 2);
        // What \strataRecord reads for the pre-master source
        state[\preMasterBus] = Bus.audio(server, 2);
        // Per slot: the recording in progress or waiting to start (an Event, or nil)
        state[\takes] = Array.newClear(numBuffers);
        state[\peakWrites] = (reports: 0, refreshes: 0, unchanged: 0, held: 0, waiting: 0);
    }

    addRecordDefs {
        var fade = this.recordFadeSeconds, preroll = this.recordPrerollSeconds;
        var points = this.waveformPoints, waiting = this.recordWaiting;
        var sampleRate = context.server.sampleRate, fadeFrames = fade * sampleRate;
        // The master's own sum (masterSum: the filtered dry bus and the
        // delay and reverb returns, times masterSumGain), for the pre-master
        // record source, before drift, the limiter and the saturator. A bypassed delay or reverb leaves its bus unwritten,
        // which In.ar reads as silence, exactly as the master does.
        SynthDef(\strataTapPreMaster, {
            arg out, in, delayIn, reverbIn;
            Out.ar(out, this.masterSum(in, delayIn, reverbIn));
        }).add;

        // One recording into a slot's buffer pair (design 3.3, section 1.4).
        // Armed at once, or once the source's level passes threshold (with a
        // 10 ms pre-roll, the source through a fixed DelayN, only then).
        // Writes old x keep + new x rec at the head, a Phasor over [0, frames)
        // from arming: rec is a 5 ms ASR on gate x armed (fades in and out,
        // no step at the seam), and a one-shot's tail fades over its last
        // 5 ms, so it ends on its length. loop wraps at frames until gated
        // off. Writes its head and D to headOut (-1 and 0 before arming, for
        // slotHeadGuard), its frames so far to framesOut (read by stopRecord),
        // and the slot's peak bins into peakBuf.
        SynthDef(\strataRecord, {
            arg in, bufnumL, bufnumR, level=1, feedback=0, loop=0, frames=1, peakFrames=1, peakBuf=0,
            framesOut=0, headOut=0, gate=1, replyID=0;
            // The threshold is fixed at creation. A scalar zero delay makes
            // DelayN pass its input through on the same sample.
            var threshold = \threshold.ir(0);
            var source = In.ar(in, 2) * level;
            var loudest = source[0].abs.max(source[1].abs);
            // (a threshold of 0 arms at once: the follower plus a tiny offset is always over it)
            var envelopeGate = this.openedGate(gate);
            // 3.13 retains the latch set by the constructor of a paused
            // node. Cancel that crossing if its first running block is
            // gated off. openedGate differs from the 0/1 gate only there.
            // Reuse the envelope's gate so the recorder stays within 24 KB.
            var armed = SetResetFF.kr((Amplitude.kr(loudest, 0.001, 0.05) + 1e-6 > threshold) * gate,
                envelopeGate - gate);
            var sig = DelayN.ar(source, preroll, (threshold > 0) * preroll);
            // Runs only once armed, from 0 (so it reads 0 until then), over
            // [0, frames)
            var phase = Phasor.ar(0, armed, 0, frames);
            var head = A2K.kr(phase);
            // The record level: a 5 ms fade in at arming and out at gate 0;
            // a one-shot's release starts 5 ms before frames, per sample, so
            // it ends on its length (and frees: the last frames write
            // nothing, the head wrapping under an env of 0)
            var hold = (phase < (frames - fadeFrames)).max(loop);
            // The envelope can initialize before a paused node receives
            // gate 0. Until a running block actually arms, its write gain
            // stays zero even if the envelope has a residual first value.
            var envelope = EnvGen.ar(Env.asr(fade, 1, fade, \lin), envelopeGate * armed * hold, doneAction: 2);
            // The stopped phasor already supplies exact audio-rate zero.
            var rec = Select.ar(armed, [phase, envelope]);
            var keep = rec.madd(feedback - 1, 1);
            var fresh = sig * rec;
            // One bin per waveformPoints of peakFrames; while the head is in
            // a bin, its peak is the old peak (latched as the head enters it,
            // in the first block for bin 0) x feedback, plus the largest
            // sample written since (both channels: the signal after the
            // pre-roll, times the record level). Nothing is written before
            // arming
            var bin = (head * points / peakFrames).floor;
            var entering = BinaryOpUGen('!=', bin, Delay1.kr(bin)) + Impulse.kr(0);
            var stored = BufRd.kr(1, peakBuf, bin, 1, 1);
            var oldPeak = Latch.kr(stored, entering);
            var peak = Peak.kr(fresh[0], entering).max(Peak.kr(fresh[1], entering));
            BufWr.kr(Select.kr(armed, [stored, ((oldPeak * feedback) + peak).min(1)]), peakBuf, bin, 1);
            [bufnumL, bufnumR].do({ arg bufnum, channel;
                var old = BufRd.ar(1, bufnum, phase, 1, 1);
                BufWr.ar((old * keep) + fresh[channel], bufnum, phase, 1);
            });
            // the frames written before this block, counted from arming
            // (sclang adds the block), which a one-shot's head, wrapping
            // under a stop's release, would not give
            Out.kr(framesOut, Select.kr(armed, [waiting, Sweep.kr(armed, sampleRate)]));
            Out.kr(headOut, Select.kr(armed, [[-1, 0], [head, frames]]));
            SendReply.kr(armed, '/strataRecord', 0, replyID);
        }).add;
    }

    addRecordCommands {
        // slot index, seconds, level, feedback, source, threshold, loop,
        // delay, sent. sclang runs a command when it gets to it (after a
        // file's check, a chunk of a write), so sent, Lua's wall clock modulo
        // 1000 s at the send, says how long it waited: a synced take's delay
        // runs from the send (#376, #565). A command without sent (h.command's
        // eight arguments, nil) counts from when sclang handles it
        this.addCommand(\recordBuffer, "ifffififf", { arg msg;
            this.areaCall(\recordSlot, msg[1], msg[2], msg[3], msg[4], msg[5], msg[6], msg[7], msg[8], msg[9]);
        });

        // Lua assigns the identity before sending. A dropped start cannot
        // shift the poll numbers of subsequent takes on that slot.
        this.addCommand(\recordBufferRequest, "ifffififfi", { arg msg;
            if (msg[10].isInteger and: { msg[10].inclusivelyBetween(1, this.maxRecordNumber) }) {
                this.areaCall(\recordSlot, msg[1], msg[2], msg[3], msg[4], msg[5], msg[6], msg[7], msg[8], msg[9], msg[10]);
            };
        });

        // A paced start following an unconfirmed file carries the sender's
        // load count in this same datagram, including when the file was lost.
        this.addCommand(\recordBufferAfterLoad, "ifffififfiii", { arg msg;
            var request = msg[10], numbered = msg[11], load = msg[12];
            if (load.isInteger and: { load.inclusivelyBetween(0, this.commandCountModulus - 1) } and: {
                ((numbered == 0) and: { request == 0 }) or: {
                    (numbered == 1) and: { request.isInteger and: { request.inclusivelyBetween(1, this.maxRecordNumber) } }
                }
            }) {
                this.areaCall(\recordSlot, msg[1], msg[2], msg[3], msg[4], msg[5], msg[6], msg[7], msg[8], msg[9],
                    if (numbered == 1) { request }, load);
            };
        });

        // End a recording now, with its fade, keeping what was captured;
        // cancels one that has not started
        this.addCommand(\stopRecord, "i", { arg msg;
            this.areaCall(\stopRecordSlot, msg[1]);
        });

        // One message per change of a recording's state (recordStateValue).
        // Not periodic.
        areaState[\record][\statePoll] = this.addPoll(\recordState, { this.recordStatePoll.value ? 0.0 }, false);

        // One message per recording that ended and was kept but whose
        // scratch take could not be written (takeWriteFailedValue), sent
        // when the write ends (#312). Not periodic; a value request resends
        // the last report (Lua ignores a repeat).
        areaState[\record][\writeFailedPoll] = this.addPoll(\takeWriteFailed, { this.takeWriteFailedPoll.value ? 0.0 }, false);
    }

    maxRecordNumber { ^(16777216 div: (4 * numBuffers)) - 1 }

    recordStatePoll { ^areaState[\record][\statePoll] }
    takeWriteFailedPoll { ^areaState[\record][\writeFailedPoll] }

    // One float (matron's /poll/value is typed "if"): record number *
    // numBuffers + slot index in magnitude. A legacy take reports positive,
    // a numbered take negative, as in recordState. 0.0 before any
    // report names record 0, never sent
    takeWriteFailedValue { arg index, number;
        ^(((number.abs * numBuffers) + index) * number.sign).asFloat
    }

    // The tap group and its first node, and the reply that says a recording
    // has armed. Started after the effects area's master (order 130).
    startRecordTaps {
        var state = areaState[\record];
        // the group and its tap in one bundle (#1386: startPersistent)
        this.areaCall(\startPersistent, {
            state[\tapGroup] = Group.tail(context.xg);
            synths[\tapPreMaster] = Synth(\strataTapPreMaster, [\out, state[\preMasterBus], \in, filterBus, \delayIn, delayBus,
                \reverbIn, reverbBus], state[\tapGroup], \addToHead);
        });
        state[\armReplies] = OSCFunc({ arg msg;
            var index = msg[2].asInteger, take = if (this.validBuffer(index)) { state[\takes][index] };
            // only this take's synth (another engine on the same server has its own)
            if (take.notNil and: { take[\synth].nodeID == msg[1] }) { this.areaCall(\takeArmed, index, take) };
        }, '/strataRecord', context.server.addr);
    }

    // The record area's nodes: the recordings first (none completes and
    // writes on free), then the tap (a persistent synth) and its group
    stopRecords {
        var state = areaState[\record];
        numBuffers.do({ arg index; this.stopRecording(index) });
        state[\armReplies] !? { state[\armReplies].free };
        synths[\tapPreMaster] !? { synths[\tapPreMaster].free; synths.removeAt(\tapPreMaster) };
        state[\tapGroup] !? { state[\tapGroup].free };
    }

    freeRecordState {
        var state = areaState[\record];
        recordFrameBuses.do({ arg bus; bus.free });
        state[\headBuses].do({ arg bus; bus.free });
        state[\idleHead].free;
        state[\voiceTaps].do({ arg bus; bus.free });
        state[\tapSink].free;
        state[\silentInput].free;
        state[\preMasterBus].free;
    }

    // A recording's state as one float (matron's /poll/value is typed "if"):
    // ((record number * 4) + state) * numBuffers + slot index; state 0 armed,
    // 1 recording, 2 ended and kept, 3 canceled
    recordStateValue { arg index, number, state;
        ^((((number.abs * 4) + state) * numBuffers + index) * number.sign).asFloat
    }

    reportRecordState { arg index, number, state;
        this.recordStatePoll.update(this.recordStateValue(index, number, state));
    }

    // A slot's record head bus: the frame the recording writes and the
    // record length D, -1 and 0 while idle. Every strataGrainBuf reads its
    // slot's (slotLengthPairs)
    slotHeadBus { arg index;
        ^areaState[\record][\headBuses][index]
    }

    // The bus a record source reads: 0 input, 1 pre-master, 2 post-master
    // (norns' output bus), 3-9 voice 1-7; any other source records the input
    recordSourceBus { arg source;
        var state = areaState[\record];
        ^case
        { source == 1 } { state[\preMasterBus] }
        { source == 2 } { context.out_b }
        { source.isInteger and: { source.inclusivelyBetween(3, 2 + numVoices) } } { state[\voiceTaps][source - 3] }
        { inputBus }
    }

    // The frame a buffer grain starts at (slotGrainPos), moved behind the
    // record head when its life would carry it across the head (design 3.3,
    // section 1.5). The head moves one frame per output frame, a grain |r| frames
    // of the slot per output frame (rate is that read rate, signed: never
    // GrainBuf's rate argument, which the server's BufRateScale divides)
    // for L = durFrames / |r| output frames
    // (|r| floored at 0.001, as readRate is), so a start s is in danger when
    //   forward (r >= 0): [h - m - max(r - 1, 0) * L, h + m + max(1 - r, 0) * L]
    //   reverse (r < 0):  [h - m,                     h + m + (|r| + 1) * L]
    // (which is one formula: below = m + max(r - 1, 0) L, above = m + max(1 - r, 0) L
    // for any r). m is recordGuardFrames (the block-rate head). Distances
    // are modulo D (the head wraps there in loop mode); a start past D is
    // never in danger, and head -1 (no recording) passes frame through. A
    // start in the zone moves to its lower edge, the newest audio just behind
    // the head, clipped to slotGrainPos's own range so it never leaves the
    // valid region. The head is sampled once per block (Latch with a
    // block-rate tick), never interpolated: the bus reads a block-rate
    // staircase whose wrap would otherwise sweep the zone across the slot
    // during the block it wraps in.
    slotHeadGuard { arg frame, lowest, highest, rate, durFrames, recHead, readRate;
        var inputs = In.kr(recHead, 2);
        var tick = Impulse.ar(ControlRate.ir);
        var head = Latch.ar(inputs[0], tick), length = Latch.ar(inputs[1], tick).max(1);
        var margin = this.recordGuardFrames;
        var life = durFrames / (readRate ?? { rate.abs.max(0.001) });
        var relative = rate - 1;
        var below = margin + (relative.max(0) * life);
        var width = (2 * margin) + (relative.abs * life);
        var edge = head - below;
        var distance = (frame - edge).wrap(0, length);
        var inZone = (head >= 0) * (frame < length) * (distance <= width);
        // the lower edge, inside slotGrainPos's range; if that range pushes
        // it back into the zone (a reverse grain too close to frame 0 to fit
        // behind the head) the zone's upper edge instead, when it fits
        var wrapped = edge.wrap(0, length);
        var lower = wrapped.clip(lowest, highest);
        var stillIn = ((lower - wrapped).abs > 0.5) * ((lower - edge).wrap(0, length) <= width);
        var moved = Select.ar(stillIn, [lower, (edge + width).clip(lowest, highest)]);
        ^Select.ar(inZone, [frame, moved])
    }

    // Free a recording now and forget it. A recording canceled by a load,
    // clear or a newer recording (including one still waiting to start, or
    // in its stop fade) reports "canceled". A take that is ending
    // (takeEnding: its synth has freed, its frame count or peaks are still
    // awaited) recorded all it was going to: it reports "ended" (#890), and
    // the steps it had left are dropped with the caller's slot change
    // (slotChanges). It leaves the slot as the take left it; each caller
    // then reports the slot's length (bufferChanged), so Lua learns which
    stopRecording { arg index;
        var synth = recordSynths[index], state = areaState[\record], take = state[\takes][index];
        var ending = this.takeEnding(index);
        recordSynths[index] = nil;
        if (take.notNil) {
            state[\takes][index] = nil;
            this.clearTakeCheck(take);
            this.forgetTakeStart(take);
            // a stop that was sent but never armed leaves no frame count to await
            if (stopReplies[index] == take[\change]) { stopReplies[index] = nil };
            // never armed: the slot keeps its length, so it gets back the
            // overview the take's start had put on the record length (#313)
            if (take[\started].not and: { take[\peaksBefore].notNil }) { this.storeSlotPeaks(index, take[\peaksBefore]) };
            this.reportRecordState(index, take[\number], if (ending) { 2 } { 3 });
            // a recording queued behind an ending take never starts (#966)
            take[\queued] !? { arg queued; this.reportRecordState(index, queued[\number], 3) };
        };
        // its take may have just completed (sendToSynth); free(false) marks
        // it freed. The head goes back to idle after the free (in order on
        // the server), so a retake waiting for its delay or its level never
        // leaves the grains steering around this one's head
        if (synth.notNil and: { synth.isPlaying }) {
            this.endFailedStart(synth);
            synth.free(false);
            this.slotHeadBus(index).setn([-1, 0]);
        };
    }

    // true while a recording runs or waits to start in the slot, or one
    // stopRecord ended still awaits its frame count (stopReplies)
    slotRecording { arg index;
        ^recordSynths[index].notNil or: { stopReplies[index].notNil }
    }

    // true while the slot's take is ending (#890): its record synth has
    // freed (a one-shot at its length, a stop's fade; recordSynthFreed) and
    // the take still waits for its frame count or its peaks file (endTake).
    // Read from the two records, never kept: the take is in takes and its
    // synth no longer in recordSynths (every other phase has it there, from
    // recordSlot until the free)
    takeEnding { arg index;
        ^areaState[\record][\takes][index].notNil and: { recordSynths[index].isNil }
    }

    // A one-shot can have freed before its real /n_end is dispatched.
    // Before its earliest possible end, preserve synchronous supersession.
    // The server can calculate a timestamped block ahead of the clock.
    takeMayHaveEnded { arg index;
        var take = areaState[\record][\takes][index], server = context.server;
        var block = server.options.blockSize / server.sampleRate;
        if (take.isNil or: { recordSynths[index].isNil } or: { take[\sent] != true }) { ^false };
        // The start report itself can have been lost. For a one-shot the
        // earliest completion is still bounded by the scheduled start.
        // A genuinely live stop fade is superseded immediately; once it
        // may have completed check the node, even for a stopped loop.
        ^((take[\loop] == 0) and: {
            thisThread.seconds + server.latency + (2 * block) >= (take[\startAt] + (take[\frames] / server.sampleRate))
        }) or: {
            take[\stopAt].notNil and: { Main.elapsedTime >= (take[\stopAt] + this.recordFadeSeconds - block) }
        }
    }

    // The engine's tree for a take's end (resolveTakeEnd, checkTakeEnd):
    // action gets the node ids, or nil when the query gave up. A full
    // waiting room asks the server nothing, so its answer says nothing
    // about the record synth (#1810): the tree is asked again
    // treeGatherSeconds later, until a query takes it (the room empties as
    // each bounded query ends), while the take is still its slot's (synth
    // and change, as action judges it). Once it is not, action gets nil at
    // once: it judges nothing then and only goes on (a rejected load's
    // report). Nothing more after the engine's stop
    askTakeTree { arg index, synth, change, action;
        this.askTree({ arg ids, query, full = false;
            case
            { full != true } { action.value(ids) }
            { (recordSynths[index] === synth).not or: { slotChanges[index] != change } } { action.value(nil) }
            { this.pastStop.not } {
                SystemClock.sched(this.treeGatherSeconds, {
                    this.areaCall(\askTakeTree, index, synth, change, action);
                    nil
                });
            };
        });
    }

    // Resolve ownership before a rejected load or a playable recording
    // can discard a one-shot. If the query gives up, end at the real
    // frame count as the watchdog does; a full waiting room is no answer
    // and asks again (askTakeTree). A subsequent change always wins.
    resolveTakeEnd { arg index, take, after;
        var change = take[\change], synth = take[\synth];
        this.askTakeTree(index, synth, change, { arg ids;
            if ((recordSynths[index] === synth) and: { slotChanges[index] == change }
                and: { ids.isNil or: { ids.includes(synth.nodeID).not } }) {
                if (ids.isNil) { take[\stopping] = true };
                this.endFailedStart(synth);
            };
            if (this.pastStop.not) { after.value };
        });
    }

    // A load cancels the slot's recording: it never completes, and the slot
    // is left as the take left it: untouched before its preparation (a
    // synced replace take still waiting, a playable recording), empty after
    // it. "canceled" is followed by the slot's length (bufferChanged), which
    // tells Lua which. The change also drops the awaited frame count
    // (stopReplies) and supersedes the loads up to throughLoad (every load
    // sent so far unless given: a long file's load passes the load before
    // its own, so it can still take effect after its check)
    cancelSlotRecording { arg index, throughLoad;
        this.stopRecording(index);
        this.slotChanged(index, throughLoad);
        this.bufferChanged(index);
    }

    // Whether sent is a send time: Lua's wall clock modulo 1000 s, so 0 to
    // 1000 (1000 itself a float32's rounding of a time just under it). nil,
    // a negative or NaN sent (a check's direct command), or one past 1000
    // or infinite (never Lua's) is none
    recordSendKnown { arg sent;
        ^sent.notNil and: { sent.isNaN.not } and: { sent >= 0 } and: { sent <= 1000 }
    }

    // How long a recordBuffer waited before sclang handled it (s): sclang's
    // wall clock (seconds, whole or modulo 1000) less sent, Lua's wall clock
    // modulo 1000 s at the send, wrapped into [0, 1000), so a send at 999.99
    // read at 0.01 waited 0.02 s. matron and sclang read one system clock.
    // A sent up to recordSendLead ahead counts as just sent (0). nil when
    // unknown: no send time (recordSendKnown), or a wait over
    // recordSendWaitLimit
    recordSendWait { arg sent, wallNow;
        var wait;
        if (this.recordSendKnown(sent).not) { ^nil };
        wait = ((wallNow % 1000) - sent) % 1000;
        if (wait > (1000 - this.recordSendLead)) { ^0 };
        if (wait > this.recordSendWaitLimit) { ^nil };
        ^wait
    }

    // When a recordBuffer was sent, in sclang's time (the elapsed time a
    // timestamped bundle and SystemClock count in): the elapsed time and
    // the wall clock read together, less the wait (recordSendWait), never
    // after now (the logical time sclang handles the command at, tens of us
    // before them), so a take with no delay never waits for a timestamp.
    // With the wait unknown, now; a send time over recordSendWaitLimit old
    // is posted too (and kept in areaState[\record][\lastSendLine], which
    // the check reads)
    recordSendStart { arg index, sent, now;
        var wall = Date.getDate.rawSeconds, elapsed = Main.elapsedTime, wait = this.recordSendWait(sent, wall), line;
        if (wait.notNil) { ^(elapsed - wait).min(now) };
        if (this.recordSendKnown(sent)) {
            line = "strata: buffer % recording sent % s before sclang read it (over % s): its delay runs from now".format(
                index + 1, (((wall % 1000) - sent) % 1000).round(0.001), this.recordSendWaitLimit);
            areaState[\record][\lastSendLine] = line;
            postln(line);
        };
        ^now
    }

    // Start a recording into a slot, replacing whatever was recording in it
    // (design 3.3, section 1.2). A replace take (feedback 0 and no loop, or a
    // slot holding audio at another sample rate: the slot would play the old
    // and the new audio at different pitches) empties its slot, the voices
    // reading it fade first (afterSlotFade), and reads 0 s until it ends.
    // Any other recording is playable: the slot keeps playing; an empty slot
    // is zeroed first, one that holds audio is left alone and at the
    // recording's start its valid length becomes the longer of its own and
    // the record length. A delay (seconds, Lua's clock sync) starts the
    // record synth by a timestamped bundle that long after the command was
    // sent (sent: Lua's wall clock modulo 1000 s, recordSendWait, #565;
    // negative or nil: from when sclang handles the command, its logical
    // time); a synced replace take prepares its slot only
    // just before it (bufferFadeWait + recordPrepMargin before), so the
    // slot keeps playing until then. threshold > 0 arms the take until the
    // source's level starts it.
    // Every delayed step (the preparation, the start) runs only if nothing
    // changed the slot meanwhile (slotChanges): a later load, clear or
    // recording always wins.
    // A playable recording sent while a replace take is ending (takeEnding,
    // the slot still reading 0 frames: the take has not announced its
    // length) waits for that take's end (#966): it is queued in the take
    // (\queued: its record number and its start), the take completes in
    // full, and endTake then starts it, judged on the take's frames.
    recordSlot { arg index, seconds, level, feedback = 0, source = 0, threshold = 0, loop = 0, delay = 0, sent, requestNumber, precedingLoad;
        var state, server = context.server, frames, number, ending, queued, throughLoad, now = thisThread.seconds, startAt;
        if (this.validBuffer(index).not) { ^this };
        // delay after the send, never more than delay after now (read first,
        // before the work below)
        startAt = this.recordSendStart(index, sent, now) + delay.max(0);
        state = areaState[\record];
        // The nine-argument command still allocates its own next number.
        number = requestNumber ?? { (state[\recordCounts][index] % this.maxRecordNumber) + 1 };
        state[\recordCounts][index] = number;
        // A superseded legacy take can have the same numeric ID as the
        // new request. Its positive polls must remain distinct throughout
        // asynchronous arming, completion and scratch writing.
        if (requestNumber.notNil) { number = number.neg };
        frames = (seconds * server.sampleRate).round.asInteger.clip(0, buffersL[index].numFrames);
        if (frames < 1) { ^this };
        this.forgetMissingLoad(index);  // this take will start or queue
        precedingLoad !? { areaState[\commands][\recordedAfterLoad][index] = precedingLoad };
        // long enough for its two 5 ms fades (\strataRecord's one-shot release)
        frames = frames.max((2 * this.recordFadeSeconds * server.sampleRate).ceil.asInteger).min(buffersL[index].numFrames);
        throughLoad = bufferLoads[index];
        this.supersedeSlotLoads(index, throughLoad);
        ending = state[\takes][index];
        if (((feedback > 0) or: { loop > 0 }) and: {
            (this.takeEnding(index) and: { bufferFrames[index] == 0 }) or: { this.takeMayHaveEnded(index) }
        }) {
            // a recording queued before it is canceled (the later command wins)
            ending[\queued] !? { arg queued; this.reportRecordState(index, queued[\number], 3) };
            queued = (number: number, start: { arg replacingLive = false;
                if ((queued[\stopPending] == true) and: { replacingLive.not }) {
                    // The previous node had ended. Stop only cancels the
                    // waiting replacement; there is no new audio to stop.
                    this.reportRecordState(index, number, 3);
                    this.bufferChanged(index);
                } {
                    this.areaCall(\beginRecording, index, number, frames, level, feedback, source, threshold, loop, delay, startAt, throughLoad);
                    if (queued[\stopPending] == true) { this.areaCall(\stopRecordSlot, index) };
                };
            });
            ending[\queued] = queued;
            if (recordSynths[index].notNil) {
                this.areaCall(\resolveTakeEnd, index, ending, {
                    // A genuinely live node is replaced. A completed node
                    // starts its queue only after publishing the kept take.
                    if ((recordSynths[index] === ending[\synth]) and: { ending[\queued] === queued }
                        and: { queued[\loadPending] != true }) {
                        ending[\queued] = nil;
                        queued[\start].value(true);
                    };
                });
            };
            ^this
        };
        this.areaCall(\beginRecording, index, number, frames, level, feedback, source, threshold, loop, delay, startAt, throughLoad);
    }

    // The rest of recordSlot, at its command or, for a recording queued
    // behind an ending take (#966), once that take has ended (endTake):
    // what was recording is canceled, the kind is judged on what the slot
    // holds now, and the take is prepared at once or before its start
    beginRecording { arg index, number, frames, level, feedback, source, threshold, loop, delay, startAt, throughLoad;
        var state = areaState[\record], server = context.server, change, take, playable, prepareAt, now = thisThread.seconds;
        this.stopRecording(index);
        change = this.slotChanged(index, throughLoad);
        // (a slot's rate describes its audio, so only a slot holding audio is
        // judged by it, #374: every step that empties a slot sets the
        // server's rate, but a load's last step takes the file's rate while
        // the slot still reads 0 frames, until its peaks file is in place)
        playable = ((feedback > 0) or: { loop > 0 })
            and: { (bufferFrames[index] == 0) or: { bufferSampleRates[index] == server.sampleRate } };
        take = (
            number: number, kind: if (playable) { \playable } { \replace },
            frames: frames, level: level, feedback: if (playable) { feedback.clip(0, 1) } { 0 },
            source: source, threshold: threshold.max(0), loop: if (playable and: { loop > 0 }) { 1 } { 0 },
            delay: delay.max(0), startAt: startAt, change: change,
            synth: Synth.basicNew(\strataRecord, server), started: false, stopping: false
        );
        state[\takes][index] = take;
        recordSynths[index] = take[\synth];
        if ((take[\delay] > 0) or: { take[\threshold] > 0 }) { this.reportRecordState(index, take[\number], 0) };

        prepareAt = (startAt - (bufferFadeWait + this.recordPrepMargin)) - now;
        if (prepareAt > 0) {
            // (prepareTake through areaCall: the take's onFree keeps the
            // frames it starts, whose caller must not be this function's
            // frame, freed as it returns, #211)
            SystemClock.sched(prepareAt, {
                if (slotChanges[index] == take[\change]) { this.areaCall(\prepareTake, index, take) };
                nil
            });
        } { this.areaCall(\prepareTake, index, take) };
    }

    // Get a slot ready for a recording (at once, or just before a synced
    // take: recordSlot): a replace take empties it, a playable recording
    // into an empty slot zeroes it (an empty slot may still hold a canceled
    // take); both after the fade (afterSlotFade), then a sync, so the
    // zeroing never lands on the new take. Whatever needs no zeroing starts
    // at once.
    // 3.7 (design §4.4): every recording, an overdub and a loop recording
    // included, sets the slot's gain to 1 here, before its record synth can
    // write, so a take is heard at its own level while it is made and
    // Strata's own output recorded into a boosted slot never feeds back
    // through the boost. A synced take so keeps the slot's gain through its
    // wait, until just before its start (the final review's engine Minor 2);
    // one armed by level is prepared at its command, since its record synth
    // is sent then and writes a pre-roll from before the crossing
    prepareTake { arg index, take;
        var replace = take[\kind] == \replace, empty = bufferFrames[index] == 0;
        this.setSlotGainValue(index, 1);
        if (replace) {
            bufferFrames[index] = 0;
            bufferSampleRates[index] = context.server.sampleRate;
            this.bufferChanged(index);
        };
        if (replace or: { empty }) {
            this.afterSlotFade(index, take[\change], {
                buffersL[index].zero;
                buffersR[index].zero;
                // sclang's copy too: the file written at arming is made from it
                this.clearSlotPeaks(index);
                // A give-up syncs again (#1369): the record synth's /s_new
                // is not queued behind the asynchronous /b_zero, so started
                // before the zeroing is done it would be wiped by it. A
                // sync sent after the zeroing is answered only once the
                // zeroing is done; the take waits for one, until it is
                // stopped or replaced (recordSynths, slotChanges: the record
                // area's stop at a free empties recordSynths)
                fork({
                    var synced = false;
                    var waiting = { (recordSynths[index] === take[\synth]) and: { slotChanges[index] == take[\change] } };
                    while { synced.not and: { waiting.value } } {
                        synced = this.areaCall(\strataSync, "buffer %'s recording".format(index + 1),
                            "syncing again before the take starts");
                    };
                    this.areaCall(\startTake, index, take);
                }, SystemClock);
            });
        } { this.startTake(index, take) };
    }

    // Send the record synth, if nothing changed the slot since the command.
    // A playable recording longer than the slot's audio first puts the
    // slot's overview on the record length (#313: the record synth's bins
    // are over that length from its first block), the old bins in the first
    // valid / length of it, zeros after (shrinkSlotPeaks, one /b_getn), and
    // keeps the overview as it was, which stopRecording puts back if the
    // take never arms; then sendTake, if nothing changed meanwhile.
    startTake { arg index, take;
        var synth = take[\synth], valid = bufferFrames[index];
        var length = if (take[\kind] == \replace) { take[\frames] } { take[\frames].max(valid) };
        var current = { (recordSynths[index] === synth) and: { slotChanges[index] == take[\change] } };
        if (current.value.not) { ^this };
        if ((take[\kind] == \playable) and: { valid > 0 } and: { length > valid }) {
            this.shrinkSlotPeaks(index, valid, length, { arg before;
                if (current.value) {
                    take[\peaksBefore] = before;
                    this.areaCall(\sendTake, index, take, length);
                };
            });
        } { this.sendTake(index, take, length) };
    }

    // With a delay still to run the record synth is created now, paused,
    // and started by a timestamped /n_run: the server starts it on the
    // block the timestamp names, and a cancel can still free it first (a
    // timestamped /s_new could not be canceled before the node exists).
    // The run is sent again at the node's /n_go (watchTakeStart, #981): one
    // the server takes late, in the callback that makes the node, would be
    // performed before the node's first calculation, which scsynth's
    // Node_SetRun ignores. Past its timestamp (a preparation that outlasted
    // the delay) it starts at once and says so. length: the bins' length
    // (peakFrames)
    sendTake { arg index, take, length;
        var server = context.server, synth = take[\synth], wait = take[\startAt] - thisThread.seconds;
        var input = this.recordSourceBus(take[\source]).index, message;
        var pausedThreshold = (wait > 0) and: { take[\threshold] > 0 };
        // Marked playing from the moment it is sent (not when /n_go arrives),
        // so stopRecording frees it from here on
        synth.register(true);
        synth.onFree({ this.areaCall(\recordSynthFreed, index, take) });
        recordFrameBuses[index].set(this.recordNotRunning);
        message = synth.newMsg(areaState[\record][\tapGroup], [
            \in, if (pausedThreshold) { areaState[\record][\silentInput].index } { input },
            \bufnumL, buffersL[index].bufnum, \bufnumR, buffersR[index].bufnum,
            \level, take[\level], \feedback, take[\feedback], \threshold, take[\threshold], \loop, take[\loop],
            \frames, take[\frames], \peakFrames, length, \peakBuf, this.slotPeakBuffer(index).bufnum,
            \framesOut, recordFrameBuses[index].index, \headOut, this.slotHeadBus(index).index, \replyID, index
        ], \addToTail);
        // from then on the server may arm it before sclang hears so (it
        // computes ahead of the clock by its latency: stopRecordSlot)
        take[\sent] = true;
        if (wait > 0) {
            server.sendBundle(nil, message, synth.runMsg(false));
            this.runPausedTake(take, wait);
            this.watchTakeStart(index, take, synth);
        } {
            if ((take[\delay] > 0) and: { wait < 0 }) {
                this.postRecordLate(index, (wait.neg * 1000).round.asInteger);
            };
            server.listSendMsg(message);
        };
        this.scheduleTakeCheck(index, take, wait.max(0));
    }

    // Attach the actual source in the same bundle as every run attempt,
    // including a retry after a lost first bundle. In.ar switches buses
    // on the first running block with the original level and sample data.
    runPausedTake { arg take, wait;
        var synth = take[\synth];
        context.server.makeBundle(wait, {
            if (take[\threshold] > 0) {
                this.sendToSynth(synth.setMsg(\in, this.recordSourceBus(take[\source]).index), synth.runMsg(true));
            } { this.sendToSynth(synth.runMsg(true)) };
        });
    }

    clearTakeCheck { arg take;
        take[\check] !? { arg timer; timer.stop };
        take[\check] = nil;
    }

    // One timer per current take. A real arm or end replaces or removes
    // it. A timeout judges the record synth, never starts another one.
    // ended: the record synth has ended and its unconfirmed take's frame
    // count is asked again (a read that gave up, #1830), while the take is
    // still the slot's and ending
    scheduleTakeCheck { arg index, take, delay = 0, ended = false;
        this.clearTakeCheck(take);
        take[\check] = Routine({
            (delay + this.recordCheckWait).wait;
            take[\check] = nil;
            case
            { ended } {
                if ((areaState[\record][\takes][index] === take) and: { slotChanges[index] == take[\change] }
                    and: { this.takeEnding(index) }) {
                    this.areaCall(\readTakeProgress, index, take, true);
                };
            }
            { recordSynths[index] === take[\synth] } {
                if (take[\started]) {
                    this.areaCall(\checkTakeEnd, index, take);
                } {
                    this.areaCall(\readTakeProgress, index, take);
                };
            };
        }).play(SystemClock);
    }

    // A /sync before the bus read excludes any reply for the same bus
    // left in flight by an earlier take. The node and change still have
    // to match when the answer arrives (a stop changes the generation).
    readTakeProgress { arg index, take, ended = false;
        var change = take[\change], started = take[\started], current = {
            (areaState[\record][\takes][index] === take) and: { slotChanges[index] == change }
            and: { ended or: { started == take[\started] } } and: { ended == this.takeEnding(index) }
        };
        fork({
            var what = if (take[\stopping]) { "the stop of buffer %'s recording" } { "buffer %'s record head" };
            var synced = this.areaCall(\strataSync, what.format(index + 1), "asking again");
            if (current.value) {
                if (synced) {
                    this.areaCall(\busValue, "buffer %'s record progress".format(index + 1), "asking again",
                        recordFrameBuses[index], { arg frames;
                        if (current.value) { this.areaCall(\takeProgress, index, take, frames, ended) };
                    });
                } { this.areaCall(\takeProgress, index, take, nil, ended) };
            };
        }, SystemClock);
    }

    takeProgress { arg index, take, frames, ended;
        var delay = 0, synth = take[\synth];
        if (frames.notNil and: { frames >= 0 } and: { take[\started].not }) {
            this.takeArmed(index, take, frames);
            if (ended.not) { ^this };
        };
        // No answer (the sync or the read gave up: the server's queue is
        // behind, which holds the arming reply too) says nothing about an
        // unconfirmed take, waiting below its level, armed or ended (#1830):
        // it keeps running, or ending, and the next check asks again, one
        // bounded read at a time. Only a count below zero cancels it
        if (frames.isNil and: { take[\started].not }) { ^this.scheduleTakeCheck(index, take, 0, ended) };
        if (ended) { this.finishRecordSynth(index, take); ^this };
        case
        { take[\started] } {
            // A tree still held the one-shot at its estimated end. Allow
            // genuine forward progress to finish at the server's rate.
            frames = frames !? { frames.min(take[\frames]) };
            if (frames.notNil and: { frames > (take[\lastProgress] ? -1) } and: { take[\stopping].not }) {
                take[\lastProgress] = frames;
                delay = (take[\frames] - frames).max(0) / context.server.sampleRate;
                this.scheduleTakeCheck(index, take, delay);
            } {
                take[\stopping] = true;
                this.endFailedStart(synth);
            };
        }
        { (frames == this.recordWaiting) and: { take[\threshold] > 0 } and: { take[\stopping].not } } {
            this.scheduleTakeCheck(index, take);
        }
        { (frames == this.recordNotRunning) and: { take[\delay] > 0 } and: { take[\ranAgain] != true }
            and: { take[\stopping].not } } {
            // A timely /n_run may have reached the server too early and
            // the corrective /n_go may have been lost. Try the run once.
            take[\ranAgain] = true;
            this.runPausedTake(take);
            this.scheduleTakeCheck(index, take);
        }
        {
            this.stopRecording(index);
            this.bufferChanged(index);
        };
    }

    // The one-shot's expected end, or the end of a stop fade. A tree
    // sampled after this call distinguishes late audio from a lost end.
    // A query that gives up ends a confirmed take at the actual frame
    // count, as a stop does; a full waiting room is no answer and asks
    // again (askTakeTree, #1810). The local end also unregisters NodeWatcher.
    checkTakeEnd { arg index, take;
        var change = take[\change], synth = take[\synth];
        this.askTakeTree(index, synth, change, { arg ids;
            if ((recordSynths[index] === synth) and: { slotChanges[index] == change }) {
                if (ids.notNil and: { ids.includes(synth.nodeID) } and: { take[\stopping].not }) {
                    this.areaCall(\readTakeProgress, index, take);
                } {
                    if (ids.isNil) { take[\stopping] = true };
                    this.endFailedStart(synth);
                };
            };
        });
    }

    // A paused take's timestamped /n_run 1, sent again when the node's
    // /n_go arrives (#981). scsynth's Node_SetRun starts a paused node only
    // once its calc function is Node_NullCalc, which a node paused at its
    // /s_new reaches at its first calculation: a run the server takes late
    // in the callback that makes the node (a wait shorter than the
    // server's lead, about one period) is performed before that, ignored,
    // and the take stayed paused. The /n_go comes after the callback, so
    // the second run reaches a calculated node: on time it runs at its
    // block, late it runs at once, and after an honored first run it does
    // nothing. Sent through sendToSynth, with the time left to the take's
    // start, only while the slot (slotChanges: a stop, load, clear or
    // recording changes it) and the take are what sendTake left. The
    // responder is the take's (take[\startWatch]) and goes with the first
    // of its /n_go, the take's arming (takeArmed), a stop (stopRecordSlot),
    // its record synth's end (recordSynthFreed) and the take's end or
    // cancel (stopRecording, which every load, clear and recording runs),
    // including a cancel by the progress check for a node that never ran
    watchTakeStart { arg index, take, synth;
        var change = slotChanges[index], state = areaState[\record], server = context.server;
        take[\startWatch] = OSCFunc({
            var wait = take[\startAt] - thisThread.seconds;
            take[\startWatch] = nil;
            if ((slotChanges[index] == change) and: { state[\takes][index] === take } and: { recordSynths[index] === synth }) {
                this.runPausedTake(take, if (wait > 0) { wait });
            };
        }, '/n_go', server.addr, argTemplate: [synth.nodeID]).oneShot;
    }

    // A take's second-run responder (watchTakeStart) freed, if it has one
    forgetTakeStart { arg take;
        take[\startWatch] !? { arg watch; watch.free };
        take[\startWatch] = nil;
    }

    postRecordLate { arg index, milliseconds;
        var line = "strata: buffer " ++ (index + 1) ++ " recording started " ++ milliseconds ++ " ms late";
        areaState[\record][\lastLateLine] = line;
        postln(line);
    }

    // The record synth has armed: it reports "recording", a playable
    // recording takes the slot's length, and its peaks start refreshing.
    // A new length is reported once the peaks file of that length is in
    // place, as a load's is (docs/notes/engine/waveform.md), unless a load,
    // clear or recording changed the slot meanwhile (a stop, which keeps
    // the take, does not drop it: the take's change follows the stop)
    takeArmed { arg index, take, recorded = 0;
        var length;
        if (take[\started]) { ^this };
        take[\started] = true;
        this.clearTakeCheck(take);
        if (this.takeEnding(index).not and: { take[\stopping] or: { take[\loop] == 0 } }) {
            this.scheduleTakeCheck(index, take, if (take[\stopping]) { this.recordFadeSeconds } {
                (take[\frames] - recorded).max(0) / context.server.sampleRate
            });
        };
        this.forgetTakeStart(take);
        this.reportRecordState(index, take[\number], 1);
        if ((take[\kind] == \playable) and: { slotChanges[index] == take[\change] }) {
            length = bufferFrames[index].max(take[\frames]);
            if (length != bufferFrames[index]) {
                bufferFrames[index] = length;
                bufferSampleRates[index] = context.server.sampleRate;
                this.writeRecordPeaks(index, length, { this.bufferChanged(index) },
                    { slotChanges[index] == take[\change] });
            };
            this.refreshRecordPeaks(index, take);
        };
    }

    // A playable recording's peaks file, refreshed while it records: no
    // length report (bufferChanged), so a loop recording's waveform
    // refreshes without a bufferState change. Every peakRefreshSeconds the
    // overview is read; one that is what the slot's file already holds
    // (peaksUnchanged: a loop of silence, or one whose bins have saturated)
    // writes nothing, and a changed one is written at most every
    // peakWriteSeconds (counted from the arming, in the refresh's logical
    // time, so the steps are exact): a live loop changes every pass, and
    // the card is written every 2 s, not twice a second (#523). The take's
    // end always writes (endTake)
    refreshRecordPeaks { arg index, take;
        var state = areaState[\record], counters = state[\peakWrites];
        take[\peaksWrittenAt] = thisThread.seconds;
        SystemClock.sched(this.peakRefreshSeconds, {
            var now = thisThread.seconds;
            if (state[\takes][index] === take) {
                // skipped while the last read still waits (#1352: a read
                // the server does not answer waits its bound, ten refreshes)
                if (take[\peakRead] == true) { counters[\waiting] = counters[\waiting] + 1 } {
                    take[\peakRead] = true;
                    this.areaCall(\readSlotPeaks, index, this.waveformPoints, {
                        take[\peakRead] = false;
                        if (state[\takes][index] === take) {
                            case
                            { this.peaksUnchanged(index, bufferFrames[index]) } { counters[\unchanged] = counters[\unchanged] + 1 }
                            { (now - take[\peaksWrittenAt]) < (this.peakWriteSeconds - 1e-6) } { counters[\held] = counters[\held] + 1 }
                            {
                                take[\peaksWrittenAt] = now;
                                this.areaCall(\writeRecordPeaks, index, bufferFrames[index], nil)
                            };
                        };
                    });
                };
                this.peakRefreshSeconds
            }
        });
    }

    // writeSlotPeaks, counted (the check cannot see inside the waveform
    // area, and sclang cannot spy on one instance)
    writeRecordPeaks { arg index, frames, action, current;
        var counters = areaState[\record][\peakWrites];
        if (action.isNil) { counters[\refreshes] = counters[\refreshes] + 1 } { counters[\reports] = counters[\reports] + 1 };
        this.writeSlotPeaks(index, frames, action, current);
    }

    // The record synth ended (a one-shot at its length, a stopRecord's
    // fade, or canceled): the head goes back to idle, and a take not
    // canceled ends. Unless it was canceled, the take's synth is still in
    // recordSynths. A stopped replace take's frame count (framesOut, the
    // bus keeps its last value and /c_get answers after the /n_end) is read
    // here, so it includes the fade. A synth that ends after the engine's
    // free (stopped there, its /n_end after the record area's buses went)
    // leaves the head alone: stopRecording set it to idle before the free
    // released the bus, whose setn would raise (#1365)
    recordSynthFreed { arg index, take;
        this.clearTakeCheck(take);
        this.forgetTakeStart(take);
        if (recordSynths[index] !== take[\synth]) {
            if (recordSynths[index].isNil and: { this.pastStop.not }) { this.slotHeadBus(index).setn([-1, 0]) };
            ^this
        };
        // An ended node leaves its slot immediately, including while its
        // last frame count is being checked. takeEnding then queues an
        // overdub behind this take instead of zeroing its recorded audio.
        recordSynths[index] = nil;
        this.slotHeadBus(index).setn([-1, 0]);
        if (take[\started]) { this.finishRecordSynth(index, take) } {
            this.readTakeProgress(index, take, true);
        };
    }

    finishRecordSynth { arg index, take;
        var change = take[\change];
        // (never armed: canceled, nothing kept; stopRecordSlot frees such
        // a synth, so this is only a safety net)
        if (take[\started].not) {
            if (stopReplies[index] == change) { stopReplies[index] = nil };
            if (areaState[\record][\takes][index] === take) {
                areaState[\record][\takes][index] = nil;
                if (take[\peaksBefore].notNil) { this.storeSlotPeaks(index, take[\peaksBefore]) };
                this.reportRecordState(index, take[\number], 3);
                this.bufferChanged(index);  // after "canceled": what the slot holds
                take[\queued] !? { arg queued; queued[\start].value };
            };
            ^this
        };
        if (take[\stopping] and: { take[\kind] == \replace }) {
            // (bounded, #1352: a give-up keeps the take's whole length,
            // silence after the stop, so the take still ends)
            this.busValue("the stop of buffer %'s recording".format(index + 1), "keeping the take's whole length",
                recordFrameBuses[index], { arg recorded;
                recorded = recorded ?? { take[\frames] };
                if (stopReplies[index] == change) { stopReplies[index] = nil };
                if (slotChanges[index] == change) { this.areaCall(\endTake, index, take, (recorded.round.asInteger + context.server.options.blockSize).clip(0, take[\frames])) };
            });
        } {
            if (slotChanges[index] == change) { this.endTake(index, take, take[\frames]) };
        };
    }

    // A recording has ended and is kept: its peaks are read and written,
    // then a replace take's length is reported, then "ended", then the
    // scratch take is written; one that cannot be written is reported on
    // takeWriteFailed with the take's record number when its write ends
    // (#312). Each step runs only if the slot has not
    // changed since (a later load, clear or recording drops the rest). Lua
    // relies on the order: the peaks file names the length when it
    // arrives, and the length comes before "ended" (the check sees it from
    // outside, through the polls and the files, #378).
    endTake { arg index, take, frames;
        var state = areaState[\record], replace = take[\kind] == \replace, change = take[\change];
        var points = this.waveformPoints;
        var usedBins = if (replace) { (points * frames / take[\frames]).ceil.asInteger.clip(1, points) } { points };
        var valid = if (replace) { frames } { bufferFrames[index] };
        var kept = { (state[\takes][index] === take) and: { slotChanges[index] == change } };
        this.readSlotPeaks(index, usedBins, {
            if (kept.value) {
                this.areaCall(\writeRecordPeaks, index, valid, {
                    if (kept.value) {
                        if (replace) {
                            bufferFrames[index] = frames;
                            this.bufferChanged(index);
                        };
                        state[\takes][index] = nil;
                        this.reportRecordState(index, take[\number], 2);
                        this.areaCall(\writeSlot, index, this.scratchPath(index), { arg written;
                            if (written.not) { this.takeWriteFailedPoll.update(this.takeWriteFailedValue(index, take[\number])) };
                        });
                        // a playable recording queued behind this take (#966)
                        // starts now, judged on the take's frames
                        take[\queued] !? { arg queued; queued[\start].value };
                    };
                });
            };
        });
    }

    // Stop a recording now and keep it: gate 0 fades it (5 ms); the synth
    // stays in recordSynths until it frees, and only then is the frame count
    // read (recordSynthFreed), so the count includes the fade. A recording
    // that has not started (still preparing or waiting for its delay or its
    // level) is canceled and keeps nothing, and leaves the slot as the take
    // left it: a synced replace take that had not yet prepared its slot
    // leaves it playing (#373), one that had leaves it empty. Every such
    // cancel is followed by the slot's length (bufferChanged), so Lua
    // learns which. An idle slot is left alone, a second stop during the
    // fade is a no-op. The kept reply applies only if no load, record or
    // clear changed the slot before it arrived (slotChanges).
    stopRecordSlot { arg index;
        var state = areaState[\record], take, change;
        if (this.validBuffer(index).not) { ^this };
        take = state[\takes][index];
        // a take that is ending has nothing to stop, but a recording queued
        // behind it (#966) is canceled: the take ends as it would have, and
        // the slot's length follows the cancel, as for one waiting (row 6)
        if (take.notNil and: { take[\queued].notNil }) {
            if (this.takeEnding(index)) {
                this.reportRecordState(index, take[\queued][\number], 3);
                take[\queued] = nil;
                this.bufferChanged(index);
            } {
                // Apply the two incoming commands in their arrival order
                // once the server distinguishes a live node from its lost
                // end. A live predecessor must still be superseded (#1631).
                take[\queued][\stopPending] = true;
            };
            ^this
        };
        if (take.isNil or: { recordSynths[index].isNil }) { ^this };
        if (take[\stopping]) { ^this };
        // not started as far as sclang knows and not sent yet (waiting for
        // its preparation, or still preparing): canceled here, and the slot
        // change drops the waiting preparation. One sent (running, or paused
        // until its timestamp: the server computes ahead of the clock, so it
        // may have armed already, its reply still on its way) is gated off
        // like a started one. A read after the gate checks for a real
        // crossing even when sclang never received its arming reply.
        if (take[\started].not and: { take[\sent] != true }) {
            this.stopRecording(index);
            this.slotChanged(index);
            // after "canceled", what the slot holds: its audio, untouched,
            // when the take had not prepared it; else 0 s
            this.bufferChanged(index);
            ^this
        };
        take[\stopping] = true;
        take[\stopAt] = Main.elapsedTime;
        this.clearTakeCheck(take);
        // no second run for a stopped take (#981)
        this.forgetTakeStart(take);
        change = this.slotChanged(index);
        take[\change] = change;
        if (take[\kind] == \replace) { stopReplies[index] = change };
        this.sendToSynth(take[\synth].setMsg(\gate, 0));
        if (take[\started]) {
            this.scheduleTakeCheck(index, take, this.recordFadeSeconds);
        } {
            // The gate precedes the barrier. The retained frame count
            // still distinguishes a lost arming reply from genuine silence.
            this.readTakeProgress(index, take);
        };
    }
}
