import AVFoundation
import Network
import UIKit

/// The unit in the child's room: advertises itself on the Wi-Fi, streams the
/// microphone to every connected parent, the camera to those who ask for it, and
/// plays a parent's voice through the speaker while they hold Talk.
final class ChildUnit: ObservableObject {
	@Published private(set) var parents = 0
	@Published private(set) var level: Float = -90
	@Published private(set) var videoOn = false
	@Published private(set) var problem: String?
	@Published private(set) var parentTalking = false
	@Published var name: String {
		didSet { UserDefaults.standard.set(name, forKey: "child.name"); restartListener(); broadcastStatus() }
	}
	@Published var frontCamera: Bool {
		didSet { UserDefaults.standard.set(frontCamera, forKey: "child.frontCamera"); updateCamera(force: true) }
	}

	private let net = DispatchQueue(label: "babymonitor.child.net")
	private var listener: NWListener?
	private var peers: [ObjectIdentifier: Peer] = [:]   // net queue only
	private let audio = AudioIO(capture: true)
	private let talkGain: Float = 2
	private var lastTalk = Date.distantPast
	private let camera = CameraCapture()
	private var videoError: String?
	private var lastChunk = Date()
	private var timer: Timer?
	private var running = false

	/// Parents find a child by its name, so a Mac must not show up as a second "Kids room".
	#if targetEnvironment(macCatalyst)
	private static let defaultName = "Mac"
	#else
	private static let defaultName = "Kids room"
	#endif

	init() {
		name = UserDefaults.standard.string(forKey: "child.name") ?? Self.defaultName
		frontCamera = UserDefaults.standard.object(forKey: "child.frontCamera") as? Bool ?? true
		audio.onChunk = { [weak self] pcm in self?.sendAudio(pcm) }
		camera.onJPEG = { [weak self] jpeg in self?.sendVideo(jpeg) }
	}

	func start() {
		guard !running else { return }
		running = true
		UIApplication.shared.isIdleTimerDisabled = true
		UIDevice.current.isBatteryMonitoringEnabled = true
		NotificationCenter.default.addObserver(self, selector: #selector(batteryChanged),
		                                       name: UIDevice.batteryLevelDidChangeNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(batteryChanged),
		                                       name: UIDevice.batteryStateDidChangeNotification, object: nil)

		AVAudioSession.sharedInstance().requestRecordPermission { granted in
			DispatchQueue.main.async {
				guard self.running else { return }
				if !granted { self.problem = "Microphone access is off. Turn it on in Settings > Babyphone."; return }
				self.startMic()
			}
		}
		restartListener()
		lastChunk = Date()
		timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.watchdog() }
	}

	func stop() {
		running = false
		timer?.invalidate()
		NotificationCenter.default.removeObserver(self)
		UIApplication.shared.isIdleTimerDisabled = false
		audio.stop()
		camera.stop()
		videoOn = false
		listener?.cancel()
		listener = nil
		net.async {
			self.peers.values.forEach { $0.conn.cancel() }
			self.peers.removeAll()
		}
		parents = 0
	}

	// MARK: microphone

	private func startMic() {
		do {
			try audio.start()
			problem = nil
		} catch {
			problem = "Microphone: \(error.localizedDescription)"
		}
	}

	/// The audio stream doubles as the heartbeat, so a stalled microphone must not go unnoticed.
	private func watchdog() {
		guard running else { return }
		if parentTalking && Date().timeIntervalSince(lastTalk) > 1 { parentTalking = false }
		guard problem == nil else { return }
		if Date().timeIntervalSince(lastChunk) > 3 {
			audio.restart()
			lastChunk = Date()
		}
	}

	private func sendAudio(_ pcm: Data) {
		let level = PCM.level(PCM.samples(pcm))
		DispatchQueue.main.async {
			self.lastChunk = Date()
			self.level = level
		}
		let frame = Wire.frame(.audio, pcm)
		net.async { self.peers.values.forEach { $0.send(frame, droppable: true) } }
	}

	// MARK: camera

	private func sendVideo(_ jpeg: Data) {
		let frame = Wire.frame(.video, jpeg)
		net.async { self.peers.values.filter(\.wantsVideo).forEach { $0.send(frame, droppable: true) } }
	}

	/// Main queue. Runs the camera exactly while at least one parent wants video.
	private func updateCamera(force: Bool = false) {
		net.async {
			let wanted = self.peers.values.contains(where: \.wantsVideo)
			DispatchQueue.main.async {
				guard self.running else { return }
				if wanted && (!self.videoOn || force) {
					AVCaptureDevice.requestAccess(for: .video) { granted in
						DispatchQueue.main.async {
							guard granted else {
								self.videoError = "Camera access is off on the child unit"
								self.videoOn = false
								self.broadcastStatus()
								return
							}
							self.camera.start(front: self.frontCamera) { message in
								self.videoError = message
								self.videoOn = message == nil
								self.broadcastStatus()
							}
						}
					}
				} else if !wanted && self.videoOn {
					self.camera.stop()
					self.videoOn = false
					self.broadcastStatus()
				}
			}
		}
	}

	// MARK: status

	@objc private func batteryChanged() { broadcastStatus() }

	private func status() -> Data {
		let device = UIDevice.current
		let status = ChildStatus(name: name, battery: device.batteryLevel,
		                         charging: device.batteryState == .charging || device.batteryState == .full,
		                         videoOn: videoOn, videoError: videoError)
		return Wire.frame(.status, (try? JSONEncoder().encode(status)) ?? Data())
	}

	private func broadcastStatus() {
		let frame = status()
		net.async { self.peers.values.forEach { $0.send(frame, droppable: false) } }
	}

	// MARK: network

	private func restartListener() {
		guard running else { return }
		listener?.cancel()
		do {
			let listener = try NWListener(using: Wire.parameters())
			listener.service = NWListener.Service(name: name, type: Wire.serviceType)
			listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
			listener.stateUpdateHandler = { [weak self, weak listener] state in
				guard let self = self, let listener = listener, listener === self.listener else { return }
				switch state {
				case .failed(let error), .waiting(let error):
					DispatchQueue.main.async { self.problem = Wire.describe(error) }
					listener.cancel()
					DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
						if self.listener === listener { self.restartListener() }
					}
				case .ready:
					DispatchQueue.main.async { if self.problem?.hasPrefix("Network") == true { self.problem = nil } }
				default: break
				}
			}
			self.listener = listener
			listener.start(queue: net)
		} catch {
			problem = Wire.describe(error)
		}
	}

	private func accept(_ conn: NWConnection) {   // net queue
		let peer = Peer(conn)
		let id = ObjectIdentifier(peer)
		peers[id] = peer
		publishPeerCount()
		var gone = false
		let drop = { [weak self] in
			guard let self = self, !gone else { return }
			gone = true
			conn.cancel()
			self.peers[id] = nil
			self.publishPeerCount()
			DispatchQueue.main.async { self.updateCamera() }
		}
		conn.stateUpdateHandler = { [weak self] state in
			switch state {
			case .ready:
				DispatchQueue.main.async {
					guard let self = self else { return }
					let frame = self.status()
					self.net.async { peer.send(frame, droppable: false) }
				}
			case .failed, .cancelled: drop()
			default: break
			}
		}
		Wire.receive(on: conn, frame: { [weak self] kind, body in
			guard let self = self else { return }
			switch kind {
			case .command:
				guard let command = try? JSONDecoder().decode(ParentCommand.self, from: body) else { return }
				peer.wantsVideo = command.wantsVideo
				DispatchQueue.main.async { self.updateCamera() }
			case .talk:
				let samples = PCM.samples(body)
				DispatchQueue.main.async {
					self.audio.play(samples, gain: self.talkGain)
					self.lastTalk = Date()
					if !self.parentTalking { self.parentTalking = true }
				}
			default: break
			}
		}, closed: drop)
		conn.start(queue: net)
	}

	private func publishPeerCount() {
		let count = peers.count
		DispatchQueue.main.async { self.parents = count }
	}
}

/// One connected parent. Touched on the child's net queue only.
final class Peer {
	let conn: NWConnection
	var wantsVideo = false
	private var inFlight = 0

	init(_ conn: NWConnection) { self.conn = conn }

	/// Audio and video are dropped when the parent can't keep up, so a slow link
	/// never builds up delay. Status frames always go out.
	func send(_ frame: Data, droppable: Bool) {
		guard case .ready = conn.state else { return }
		if droppable && inFlight > 200_000 { return }
		inFlight += frame.count
		conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
			self?.inFlight -= frame.count
		})
	}
}
