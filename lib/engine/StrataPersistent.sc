// StrataPersistent.sc
// The persistent area: each area's start sends its persistent nodes as one
// bundle with the groups they go into (startPersistent), and the start's
// check, after every other area's start, finds each of them on the server
// or starts it again in its place (#1386). See docs/notes/engine/lifecycle.md
// (The start's persistent nodes).

+ Engine_Strata {
    // The persistent area (order 200: its start runs after every other's)
    strataAreaPersistent {
        ^(
            order: 200,
            start: { this.areaCall(\confirmPersistentNodes) }
        )
    }

    // Send the node creations func makes (Group and Synth calls, as in any
    // start) as one bundle, so a group and the nodes placed in it reach the
    // server together or not at all: scsynth runs a bundle's messages in
    // order, where a synth in a datagram of its own can arrive before its
    // group's ("Group N not found", and the node never runs: #1386, a
    // voice's stage, silent all session). A bundle that places a node into
    // a group an earlier bundle made waits for the server's replies first
    // (drainReplies: one bounded sync), so that group is there. Each
    // creation is kept for the start's check (confirmPersistentNodes), a
    // synth's with its holder, its key in synths (#1396), and the check is
    // pending from the first (startCheckPending) until it has answered or
    // given up.
    startPersistent { arg func;
        var state = areaState[\persistent], server = context.server, messages;
        if (state[\made].isNil) {
            state[\made] = List.new; state[\unsynced] = IdentitySet.new; state[\holders] = IdentityDictionary.new;
            state[\checkPending] = true;
        };
        messages = server.makeBundle(false, func);
        if (messages.any({ arg msg; this.persistentPlace(msg) !? { arg place; state[\unsynced].includes(place[1]) } ? false })) {
            this.areaCall(\drainReplies, "the engine's start");
            state[\unsynced].clear;
        };
        if (messages.notEmpty) { server.sendBundle(nil, *messages) };
        messages.do({ arg msg;
            if (this.persistentPlace(msg).notNil) { state[\made].add(msg) };
            if (this.persistentCommand(msg) == \g_new) { state[\unsynced].add(msg[1]) };
            if (this.persistentCommand(msg) == \s_new) {
                synths.keysValuesDo({ arg key, node; if (node.nodeID == msg[2]) { state[\holders][msg[2]] = key } });
            };
        });
    }

    // Whether the start's check has yet to answer (#1396): a node lost at
    // the start is the check's until then, so a start judgment of its own
    // (judgeWriterStart) waits for it instead of forgetting the node the
    // check is about to start again
    startCheckPending {
        ^(areaState !? { areaState[\persistent] } !? { arg state; state[\checkPending] == true }) ? false
    }

    // A message's command if it makes a node (\s_new, \g_new), else nil
    persistentCommand { arg msg;
        var name = msg[0];
        ^case
            { (name == 9) or: { name.asString == "/s_new" } } { \s_new }
            { (name == 21) or: { name.asString == "/g_new" } } { \g_new }
            { nil }
    }

    // A node creation's node id, and its place: [add action, target id]
    // (0 head, 1 tail, 2 before, 3 after); nil for any other message
    persistentNodeID { arg msg;
        ^switch (this.persistentCommand(msg), \s_new, { msg[2] }, \g_new, { msg[1] }, { nil })
    }
    persistentPlace { arg msg;
        ^switch (this.persistentCommand(msg), \s_new, { [msg[3], msg[4]] }, \g_new, { [msg[2], msg[3]] }, { nil })
    }

    // The start's check (#1386): one query of the engine's tree through
    // serverReply, bounded (a give-up posts its line and goes on, the
    // nodes unchecked), then every persistent node the starts made and the
    // server lacks started again (restartMissingNodes). Inside a routine
    // (alloc's, norns' setEngine's) alloc waits for it, so the engine
    // reports itself ready with its nodes in place.
    confirmPersistentNodes {
        var state = areaState[\persistent], made = state[\made], holders = state[\holders], condition = Condition(false);
        var xg = context.xg.nodeID;
        state[\made] = nil;
        state[\unsynced] = nil;
        state[\holders] = nil;
        if (made.isNil) { state[\checkPending] = false; ^this };
        this.serverReply("the start's check of its nodes", "going on unchecked", '/g_queryTree.reply', [0, xg],
            ['/g_queryTree', xg, 0], { arg reply;
                // (cleared and signaled whatever the restarts do: left
                // pending, every first writer's judgment would wait for good,
                // and alloc with it)
                protect {
                    if (reply.notNil and: { this.pastStop.not }) { this.areaCall(\restartMissingNodes, made, reply, holders) };
                } {
                    state[\checkPending] = false;
                    condition.test = true;
                    condition.signal;
                };
            });
        if (thisThread.isKindOf(Routine)) { condition.wait };
    }

    // Start again, in creation order, every node of made whose id the
    // /g_queryTree reply lacks, with its own message and node id (its
    // object, kept in synths or areaState, stays the engine's), in its
    // place among the nodes made with it: one added at a target's head or
    // tail goes after (head) or before (tail) the nearest node made later
    // at the same place that the server has, as it was. All of them go as
    // one bundle, in that order, so a group and the nodes started again in
    // it arrive together, as at the start. One console line each, and the
    // count and the last line in areaState[\persistent][\restarted] (the
    // engine check reads them). A synth whose holder (holders: its key in
    // synths) names another node now, or none, is no longer the engine's
    // (replaced meanwhile: a stage's bad-value replacement or its restart,
    // an effect's bypass) and is left alone, with a line of its own, counted
    // in [\skipped] (#1396): started again, the server would run a node
    // the engine does not hold.
    restartMissingNodes { arg made, reply, holders;
        var present = IdentitySet.new, state = areaState[\persistent], i = 4, again = List.new;
        // the root's id and child count precede the depth-first records:
        // each record is an id and a child count, a synth's (-1) its def
        while { i < reply.size } {
            present.add(reply[i]);
            i = i + if (reply[i + 1] == -1) { 3 } { 2 };
        };
        made.do({ arg msg, index;
            var id = this.persistentNodeID(msg), place = this.persistentPlace(msg), resend = msg.copy, later, line;
            var holder = holders !? { holders[id] };
            if (present.includes(id).not and: { holder.notNil } and: { (synths[holder] !? _.nodeID) != id }) {
                line = "strata: node % (%) was missing after the engine's start and the engine holds another in its place; not started again".format(
                    id, msg[1]);
                line.postln;
                if (state[\skipped].isNil) { state[\skipped] = (count: 0, line: "") };
                state[\skipped][\count] = state[\skipped][\count] + 1;
                state[\skipped][\line] = line;
            } {
                if (present.includes(id).not) {
                    if (place[0] <= 1) {
                        later = made.copyToEnd(index + 1).detect({ arg each;
                            (this.persistentPlace(each) == place) and: { present.includes(this.persistentNodeID(each)) }
                        });
                    };
                    later !? {
                        if (this.persistentCommand(msg) == \s_new) {
                            resend[3] = if (place[0] == 1) { 2 } { 3 }; resend[4] = this.persistentNodeID(later)
                        } {
                            resend[2] = if (place[0] == 1) { 2 } { 3 }; resend[3] = this.persistentNodeID(later)
                        };
                    };
                    again.add(resend);
                    present.add(id);
                    line = "strata: node % (%) was missing after the engine's start; started again".format(id,
                        if (this.persistentCommand(msg) == \s_new) { msg[1] } { "a group" });
                    line.postln;
                    if (state[\restarted].isNil) { state[\restarted] = (count: 0, line: "") };
                    state[\restarted][\count] = state[\restarted][\count] + 1;
                    state[\restarted][\line] = line;
                };
            };
        });
        if (again.notEmpty) { context.server.sendBundle(nil, *again) };
    }
}
