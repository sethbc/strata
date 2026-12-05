// StrataEnvelopes.sc
// The envelopes area (3.7, design §7.1, §7.3): envelope nodes that a
// voice's hits fire and that write the fast-modulation buses. A route
// (0..numEnvRoutes - 1, Lua's matrix slot) has at most one node,
// \strataEnvelope, at the tail of the modulation area's fastModGroup, on one
// channel of fastModBus (fastModChannel); its source is the voice whose
// hits fire it. The voiceHit hook sends each route of the hit voice its
// hold and a trigger, in one message: no message from Lua per hit, and
// never a node per hit. setFastEnv starts, moves and sets a route's node;
// stopFastEnv releases it. The rules are the engine LFOs': offsets only,
// one node per route at every moment (a releasing one included), a channel
// zeroed when its last writer ends, every message through sendToSynth. See
// docs/notes/engine/envelopes.md.

+ Engine_Strata {
    // The routes (setFastEnv's route 0-15): one per matrix slot. Lua's
    // S.constants.MATRIX_SLOTS is the same number (a docs test compares them)
    numEnvRoutes { ^16 }

    // The control block (frames) a looping envelope's period is counted in
    // (#1301): norns' scsynth runs 64-frame blocks, and \strataEnvelope's
    // segments each take whole blocks and its loop starts again a block
    // after its end. Lua's model (lib/envelopes.lua, ENV.control_block)
    // counts the same blocks (a unit test compares the two); the engine
    // check holds its server's block to it
    envControlBlockFrames { ^64 }

    // The envelopes area (order 190, after modulation's 160: fastModGroup
    // exists from its start)
    strataAreaEnvelopes {
        ^(
            order: 190,
            allocState: { this.areaCall(\allocEnvelopes) },
            addDefs: { this.areaCall(\addEnvelopeDefs); [] },
            addCommands: { this.areaCall(\addEnvelopeCommands) },
            start: { this.areaCall(\startEnvelopes) },
            stop: { this.areaCall(\stopEnvelopes) },
            free: { this.areaCall(\freeEnvelopes) },
            voiceHit: { arg voice, kind; this.areaCall(\envelopesHit, voice, kind) }
        )
    }

    // areaState[\envelopes]: routes (one place per route: nil, or an Event
    // of its node and settings), nodeChannels (each envelope node -> the
    // channel it writes, until it ends), levels (a control bus of one
    // channel per route, where the route's node writes what it puts on its
    // channel, so a source change's new node or a moved node can fade from
    // it: #1309, #1315; then one sink channel, envLevelSink, the default of
    // a node's level and leave; a freed control bus keeps its last value on
    // the server, so it starts at 0), received (what each command last
    // took, for the engine check) and stopped (true until start: the area
    // not started yet). While it is true, and once the engine is past stop
    // (pastStop, from free's stop phase, #942), commands and hits do
    // nothing, and no node's end
    // restarts or zeroes anything
    allocEnvelopes {
        var state = areaState[\envelopes];
        state[\levels] = Bus.control(context.server, this.numEnvRoutes + 1);
        state[\levels].setAll(0);
        state[\routes] = Array.newClear(this.numEnvRoutes);
        state[\held] = Array.newClear(this.numEnvRoutes);
        state[\nodeChannels] = IdentityDictionary.new;
        state[\received] = IdentityDictionary.new;
        state[\stopped] = true;
    }

    startEnvelopes { areaState[\envelopes][\stopped] = false }

    // The places are forgotten first, and the engine is past stop by now
    // (pastStop), so no node's end starts another or zeroes a channel; the
    // nodes are freed (the modulation area's stop,
    // after this one, frees fastModGroup too)
    stopEnvelopes {
        var state = areaState[\envelopes], nodes = state[\nodeChannels].keys;
        state[\routes] = Array.newClear(this.numEnvRoutes);
        state[\held] = Array.newClear(this.numEnvRoutes);
        state[\nodeChannels] = IdentityDictionary.new;
        nodes.do({ arg synth; this.sendToSynth(synth.freeMsg) });
    }

    // How long a route's change fades (s): the fade and a control block. A
    // change that would start another fade (a source change, a move) sooner
    // than this after the route's last one is held until then (#1317)
    envChangeSeconds { ^this.fastLfoFadeSeconds + (context.server.options.blockSize / context.server.sampleRate) }

    // The time a route's change is made and dated from (s): when it runs,
    // not when it was scheduled. In a SystemClock callback (a held
    // change's release) SystemClock.seconds is the callback's scheduled
    // time, however late sclang runs it, so a late release would date its
    // fade window too early and a later change could cut that fade (#1340);
    // Main.elapsedTime is the same clock read now (never earlier than the
    // scheduled time, which the max keeps)
    envNow { ^Main.elapsedTime.max(SystemClock.seconds) }

    // The level bus's sink: the channel after the routes' (a node started
    // without level or leave writes there, never a live channel)
    envLevelSink { ^areaState[\envelopes][\levels].index + this.numEnvRoutes }

    // The routes' level bus (after every node is freed: free runs every
    // stop first). After an alloc that failed before allocEnvelopes the
    // place is nil, which answers free
    freeEnvelopes { areaState[\envelopes][\levels].free }

    // \strataEnvelope (design §7.1): 0 to 1 over attack, 1 to sustain over
    // decay, sustain for hold, sustain to 0 over release, each slope bent by
    // curve, from a trigger (t_hit, or loop's restart); a trigger starts the
    // attack from the level the envelope is at (EnvGen restarts a segment
    // from its current level). Sustain 0 is an attack and a decay: its hold
    // and release take no time. With loop 1 it starts again each time it
    // ends (the end, read through LocalIn, is a trigger a block later),
    // and at once when it has never run. The shape times depth (lagged 20
    // ms) on one channel, under a 20 ms ASR on gate that frees the node at
    // its release's end. Control rate, no delay line or table (LocalIn.kr
    // keeps one value in the graph). What it writes also goes to its
    // route's channel of the level bus (level; every start passes it, the
    // default is the sink). At t_fade it latches what that channel holds
    // (for a source change's new node, started with t_fade 1, its route's
    // old node's last block; for a moved node, its own last block on the
    // channel it leaves) and writes it to leave, the channel left (the same
    // channel when a source change stays), falling to 0 in a line over
    // fastLfoFadeSeconds, so no channel steps (#1309, #1315); the level bus
    // takes that fade too while it is on the node's own channel, so a
    // second source change within 20 ms carries the rest of it. A move also
    // sends t_enter, from which the node's own output rises on the channel
    // it enters in the same line, 0 to 1 (#1316; the level bus holds the
    // ramped level). Never triggered, the fade is 0 and the ramp exactly 1,
    // and the node writes what it did before
    addEnvelopeDefs {
        var fade = this.fastLfoFadeSeconds, sink = this.envLevelSink;
        SynthDef(\strataEnvelope, { arg out, depth = 0, attack = 0.005, decay = 0.2, sustain = 0, release = 0.2, curve = -4,
            loop = 0, hold = 0, t_hit = 0, gate = 1, t_fade = 0, t_enter = 0;
            var ended = LocalIn.kr(1, 1), held = sustain > 0, level = \level.kr(sink), leave = \leave.kr(sink);
            var trigger, shape, gateEnv, falling, carried, sig;
            trigger = t_hit + ((loop > 0) * ended);
            shape = EnvGen.kr(Env([0, 1, sustain, sustain, 0], [attack, decay, hold * held, release * held], curve), trigger);
            // ended: the envelope has run to its end, or has never run
            LocalOut.kr(Done.kr(shape).max(PulseCount.kr(trigger) < 1));
            gateEnv = EnvGen.kr(Env.asr(fade, 1, fade), this.openedGate(gate), doneAction: 2);
            // a line from 1 to 0 from t_fade (a Sweep reset by it)
            falling = (1 - Sweep.kr(t_fade, fade.reciprocal)).max(0);
            // the level channel at t_fade (read before this node writes it in
            // the block) in that line; 0 before any t_fade
            carried = Latch.kr(In.kr(level), t_fade) * falling;
            // after a move (t_enter, with its t_fade) the output rises in the
            // same line's complement; never moved, the factor is exactly 1
            sig = shape * depth.lag(fade) * gateEnv * (1 - (falling * Latch.kr(1, t_enter)));
            ReplaceOut.kr(level, sig + (carried * BinaryOpUGen('==', leave, out)));
            Out.kr(out, sig);
            Out.kr(leave, carried);
        }).add;
    }

    // A route's node from its place (its controls), its route's level
    // channel and a leave, at the tail of fastModGroup, watched until it
    // ends; leave (a source change's: the channel the old node wrote) fades
    // the old node's last level out there. Without one the node's leave is
    // this engine's sink, never the def's default: a second engine on the
    // server rebuilds the def with its own sink, freed with it
    startFastEnv { arg route, place, leave;
        var state = areaState[\envelopes], synth;
        var args = place[\controls] ++ [\level, state[\levels].index + route, \leave, leave ? this.envLevelSink];
        if (leave.notNil) { args = args ++ [\t_fade, 1] };
        synth = Synth(\strataEnvelope, args, areaState[\modulation][\fastModGroup], \addToTail);
        ^this.areaCall(\watchFastEnv, route, synth, place[\channel])
    }

    watchFastEnv { arg route, synth, channel;
        areaState[\envelopes][\nodeChannels][synth] = channel;
        this.watchSynthEnd(synth, { this.fastEnvEnded(route, synth) });
        ^synth
    }

    // Whether no envelope node writes channel now
    envChannelUnwritten { arg channel; ^areaState[\envelopes][\nodeChannels].includes(channel).not }

    // A route's node ended. Still its place's and running: its release ended
    // just as setFastEnv re-gated it, so it starts again (a route is never
    // left without its node). Its place's, not running (stopFastEnv
    // released it): the route has none now.
    // Either way, or for a node no longer its route's, its channel goes to 0
    // unless another envelope node writes it now
    fastEnvEnded { arg route, synth;
        var state = areaState[\envelopes], channel = state[\nodeChannels].removeAt(synth), place;
        if (state[\stopped] or: { this.pastStop }) { ^this };
        place = state[\routes][route];
        if (place.notNil and: { place[\synth] === synth }) {
            if (place[\running]) { place[\synth] = this.startFastEnv(route, place); ^this };
            state[\routes][route] = nil;
        };
        if (channel.notNil and: { this.envChannelUnwritten(channel) }) { this.zeroFastModChannels(channel, 1) };
    }

    // Edits keep the active segment of a route from the same source.
    // A new source gets a fresh generator, including when the old node
    // is releasing. Only the source's own hits (or its loop) start it.
    // The channel a change leaves (the old node's, for a source change; the
    // node's own old one, for a move) fades from its last level over 20 ms,
    // never a /c_fill (#1309, #1315: an amp offset is read unlagged)
    setFastEnv { arg route, source, voice, destination, depth, attack, decay, sustain, release, curve, loop;
        var state = areaState[\envelopes], place = state[\routes][route], channel = this.fastModChannel(voice, 0, destination);
        var controls = [\out, channel, \depth, depth, \attack, attack, \decay, decay, \sustain, sustain, \release, release,
            \curve, curve, \loop, loop];
        var held = [source, voice, destination, depth, attack, decay, sustain, release, curve, loop];
        var oldChannel, sourceChanged;
        if (state[\stopped] or: { this.pastStop }) { ^this };
        this.stretchFastRoute(voice, destination);
        if (place.notNil and: { place[\channel] != channel }) {
            numVoices.do({ arg previous;
                var first = this.fastModBlock(previous, 0);
                if (place[\channel].inclusivelyBetween(first, first + 2)) {
                    areaState[\positions][\stretchSettle][previous] = this.envNow + this.envChangeSeconds;
                };
            });
        };
        if (place.isNil) {
            // a set that finds no place is the latest: a change held for a
            // place since forgotten is dropped
            state[\held][route] = nil;
            place = (source: source, channel: channel, controls: controls, running: true);
            state[\routes][route] = place;
            place[\synth] = this.startFastEnv(route, place);
            ^this
        };
        // a change after a held one waits with it (the latest wins); a
        // change that would start a fade while the last one fades is held
        if (state[\held][route].notNil) { state[\held][route] = held; ^this };
        if (((place[\source] != source) or: { place[\channel] != channel })
            and: { place[\fadeUntil].notNil } and: { this.envNow < place[\fadeUntil] }) {
            state[\held][route] = held;
            this.areaCall(\holdFastEnv, route, place[\fadeUntil]);
            ^this
        };
        oldChannel = place[\channel];
        sourceChanged = place[\source] != source;
        if (sourceChanged or: { oldChannel != channel }) { place[\fadeUntil] = this.envNow + this.envChangeSeconds };
        place[\source] = source;
        place[\channel] = channel;
        place[\controls] = controls;
        place[\running] = true;
        if (sourceChanged) {
            context.server.makeBundle(nil, {
                var old = place[\synth];
                this.sendToSynth(old.freeMsg);
                state[\nodeChannels].removeAt(old);
                place[\synth] = this.areaCall(\startFastEnv, route, place, oldChannel);
            });
            ^this
        };
        state[\nodeChannels][place[\synth]] = channel;
        this.sendToSynth(place[\synth].setMsg(\gate, 1,
            *(controls ++ (if (oldChannel != channel) { [\leave, oldChannel, \t_fade, 1, \t_enter, 1] } { [] }))));
    }

    // A held change (areaState[\envelopes][\held], one place per route) goes
    // when its route's fade ends, if it is still held (a stop drops it, and
    // so does a set that found the route without a place): to its place,
    // or as a fresh set if its route's node ended and the place was
    // forgotten meanwhile, so the latest change is never lost. The delay
    // is counted from SystemClock.seconds, as SystemClock.sched counts it
    // (from the calling thread's time), so the release is due at until
    holdFastEnv { arg route, until;
        SystemClock.sched((until - SystemClock.seconds).max(0), {
            this.areaCall(\releaseHeldFastEnv, route);
            nil
        });
    }

    releaseHeldFastEnv { arg route;
        var state = areaState[\envelopes], held;
        if (state[\stopped] or: { this.pastStop }) { ^this };
        held = state[\held][route];
        if (held.isNil) { ^this };
        state[\held][route] = nil;
        this.setFastEnv(route, *held);
    }

    // stopFastEnv: release the route's node (20 ms); its channel is zeroed
    // when it ends (fastEnvEnded). No-op without a running node. A held
    // change is dropped: the stop is later
    stopFastEnv { arg route;
        var place = areaState[\envelopes][\routes][route];
        areaState[\envelopes][\held][route] = nil;
        if (place.notNil and: { place[\running] }) {
            place[\running] = false;
            this.sendToSynth(place[\synth].setMsg(\gate, 0));
        };
    }

    // A hit on voice (every kind: \start, \retrigger, \note): each running
    // route whose source is voice gets the hit's hold (ruling 26: seqGate x
    // gateSeconds as the stage keeps them, 0 and 0.1 until Lua sends them)
    // and a trigger, in one message. An inlined while, no closure: hits can
    // come hundreds a second
    envelopesHit { arg voice, kind;
        var state = areaState[\envelopes], places = state[\routes], route = 0, place, controls, hold;
        if (state[\stopped] or: { this.pastStop }) { ^this };
        controls = grainControls[voice];
        hold = (controls[\seqGate] ? 0) * (controls[\gateSeconds] ? 0.1);
        while { route < places.size } {
            place = places[route];
            if (place.notNil and: { place[\running] } and: { place[\source] == voice }) {
                this.sendToSynth(place[\synth].setMsg(\hold, hold, \t_hit, 1));
            };
            route = route + 1;
        };
    }

    // What a command took, for the engine check
    receiveEnvelope { arg command, values;
        areaState[\envelopes][\received][command] = values;
    }

    // The two commands (design §7.3). Each checks its indices, then every
    // continuous argument's finiteness, as the modulation area's do (a bad
    // one of either is ignored with one line, and the command does
    // nothing), clips the continuous arguments only then, records what it
    // took and acts. The Lua engine stub reads the clips (name =
    // msg[i].clip(...)) as its limits, and its index limits from
    // numEnvRoutes and the modulation area's numbers
    addEnvelopeCommands {
        var lastRoute = this.numEnvRoutes - 1, lastVoice = numVoices - 1, lastDestination = this.numFastDestinations - 1;

        // Route route, fired by source's hits, on voice's fast destination
        // (note slot 0): depth (half ranges), attack, decay and release (s),
        // sustain (0-1), curve and loop (0 or 1)
        this.addCommand(\setFastEnv, "iiiiffffffi", { arg msg;
            var route = msg[1], source = msg[2], voice = msg[3], destination = msg[4], loop = msg[11];
            var depth, attack, decay, sustain, release, curve;
            if (this.fastModIndicesValid(\setFastEnv, [[\route, route, lastRoute], [\source, source, lastVoice],
                [\voice, voice, lastVoice], [\destination, destination, lastDestination], [\loop, loop, 1]])
                and: { this.fastModValuesFinite(\setFastEnv, [[\depth, msg[5]], [\attack, msg[6]], [\decay, msg[7]],
                    [\sustain, msg[8]], [\release, msg[9]], [\curve, msg[10]]]) }) {
                depth = msg[5].clip(-2, 2); attack = msg[6].clip(0.001, 10); decay = msg[7].clip(0.001, 10);
                sustain = msg[8].clip(0, 1); release = msg[9].clip(0.001, 10); curve = msg[10].clip(-8, 8);
                this.receiveEnvelope(\setFastEnv, [route, source, voice, destination, depth, attack, decay, sustain, release, curve, loop]);
                this.setFastEnv(route, source, voice, destination, depth, attack, decay, sustain, release, curve, loop);
            };
        });

        // Release a route's node
        this.addCommand(\stopFastEnv, "i", { arg msg;
            var route = msg[1];
            if (this.fastModIndicesValid(\stopFastEnv, [[\route, route, lastRoute]])) {
                this.receiveEnvelope(\stopFastEnv, [route]);
                this.stopFastEnv(route);
            };
        });
    }
}
