// Observe the allocation peak, outside the CPU windows. The two source
// groups are held just as in engine_check/memory.scd while matron sends
// its ordinary source changes. Only a fresh tree after resumption counts.
{ |engine, server, tag|
    var state = (tag: tag, root: engine.context.xg.nodeID);
    var groups = [engine.voiceGroup.nodeID, engine.processGroup.nodeID];
    var run = { |on| ['/n_run', groups[0], on, groups[1], on] };
    var await = { |ready, seconds|
        var until = Main.elapsedTime + seconds;
        while { ready.value.not and: { Main.elapsedTime < until } } { 0.004.wait };
        ready.value
    };
    {
        var off = Set.new, on = Set.new, packet, tree, ack, id, deadline, watchdog, held = false, releasing = false;
        var offReader, onReader, trees, receipts;
        var change = { |running|
            ack = false; id = UniqueID.next;
            server.sendBundle(nil, run.(running), ['/sync', id]);
            if(running == 1) {
                // Schedule on scsynth now. Waiting for the language's /synced
                // callback before querying can consume the whole 50 ms fade.
                server.sendBundle(0.028, ['/g_queryTree', state[\root], 0]);
            };
            await.({ ack }, 0.4)
        };
        var query = {
            tree = nil;
            server.sendMsg('/g_queryTree', groups[0], 0);
            await.({ tree.notNil }, 0.25);
            tree
        };
        offReader = OSCFunc({ |msg| if(groups.includes(msg[1])) {off.add(msg[1])} }, '/n_off', server.addr);
        onReader = OSCFunc({ |msg| if(groups.includes(msg[1])) {on.add(msg[1])} }, '/n_on', server.addr);
        receipts = OSCFunc({ |msg| if(msg[1] == id) {ack = true} }, '/synced', server.addr);
        // Different node IDs distinguish a delayed held reply from the
        // post-release query even if an earlier query timed out.
        trees = OSCFunc({ |msg|
            if(msg[2] == if(releasing) {state[\root]} {groups[0]}) {
                if(releasing.not or: {on.size == 2}) { tree = msg };
            };
        }, '/g_queryTree.reply', server.addr, argTemplate: [0]);
        {
            // Queue the device-server release before pausing, so even the
            // loss of the observing client leaves a bounded hold.
            watchdog = Main.elapsedTime + 6.1;
            server.sendBundle(6, run.(1));
            held = true;
            state[\pause_ack] = change.(0) and: { await.({ off.size == 2 }, 0.3) };
            if(state[\pause_ack]) {
                ("rig16-pool-ready-" ++ tag).postln;
                deadline = Main.elapsedTime + 4;
                while {
                    packet = query.value;
                    if(packet.notNil) { state[\held] = packet };
                    // The voice group identifies the end of the transition. The final judge
                    // independently checks every required def in one reply.
                    (packet.isNil or: {
                        (packet.count(_ == \strataKarplus) < 14) or: {
                            packet.count(_ == \strataRingWriteSpectral) < 7
                        }
                    }) and: { state[\cancel] != true } and: { Main.elapsedTime < deadline }
                } { 0.015.wait };
            };
        }.try({ |err| state[\error] = err.errorString });
        // Resume both groups even on cancellation or an incomplete graph.
        if(held) {
            releasing = true; tree = nil;
            state[\resume_ack] = change.(1);
            if(state[\resume_ack] != true) { state[\resume_ack] = change.(1) };
            state[\groups_resumed] = await.({ on.size == 2 }, 0.3);
            if(state[\resume_ack] and: {state[\groups_resumed]}) {
                if(await.({tree.notNil}, 0.3)) {state[\running] = tree};
            };
        };
        // The timed watchdog must have drained before another case can own
        // these groups. A final acknowledged release also covers a lost one.
        if(watchdog.notNil) {
            (watchdog - Main.elapsedTime).max(0).wait;
            id = UniqueID.next; ack = false;
            server.sendBundle(nil, run.(1), ['/sync', id]);
            state[\final_resume_ack] = await.({ack},0.4);
        };
        [trees, receipts, offReader, onReader].do(_.free);
        state[\done] = true;
    }.fork(SystemClock);
    state
}
