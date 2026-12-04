// Pool measurements shared by the memory budgets and the FDN comparison.
// parent resolves the current engine group after a tier change. reserveDef
// selects the original headroom for each area (64 or 256 KB per reserve).
{ arg h, parent, reserveDef;
var server = h.server, floodCount = 640, probeKB, calibrationCount;
// The measured nodes have their own group. Read IDs without controls so
// the 256-node guard comparison fits in one tree reply.
var requireNodes = { arg group, expected, stage;
    var found = IdentitySet.new(expected.size), missing, extra;
    h.synthNames(group, stage, { arg id; if (id != group.nodeID) { found.add(id) } });
    missing = expected.difference(found); extra = found.difference(expected);
    if (missing.notEmpty or: { extra.notEmpty }) {
        Error("%: missing %; unexpected %".format(stage, missing.asArray.sort, extra.asArray.sort)).throw;
    };
};

// Send the flood of small probes now (in processGroup, at the tail), with
// expected allocation failures quiet. Returns the bus, group and optional
// census (node ID -> def in the requested group at allocation). Read
// the count with floodResult once the server has answered.
// (A DelayN, and a GrainBuf or Pluck of a synth just started, takes its
// memory when it first runs, in the next block, where a graph takes its
// own at /s_new: so the flood waits a sync and 10 ms, past that block, for
// everything sent before it, the reserve included)
var floodStart = { arg censusGroup;
    var bus = Bus.control(server, floodCount + 1), group, reserve, allocations, receipt, census;
    // A census follows the allocations in this packet. Give its probes
    // server-assigned negative IDs so their /n_go burst cannot bury the
    // tree reply. Each probe reports on its own bus and frees with its group.
    var ids = floodCount.collect({ if (censusGroup.isNil) { server.nextNodeID } { -1 } });
    h.syncCommands("a flood's group, zeroed bus and reserve", {
        group = Group.tail(parent.value);
        bus.setAll(0);
        // The two delay probes write only zero or positive values here.
        reserve = 2.collect({ Synth(reserveDef, [\out, bus.index + floodCount], group) });
    });
    requireNodes.(group, reserve.collect(_.nodeID).as(IdentitySet), "flood reserve");
    0.01.wait;
    // Fill and release the reserve in one audio block. The last channel
    // is a receipt for this exact packet, even if its /n_go burst loses
    // the next /synced. Only the graph allocations may fail quietly.
    allocations = [['/error', -1]] ++ ids.collect({ arg id, index;
        ['/s_new', \strataCheckPoolProbe, id, 1, group.nodeID, \out, bus.index + index]
    }) ++ [['/error', -2]];
    receipt = ['/c_set', bus.index + floodCount, -1];
    if (censusGroup.isNil) {
        server.sendBundle(nil, *(allocations ++ reserve.collect(_.freeMsg) ++ [receipt]));
    } {
        // Take the tree in the same block, after every allocation: scsynth
        // needs pool memory for the reply. Free one reserve for it. The
        // other marks the tree's first child only until this packet ends.
        census = IdentityDictionary.new;
        try {
            h.synthNames(censusGroup, "workload at the allocation flood",
                { arg id, def; if (def.notNil) { census[id] = def } },
                { arg query;
                    server.sendBundle(nil, *(allocations ++ [reserve.last.freeMsg,
                        ['/g_head', censusGroup.nodeID, reserve.first.nodeID], query, reserve.first.freeMsg, receipt]));
                },
                reserve.first.nodeID);
        } { arg error; h.check(false, error.errorString) }; // finish the flood and free it even without a tree
    };
    [bus, group, census]
};
var floodResult = { arg flood;
    var values;
    protect {
        h.awaitSync("a flood of probes"); 0.05.wait;
        values = h.readBus(flood[0]);
        if ((values.size != (floodCount + 1)) or: { values.last != -1 }) {
            Error("missing receipt for the flood of % allocation probes".format(floodCount)).throw;
        };
    } {
        h.freeCheckedGroup(flood[1], "a flood's free");
        flood[0].free;
    };
    values.count({ arg value; value > 0.5 })
};
var floodFit = { var flood; h.awaitSync("before a flood"); flood = floodStart.value; floodResult.(flood) };
var difference = { arg start, count, settle = 0.1;
    var before = floodFit.value, synths, after, group, stage;
    h.syncCommands("% measured nodes started".format(count), { synths = count.collect(start) });
    group = synths.first.group;
    stage = "% measured % nodes".format(count, synths.first.defName);
    protect {
        settle.wait;
        after = floodFit.value;
        requireNodes.(group, synths.collect(_.nodeID).as(IdentitySet), stage);
    } {
        group.freeAll;
        h.teardownSync(stage ++ " cleared");
        requireNodes.(group, IdentitySet.new, stage ++ " after cleanup");
    };
    before - after
};

// Four 256 KB DelayN probes take 1028 KB including their graphs.
var calibrate = {
    var bus = Bus.control(server, 4), group;
    h.syncCommands("calibration group", { group = Group.tail(parent.value) });
    protect {
        calibrationCount = difference.({ arg index;
            Synth(\strataCheckMemProbe, [\out, bus.index + index], group, \addToTail)
        }, 4, 0.01);
    } {
        h.freeCheckedGroup(group, "calibration group freed");
        bus.free;
    };
    if (calibrationCount <= 0) { Error("no allocation probes displaced by the 1 MB calibration").throw };
    probeKB = 1028 / calibrationCount;
    [probeKB, calibrationCount]
};
(
    floodCount: floodCount, floodStart: floodStart, floodResult: floodResult, floodFit: floodFit,
    calibrate: calibrate,
    sizeOf: { arg start, count = 20, settle = 0.1; difference.(start, count, settle) * probeKB / count }
)
}
