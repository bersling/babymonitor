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
	/// This device's volume, so how loud a parent's voice is here. Parents see it and can change it.
	@Published private(set) var volume: Float = 0
	@Published var name: String {
		didSet {
			UserDefaults.standard.set(name, forKey: "child.name")
			code.name = name
			restartListener()
			broadcastStatus()
		}
	}
	/// What the QR code says. Its key stays until someone makes a new code.
	@Published private(set) var code: PairingCode
	@Published private(set) var routes = RouteChoice.load()
	/// What the connected parent units use.
	@Published private(set) var routesInUse: Set<Route> = []
	@Published var frontCamera: Bool {
		didSet { UserDefaults.standard.set(frontCamera, forKey: "child.frontCamera"); updateCamera(force: true) }
	}

	private let net = DispatchQueue(label: "babymonitor.child.net")
	private var listener: NWListener?
	private var peers: [ObjectIdentifier: Peer] = [:]   // net queue only
	private let audio = AudioIO(capture: true)
	let systemVolume = SystemVolume()
	private let talkGain: Float = 2
	private var lastTalk = Date.distantPast
	private let camera = CameraCapture()
	private var videoError: String?
	private var lastChunk = Date()
	private var timer: Timer?
	private var running = false

	/// Parent units list child units by name, so a Mac shouldn't show up as a second "Kids room".
	private static let defaultName = ProcessInfo.processInfo.isMacCatalystApp ? "Mac" : "Kids room"

	init() {
		let name = UserDefaults.standard.string(forKey: "child.name") ?? Self.defaultName
		self.name = name
		if let data = Vault.read("child"), var saved = try? JSONDecoder().decode(PairingCode.self, from: data) {
			saved.name = name
			code = saved
		} else {
			let fresh = PairingCode.random(name: name)
			Vault.write(try? JSONEncoder().encode(fresh), "child")
			code = fresh
		}
		frontCamera = UserDefaults.standard.object(forKey: "child.frontCamera") as? Bool ?? true
		code.routes = routes
		volume = systemVolume.level
		systemVolume.onChange = { [weak self] in
			guard let self = self else { return }
			self.volume = self.systemVolume.level
			self.broadcastStatus()
		}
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
				if !granted { self.problem = "Microphone access is off. Turn it on in Settings > Moonwave."; return }
				self.startMic()
			}
		}
		restartListener()
		#if DEBUG
		// Simulators have no camera to scan with, see "Testing on simulators" in the README.
		if ProcessInfo.processInfo.environment["BABYPHONE_PRINT_CODE"] != nil { NSLog("pairing code: %@", code.text) }
		#endif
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

	/// Parent units paired with the old code can't connect any more until they scan the new one.
	func newCode() {
		code.key = PairingCode.randomBytes(32)
		Vault.write(try? JSONEncoder().encode(code), "child")
		net.async { self.peers.values.forEach { $0.conn.cancel() } }
		restartListener()
	}

	// MARK: routes

	func setRoute(_ route: Route, _ on: Bool) { apply(routes.setting(route, on)) }

	private func apply(_ choice: RouteChoice) {
		routes = choice
		choice.save()
		code.routes = choice
		restartListener()
		broadcastStatus()   // a parent unit on a route that's off now leaves it by itself; never cut one off here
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
		systemVolume.check()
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
					CameraCapture.requestAccess { granted in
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
		                         videoOn: videoOn, videoError: videoError, volume: volume, routes: routes)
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
			let parameters = Wire.parameters(key: code.key)
			parameters.includePeerToPeer = routes.has(.direct)
			let listener = try NWListener(using: parameters)
			listener.service = NWListener.Service(name: name, type: Wire.serviceType, domain: nil,
			                                      txtRecord: NWTXTRecord(["id": code.id, "check": code.check]))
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
		var gone = false
		let drop = { [weak self] in
			guard let self = self, !gone else { return }
			gone = true
			conn.cancel()
			guard self.peers.removeValue(forKey: id) != nil else { return }
			self.publishPeerCount()
			DispatchQueue.main.async { self.updateCamera() }
		}
		conn.stateUpdateHandler = { [weak self] state in
			guard let self = self else { return }
			switch state {
			case .ready:
				// Only a parent unit with the pairing key gets past the TLS handshake.
				peer.route = Route(conn.currentPath)
				self.peers[id] = peer
				self.publishPeerCount()
				DispatchQueue.main.async {
					UserDefaults.standard.set(true, forKey: "child.paired")
					let frame = self.status()
					self.net.async { peer.send(frame, droppable: false) }
				}
			case .failed, .cancelled: drop()
			default: break
			}
		}
		net.asyncAfter(deadline: .now() + 10) { [weak self] in
			if self?.peers[id] == nil { drop() }   // never finished the handshake
		}
		Wire.receive(on: conn, frame: { [weak self] kind, body in
			guard let self = self else { return }
			switch kind {
			case .command:
				guard let command = try? JSONDecoder().decode(ParentCommand.self, from: body) else { return }
				peer.wantsVideo = command.wantsVideo
				DispatchQueue.main.async {
					self.updateCamera()
					if let volume = command.volume { self.systemVolume.set(volume) }
					if let routes = command.routes, routes.changed > self.routes.changed { self.apply(routes) }
				}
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
		let count = peers.count, inUse = Set(peers.values.compactMap(\.route))
		DispatchQueue.main.async {
			self.parents = count
			self.routesInUse = inUse
		}
	}
}

/// One connected parent. Touched on the child's net queue only.
final class Peer {
	let conn: NWConnection
	var wantsVideo = false
	var route: Route?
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
