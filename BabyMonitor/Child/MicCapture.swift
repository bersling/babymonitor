import AVFoundation

/// Records the microphone and hands out ~85 ms chunks of 16 kHz mono Int16 PCM.
/// Restarts itself after interruptions (Siri, FaceTime, a route change).
final class MicCapture {
	var onChunk: ((Data) -> Void)?

	private var engine = AVAudioEngine()
	private var converter: AVAudioConverter?
	private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Wire.sampleRate,
	                                   channels: 1, interleaved: true)!
	private var wanted = false
	private var observers: [NSObjectProtocol] = []

	init() {
		let nc = NotificationCenter.default
		observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
			guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
			      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
			self?.restart()
		})
		observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
			self?.engine = AVAudioEngine()
			self?.restart()
		})
		observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
			guard let self = self, (note.object as? AVAudioEngine) === self.engine else { return }
			self.restart()
		})
	}

	deinit { observers.forEach(NotificationCenter.default.removeObserver) }

	func start() throws {
		wanted = true
		let session = AVAudioSession.sharedInstance()
		try session.setCategory(.record, mode: .default)
		try session.setActive(true)

		let input = engine.inputNode
		let inFormat = input.outputFormat(forBus: 0)
		guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
			throw NSError(domain: "Mic", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone available"])
		}
		converter = AVAudioConverter(from: inFormat, to: format)
		input.removeTap(onBus: 0)
		input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
			self?.convert(buffer)
		}
		engine.prepare()
		try engine.start()
	}

	func stop() {
		wanted = false
		engine.inputNode.removeTap(onBus: 0)
		engine.stop()
		try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
	}

	/// Called by the watchdog too, when chunks stop arriving.
	func restart() {
		guard wanted else { return }
		engine.inputNode.removeTap(onBus: 0)
		engine.stop()
		try? start()
	}

	private func convert(_ buffer: AVAudioPCMBuffer) {
		guard let converter = converter else { return }
		let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 64
		guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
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
}
