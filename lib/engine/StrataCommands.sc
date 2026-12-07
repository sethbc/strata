// StrataCommands.sc
// The commands area (#1391): every command the engine takes counts in a
// bucket (a voice's, the global one or the buffers'), and checkCommands
// compares Lua's counts with the engine's. Lua's engine gate
// (lib/engine_gate.lua) paces every command, counts each one it sends in
// the same buckets and sends a check while nothing waits, so every command
// it counted before the check reached sclang's socket ahead of it (UDP on
// loopback keeps the order). The answer, on the commandCheck poll, names
// the buckets whose difference changed since the last check Lua acted on
// (a command lost at the socket) and the slots whose load number the
// engine took from Lua. See docs/notes/engine/structure.md (Commands).

+ Engine_Strata {
    // Counts are taken modulo this (Lua's ENGINE_GATE.count_modulus)
    commandCountModulus { ^16777216 }

    // A check's number runs 1..this (Lua's ENGINE_GATE.check_numbers): the
    // answer keeps it modulo this + 1, so it fits a float32 with the masks
    commandCheckNumbers { ^127 }

    // The commands that carry their voice (0-based) first and count in its
    // bucket, and the buffers' commands: Lua's ENGINE_GATE.voice_commands
    // and buffer_commands list the same (a docs test). Every other command
    // counts in the global bucket (numVoices), the buffers' in numVoices + 1,
    // but the uncounted (\none, Lua's uncounted_commands): the check itself
    // and the two its owner sends again until answered
    commandBuckets {
        var buckets = IdentityDictionary.new;
        #[\voiceOn, \voiceOff, \retrigger, \setVoiceParam, \setGrainParam, \setGrainSource, \setVoiceType,
            \setModSource, \setModAmpAmt, \setModFreqAmt, \setModSpeed, \setFastOffset, \noteOn, \noteOff,
            \noteExpression, \noteRegion, \syncScan, \prepareStretch].do({ arg name; buckets[name] = \voice });
        #[\loadBuffer, \recordBuffer, \recordBufferRequest, \recordBufferAfterLoad, \clearBuffer, \stopRecord, \saveBuffer, \saveBufferRequest,
            \analyzeBuffer].do({ arg name; buckets[name] = \buffers });
        #[\checkCommands, \requestSaveResult, \bindSaveResults].do({ arg name; buckets[name] = \none });
        ^buckets
    }

    // The commands area (order 5: its state is there before any area adds
    // a command, every allocState running before any addCommands)
    strataAreaCommands {
        ^(
            order: 5,
            allocState: { this.areaCall(\allocCommandState) },
            addCommands: { this.areaCall(\addCheckCommands) }
        )
    }

    // areaState[\commands]: \buckets (commandBuckets), \taken (the commands
    // taken per bucket), \baseline (per bucket, the difference the last
    // acknowledged repair left), \lastNumber (the answer eligible for an
    // ack), \lastDiff (that check's differences), \pendingSlots (adopted
    // loads awaiting a receipt), \recordedAfterLoad (per slot, the load
    // number a recordBufferAfterLoad take named, until a counted load,
    // clear or stopRecord or the next check: a slot whose load count Lua
    // is ahead on gets no missing-load bit when it names that load, #1702),
    // \answer (the published value), \poll
    allocCommandState {
        var state = areaState[\commands], count = numVoices + 2;
        state[\buckets] = this.commandBuckets;
        state[\taken] = Array.fill(count, 0);
        state[\baseline] = Array.fill(count, 0);
        state[\lastNumber] = nil;
        state[\lastDiff] = nil;
        state[\pendingSlots] = 0;
        state[\recordedAfterLoad] = Array.newClear(numBuffers);
        state[\answer] = 0.0;
    }

    // A copy of the commands taken per bucket (the engine check reads it)
    commandsTaken { ^areaState[\commands][\taken].copy }

    // CroneEngine's addCommand, each handler counted before it runs (an
    // uncounted one, \none in commandBuckets, is not)
    addCommand { arg name, format, func;
        var handler = func;
        if (this.commandBuckets[name.asSymbol] != \none) { handler = this.areaCall(\countedHandler, name.asSymbol, func) };
        ^super.addCommand(name, format, handler)
    }

    countedHandler { arg name, func;
        ^{ arg msg; this.areaCall(\countCommand, name, msg); func.value(msg) }
    }

    // The bucket a command counts in: its voice's for a voice command whose
    // first argument is a voice, the buffers' for a buffer command, else
    // the global one
    commandBucket { arg name, msg;
        var kind = areaState[\commands][\buckets][name], voice = msg[1];
        if ((kind == \voice) and: { voice.isNumber } and: { voice == voice.asInteger }
            and: { voice >= 0 } and: { voice < numVoices }) { ^voice.asInteger };
        if (kind == \buffers) { ^numVoices + 1 };
        ^numVoices
    }

    // Only an accepted mutation can supersede this slot's missing load.
    forgetMissingLoad { arg slot;
        var state = areaState[\commands];
        state[\pendingSlots] = state[\pendingSlots].setBit(slot, false);
    }

    countCommand { arg name, msg;
        var state = areaState[\commands], bucket;
        if (state.isNil or: { state[\taken].isNil }) { ^this };
        bucket = this.commandBucket(name, msg);
        state[\taken][bucket] = (state[\taken][bucket] + 1) % this.commandCountModulus;
        // recordSlot retires a recording's receipt only after accepting the take.
        if ((bucket == (numVoices + 1)) and: { #[\loadBuffer, \clearBuffer, \stopRecord].includes(name) }
            and: { this.validBuffer(msg[1]) }) {
            this.forgetMissingLoad(msg[1]);
            state[\recordedAfterLoad][msg[1]] = nil;
        };
    }

    addCheckCommands {
        areaState[\commands][\poll] = this.addPoll(\commandCheck, { areaState[\commands][\answer] ? 0.0 }, false);
        // number, ack, ack mask (Lua's running voices above its buckets,
        // #1420), the counts by bucket (numVoices voices, global, buffers),
        // each slot's loads (numBuffers)
        this.addCommand(\checkCommands, "iiiiiiiiiiiiiiiiiiii", { arg msg; this.areaCall(\checkCommands, msg) });
    }

    // A check: number, the answer Lua acted on and the buckets it repaired
    // then (the mask's low numVoices + 2 bits) with Lua's running voices
    // above them (bit numVoices + 2 + v for voice v, #1420), Lua's counts
    // and each slot's loadBuffer count. A repaired bucket's difference at
    // that answer becomes its baseline; a bucket whose difference is not
    // its baseline differs, and so does a voice whose running state is not
    // Lua's (voiceRunDiffers), so Lua's repair restores it. A slot whose load count
    // is not Lua's takes Lua's: every load Lua counted reached the socket
    // before the check, so from here on both count the same loads (Lua
    // loads that slot again when its last command was a load). Answered on
    // commandCheck magnitude: number * 2^(numVoices + 2 + numBuffers) + slots *
    // 2^(numVoices + 2) + buckets, one float32 (at most 2^24). A negative
    // answer requests another check for a pending start; a positive answer
    // settles this check when no repair or newer command needs a follow-up.
    checkCommands { arg msg;
        var state = areaState[\commands], count = numVoices + 2, modulus = this.commandCountModulus;
        var number, ack, ackMask, luaRuns, diff, differ = 0, slots = 0, pending = false;
        if (msg.size < (4 + count + numBuffers)) {
            "Strata: checkCommands needs % values, got %".format(3 + count + numBuffers, msg.size - 1).postln;
            ^this
        };
        if (msg.copyRange(1, 3 + count + numBuffers).every({ arg value; value.isKindOf(Integer) }).not) {
            "Strata: checkCommands takes whole numbers only".postln;
            ^this
        };
        number = msg[1]; ack = msg[2]; ackMask = msg[3] & ((1 << count) - 1); luaRuns = msg[3] >> count;
        diff = Array.fill(count, { arg bucket; (msg[4 + bucket] - state[\taken][bucket]) % modulus });
        slots = state[\pendingSlots];
        if (ack == state[\lastNumber]) {
            // Lua handles the slot bits of every matching answer independently
            // of the buckets it repaired. The same receipt identifies both.
            slots = 0;
            count.do({ arg bucket;
                if (((ackMask >> bucket) & 1) == 1) { state[\baseline][bucket] = state[\lastDiff][bucket] };
            });
        };
        count.do({ arg bucket;
            if (diff[bucket] != state[\baseline][bucket]) { differ = differ | (1 << bucket) };
        });
        numVoices.do({ arg voice;
            var running = ((luaRuns >> voice) & 1) == 1;
            if (this.voiceRunDiffers(voice, running)) { differ = differ | (1 << voice) };
            if (running and: { pending.not }) { pending = this.voiceStartPending(voice) };
        });
        numBuffers.do({ arg slot;
            var loads = msg[4 + count + slot];
            var current = bufferLoads[slot], forward = (loads - (current % modulus)) % modulus;
            var backward = modulus - forward;
            if (forward != 0) {
                // File checks and bufferState keep the absolute number. Choose
                // the nearest nonnegative count with Lua's 24-bit residue.
                bufferLoads[slot] = if ((backward < forward) and: { current >= backward }) {
                    current - backward
                } { current + forward };
                // A newer take can accept this load number before any check
                // first observes the gap. A later file has a different number.
                if (state[\recordedAfterLoad][slot] != loads) { slots = slots | (1 << slot) };
            };
            state[\recordedAfterLoad][slot] = nil;
        });
        state[\pendingSlots] = slots;
        // After a wrap, a check can itself have the number of its older
        // acknowledgement. Its repetition cannot prove receipt of this answer.
        state[\lastNumber] = if (number != ack) { number };
        state[\lastDiff] = diff;
        state[\answer] = (((number % (this.commandCheckNumbers + 1)) << (count + numBuffers)) | (slots << count) | differ).asFloat;
        if (pending) { state[\answer] = state[\answer].neg };
        state[\poll] !? { arg poll; poll.update(state[\answer]) };
        // Reconcile watched ends and unresolved starts against a fresh tree (#1421).
        this.rejudgeOnCheck;
    }

    // A match before a live start's ordered judgment is provisional (#1550).
    // Only the voice's own current synths determine its running state.
    voiceStartPending { arg voice;
        ^[this.voiceKey(voice), this.grainKey(voice), this.modKey(voice)].any({ arg key;
            var synth = synths[key];
            synth.notNil and: { this.unconfirmedStarts[synth].notNil or: { this.unjudgedStarts[synth].notNil } }
        })
    }

    // Whether the engine's voice runs otherwise than Lua holds (#1420).
    // Lua running it: the engine lacks a live grain synth, its mod synth or,
    // on the synth source, its voice synth (a start the server never ran,
    // judged and forgotten; a restart refused, #940). Lua stopped: the
    // engine still holds any of them live. Live is what synths holds, so
    // what a legitimate change leaves reads as no difference: a release in
    // progress (releasingSynths, Lua stopped), a start pending its judgment
    // (in synths from its /s_new on), a switch's or a type change's fade
    // (the new synths live, the old ones fading), a freeze (the voice's
    // synths kept or replaced in place), a buffer, input or voice-source
    // voice (no voice synth)
    voiceRunDiffers { arg voice, luaRuns;
        var voiceSynth = synths[this.voiceKey(voice)].notNil, grainSynth = synths[this.grainKey(voice)].notNil;
        var modSynth = synths[this.modKey(voice)].notNil;
        if (luaRuns.not) { ^voiceSynth or: { grainSynth } or: { modSynth } };
        ^(grainSynth and: { modSynth } and: { voiceSynth or: { grainSource[voice] != 0 } }).not
    }
}
