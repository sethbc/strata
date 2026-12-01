// tools/factory/render/fixture/tick.scd: the runner's test fixture, 0.1 s
// mono (4,800 frames): a short decaying tick with seeded noise in it, so
// two renders are identical bytes only because the seeds hold.
// Run: tools/factory/render.sh tools/factory/render/fixture/tick.scd <out.wav>
(
var out = thisProcess.argv[0], score = thisProcess.argv[1];
var rate = 48000, block = 64, seconds = 0.1, seed = 4800;
var def = SynthDef(\factoryTick, {
	var env;
	RandSeed.ir(1, seed);
	env = EnvGen.ar(Env.perc(0.001, 0.08));
	Out.ar(0, (SinOsc.ar(1200) + WhiteNoise.ar(0.5)) * env * 0.4);
});
thisThread.randSeed = seed;
// scsynth writes one block past the score's last time, so the score ends
// a block early and the file holds exactly seconds × rate frames
Score([
	[0, ['/d_recv', def.asBytes]],
	[0, ['/s_new', \factoryTick, 1000, 0, 0]],
	[seconds - (block / rate), ['/c_set', 0, 0]]
]).recordNRT(score, out, nil, rate, "WAV", "int16",
	ServerOptions.new.numOutputBusChannels_(1).numInputBusChannels_(0).sampleRate_(rate).blockSize_(block),
	action: { |status|
		if(status != 0) { ("ERROR: scsynth exited " ++ status).postln };
		0.exit
	});
)
