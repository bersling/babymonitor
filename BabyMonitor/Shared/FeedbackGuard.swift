import Accelerate
import Foundation

/// Keeps two units in earshot of each other from howling.
///
/// A unit that plays what the other one hears closes a loop once they are close: the speaker
/// reaches the other unit's microphone and the sound comes around again, louder every time.
/// The operating system's echo cancellation can't help, since it only knows about sound the
/// microphone's own device plays.
///
/// So this looks for the unit's own recent output in what comes in. Finding it gives the delay of
/// the loop and how much of the output makes it back, and from that the highest volume
/// at which the sound dies out instead of building up. The limit rises again by itself once the
/// units are apart.
///
/// Everything goes out shifted up by a few hertz. Nobody notices on a voice, but it tells the
/// unit's own sound from one that just repeats in the room, like a fan, a hum or a melody, and it
/// keeps the loop from settling on one pitch.
final class FeedbackGuard {
	/// The highest gain that is safe right now. Infinite while there is no loop.
	private(set) var limit = Float.infinity

	/// How alike the incoming sound and the own output have to be, 0...1.
	private let threshold: Float = 0.2
	/// Part of the output that may come back. 0.25 takes 12 dB off every round.
	private let target: Float = 0.25
	/// Incoming sound above this (-17 dB) is a loop building up, even if it repeats itself.
	private let loud: Float = 0.14
	/// The lowest the limit goes, so a wrong guess never silences a unit.
	private let floor: Float = 0.05
	private let maxGain: Float = 12
	/// Rise of the limit while nothing comes back, in dB per second.
	private let release: Float = 2
	/// The same while it can't tell. Never 0, or a heartbeat app would keep the sound down all night.
	private let slowRelease: Float = 0.5
	private static let shift = 8.0   // Hz
	/// Walking up to the other unit raises the pitch of the echo a little, enough to blur the
	/// comparison. These are the speeds to try, in m/s. Walking away isn't here: it lowers the pitch,
	/// and then a plain repeating tone could pass for the shifted output. The loop only fades then anyway.
	private static let speeds: [Float] = [0, 0.35, 0.7, 1.05, 1.4]

	// The comparison runs at half the sample rate, which covers voices and takes half the work.
	private static let rate = Wire.sampleRate / 2
	private static let size = 1 << 14
	private static let window = 4096                              // incoming sound to compare, 0.5 s
	private static let lags = Int(rate * 0.08)...Int(rate * 1.5)  // one chunk ... a full playback backlog
	private static let history = window + lags.upperBound

	private var heard = History(history)    // what came in
	private var played = History(history)   // what went out for it, on the same timeline
	private var shifter = FrequencyShifter(hertz: shift, rate: Wire.sampleRate)
	private let fft = RealFFT(size: size)
	private var lastGain: Float = 0
	private var lastLag: Int?
	private var hits = 0
	private var unsure = false   // something matched, but the room may just repeat itself

	/// Returns `samples` at `gain`, or lower if that would howl.
	func process(_ samples: [Int16], gain: Float) -> [Float] {
		let input = samples.map { Float($0) / 32768 }
		heard.append(input)
		recover(Double(samples.count) / Wire.sampleRate)
		look()

		var out = shifter.process(input)
		let from = lastGain, to = min(gain, limit)
		for i in 0..<out.count {
			out[i] = max(-1, min(1, out[i] * (from + (to - from) * Float(i + 1) / Float(out.count))))
		}
		lastGain = to
		played.append(out)
		return out
	}

	/// Nothing came in for a while, between two presses of Talk.
	func rest(_ seconds: TimeInterval) { recover(seconds) }

	private func recover(_ seconds: TimeInterval) {
		limit *= pow(10, (unsure ? slowRelease : release) * Float(seconds) / 20)
		if limit > maxGain { limit = .infinity }
	}

	// MARK: looking for the own output

	private struct Match { var lag: Int; var score: Float; var coupling: Float }

	private func look() {
		guard let match = match() else { lastLag = nil; return }
		// Three times in a row at the same delay, or it's a coincidence. More in a room that repeats itself.
		if let last = lastLag, abs(match.lag - last) <= 3 { hits += 1 } else { hits = 1 }
		if hits >= (unsure ? 5 : 3) { limit = min(limit, max(floor, target / match.coupling)) }
		lastLag = match.lag
	}

	/// The delay at which the incoming sound looks most like the own output, how alike the two are,
	/// and the part of the output that came back.
	private func match() -> Match? {
		let now = recent(at: 0)
		// Flatten the spectrum of the incoming sound and treat the output the same way. Otherwise a few
		// strong overtones of a voice drown the rest, and they look alike at any delay.
		guard let flat = flattening(now) else { return nil }
		// `played` is still one chunk behind `heard`
		let behind = heard.count - played.count
		let output = Reference(fft, played.values.dropFirst(behind) + [Float](repeating: 0, count: behind), flat)

		// A room that repeats itself, with a heartbeat app or a drum loop, looks like its own past just as
		// much as like the shifted output. The real echo only looks like the output.
		lazy var past = Reference(fft, heard.values, flat)
		let mayRepeat = vDSP.rootMeanSquare(heard.values.suffix(Self.window)) < loud

		unsure = false
		var best: Match?
		for speed in Self.speeds {
			let spectrum = (speed == 0 ? now : recent(at: speed)).scaled(flat)
			let found = output.compare(spectrum)
			lazy var repeats = blockPeaks(past.compare(spectrum).score)
			for lag in Self.lags where found.score[lag] > max(threshold, best?.score ?? 0) {
				if mayRepeat && repeats[lag / Self.block] > found.score[lag] * 0.6 { unsure = true; continue }
				best = Match(lag: lag, score: found.score[lag], coupling: found.coupling[lag])
			}
		}
		return best
	}

	private static let block = 128
	/// The highest score within about 50 ms of each block of 16 ms. A sound that repeats itself also
	/// looks like the output a little before and after the repeat.
	private func blockPeaks(_ score: [Float]) -> [Float] {
		let peaks = stride(from: 0, to: score.count, by: Self.block).map { score[$0..<min($0 + Self.block, score.count)].max()! }
		return peaks.indices.map { peaks[max(0, $0 - 3)...min(peaks.count - 1, $0 + 3)].max()! }
	}

	/// The last half second of incoming sound as a listener at that walking speed would have heard it.
	private func recent(at speed: Float) -> RealFFT.Spectrum {
		var y = [Float](repeating: 0, count: Self.size)
		let start = Self.lags.upperBound
		if speed == 0 {
			for i in start..<Self.history { y[i] = heard.values[i] }
		} else {
			let middle = Float(start + Self.window / 2), stretch = speed / 343
			for i in start..<Self.history {
				let at = Float(i) - (Float(i) - middle) * stretch
				let whole = min(Self.history - 2, Int(at)), part = at - Float(whole)
				y[i] = heard.values[whole] * (1 - part) + heard.values[whole + 1] * part
			}
		}
		return fft.forward(y)
	}

	private func flattening(_ s: RealFFT.Spectrum) -> [Float]? {
		let half = Self.size / 2, radius = 8
		var sum = [Float](repeating: 0, count: half + 1)
		for k in 0..<half { sum[k + 1] = sum[k] + s.re[k] * s.re[k] + s.im[k] * s.im[k] }
		let power = (0..<half).map { k -> Float in
			let lo = max(0, k - radius), hi = min(half, k + radius + 1)
			return (sum[hi] - sum[lo]) / Float(hi - lo)
		}
		let top = power.max() ?? 0
		guard top > 1e-6 else { return nil }
		let band = Int(150 / Self.rate * Double(Self.size))...Int(3600 / Self.rate * Double(Self.size))
		return (0..<half).map { band.contains($0) ? 1 / (power[$0] + top * 1e-5).squareRoot() : 0 }
	}

	/// A stretch of sound to find something in.
	private struct Reference {
		let fft: RealFFT
		let spectrum: RealFFT.Spectrum
		let energy: [Float]   // running sum

		init(_ fft: RealFFT, _ sound: [Float], _ weight: [Float]) {
			self.fft = fft
			spectrum = fft.forward(sound + [Float](repeating: 0, count: size - sound.count)).scaled(weight)
			var sum = [Float](repeating: 0, count: size + 1)
			for (i, v) in fft.inverse(spectrum).enumerated() { sum[i + 1] = sum[i] + v * v }
			energy = sum
		}

		/// For every delay: how alike `y` and this sound are, and how much of this sound is in `y`.
		func compare(_ y: RealFFT.Spectrum) -> (score: [Float], coupling: [Float]) {
			let alike = fft.inverse(y.correlated(with: spectrum))
			let loudness = y.energy / Float(size)
			let quiet = max(energy[size] * 1e-3, .leastNormalMagnitude)
			var score = [Float](repeating: 0, count: lags.upperBound + 8), coupling = score
			for lag in lags {
				let from = lags.upperBound - lag
				let own = energy[from + window] - energy[from]
				guard own > quiet else { continue }
				// The true delay falls between two samples, so look there too.
				let between = 0.625 * (alike[lag] + alike[lag + 1]) - 0.156 * (alike[lag - 1] + alike[lag + 2])
					+ 0.031 * (alike[lag - 2] + alike[lag + 3])
				let c = max(abs(alike[lag]), abs(between))
				score[lag] = min(1, c / (own * loudness).squareRoot())
				coupling[lag] = c / own
			}
			return (score, coupling)
		}
	}
}

/// The last `length` samples of a sound at half its sample rate, oldest first.
private struct History {
	private(set) var values: [Float]
	private(set) var count = 0   // samples ever appended
	private var tail = [Float](repeating: 0, count: 14)
	private var odd = false
	/// Half-band low-pass, 15 taps.
	private static let filter: [Float] = [-0.0052, 0, 0.0253, 0, -0.0758, 0, 0.3056, 0.5, 0.3056, 0, -0.0758, 0, 0.0253, 0, -0.0052]

	init(_ length: Int) { values = [Float](repeating: 0, count: length) }

	mutating func append(_ new: [Float]) {
		let all = tail + new
		var half: [Float] = []
		half.reserveCapacity(new.count / 2 + 1)
		var i = odd ? 1 : 0
		while i < new.count {
			var v: Float = 0
			for t in 0..<15 { v += Self.filter[t] * all[i + t] }
			half.append(v)
			i += 2
		}
		odd = (i - new.count) == 1
		tail = Array(all.suffix(14))
		count += half.count
		values.append(contentsOf: half)
		values.removeFirst(half.count)
	}
}

/// vDSP's real FFT with its scale factors taken out.
private final class RealFFT {
	struct Spectrum {
		var re: [Float], im: [Float]   // without the Nyquist bin

		func scaled(_ w: [Float]) -> Spectrum {
			Spectrum(re: vDSP.multiply(re, w), im: vDSP.multiply(im, w))
		}
		/// Peaks at `d` when this sound is the other one `d` samples later.
		func correlated(with o: Spectrum) -> Spectrum {
			Spectrum(re: vDSP.add(vDSP.multiply(re, o.re), vDSP.multiply(im, o.im)),
			         im: vDSP.subtract(vDSP.multiply(im, o.re), vDSP.multiply(re, o.im)))
		}
		var energy: Float { 2 * (vDSP.sumOfSquares(re) + vDSP.sumOfSquares(im)) }
	}

	private let size: Int, log2n: vDSP_Length, setup: FFTSetup

	init(size: Int) {
		self.size = size
		log2n = vDSP_Length(size.trailingZeroBitCount)
		setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
	}
	deinit { vDSP_destroy_fftsetup(setup) }

	func forward(_ a: [Float]) -> Spectrum {
		var s = Spectrum(re: [Float](repeating: 0, count: size / 2), im: [Float](repeating: 0, count: size / 2))
		s.re.withUnsafeMutableBufferPointer { re in s.im.withUnsafeMutableBufferPointer { im in
			var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
			a.withUnsafeBytes {
				vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(size / 2))
			}
			vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
		} }
		s.im[0] = 0
		return Spectrum(re: vDSP.multiply(0.5, s.re), im: vDSP.multiply(0.5, s.im))
	}

	func inverse(_ spectrum: Spectrum) -> [Float] {
		var s = spectrum
		var a = [Float](repeating: 0, count: size)
		s.re.withUnsafeMutableBufferPointer { re in s.im.withUnsafeMutableBufferPointer { im in
			var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
			vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
			a.withUnsafeMutableBytes {
				vDSP_ztoc(&split, 1, $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(size / 2))
			}
		} }
		return vDSP.multiply(1 / Float(size), a)
	}
}

/// Moves every frequency up by the same few hertz: two all-pass chains 90° apart
/// (coefficients by Olli Niemitalo), multiplied with a quadrature oscillator.
struct FrequencyShifter {
	private static let a: [Double] = [0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737].map { $0 * $0 }
	private static let b: [Double] = [0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278].map { $0 * $0 }
	private var za = [Double](repeating: 0, count: 16)
	private var zb = [Double](repeating: 0, count: 16)
	private var delayed = 0.0
	private var phase = 0.0
	private let step: Double

	init(hertz: Double, rate: Double) { step = 2 * .pi * hertz / rate }

	mutating func process(_ input: [Float]) -> [Float] {
		var out = [Float](repeating: 0, count: input.count)
		for i in 0..<input.count {
			let x = Double(input[i])
			let p = Self.chain(x, Self.a, &za)
			let q = Self.chain(x, Self.b, &zb)
			out[i] = Float(delayed * cos(phase) + q * sin(phase))
			delayed = p
			phase += step
			if phase > 2 * .pi { phase -= 2 * .pi }
		}
		return out
	}

	/// y[n] = c · (x[n] + y[n-2]) − x[n-2], four times in a row.
	private static func chain(_ x: Double, _ c: [Double], _ z: inout [Double]) -> Double {
		var v = x
		for s in 0..<4 {
			let o = s * 4
			let y = c[s] * (v + z[o + 3]) - z[o + 1]
			z[o + 1] = z[o]; z[o] = v
			z[o + 3] = z[o + 2]; z[o + 2] = y
			v = y
		}
		return v
	}
}
