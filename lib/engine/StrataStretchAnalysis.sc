// Bounded analysis of the four central windows in each channel of a slice.
// The measured periods select a single launch displacement for both channels.
StrataStretchAnalysis {
    *windowFrames { arg rate; ^(rate * 0.032).round.asInteger }
    *mapFrames { ^1025 }
    *searchRadius { ^384 }

    *observation { arg samples, rate, cosineTable;
        var size = samples.size, limit = (rate / 80).floor.asInteger.min(size div: 2);
        var centered = samples - (samples.integral / size);
        var energy = centered.squared, power = energy.integral, offset = 1;
        var padded, spectrum, correlation, earlier, later, peaks, highest, chosen, fraction;
        if (power.isNaN or: {power == inf} or: {power < 1e-12}) { ^nil };
        while { offset < size } { energy = energy.copy.overDub(energy, offset); offset = offset * 2 };
        padded = centered.zeroPad(size * 2);
        spectrum = padded.fft(Signal.newClear(padded.size), cosineTable);
        correlation = (spectrum.real.squared + spectrum.imag.squared)
            .ifft(Signal.newClear(padded.size), cosineTable).real.copyRange(0, limit);
        earlier = energy.copyRange(size - 1 - limit, size - 1).reverse;
        later = power - (Signal[0] ++ energy.copyRange(0, limit - 1));
        correlation = correlation / (earlier * later).max(1e-32).sqrt;
        peaks = List.new(limit);
        ((rate / 4000).ceil.asInteger .. (limit - 1)).do({ arg lag;
            if ((correlation[lag] > correlation[lag-1]) and: {correlation[lag] > correlation[lag+1]}) {
                peaks.add(lag)
            }
        });
        if (peaks.isEmpty) { ^nil };
        highest = peaks.maxItem({ arg lag; correlation[lag] });
        chosen = peaks.detect({ arg lag; correlation[lag] >= (correlation[highest]-0.02).max(0.92) });
        if (chosen.isNil) { ^nil };
        fraction = 0.5 * (correlation[chosen-1] - correlation[chosen+1])
            / (correlation[chosen-1] + correlation[chosen+1] - (2 * correlation[chosen]));
        ^[rate / (chosen + fraction), (power/size).sqrt]
    }

    *carrier { arg windows, rate, cosineTable, proceed;
        var readings = Array.new(4);
        var pitch, levels, size = windows.first.size, phase, envelope, cosine, sine;
        windows.do({ arg window;
            if (proceed.notNil and: {proceed.value.not}) { ^nil };
            readings.add(this.observation(window, rate, cosineTable));
        });
        [[0,1,2], [0,1,3], [0,2,3], [1,2,3]].do({ arg indices;
            var trio = indices.collect({ arg i; readings[i] });
            if (pitch.isNil and: { trio.includes(nil).not }) {
                var values = trio.collect(_.first), rms = trio.collect(_.last);
                if ((values.maxItem <= (values.minItem * 1.02)) and: { rms.maxItem <= (rms.minItem * 2) }) {
                    pitch = values.sort[1]
                }
            }
        });
        if (pitch.isNil) { ^nil };
        phase = Signal.series(size, 0, 2pi * pitch / rate);
        envelope = Signal.hanningWindow(size);
        cosine = phase.cos * envelope;
        sine = phase.sin * envelope;
        levels = windows.collect({ arg window;
            var re = (cosine * window).integral, im = (sine * window).integral;
            (re.squared + im.squared).sqrt.max(1e-12).ampdb
        });
        if ((levels.maxItem - levels.minItem) > 1) { ^nil };
        ^pitch
    }

    *carriers { arg windows, rate, proceed;
        var size = this.windowFrames(rate), table, pitches;
        if ((size < 64) or: { size > 4096 } or: { windows.size != 2 }
            or: { windows.any({ arg side; side.size != 4 or: { side.any({ arg w; w.size != size }) } }) }) { ^nil };
        table = Signal.fftCosTable((size*2).nextPowerOfTwo);
        pitches = windows.collect({ arg side; this.carrier(side, rate, table, proceed) });
        if (pitches.includes(nil)) { ^nil };
        ^pitches
    }

    *phaseMap { arg pitches, rate, start, length, frames, readFrames, scan, density, proceed;
        var high = frames - 4 - readFrames, first, last, span, effective, bins = this.mapFrames;
        var radius = this.searchRadius, offsets, penalty, cosines, sines, result;
        if ((scan <= 0) or: {scan == 1} or: {length <= 0} or: {density <= 0} or: { high <= 0 }) { ^nil };
        first = start.clip(0, high);
        last = (start + length).clip(first, high);
        span = last - first;
        if (span <= 0) { ^nil };
        effective = scan * span / length;
        if (pitches.any({ arg hz;
            var sideband = (effective * hz) + (((1 - effective) * hz / density).round * density);
            ((sideband / hz) - 1).abs > 0.05
        }).not) { ^nil };
        offsets = Signal.series((2*radius)+1, radius.neg, 1);
        penalty = 2 - ((offsets / radius).squared * 0.015);
        cosines = pitches.collect({ arg hz; (offsets * (2pi * hz/rate)).cos });
        sines = pitches.collect({ arg hz; (offsets * (2pi * hz/rate)).sin });
        result = Signal.newClear(bins);
        bins.do({ arg bin;
            var u = bin / (bins-1), position = u*span, expected = start+(u*length/scan);
            var difference = first + position - expected, score = penalty, targets, winner;
            if (proceed.notNil and: { (bin % 8) == 0 } and: { proceed.value.not }) { ^nil };
            if ((position < radius) or: { position > (span-radius) }) {
                targets = (offsets + position).clip(0, span) - position;
            };
            pitches.do({ arg hz, lane;
                var phase = 2pi * hz * difference/rate;
                score = if (targets.notNil) {
                    score + (((targets*(2pi*hz/rate)) + phase).cos * 0.5)
                } {
                    score + (cosines[lane] * (phase.cos*0.5)) - (sines[lane] * (phase.sin*0.5))
                };
            });
            winner = score.indexOf(score.peak);
            result[bin] = if (targets.notNil) { targets[winner] } { winner-radius } / span;
        });
        ^result
    }
}
