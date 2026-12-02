// StrataRings.sc
// The rings area: each voice's ring and the input ring the ring grain
// synths read, their persistent writers and phase buses, each voice's copy
// ring (an input or voice-source freeze's copy: the freeze area's), the
// ring readers and the input channel (3.8). A voice source's ring is the
// out rings area's (StrataOutRings.sc).
// See docs/notes/engine/rings.md.

+ Engine_Strata {
    // Seconds each voice's ring holds
    ringSeconds { ^4 }

    // Seconds the input ring holds beyond historySeconds (and one more)
    ringGuardSeconds { ^4 }

    // How far behind the write head a ring grain starts at the least (s):
    // the block A2K reports the head at its start, plus interpolation
    ringReadMargin { ^0.005 }

    // A ring grain's position spread: a random offset of up to
    // posSpread x this, backward from where it would start (s)
    ringSpreadSeconds { ^0.5 }

    // Ring grain rates are clipped to +/- this, so the lookback stays bounded
    ringMaxRate { ^4 }

    // The rings area (order 70): writers at the tail of voiceGroup, after
    // the input synth and the voice synths (the record synths run in the
    // tap group, after the master), so a voice writer records only its
    // voice synth: the voice's stage writes its mirror to the voice bus
    // later, at the tail of its mix group in processGroup (after the
    // synth-source grain synths at the head and the voice's buffer and
    // input grain synths at its group's head, before its mod synth). The
    // writers never end on their own: their keys are effectKeys (plain
    // messages).
    strataAreaRings {
        ^(
            order: 70,
            allocState: { this.areaCall(\allocRings) },
            addDefs: { this.areaCall(\addRingDefs); [] },
            start: { this.areaCall(\startRingWriters) },
            stop: { this.areaCall(\stopRingWriters) },
            free: { this.areaCall(\freeRings) },
            effectKeys: this.ringWriterKeys,
            // 3.8: an input voice's channel (handler-only: no grain def has
            // the control; grainReadPairs applies it)
            grainParamHandlers: (
                inputChannel: { arg voice, value; this.areaCall(\setInputChannel, voice, value) }
            )
        )
    }

    // The input channel (3.8, design §5): 0 stereo, 1 the left ring to both
    // of the grain synth's reads, 2 the right; no UGen. Kept with the
    // voice's grain controls (a switch away and back keeps it) and, on an
    // input voice, sent as the read pairs to its grain synths, its live
    // extra notes' too (grainReadPairs: a frozen one's copy the same way).
    // A voice source ignores it. True: setGrainParam stores and sends
    // nothing more
    setInputChannel { arg voice, inputChannel;
        // (a whole number: channelPair's switch matches 1 and 2, never 1.0)
        grainControls[voice][\inputChannel] = inputChannel.round.clip(0, 2).asInteger;
        if (grainSource[voice] == this.inputSource) { this.setGrainSynths(voice, *this.grainReadPairs(voice)) };
        ^true
    }

    // The writers' synth keys: one per voice, then the input's
    ringWriterKeys {
        ^numVoices.collect({ arg voice; ("ringWrite" ++ voice).asSymbol }) ++ [\ringWriteInput]
    }

    // Every ring grain synth until it frees -> the voice it plays for (the
    // reading voice, never the ring: nothing needs a ring's readers, since a
    // ring only appends and no reader is told anything)
    ringReaders { ^areaState[\rings][\readers] }

    // Per voice: counts the changes that make a pending ring copy stale
    // (a source switch here, freeze and unfreeze in the freeze area)
    ringChanges { ^areaState[\rings][\changes] }

    // [left buffer, right buffer, phase bus] a ring grain synth reads for a
    // voice's source: the voice's own ring for the synth source, the input
    // ring for the input source, the read voice's output ring for a voice
    // source (3.8: the out rings area's, outRingFor); nil for a buffer slot
    ringBuffersFor { arg voice, source;
        var rings = areaState[\rings];
        case
        { source == 0 } { ^[rings[\voiceL][voice], rings[\voiceR][voice], rings[\phaseBuses][voice]] }
        { source == this.inputSource } { ^[rings[\inputL], rings[\inputR], rings[\phaseBuses][numVoices]] }
        { this.voiceSource(source) } { ^this.outRingFor(this.readVoiceOf(source)) };
        ^nil
    }

    // [left buffer, right buffer, phase bus] of a voice's copy ring: what an
    // input or voice-source freeze holds (the freeze area writes it), read
    // only by the voice's input and voice-source grain synths. The voice's
    // own ring only ever holds its voice bus, so a synth-source grain synth
    // never reads input audio
    copyRingFor { arg voice;
        var rings = areaState[\rings];
        ^[rings[\copyL][voice], rings[\copyR][voice], rings[\copyPhaseBuses][voice]]
    }

    allocRings {
        var server = context.server, rings = areaState[\rings];
        var voiceFrames = server.sampleRate * this.ringSeconds;
        var inputFrames = server.sampleRate * (historySeconds + this.ringGuardSeconds + 1);
        rings[\voiceL] = Array.fill(numVoices, { Buffer.alloc(server, voiceFrames, 1) });
        rings[\voiceR] = Array.fill(numVoices, { Buffer.alloc(server, voiceFrames, 1) });
        // each voice's copy ring, as long as its own (an input freeze's 4 s)
        rings[\copyL] = Array.fill(numVoices, { Buffer.alloc(server, voiceFrames, 1) });
        rings[\copyR] = Array.fill(numVoices, { Buffer.alloc(server, voiceFrames, 1) });
        rings[\inputL] = Buffer.alloc(server, inputFrames, 1);
        rings[\inputR] = Buffer.alloc(server, inputFrames, 1);
        // the last is the input's; zeroed, since a writer starts from its bus
        rings[\phaseBuses] = Array.fill(numVoices + 1, { Bus.control(server, 1) });
        rings[\phaseBuses].do({ arg bus; bus.set(0) });
        // the copy rings' (a spectral input freeze's writer moves one)
        rings[\copyPhaseBuses] = Array.fill(numVoices, { Bus.control(server, 1) });
        rings[\copyPhaseBuses].do({ arg bus; bus.set(0) });
        rings[\readers] = IdentityDictionary.new;
        rings[\changes] = Array.fill(numVoices, 0);
    }

    // A ring writer's frame position (audio rate), for both writer defs: a
    // count of the frames since the writer started, from where it starts,
    // wrapped to the ring. It starts at the frame on phaseOut, latched on
    // its first sample: a new writer (resume 0: a fresh engine's writers, a
    // copy writer at its copy's end) there, and a writer that replaces
    // another (resume 1: replaceRingWriter) a block on, for phaseOut holds
    // the frame the old one wrote at the start of its last block, so it
    // carries on where that one was. A paused writer run again goes on from
    // where it stood (its count waits with it). No Phasor reset by a
    // trigger on the first sample: SuperCollider 3.13's Phasor takes its
    // trigger's first value as the last one, so it never sees that trigger,
    // and a replaced writer started at frame 0 (#801). Latch sees a trigger
    // on its first sample on 3.13 and 3.14 alike.
    ringWritePhase { arg bufL, phaseOut, resume;
        var frames = BufFrames.kr(bufL);
        var start = Latch.ar(In.kr(phaseOut) + (resume * context.server.options.blockSize), Impulse.ar(0));
        ^(Phasor.ar(0, 1, 0, frames) + start).wrap(0, frames)
    }

    addRingDefs {
        // A ring writer: its frame position (ringWritePhase) drives two
        // BufWrs (always appending: the ring holds the last BufFrames of its
        // input) and it reports the position on phaseOut, carrying on from
        // the writer it replaces (resume 1). The input goes through
        // zeroBadValues first: a voice that blows up never writes NaN into a
        // ring that frozen or later grains replay.
        SynthDef(\strataRingWrite, {
            arg in, bufL, bufR, phaseOut, resume = 0;
            var sig = In.ar(in, 2).collect({ arg channel; this.zeroBadValues(channel) });
            var phase = this.ringWritePhase(bufL, phaseOut, resume);
            BufWr.ar(sig[0], bufL, phase);
            BufWr.ar(sig[1], bufR, phase);
            Out.kr(phaseOut, A2K.kr(phase));
        }).add;
    }

    // One writer per voice (reading its voice bus), then the input's
    // (reading inputBus), each at the tail of voiceGroup. synths, under
    // ringWriterKeys, is the writers' one record (#943). Each voice's writer
    // is watched until its first block (watchWriterStart, as the freeze
    // area's replaced writers are, #1018): the engine reports itself ready
    // with no sync after the areas' starts, so a freeze sent at once can
    // reach a writer still waiting for that block, where a pause and a run
    // break (#1000); a hold's pause or run of a writer still waiting then
    // replaces it (runRingWriter). The input's writer is never paused
    startRingWriters {
        // (one bundle, #1386: startPersistent)
        this.areaCall(\startPersistent, {
            this.ringWriterKeys.do({ arg key, index;
                var isInput = index == numVoices;
                var buffers = this.ringBuffersFor(index, if (isInput) { this.inputSource } { 0 });
                synths[key] = Synth(\strataRingWrite, [
                    \in, if (isInput) { inputBus } { granBuses[index] },
                    \bufL, buffers[0], \bufR, buffers[1], \phaseOut, buffers[2]
                ], voiceGroup, \addToTail);
                if (isInput.not) { this.areaCall(\watchWriterStart, index, synths[key], true) };
            });
        });
    }

    // The writers (quietly, as the voices' are freed)
    stopRingWriters {
        this.ringWriterKeys.do({ arg key;
            var synth = synths.removeAt(key);
            if (synth.notNil) { this.sendToSynth(synth.freeMsg); synth.free(false) };
        });
    }

    // The rings, the copy rings and their phase buses (every area's nodes
    // are gone by now)
    freeRings {
        var rings = areaState[\rings];
        // (each key may be missing after an alloc that failed part way)
        ([\voiceL, \voiceR, \copyL, \copyR].collect({ arg key; rings[key] ? [] }).flatten
            ++ [rings[\inputL], rings[\inputR]]).do({ arg buffer; buffer !? { buffer.free } });
        ((rings[\phaseBuses] ? []) ++ (rings[\copyPhaseBuses] ? [])).do({ arg bus; bus.free });
        rings[\readers] !? { arg readers; readers.clear };
    }
}
