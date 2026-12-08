import AVFoundation

/// Plays the child's audio and the alarm tone. Stays running the whole time the
/// parent unit is open, even while it plays silence: a running audio engine is
/// what keeps iOS from suspending the app when the phone is locked, and a
/// suspended app could not raise the connection-lost alarm.
final class Playback {
	private var engine = AVAudioEngine()
	private let voice = AVAudioPlayerNode()
	private let siren = AVAudioPlayerNode()
	private let format = AVAudioFormat(standardFormatWithSampleRate: Wire.sampleRate, channels: 1)!
	private lazy var alarmTone = makeAlarmTone()
	private let lock = NSLock()
	private var queued = 0          // frames scheduled on `voice` but not yet played; under `lock`
	private var wanted = false
	private(set) var alarming = false
	private var observers: [NSObjectProtocol] = []

	/// Wi-Fi delivers in bursts. After running dry, wait this long before playing again.
	private let cushion = 0.2
	/// More than this queued means we fell behind; drop audio to get back to live.
	private let maxDelay = 1.0

	init() {
		let nc = NotificationCenter.default
		observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
			guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
			      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
			self?.restart()
		})
		observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
			self?.rebuild()
		})
		observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
			guard let self = self, (note.object as? AVAudioEngine) === self.engine else { return }
			self.restart()
		})
		attach()
	}

	deinit { observers.forEach(NotificationCenter.default.removeObserver) }

	private func attach() {
		engine.attach(voice)
		engine.attach(siren)
		engine.connect(voice, to: engine.mainMixerNode, format: format)
		engine.connect(siren, to: engine.mainMixerNode, format: format)
	}

	func start() throws {
		wanted = true
		let session = AVAudioSession.sharedInstance()
		// .playback plays with the ring switch on silent and keeps going when locked.
		try session.setCategory(.playback, mode: .default)
		try session.setActive(true)
		if !engine.isRunning { try engine.start() }
		voice.play()
		if alarming { startSiren() }
	}

	func stop() {
		wanted = false
		voice.stop()
		siren.stop()
		engine.stop()
		lock.lock(); queued = 0; lock.unlock()
		try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
	}

	var isRunning: Bool { engine.isRunning }

	/// Called by the parent's watchdog too.
	func restart() {
		guard wanted else { return }
		voice.stop()
		siren.stop()
		lock.lock(); queued = 0; lock.unlock()
		try? start()
	}

	private func rebuild() {
		engine = AVAudioEngine()
		attach()
		restart()
	}

	/// `gain` 0 plays silence in place of the chunk, which keeps the timing intact.
	func play(_ samples: [Int16], gain: Float) {
		guard engine.isRunning, !samples.isEmpty,
		      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
		      let out = buffer.floatChannelData?[0] else { return }
		buffer.frameLength = AVAudioFrameCount(samples.count)
		let scale = gain / 32768
		for i in 0..<samples.count { out[i] = max(-1, min(1, Float(samples[i]) * scale)) }

		lock.lock(); let backlog = queued; lock.unlock()
		if Double(backlog) > maxDelay * format.sampleRate { return }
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
