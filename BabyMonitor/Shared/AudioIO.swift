import AVFoundation

/// The one audio engine of a unit. Plays 16 kHz PCM chunks and an alarm tone and,
/// while `capture` is on, records the microphone into 16 kHz chunks as well.
///
/// The child unit captures all the time and plays the parent's voice. The parent
/// unit plays the child and captures only while you hold Talk.
///
/// One engine per app on purpose: two engines in one process trigger configuration
/// changes in each other. Any change (capture on or off, an interruption, a route
/// change) tears the engine down and builds a fresh one, which takes a few
/// milliseconds and never works with stale formats. Call it on the main queue.
///
/// On the parent it runs the whole time, even while it plays silence: a running
/// audio engine is what keeps iOS from suspending the app when the phone is
/// locked, and a suspended app could not raise the connection-lost alarm.
final class AudioIO {
	/// Microphone chunks of ~85 ms, mono Int16 at `Wire.sampleRate`. Called on an audio thread.
	var onChunk: ((Data) -> Void)?

	private(set) var capture: Bool
	private let duckOthersWhenCapturing: Bool
	private(set) var alarming = false
	var isRunning: Bool { engine.isRunning }
	/// The highest gain that doesn't howl right now; infinite while the other unit is out of earshot.
	var safeGain: Float { feedback.isTesting ? .infinity : feedback.limit }

	private var engine = AVAudioEngine()
	private var voice = AVAudioPlayerNode()
	private var siren = AVAudioPlayerNode()
	private var tapped = false
	private var wanted = false
	private let format = AVAudioFormat(standardFormatWithSampleRate: Wire.sampleRate, channels: 1)!
	private let wireFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Wire.sampleRate,
	                                       channels: 1, interleaved: true)!
	private lazy var alarmTone = makeAlarmTone()
	private let lock = NSLock()
	private var queued = 0   // frames scheduled on `voice` but not played yet; under `lock`
	private var observers: [NSObjectProtocol] = []
	private let feedback = FeedbackGuard()
	private var lastPlay = Date.distantPast

	/// Wi-Fi delivers in bursts. After running dry, wait this long before playing again.
	var cushion = 0.2
	/// More than this queued means we fell behind; drop audio to get back to live.
	var maxDelay = 1.0

	/// `duckOthersWhenCapturing`: turn other apps' audio (music) down while capturing, for talk-back.
	init(capture: Bool, duckOthersWhenCapturing: Bool = false) {
		self.capture = capture
		self.duckOthersWhenCapturing = duckOthersWhenCapturing
		let nc = NotificationCenter.default
		observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
			guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
			      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
			self?.restart()
		})
		observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
			self?.restart()
		})
		// The engine stops itself when the hardware format changes (headphones, a call).
		observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
			guard let self = self, (note.object as? AVAudioEngine) === self.engine, !self.engine.isRunning else { return }
			self.restart()
		})
	}

	deinit { observers.forEach(NotificationCenter.default.removeObserver) }

	func start() throws {
		wanted = true
		try build()
	}

	func stop() {
		wanted = false
		teardown()
		try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
	}

	/// Also called by the watchdogs when audio stops flowing.
	func restart() {
		guard wanted else { return }
		try? build()
	}

	func setCapture(_ on: Bool) throws {
		guard on != capture else { return }
		capture = on
		if wanted { try build() }
	}

	// MARK: engine

	private func teardown() {
		if tapped { engine.inputNode.removeTap(onBus: 0) }
		tapped = false
		voice.stop()
		siren.stop()
		engine.stop()
		lock.lock(); queued = 0; lock.unlock()
	}

	private func build() throws {
		teardown()

		// Without capture: .playback, which plays with the ring switch on silent and keeps going
		// when locked. With capture: speaker rather than earpiece, Bluetooth headphones in stereo.
		// Always mixable. An exclusive session gets interrupted when you start music (or a white
		// noise app on the child phone), and an interrupted app in the background is suspended
		// without a sound: no monitoring, and no connection-lost alarm either.
		let session = AVAudioSession.sharedInstance()
		let category: AVAudioSession.Category = capture ? .playAndRecord : .playback
		let mixing: AVAudioSession.CategoryOptions = capture && duckOthersWhenCapturing ? .duckOthers : .mixWithOthers
		let options: AVAudioSession.CategoryOptions = capture ? [.defaultToSpeaker, .allowBluetoothA2DP, mixing] : mixing
		if session.category != category || session.categoryOptions != options {
			try session.setCategory(category, mode: .default, options: options)
		}
		try session.setActive(true)

		engine = AVAudioEngine()
		voice = AVAudioPlayerNode()
		siren = AVAudioPlayerNode()
		engine.attach(voice)
		engine.attach(siren)
		engine.connect(voice, to: engine.mainMixerNode, format: format)
		engine.connect(siren, to: engine.mainMixerNode, format: format)

		if capture {
			let input = engine.inputNode
			// The tap has to use the hardware format. outputFormat(forBus:) can be stale right
			// after a configuration change, and a mismatch raises an uncatchable exception.
			let hardware = input.inputFormat(forBus: 0)
			guard hardware.sampleRate > 0, hardware.channelCount > 0,
			      let converter = AVAudioConverter(from: hardware, to: wireFormat) else {
				throw NSError(domain: "Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone available"])
			}
			input.installTap(onBus: 0, bufferSize: 4096, format: hardware) { [weak self] buffer, _ in
				self?.convert(buffer, with: converter)
			}
			tapped = true
		}

		engine.prepare()
		try engine.start()
		voice.play()
		if alarming { startSiren() }
	}

	private func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) {
		let capacity = AVAudioFrameCount(Double(buffer.frameLength) * wireFormat.sampleRate / buffer.format.sampleRate) + 64
		guard let out = AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: capacity) else { return }
		var fed = false
		var error: NSError?
		converter.convert(to: out, error: &error) { _, status in
			if fed { status.pointee = .noDataNow; return nil }
			fed = true
			status.pointee = .haveData
			return buffer
		}
		guard error == nil, out.frameLength > 0, let channel = out.int16ChannelData else { return }
		onChunk?(Data(bytes: channel[0], count: Int(out.frameLength) * 2))
	}

	// MARK: playback

	/// `gain` 0 plays silence in place of the chunk, which keeps the timing intact. Close to the other
	/// unit it plays more quietly than asked, see `FeedbackGuard`.
	func play(_ samples: [Int16], gain: Float) {
		guard engine.isRunning, !samples.isEmpty,
		      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
		      let out = buffer.floatChannelData?[0] else { return }
		buffer.frameLength = AVAudioFrameCount(samples.count)

		lock.lock(); let backlog = queued; lock.unlock()
		let late = Double(backlog) > maxDelay * format.sampleRate
		let now = Date(), pause = now.timeIntervalSince(lastPlay)
		if pause > 1 { feedback.rest(pause) }
		lastPlay = now
		let sound = feedback.process(samples, gain: late ? 0 : gain)
		if late { return }
		out.update(from: sound, count: sound.count)
		if backlog == 0, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(cushion * format.sampleRate)) {
			silence.frameLength = silence.frameCapacity
			silence.floatChannelData?[0].update(repeating: 0, count: Int(silence.frameLength))
			schedule(silence)
		}
		schedule(buffer)
	}

	private func schedule(_ buffer: AVAudioPCMBuffer) {
		let frames = Int(buffer.frameLength)
		lock.lock(); queued += frames; lock.unlock()
		voice.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
			guard let self = self else { return }
			self.lock.lock(); self.queued = max(0, self.queued - frames); self.lock.unlock()
		}
	}

	// MARK: alarm

	func setAlarm(_ on: Bool) {
		guard on != alarming else { return }
		alarming = on
		if on { startSiren() } else { siren.stop() }
	}

	private func startSiren() {
		guard engine.isRunning else { return }
		siren.stop()
		siren.scheduleBuffer(alarmTone, at: nil, options: .loops)
		siren.play()
	}

	/// Three short high beeps, then a pause, looped.
	private func makeAlarmTone() -> AVAudioPCMBuffer {
		let rate = format.sampleRate
		let length = Int(rate * 2.2)
		let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length))!
		buffer.frameLength = AVAudioFrameCount(length)
		let out = buffer.floatChannelData![0]
		for i in 0..<length {
			let t = Double(i) / rate
			let beep = t.truncatingRemainder(dividingBy: 0.3) < 0.18 && t < 0.9
			out[i] = beep ? Float(sin(2 * .pi * 1760 * t) * 0.9) : 0
		}
		return buffer
	}
}
