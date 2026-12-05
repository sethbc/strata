// Optional, generation-bound phase tables for sliced Stretch. No playback
// command waits for the feeder. Live or unconfirmed mappings cannot be reused.
+ Engine_Strata {
    stretchTableLimit { ^32 }

    allocStretchState {
        var state = (queue: List.new(this.stretchTableLimit), features: List.new(64),
            bypass: List.new(64), pins: IdentityDictionary.new, running: false, stopped: false);
        areaState[\buffers][\stretch] = state;
        state[\tables] = List.new(this.stretchTableLimit);
        this.stretchTableLimit.do({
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
        state !? { state[\tables].do({ arg entry; entry[\buffer].free }); state[\tables].clear };
    }

    stretchSourceCurrent { arg source;
        var slot = source[0];
        ^this.pastStop.not and: { slotChanges[slot] == source[1] }
            and: { bufferFrames[slot] == source[2] } and: { bufferSampleRates[slot] == source[3] }
            and: { this.slotRecording(slot).not } and: { this.takeEnding(slot).not }
    }

    warmStretchMap { arg slot, start, length, scan, grainSize, grainRate, density, phase;
        var state = areaState[\buffers][\stretch], source, key, current, frames, rate;
        var limits = [start, length, scan, grainSize, grainRate, density];
        if (this.pastStop or: { state.isNil } or: { state[\stopped] } or: { slot.isInteger.not }
            or: { this.validBuffer(slot).not } or: { phase != 0 } or: { scan == 1 }
            or: { limits.any({ arg n; n.isNumber.not or: { n.isNaN } or: { n.abs == inf } }) }
            or: { start < 0 } or: {length <= 0} or: { (start+length) > 1.000001 }
            or: {scan <= 0} or: {grainSize <= 0} or: {grainRate <= 0} or: {density <= 0}) { ^this.neutralStretchMap };
        frames = bufferFrames[slot]; rate = bufferSampleRates[slot];
        if ((grainRate - (rate/context.server.sampleRate)).abs > 1e-5) { ^this.neutralStretchMap };
        if ((frames * length) < (2 * StrataStretchAnalysis.windowFrames(rate))) { ^this.neutralStretchMap };
        source = [slot, slotChanges[slot], frames, rate, frames*start, frames*length];
        if (this.stretchSourceCurrent(source).not) { ^this.neutralStretchMap };
        key = [source, scan, grainSize, grainRate, density];
        current = state[\tables].detect({ arg entry; entry[\key] == key });
        if (current.notNil) { current[\used] = Main.elapsedTime; ^current[\buffer] };
        if (state[\active] != key and: { state[\queue].includesEqual(key).not }
            and: { state[\bypass].includesEqual(key).not } and: { state[\queue].size < this.stretchTableLimit }) {
            state[\queue].add(key);
            if (state[\running].not) {
                state[\running] = true;
                fork { this.areaCall(\drainStretchRequests, state) };
            };
        };
        ^this.neutralStretchMap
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

    buildStretchMap { arg state, key;
        var source = key[0], features, windows, pitches, table, entry, buf, request, reply;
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
            if (this.stretchSourceCurrent(source).not) { ^this };
            if (state[\features].size >= 64) { state[\features].removeAt(0) };
            state[\features].add([source,pitches]);
        } { pitches = features[1] };
        table = pitches !? { StrataStretchAnalysis.phaseMap(pitches, source[3], source[4], source[5],
            source[2], key[2] * key[3] * context.server.sampleRate, key[1], key[4], proceed) };
        if (this.stretchSourceCurrent(source).not) { ^this };
        if (table.isNil) {
            if (state[\bypass].size >= 64) { state[\bypass].removeAt(0) };
            state[\bypass].add(key); ^this
        };
        entry = state[\tables].reject({ arg row; this.stretchMapPinned(row[\buffer]) }).minItem({ arg row; row[\used] });
        if (entry.isNil) { ^this };
        entry[\key] = nil; buf = entry[\buffer].bufnum;
        request = [buf, 0, table.size];
        reply = this.areaCall(\stretchReadBatch, state, [request],
            [(['/b_setn'] ++ request) ++ table.asArray, ['/b_getn'] ++ request]);
        if (reply.notNil and: {this.stretchSourceCurrent(source)} and: {(reply[request]-table).peak == 0}) {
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
