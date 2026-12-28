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
	@Published private(set) var relay = RelayHost.State.off
	@Published private(set) var bluetoothProblem: String?
	@Published var frontCamera: Bool {
		didSet { UserDefaults.standard.set(frontCamera, forKey: "child.frontCamera"); updateCamera(force: true) }
	}

	private let net = DispatchQueue(label: "babymonitor.child.net")
	private var listener: NWListener?
	private lazy var relayHost = RelayHost(queue: net)
	private lazy var bluetoothHost = BluetoothHost(queue: net)
	private let encoder = Voice.Encoder()   // net queue only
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
	private var bluetoothKey: Data?   // net queue only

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
		relayHost.onPipe = { [weak self] pipe in self?.accept(pipe) }
		relayHost.onState = { [weak self] state in
			guard let self = self, state != self.relay else { return }
			self.relay = state
			self.broadcastStatus()
		}
		bluetoothHost.onCarrier = { [weak self] carrier in
			guard let self = self, let key = self.bluetoothKey else { return }
			let pipe = SealedPipe(carrier, side: .child, key: key, route: .bluetooth, queue: self.net)
			self.accept(pipe)
			pipe.start()
		}
		bluetoothHost.onProblem = { [weak self] problem in
			guard let self = self, problem != self.bluetoothProblem else { return }
			self.bluetoothProblem = problem
			self.broadcastStatus()
		}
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
		openRoutes()
		#if DEBUG
		// Simulators have no camera to scan with, see "Testing on simulators" in the README.
		if ProcessInfo.processInfo.environment["BABYPHONE_PRINT_CODE"] != nil { NSLog("pairing code: %@", code.text) }
		#endif
		lastChunk = Date()
		timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.watchdog() }
	}

	/// `onPurpose`: someone ended child mode. The parent units hear about it, or they'd sound the alarm.
	func stop(onPurpose: Bool = false) {
		guard running else { return }
		running = false
		timer?.invalidate()
		NotificationCenter.default.removeObserver(self)
		UIApplication.shared.isIdleTimerDisabled = false
		audio.stop()
		camera.stop()
		videoOn = false
		listener?.cancel()
		listener = nil
		relayHost.run(key: nil)
		bluetoothHost.run(key: nil)
		if onPurpose { broadcastStatus(stopped: true) }
		// The goodbye needs a moment to get out. Parent units hang up by themselves once they have it.
		net.asyncAfter(deadline: .now() + (onPurpose ? 2 : 0)) { self.peers.values.forEach { $0.pipe.cancel() } }
		parents = 0
	}

	/// Parent units paired with the old code can't connect any more until they scan the new one.
	func newCode() {
		code.key = PairingCode.randomBytes(32)
		Vault.write(try? JSONEncoder().encode(code), "child")
		net.async { self.peers.values.forEach { $0.pipe.cancel() } }
		openRoutes()
	}

	// MARK: routes

	func setRoute(_ route: Route, _ on: Bool) { apply(routes.setting(route, on)) }
	func setOrder(_ order: [Route]) { apply(routes.ordered(order)) }

	private func apply(_ choice: RouteChoice) {
		let before = Set(routes.routes)
		routes = choice
		choice.save()
		code.routes = choice
		if before != Set(choice.routes) { openRoutes() }
		broadcastStatus()   // a parent unit on a route that's off now leaves it by itself; never cut one off here
	}

	/// Makes this unit reachable over the routes that are on, and only those.
	private func openRoutes() {
		guard running else { return }
		restartListener()
		lookForRelay()
		let key = code.key
		net.async { self.bluetoothKey = key }
		bluetoothHost.run(key: routes.has(.bluetooth) ? key : nil)
		relayHost.run(key: routes.has(.internet) ? key : nil)
	}

	private func lookForRelay() {
		guard running else { return }
		Relay.look(routes.on.contains(Route.internet.rawValue), trouble: relay == .unreachable) { [weak self] in
			guard let self = self else { return }
			self.objectWillChange.send()
			self.openRoutes()
			self.broadcastStatus()
		}
	}

	/// How a route is doing, in words.
	func state(of route: Route) -> String {
		if routesInUse.contains(route) { return "In use" }
		if !routes.has(route) { return "Off" }
		return trouble[route.rawValue] ?? "Ready"
	}

	private var trouble: [String: String] {
		var list: [String: String] = [:]
		if routes.has(.bluetooth), let problem = bluetoothProblem { list[Route.bluetooth.rawValue] = problem }
		if routes.has(.internet), let missing = Relay.missing {
			list[Route.internet.rawValue] = missing
		} else if routes.has(.internet) {
			switch relay {
			case .unreachable: list[Route.internet.rawValue] = "This device can't reach the relay. Is it online?"
			case .connecting: list[Route.internet.rawValue] = "Connecting to the relay…"
			case .waiting, .off: break
			}
		}
		return list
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
		lookForRelay()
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
		net.async {
			var small: Data?
			for peer in self.peers.values {
				if peer.pipe.route?.isFast ?? true { peer.pipe.send(.audio, pcm, droppable: true); continue }
				let body = small ?? self.encoder.encode(pcm)
				small = body
				peer.pipe.send(.audioOpus, body, droppable: true)
			}
		}
	}

	// MARK: camera

	private func sendVideo(_ jpeg: Data) {
		net.async { self.peers.values.filter(\.wantsVideo).forEach { $0.pipe.send(.video, jpeg, droppable: true) } }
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

	private func status(stopped: Bool = false) -> Data {
		let device = UIDevice.current
		let status = ChildStatus(name: name, battery: device.batteryLevel,
		                         charging: device.batteryState == .charging || device.batteryState == .full,
		                         videoOn: videoOn, videoError: videoError, volume: volume, routes: routes, trouble: trouble,
		                         stopped: stopped ? true : nil)
		return (try? JSONEncoder().encode(status)) ?? Data()
	}

	private func broadcastStatus(stopped: Bool = false) {
		let body = status(stopped: stopped)
		net.async { self.peers.values.forEach { $0.pipe.send(.status, body) } }
	}

	// MARK: network

	private func restartListener() {
		guard running else { return }
		listener?.cancel()
		listener = nil
		guard routes.has(.wifi) || routes.has(.direct) else { return }
		do {
			let parameters = Wire.parameters(key: code.key)
			parameters.includePeerToPeer = routes.has(.direct)
			let listener = try NWListener(using: parameters)
			listener.service = NWListener.Service(name: name, type: Wire.serviceType, domain: nil,
			                                      txtRecord: NWTXTRecord(["id": code.id, "check": code.check]))
			listener.newConnectionHandler = { [weak self] conn in
				guard let self = self else { return }
				let pipe = NetworkPipe(conn, queue: self.net)
				self.accept(pipe)
				pipe.start()
			}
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

	/// net queue. Only a parent unit with the pairing key becomes ready, whatever the route.
	private func accept(_ pipe: Pipe) {
		let peer = Peer(pipe)
		let id = ObjectIdentifier(peer)
		pipe.onReady = { [weak self] in
			guard let self = self else { return }
			self.peers[id] = peer
			DispatchQueue.main.async {
				UserDefaults.standard.set(true, forKey: "child.paired")
				let body = self.status()
				self.net.async { peer.pipe.send(.status, body) }
			}
		}
		pipe.onClosed = { [weak self] in
			guard let self = self, self.peers.removeValue(forKey: id) != nil else { return }
			self.publishPeers()
			DispatchQueue.main.async { self.updateCamera() }
		}
		pipe.onFrame = { [weak self] kind, body in self?.took(kind, body, from: peer) }
		net.asyncAfter(deadline: .now() + 10) { [weak pipe] in
			if let pipe = pipe, !pipe.isReady { pipe.cancel() }   // never finished the handshake
		}
	}

	private func took(_ kind: Wire.Kind, _ body: Data, from peer: Peer) {   // net queue
		switch kind {
		case .command:
			guard let command = try? JSONDecoder().decode(ParentCommand.self, from: body) else { return }
			peer.wantsVideo = command.wantsVideo
			peer.inUse = command.trying != true
			publishPeers()
			DispatchQueue.main.async {
				self.updateCamera()
				if let volume = command.volume { self.systemVolume.set(volume) }
				if let routes = command.routes, routes.changed > self.routes.changed { self.apply(routes) }
			}
		case .talk: play(PCM.samples(body), cushion: 0.2)
		case .talkOpus: play(peer.decoder.decode(body), cushion: 0.4)
		default: break
		}
	}

	private func play(_ samples: [Int16], cushion: Double) {
		DispatchQueue.main.async {
			self.audio.cushion = cushion
			self.audio.play(samples, gain: self.talkGain)
			self.lastTalk = Date()
			if !self.parentTalking { self.parentTalking = true }
		}
	}

	private func publishPeers() {
		let inUse = peers.values.filter(\.inUse), routes = Set(inUse.compactMap(\.pipe.route))
		DispatchQueue.main.async {
			self.parents = self.running ? inUse.count : 0
			self.routesInUse = routes
		}
	}
}

/// One connection with a parent unit. Touched on the child's net queue only.
final class Peer {
	let pipe: Pipe
	var wantsVideo = false
	/// A parent unit may try a second connection next to the one it uses, and says so.
	var inUse = false
	lazy var decoder = Voice.Decoder()

	init(_ pipe: Pipe) { self.pipe = pipe }
}
