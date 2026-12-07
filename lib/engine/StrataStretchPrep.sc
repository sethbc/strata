// Optional, generation-bound phase tables for sliced Stretch. No playback
// command waits for the feeder. Live or unconfirmed mappings cannot be reused.
+ Engine_Strata {
    // The phase tables the feeder holds, and its most pending builds,
    // analyzed regions and refused keys: every slice of two voices' slots of
    // stretchMarkerLimit slices (#1846), so in-order playback of both never
    // evicts a table it still needs. 256 frames a table, ordinary RAM
    // (fixedBufferBytes counts them). Allocated and freed in chunks of
    // drainBatch, the server's replies read between them (drainReplies,
    // #1387), as the window bank's are
    stretchTableLimit { ^this.stretchMarkerLimit * 2 }

    allocStretchState {
        var state = (queue: List.new(this.stretchTableLimit), features: List.new(this.stretchTableLimit),
            bypass: List.new(this.stretchTableLimit), pins: IdentityDictionary.new, running: false, stopped: false);
        areaState[\buffers][\stretch] = state;
        state[\tables] = List.new(this.stretchTableLimit);
        this.stretchTableLimit.do({ arg index;
            if ((index > 0) and: { index % this.drainBatch == 0 }) { this.areaCall(\drainReplies, "the engine's start") };
            state[\tables].add((buffer: Buffer.alloc(context.server, StrataStretchAnalysis.mapFrames), used: 0))
        });
    }

    invalidateStretchSlot { arg index;
        var state = areaState[\buffers][\stretch];
        if (state.notNil) {
            if (this.pastStop.not and: { state[\pins].notEmpty }) {
                this.slotGrainSynths(index).do({ arg synth;
                    if (this.hasStretchMap(synth)) {
                        this.sendToSynth(synth.setMsg(\stretchPhaseMap, this.neutralStretchMap.bufnum));
                        this.areaCall(\retainStretchMap, synth, this.neutralStretchMap);
                    };
                });
            };
            state[\queue].removeAllSuchThat({ arg key; key[0][0] == index });
            state[\features].removeAllSuchThat({ arg row; row[0][0] == index });
            state[\bypass].removeAllSuchThat({ arg key; key[0][0] == index });
            state[\tables].do({ arg table;
                if (table[\key].notNil and: { table[\key][0][0] == index }) { table[\key] = nil }
            });
        };
    }

    stopStretchState {
        var state = areaState[\buffers][\stretch];
        state !? {
            state[\stopped] = true;
            state[\queue].clear;
            state[\cancel].value;
            state[\pins].values.do({ arg owner; owner[\watcher] !? { arg watcher; watcher.free } });
            state[\pins].clear;
        };
    }

    freeStretchState {
        var state = areaState[\buffers][\stretch];
        state !? {
            state[\tables].clump(this.drainBatch).do({ arg chunk, index;
                if (index > 0) { this.areaCall(\drainReplies, "the engine's free") };
                chunk.do({ arg entry; entry[\buffer].free });
            });
            state[\tables].clear;
        };
    }

    stretchSourceCurrent { arg source;
        var slot = source[0];
        ^this.pastStop.not and: { slotChanges[slot] == source[1] }
            and: { bufferFrames[slot] == source[2] } and: { bufferSampleRates[slot] == source[3] }
            and: { this.slotRecording(slot).not } and: { this.takeEnding(slot).not }
    }

    // The lookup stores displacement in units of this region's legal span.
    // Its source measurements and table do not change with tempo or density.
    stretchMapInfo { arg slot, start, length, grainSize, grainRate;
        var state = areaState[\buffers][\stretch], source, key, current, frames, rate;
        var limits = [start, length, grainSize, grainRate];
        if (this.pastStop or: { state.isNil } or: { state[\stopped] } or: { slot.isInteger.not }
            or: { this.validBuffer(slot).not }
            or: { limits.any({ arg n; n.isNumber.not or: { n.isNaN } or: { n.abs == inf } }) }
            or: { start < 0 } or: { length <= 0 } or: { (start + length) > 1.000001 }
            or: { grainSize <= 0 } or: { grainRate <= 0 }) { ^nil };
        frames = bufferFrames[slot]; rate = bufferSampleRates[slot];
        if ((grainRate - (rate / context.server.sampleRate)).abs > 1e-5) { ^nil };
        if ((frames * length) < (2 * StrataStretchAnalysis.windowFrames(rate))) { ^nil };
        source = [slot, slotChanges[slot], frames, rate, frames * start, frames * length];
        if (this.stretchSourceCurrent(source).not) { ^nil };
        key = [source, grainSize, grainRate];
        current = state[\tables].detect({ arg entry; entry[\key] == key });
        if (current.notNil) { current[\used] = Main.elapsedTime; ^current[\info] };
        if (state[\active] != key and: { state[\queue].includesEqual(key).not }
            and: { state[\bypass].includesEqual(key).not } and: { state[\queue].size < this.stretchTableLimit }) {
            state[\queue].add(key);
            if (state[\running].not) {
                state[\running] = true;
                fork { this.areaCall(\drainStretchRequests, state) };
            };
        };
        ^nil
    }

    warmStretchMap { arg slot, start, length, scan, grainSize, grainRate, density, phase;
        var info = this.stretchMapInfo(slot, start, length, grainSize, grainRate);
        ^if (info.notNil) { info[\buffer] } { this.neutralStretchMap }
    }

    stretchMapFor { arg slot, start, length, scan, grainSize, grainRate, density, phase;
        ^this.warmStretchMap(slot, start, length, scan, grainSize, grainRate, density, phase)
    }

    drainStretchRequests { arg state;
        {
            while { state[\stopped].not and: { state[\queue].notEmpty } } {
                state[\active] = state[\queue].removeAt(0);
                try { this.areaCall(\buildStretchMap, state, state[\active]) } { arg error;
                    ("strata: optional Stretch preparation failed: " ++ error).postln;
                };
                state[\active] = nil;
                0.001.wait;
            };
        }.protect { state[\active] = nil; state[\running] = false };
    }

    // One private set of responders for the serial feeder. Only a matched,
    // complete reply supplies samples. Timeout leaves the entry retryable.
    stretchReadBatch { arg state, requests, messages;
        var result = Dictionary.new, condition = Condition(false), watcher, finish, closed = false;
        finish = {
            if (closed.not) {
                closed = true; watcher.free; condition.test = true; condition.signal;
            };
        };
        watcher = OSCFunc({ arg reply;
            var key = reply.copyRange(1,3);
            if (requests.includesEqual(key) and: { reply.size == (4+key[2]) }) {
                result[key] = reply.copyToEnd(4).as(Signal);
                if (result.size == requests.size) { finish.value };
            };
        }, '/b_setn', context.server.addr);
        state[\cancel] = finish;
        {
            context.server.sendBundle(nil, *messages);
            SystemClock.sched(0.25, { finish.value; nil });
            condition.wait;
        }.protect { finish.value; state[\cancel] = nil };
        ^if (result.size == requests.size and: {state[\stopped].not}) { result }
    }

    stretchWindows { arg state, source;
        var slot = source[0], rate = source[3], start = source[4], length = source[5];
        var count = StrataStretchAnalysis.windowFrames(rate), requests = List.new(32), replies, positions, buffers;
        if (count < 64 or: {count > 4096}) { ^nil };
        positions = Array.fill(4, { arg j; (start+(length*0.25)+(j/3*((length*0.5)-count))).round.asInteger });
        buffers = [buffersL[slot].bufnum,buffersR[slot].bufnum];
        buffers.do({ arg buf; positions.do({ arg pos;
            (0, 1536 .. count-1).do({ arg offset;
                var key = [buf,pos+offset,(count-offset).min(1536)];
                if (requests.includesEqual(key).not) { requests.add(key) }
            })
        }) });
        replies = this.areaCall(\stretchReadBatch, state, requests,
            requests.collect({ arg key; ['/b_getn'] ++ key }));
        if (replies.isNil or: {this.stretchSourceCurrent(source).not}) { ^nil };
        ^buffers.collect({ arg buf; positions.collect({ arg pos;
            var signal = Signal.newClear(count);
            (0, 1536 .. count-1).do({ arg offset;
                signal.overWrite(replies[[buf,pos+offset,(count-offset).min(1536)]],offset)
            });
            signal
        }) })
    }

    // A silent window cannot establish a silent channel. Check the complete
    // region plus any audio the last legal grain can reach. A very long or
    // unavailable region receives no single-carrier correction.
    stretchSilentLane { arg state, source, lane, first, last;
        var pos = first, buf = [buffersL[source[0]], buffersR[source[0]]][lane].bufnum;
        var pageFrames = 1536, batchPages = 4, maxPages = 64;
        if ((last - first) > (pageFrames * maxPages)) { ^false };
        while { pos < last } {
            var requests = List.new(batchPages), replies;
            batchPages.do({
                if (pos < last) {
                    var frames = pageFrames.min(last - pos);
                    requests.add([buf, pos, frames]); pos = pos + frames;
                }
            });
            replies = this.areaCall(\stretchReadBatch, state, requests,
                requests.collect({ arg key; ['/b_getn'] ++ key }));
            if (replies.isNil or: {this.stretchSourceCurrent(source).not}) { ^nil };
            if (replies.values.any({ arg samples; samples.peak != 0 or: {StrataStretchAnalysis.finiteSamples(samples).not} })) { ^false };
            this.yieldToCommands(this.commandGap);
        };
        ^true
    }

    buildStretchMap { arg state, key;
        var source = key[0], features, windows, pitches, table, entry, buf, request, reply, active;
        var readFrames = key[1] * key[2] * context.server.sampleRate;
        var high = (source[2] - 4 - readFrames).max(0), first = source[4].min(high);
        var last = (source[4] + source[5]).min(high), width = last - first;
        var proceed = {
            this.yieldToCommands(this.commandGap);
            state[\stopped].not and: { this.stretchSourceCurrent(source) }
        };
        if (this.stretchSourceCurrent(source).not) { ^this };
        features = state[\features].detect({ arg row; row[0] == source });
        if (features.isNil) {
            windows = this.areaCall(\stretchWindows, state, source);
            if (windows.isNil) { ^this };
            pitches = StrataStretchAnalysis.carriers(windows, source[3], proceed);
            if (this.stretchSourceCurrent(source).not or: {state[\stopped]}) { ^this };
            features = [source, pitches, windows.collect({ arg lane; lane.every({ arg w; w.peak == 0 }) })];
            if (state[\features].size >= this.stretchTableLimit) { state[\features].removeAt(0) };
            state[\features].add(features);
        };
        pitches = features[1];
        if (width > 0 and: {pitches.notNil}) {
            active = pitches.count(_.notNil);
            if (active == 1) {
                var lane = pitches.indexOf(nil), silent = false;
                if (features[2][lane]) {
                    silent = this.areaCall(\stretchSilentLane, state, source, lane,
                        first.floor.asInteger,
                        (source[4] + source[5]).max(last + readFrames + 4).ceil.asInteger.min(source[2].asInteger));
                };
                if (silent.isNil) { ^this };
                if (silent.not) { active = 0 };
            };
            if (active > 0) { table = StrataStretchAnalysis.pairedTable(pitches, source[3], width, proceed) };
        };
        if (this.stretchSourceCurrent(source).not or: {state[\stopped]}) { ^this };
        if (table.isNil) {
            if (state[\bypass].size >= this.stretchTableLimit) { state[\bypass].removeAt(0) };
            state[\bypass].add(key); ^this
        };
        entry = state[\tables].reject({ arg row; this.stretchMapPinned(row[\buffer]) }).minItem({ arg row; row[\used] });
        if (entry.isNil) { ^this };
        entry[\key] = nil; buf = entry[\buffer].bufnum;
        request = [buf, 0, table.size];
        reply = this.areaCall(\stretchReadBatch, state, [request],
            [(['/b_setn'] ++ request) ++ table.asArray, ['/b_getn'] ++ request]);
        if (reply.notNil and: {this.stretchSourceCurrent(source)} and: {StrataStretchAnalysis.matchesTable(reply[request], table)}) {
            var measured = pitches.reject(_.isNil).first;
            entry[\info] = (buffer: entry[\buffer], pitches: pitches, width: width, length: source[5],
                cycles: pitches.collect({ arg hz; (hz ? measured) / source[3] }));
            entry[\key] = key; entry[\used] = Main.elapsedTime;
        };
    }

    hasStretchMap { arg synth;
        var state = areaState[\buffers][\stretch], owner = state !? { state[\pins][synth] };
        ^owner.notNil and: {owner[\desired] !== this.neutralStretchMap}
    }

    stretchMapPinned { arg buffer;
        ^areaState[\buffers][\stretch][\pins].values.any({ arg owner; owner[\held].includes(buffer) })
    }

    forgetStretchMap { arg synth;
        var state = areaState[\buffers][\stretch];
        state !? { state[\pins].removeAt(synth) !? { arg owner; owner[\watcher] !? { arg watcher; watcher.free } } };
    }

    retainStretchMap { arg synth, buffer;
        var state = areaState[\buffers][\stretch], owner;
        if (state.isNil or: {state[\stopped]}) { ^this };
        owner = state[\pins][synth];
        if (owner.isNil) {
            if (buffer === this.neutralStretchMap) { ^this };
            owner = (held: IdentitySet.new, serial: 0);
            state[\pins][synth] = owner;
        };
        if (owner[\desired] !== buffer) {
            owner[\serial] = owner[\serial]+1; owner[\desired] = buffer;
            if (buffer !== this.neutralStretchMap) { owner[\held].add(buffer) };
        };
        if (owner[\checking] != true and: {owner[\held].size > if (buffer === this.neutralStretchMap) {0} {1}}) {
            owner[\checking] = true;
            SystemClock.sched(0, { this.areaCall(\confirmStretchMap, state, synth, owner); nil });
        };
    }

    // Binding and reset are sent together by the reader. Ask that same
    // node which buffer it now reads before reusing any displaced table.
    confirmStretchMap { arg state, synth, owner;
        var buffer, serial, watch;
        if (state[\pins][synth] !== owner or: { state[\stopped] }) { ^this };
        buffer = owner[\desired]; serial = owner[\serial];
        watch = OSCFunc({ arg reply;
            if (reply[3] == buffer.bufnum and: {owner[\serial] == serial}) {
                owner[\held].clear;
                if (buffer === this.neutralStretchMap) { state[\pins].removeAt(synth) } { owner[\held].add(buffer) };
            };
            watch.free; owner[\watcher] = nil; owner[\checking] = false;
            if (owner[\serial] != serial) { this.areaCall(\retainStretchMap, synth, owner[\desired]) };
        }, '/n_set', context.server.addr, argTemplate: [synth.nodeID, \stretchPhaseMap]);
        owner[\watcher] = watch;
        this.sendToSynth(['/s_get', synth.nodeID, \stretchPhaseMap]);
        SystemClock.sched(0.25, {
            if (owner[\watcher] === watch) {
                watch.free; owner[\watcher] = nil; owner[\checking] = false;
            }; nil
        });
    }
}
