// An independent non-real-time server reads each score. Nothing here sends to the running audio server.
{ |dir, engine, fdn|
    var seed = SynthDef(\rigTwinSeed, {
        var initial = RandSeed.ir(1, 1733), block = Impulse.ar(ControlRate.ir);
        Out.kr(0, A2K.kr(RandSeed.ar(block, 1733 + PulseCount.ar(block))));
    });
    var drive = SynthDef(\rigTwinDrive, {
        Out.ar(8, ((SinOsc.ar(500) + SinOsc.ar(18000)) * 0.05 * \amp.kr(1)) ! 2);
    });
    var buffers = engine.fdnLineFrames.stutter(2) ++ (engine.shimmerRingFrames ! 2);
    File.use(dir +/+ "strataReverbFDN.scsyndef", "wb", { |file| file.write(fdn.asBytes) });
    [\heldSize, \held, \sham, \live, \liveSham, \reverse].do({ |mode|
        var held = [\heldSize, \held, \sham, \reverse].includes(mode);
        var sizeTurn = [\heldSize, \live].includes(mode), dampTurn = [\held, \reverse].includes(mode);
        var dark = if(mode == \reverse, 0.1, 0.9);
        var bright = if(mode == \reverse, 0.9, 0.1);
        var defs = [drive, seed, fdn].collect({ |d| [\d_recv, d.asBytes] });
        var alloc = buffers.collect({ |frames, i| [\b_alloc, i, frames, 1] });
        var events = [[0] ++ defs ++ alloc, [0.01, [\g_new, 1, 0, 0],
            [\s_new, \rigTwinDrive, 101, 1, 1], [\s_new, \rigTwinSeed, 102, 1, 1]],
            [0.02, [\s_new, \strataReverbFDN, 103, 1, 1, \in, 8, \delayIn, 10, \out, 0,
                \mix, 1, \size, 0.8, \damp, 0.5, \delayToReverb, 0, \lineBuf, 0, \shiftL, 16, \shiftR, 17]],
            [2, [\n_set, 103, \frozen, held.asInteger]],
            [2.2, [\n_set, 101, \amp, 1 - held.asInteger]],
            [3, [\n_set, 103, \size, if(sizeTurn, 0.3, 0.8)]],
            [4, [\n_set, 103, \damp, if(dampTurn, dark, 0.5)]],
            [5, [\n_set, 103, \damp, if(dampTurn, bright, 0.5)]],
            [6, [\n_set, 103, \damp, 0.5]], [7, [\g_freeAll, 1]]];
        Score.write(events, dir +/+ (mode.asString ++ ".osc"), (tempo: 1));
    });
}
