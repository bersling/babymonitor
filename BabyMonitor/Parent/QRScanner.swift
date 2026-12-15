import AVFoundation
import SwiftUI

/// Full-screen camera that waits for a child unit's pairing code.
struct ScanSheet: View {
	var paired: (PairingCode) -> Void
	@Environment(\.dismiss) private var dismiss
	@State private var message: String?

	var body: some View {
		NavigationView {
			ZStack(alignment: .bottom) {
				Color.black.ignoresSafeArea()
				QRScanner(found: { text in
					guard let code = PairingCode(text: text) else {
						message = "That's not a Moonwave code."
						return false
					}
					UINotificationFeedbackGenerator().notificationOccurred(.success)
					paired(code)
					dismiss()
					return true
				}, failed: { message = $0 })
				.ignoresSafeArea()
				Text(message ?? "Point the camera at the code on the child unit.")
					.multilineTextAlignment(.center)
					.padding()
					.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
					.padding()
			}
			.navigationTitle("Scan pairing code")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
			}
		}
		.navigationViewStyle(.stack)
	}
}

/// Camera preview that reports every QR code it reads until `found` returns true.
struct QRScanner: UIViewRepresentable {
	var found: (String) -> Bool
	var failed: (String) -> Void

	func makeCoordinator() -> Coordinator { Coordinator(self) }

	func makeUIView(context: Context) -> Preview {
		let view = Preview()
		view.preview.session = context.coordinator.session
		view.preview.videoGravity = .resizeAspectFill
		context.coordinator.start()
		return view
	}

	func updateUIView(_ view: Preview, context: Context) {}

	static func dismantleUIView(_ view: Preview, coordinator: Coordinator) { coordinator.stop() }

	final class Preview: UIView {
		override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
		var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
	}

	final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
		let session = AVCaptureSession()
		private let scanner: QRScanner
		private let queue = DispatchQueue(label: "babymonitor.scanner")
		private var done = false

		init(_ scanner: QRScanner) { self.scanner = scanner }

		func start() {
			AVCaptureDevice.requestAccess(for: .video) { granted in
				guard granted else {
					self.fail("Camera access is off. Turn it on in Settings > Moonwave, or copy the code on the child unit and paste it here.")
					return
				}
				self.queue.async { self.configure() }
			}
		}

		func stop() {
			queue.async { if self.session.isRunning { self.session.stopRunning() } }
		}

		private func configure() {
			guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
				?? AVCaptureDevice.default(for: .video),
			      let input = try? AVCaptureDeviceInput(device: camera) else {
				fail("No camera. Copy the code on the child unit and paste it here instead.")
				return
			}
			let output = AVCaptureMetadataOutput()
			session.beginConfiguration()
			guard session.canAddInput(input), session.canAddOutput(output) else {
				session.commitConfiguration()
				fail("The camera is busy.")
				return
			}
			session.addInput(input)
			session.addOutput(output)
			guard output.availableMetadataObjectTypes.contains(.qr) else {
				session.commitConfiguration()
				fail("This camera can't read codes. Copy the code on the child unit and paste it here instead.")
				return
			}
			output.metadataObjectTypes = [.qr]
			output.setMetadataObjectsDelegate(self, queue: .main)
			session.commitConfiguration()
			session.startRunning()
		}

		private func fail(_ message: String) {
			DispatchQueue.main.async { self.scanner.failed(message) }
		}

		func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
		                    from connection: AVCaptureConnection) {
			for case let code as AVMetadataMachineReadableCodeObject in objects {
				guard !done, let text = code.stringValue else { continue }
				done = scanner.found(text)
				if done { stop() }
			}
		}
	}
}
