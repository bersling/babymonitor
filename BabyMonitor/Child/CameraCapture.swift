import AVFoundation
import CoreImage

/// Takes a few JPEG pictures a second. Only runs while some parent has video on,
/// so the camera light stays off otherwise.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
	var onJPEG: ((Data) -> Void)?
	var framesPerSecond: Double = 4

	private let session = AVCaptureSession()
	private let queue = DispatchQueue(label: "babymonitor.camera")
	private let context = CIContext()
	private let output = AVCaptureVideoDataOutput()
	private var lastFrame = Date.distantPast
	private var demoTimer: DispatchSourceTimer?

	/// Calls back on any queue.
	static func requestAccess(_ done: @escaping (Bool) -> Void) {
		#if DEBUG
		if ProcessInfo.processInfo.environment["BABYPHONE_DEMO_PICTURE"] != nil { done(true); return }
		#endif
		AVCaptureDevice.requestAccess(for: .video, completionHandler: done)
	}

	/// Calls back on the main queue with nil on success or a message on failure.
	func start(front: Bool, done: @escaping (String?) -> Void) {
		#if DEBUG
		if startDemo() { done(nil); return }
		#endif
		queue.async {
			let message = self.configure(front: front)
			if message == nil, !self.session.isRunning { self.session.startRunning() }
			DispatchQueue.main.async { done(message) }
		}
	}

	func stop() {
		queue.async {
			self.demoTimer?.cancel()
			self.demoTimer = nil
			if self.session.isRunning { self.session.stopRunning() }
		}
	}

	#if DEBUG
	/// Store screenshots on simulators, which have no camera:
	/// `SIMCTL_CHILD_BABYPHONE_DEMO_PICTURE=/path/to.jpg xcrun simctl launch …` sends that picture instead.
	private func startDemo() -> Bool {
		guard let path = ProcessInfo.processInfo.environment["BABYPHONE_DEMO_PICTURE"],
		      let jpeg = FileManager.default.contents(atPath: path) else { return false }
		queue.async {
			guard self.demoTimer == nil else { return }
			let timer = DispatchSource.makeTimerSource(queue: self.queue)
			timer.schedule(deadline: .now(), repeating: 1 / self.framesPerSecond)
			timer.setEventHandler { self.onJPEG?(jpeg) }
			timer.resume()
			self.demoTimer = timer
		}
		return true
	}
	#endif

	private func configure(front: Bool) -> String? {
		let position: AVCaptureDevice.Position = front ? .front : .back
		guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
			?? AVCaptureDevice.default(for: .video) else { return "No camera" }
		guard let input = try? AVCaptureDeviceInput(device: device) else { return "Camera not allowed" }

		session.beginConfiguration()
		defer { session.commitConfiguration() }
		if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
		session.inputs.forEach { session.removeInput($0) }
		guard session.canAddInput(input) else { return "Camera busy" }
		session.addInput(input)
		if session.outputs.isEmpty {
			output.alwaysDiscardsLateVideoFrames = true
			output.setSampleBufferDelegate(self, queue: queue)
			if session.canAddOutput(output) { session.addOutput(output) }
		}
		if (try? device.lockForConfiguration()) != nil {
			if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = true }
			device.unlockForConfiguration()
		}
		return nil
	}

	func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
		let now = Date()
		guard now.timeIntervalSince(lastFrame) >= 1 / framesPerSecond,
		      let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
		lastFrame = now
		let image = CIImage(cvPixelBuffer: pixels)
		let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
		guard let jpeg = context.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
		                                            options: [quality: 0.5]) else { return }
		onJPEG?(jpeg)
	}
}
