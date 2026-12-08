// StrataStretchPlayback.sc
// Prewarm a known file's slice regions before an anchored one-shot Stretch note.
// Readers take a ready table or the engine's neutral default; playback never waits.
+ Engine_Strata {
    stretchMarkerLimit { ^64 }

    // Lua's markers are absolute file frames (truncated loads use the current
    // slot's frame domain). Reject unordered, repeated or out-of-range starts.
    stretchFrameMarkers { arg text, frames;
        var fields, previous = -1, markers;
        if (text.isString.not or: { text.size > (this.stretchMarkerLimit * 12) }) { ^nil };
        fields = text.split($,);
        if (fields.size.inclusivelyBetween(1, this.stretchMarkerLimit).not) { ^nil };
        markers = Array.new(fields.size);
        fields.do({ arg field;
            var frame;
            if (field.isEmpty or: { field.size > 9 } or: { field.every(_.isDecDigit).not }) { ^nil };
            frame = field.asInteger;
            if (frame <= previous or: { frame >= frames }) { ^nil };
            markers.add(frame);
            previous = frame;
        });
        if (markers.first != 0) { ^nil };
        ^markers
    }

    addStretchPlaybackCommand {
        this.addCommand(\prepareStretch, "iiifffs", { arg msg;
            var voice = msg[1], slot = msg[2], frames = msg[3];
            if (this.fastModIndicesValid(\prepareStretch, [[\voice, voice, numVoices - 1], [\slot, slot, numBuffers - 1]])
                and: { this.fastModValuesFinite(\prepareStretch, [[\scan, msg[4]], [\size, msg[5]], [\density, msg[6]]]) }) {
                this.areaCall(\prepareStretchRegions, voice, slot, frames, msg[4], msg[5], msg[6], msg[7].asString);
            };
        });
    }

    // The guarded command's rules (#1784): frames 0 withdraws the voice's
    // request. Otherwise the size (0.001 to grainMaxSeconds) and density (1
    // to 200 Hz) are clipped, and the scan is taken as it is: no table
    // depends on it, and every binding reads the reader's own bufScan
    // (readyStretchInfo). A frame count other than the slot's, a voice not
    // on the slot or a marker list stretchFrameMarkers rejects is ignored
    // with one line, and the voice's request stays as it was
    prepareStretchRegions { arg voice, slot, frames, scan, size, density, text;
        var markers, request, why, requests = areaState[\positions][\stretchRequests];
        var previous = requests[voice];
        if (frames != 0) {
            why = case
                { frames != bufferFrames[slot] } { "frames % are not slot %'s %".format(frames, slot, bufferFrames[slot]) }
                { grainSource[voice] != (slot + 1) } { "voice % does not read slot %".format(voice, slot) }
                { (markers = this.stretchFrameMarkers(text, frames)).isNil } { "markers are not 1 to % ascending frames from 0 inside the slot".format(this.stretchMarkerLimit) };
            if (why.notNil) { this.postFastModIgnored(\prepareStretch, why); ^this };
            request = (slot: slot, change: slotChanges[slot], frames: frames, markers: markers,
                size: size.clip(0.001, this.grainMaxSeconds), density: density.clip(1, 200));
        };
        // Tempo is a server-side reader control. A tempo edit keeps the table
        // already playing and its two accumulated phases.
        if (previous == request) { ^this };
        if (previous.notNil) { this.clearVoiceStretchMaps(voice) };
        requests[voice] = request;
        if (request.isNil) { ^this };
        markers.do({ arg frame, index;
            var end = markers.at(index + 1) ? frames;
            this.areaCall(\warmStretchMap, slot, frame / frames, (end - frame) / frames, scan,
                request[\size], this.bufferRateScale(slot), request[\density], 0);
        });
    }

    // A running note may have overriding rate, region or expression. The Lua
    // request is just a hint to prepare; the actual reader controls decide.
    readyStretchInfo { arg voice, extraPairs;
        var request = areaState[\positions][\stretchRequests][voice], slot, frames, source, note, value, start, length, ix, end;
        if (request.isNil) { ^nil };
        slot = request[\slot];
        if (grainSource[voice] != (slot + 1) or: { request[\change] != slotChanges[slot] }
            or: { request[\frames] != bufferFrames[slot] } or: { recordSynths[slot].notNil }) { ^nil };
        if (this.stretchModulated(voice)) { ^nil };
        frames = request[\frames];
        source = grainControls[voice];
        note = IdentityDictionary.new;
        extraPairs.pairsDo({ arg key, val; note[key] = val });
        value = { arg key, fallback; note[key] ?? { source[key] ?? { voiceControls[voice][key] ? fallback } } };
        if (value.(\scanMode, 0) != 2 or: { value.(\followRate, 1) != 1 } or: { value.(\repitchRegion, 0) != 0 }
            or: { value.(\bufScan, 0) <= 0 }
            or: { (value.(\grainSize, 0.1) - request[\size]).abs > 0.00001 }
            or: { (value.(\grainDensity, 20) - request[\density]).abs > 0.00001 }
            // (pan wander, panSpread, is a level after both GrainBufs: no
            // grain start or phase moves with it, #1845)
            or: { value.(\posSpread, 0.5) != 0 }
            or: { (value.(\windowShape, 0.57) * (this.windowShapes - 1)).round != this.windowHannShape }
            or: { ((value.(\windowSkew, 0) + 1) * this.windowSkewMiddle).round != this.windowSkewMiddle }
            or: { value.(\intervalCount, 0) != 0 }
            or: { #[\bufPos, \freeze, \scanHold, \scrubRate, \sizeJitter, \pitchJitter, \reverseProb,
                \overlapOn, \grainMode, \notePos, \noteSize, \quantize, \arpOn].any({ arg key; value.(key, 0) != 0 }) }
            or: { #[\bufRate, \pitchShift, \noteBend, \bend, \grainProb].any({ arg key; value.(key, 1) != 1 }) }) { ^nil };
        start = (value.(\regionStart, 0) * frames).round.asInteger;
        length = (value.(\regionLength, 0) * frames).round.asInteger;
        if (length < 1) { ^nil };
        ix = request[\markers].indexOfEqual(start);
        if (ix.isNil) { ^nil };
        end = request[\markers].at(ix + 1) ? frames;
        if ((end - start) != length) { ^nil };
        ^this.areaCall(\stretchMapInfo, slot, start / frames, length / frames, request[\size], this.bufferRateScale(slot))
    }

    stretchBindingPairs { arg info, voice;
        var base = info[\cycles] * this.bufferRateScale(grainSource[voice] - 1), slope;
        base = base * this.stretchPhaseBins;
        slope = base * (info[\width].neg / info[\length]);
        ^[\stretchPhaseMap, info[\buffer].bufnum, \stretchBaseL, base[0], \stretchBaseR, base[1],
            \stretchSlopeL, slope[0], \stretchSlopeR, slope[1]]
    }

    // Existing readers change the map and restart the scan in one n_set.
    stretchResetPairs { arg voice, synth, notePairs;
        var info;
        if (synth.isNil or: { synth.defName.asSymbol != \strataGrainBuf }) { ^[] };
        info = this.readyStretchInfo(voice, notePairs);
        if (info.isNil) {
            if (this.hasStretchMap(synth).not) { ^[] };
            this.areaCall(\retainStretchMap, synth, this.neutralStretchMap);
            ^[\stretchPhaseMap, this.neutralStretchMap.bufnum]
        };
        this.areaCall(\retainStretchMap, synth, info[\buffer]);
        ^this.stretchBindingPairs(info, voice)
    }

    // Pitch, position and size are the first three destinations in the
    // voice's existing fast-modulation block. Releasing nodes still own their
    // channels until their real end notification.
    stretchModulated { arg voice;
        var state = areaState[\positions], mod = areaState[\modulation], env = areaState[\envelopes];
        var first = this.fastModBlock(voice, 0), relevant = { arg channel;
            channel.notNil and: { channel.inclusivelyBetween(first, first + 2) }
        };
        if (state[\stretchOffsets][voice] != 0 or: { this.envNow < state[\stretchSettle][voice] }
            or: { mod[\scatter].notNil and: { state[\stretchScatter].bitTest(voice) } }) { ^true };
        if ([mod[\nodeChannels], env[\nodeChannels]].any({ arg owners; owners.values.any(relevant) })) { ^true };
        ^(1 .. this.numModSlots).any({ arg slot;
            var controls = voiceControls[voice], bus = controls[("modBus" ++ slot).asSymbol];
            bus.notNil and: { bus != silentBus.index } and: { (controls[("modFreqAmt" ++ slot).asSymbol] ? 0) != 0 }
        })
    }

    stretchFastRoute { arg voice, destination;
        if (destination < 3) { this.clearVoiceStretchMaps(voice) };
    }

    stretchFastOffset { arg voice, destination, offset;
        var state = areaState[\positions], mask;
        if (destination >= 3) { ^this };
        mask = state[\stretchOffsets][voice];
        if ((offset == 0) and: { mask.bitTest(destination) }) {
            this.stretchSettleUntil(voice, this.fastOffsetLag);
        };
        state[\stretchOffsets][voice] = mask.setBit(destination, offset != 0);
        if (offset != 0) { this.clearVoiceStretchMaps(voice) };
    }

    // A voice stays modulated while it settles: until the glide of the
    // channels its modulation leaves (seconds from now) has brought them to
    // 0. A later settle never shortens an earlier one: every write of the
    // settle but alloc's goes through here (#2021)
    stretchSettleUntil { arg voice, seconds;
        var settle = areaState[\positions][\stretchSettle];
        settle[voice] = settle[voice].max(this.envNow + seconds);
    }

    // The voices a running scatter moves on pitch, position or size: the
    // mask it was last given (#1838; a fresh node's replaces the ended
    // one's). A voice that leaves the mask, or every voice when the
    // destinations leave those three, settles over scatter's gain glide
    // (scatterGainLagSeconds); one that enters is modulated at once
    stretchScatterChanged { arg fresh, destinations, voices;
        var state = areaState[\positions], previous = if (fresh) { 0 } { state[\stretchScatter] };
        var mask = if (destinations.bitAnd(7) != 0) { voices } { 0 };
        numVoices.do({ arg voice;
            if (previous.bitTest(voice) and: { mask.bitTest(voice).not }) {
                this.stretchSettleUntil(voice, this.scatterGainLagSeconds);
            };
            if (mask.bitTest(voice)) { this.clearVoiceStretchMaps(voice) };
        });
        state[\stretchScatter] = mask;
    }

    // Only a reset can install a correction. Ordinary pitch, scan, window or
    // source edits invalidate it before the changed control reaches the reader.
    stretchControlChanged { arg voice, key, previous, next;
        if (previous == next or: { areaState[\positions][\stretchRequests][voice].isNil }) { ^this };
        // Per-note grain controls sent to the own slot do not reach an
        // overlapping extra. Keep its independently bound region and pitch.
        if (#[\bufRate, \regionStart].includes(key)) {
            this.clearReaderStretchMap(synths[this.grainKey(voice)]);
            ^this
        };
        if ((key == \bufScan) and: { next <= 0 }) { this.clearVoiceStretchMaps(voice) };
        if (#[\grainDensity, \grainSize, \pitchShift, \bufPos, \posSpread,
            \scanMode, \followRate, \repitchRegion, \freeze, \scrubRate, \scanHold,
            \pitchJitter, \sizeJitter, \reverseProb, \quantize, \arpOn, \overlapOn,
            \grainOverlap, \grainMode, \grainProb, \windowShape, \windowSkew,
            \intervalCount, \intervalProb, \interval1, \interval2, \interval3, \interval4,
            \interval5, \interval6, \interval7, \interval8, \bend,
            \modFreqAmt1, \modFreqAmt2, \modFreqAmt3, \modBus1, \modBus2, \modBus3].includes(key)) {
            this.clearVoiceStretchMaps(voice);
        };
    }

    stretchExpressionMoved { arg expression;
        ^expression[\bend] != 1 or: { expression[\position] != 0 } or: { expression[\size] != 0 }
    }

    ownStretchResetPairs { arg voice;
        var synth = synths[this.grainKey(voice)];
        if (synth.isNil or: { synth.defName.asSymbol != \strataGrainBuf }) { ^[] };
        ^this.stretchResetPairs(voice, synth, this.ownNotePairs(voice, \strataGrainBuf))
    }

    extraStretchResetPairs { arg voice, record;
        if (record[\kind] != \buffer) { ^[] };
        ^this.stretchResetPairs(voice, record[\synth], this.noteRegionPairs(record) ++ this.notePitchPairs(voice, record)
            ++ this.noteExpressionPairs(record[\kind], record[\expression]))
    }

    clearReaderStretchMap { arg synth;
        if (this.hasStretchMap(synth)) {
            this.sendToSynth(synth.setMsg(\stretchPhaseMap, this.neutralStretchMap.bufnum));
            this.areaCall(\retainStretchMap, synth, this.neutralStretchMap);
        };
    }

    clearVoiceStretchMaps { arg voice;
        this.clearReaderStretchMap(synths[this.grainKey(voice)]);
        this.noteSynths(voice, \grain).do({ arg synth; this.clearReaderStretchMap(synth) });
    }
}
