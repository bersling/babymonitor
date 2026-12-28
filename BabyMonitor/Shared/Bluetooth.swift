import CoreBluetooth
import CryptoKit
import Foundation

/// The Bluetooth route: the child unit offers an L2CAP channel, which is a plain stream of bytes, and
/// `SealedPipe` encrypts what goes through. No Bluetooth pairing, so no system dialog either.
enum Bluetooth {
	static let service = CBUUID(string: "6D6F6F6E-7761-7665-8001-0A1B2C3D4E5F")
	/// Channel number (2 bytes), a random number (16), and a proof made from it with the pairing key (16).
	/// Only units with the key can tell whose child unit it is, so it can't be used to follow anybody.
	static let card = CBUUID(string: "6D6F6F6E-7761-7665-8002-0A1B2C3D4E5F")

	static func proof(_ key: Data, _ random: Data, _ psm: CBL2CAPPSM) -> Data {
		let text = Data("moonwave bluetooth".utf8) + random + withUnsafeBytes(of: psm.bigEndian) { Data($0) }
		return Data(HMAC<SHA256>.authenticationCode(for: text, using: SymmetricKey(data: key)).prefix(16))
	}

	static func card(_ key: Data, _ psm: CBL2CAPPSM) -> Data {
		let random = PairingCode.randomBytes(16)
		return withUnsafeBytes(of: psm.bigEndian) { Data($0) } + random + proof(key, random, psm)
	}

	/// Whose card this is, and on which channel to call.
	static func read(_ card: Data, _ keys: [String: Data]) -> (id: String, psm: CBL2CAPPSM)? {
		guard card.count == 34 else { return nil }
		let bytes = [UInt8](card)
		let psm = CBL2CAPPSM(bytes[0]) << 8 | CBL2CAPPSM(bytes[1])
		let random = Data(bytes[2..<18]), mac = Data(bytes[18..<34])
		return keys.first { proof($0.value, random, psm) == mac }.map { ($0.key, psm) }
	}

	static func problem(_ state: CBManagerState) -> String? {
		switch state {
		case .poweredOff: return "Bluetooth is switched off on this device."
		case .unauthorized: return "Moonwave may not use Bluetooth. Turn it on in Settings > Moonwave."
		case .unsupported: return "This device can't do this."
		default: return nil
		}
	}
}

/// The child unit's end. Asks for the Bluetooth permission the first time it runs.
final class BluetoothHost: NSObject, CBPeripheralManagerDelegate {
	/// On `queue`.
	var onCarrier: (Carrier) -> Void = { _ in }
	/// On the main queue. nil when all is well.
	var onProblem: (String?) -> Void = { _ in }
	private let queue: DispatchQueue
	private var manager: CBPeripheralManager?
	private var key: Data?
	private var psm: CBL2CAPPSM?

	init(queue: DispatchQueue) { self.queue = queue }

	/// nil turns it off.
	func run(key: Data?) {
		queue.async {
			guard key != self.key else { return }
			self.key = key
			guard let manager = self.manager else {
				if key != nil {
					self.manager = CBPeripheralManager(delegate: self, queue: self.queue, options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
				}
				return
			}
			guard manager.state == .poweredOn else { return }
			if key != nil {
				if self.psm == nil { manager.publishL2CAPChannel(withEncryption: false) } else { self.offer() }
			} else {
				// The manager stays, or a connection in use would end before the parent unit found another way.
				manager.stopAdvertising()
				manager.removeAllServices()
				if let psm = self.psm { manager.unpublishL2CAPChannel(psm) }
				self.psm = nil
			}
		}
	}

	func peripheralManagerDidUpdateState(_ manager: CBPeripheralManager) {
		let problem = Bluetooth.problem(manager.state)
		DispatchQueue.main.async { self.onProblem(problem) }
		psm = nil   // whatever was published is gone after a power cycle
		if manager.state == .poweredOn && key != nil { manager.publishL2CAPChannel(withEncryption: false) }
	}

	func peripheralManager(_ manager: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
		guard error == nil, key != nil else { return }
		self.psm = psm
		offer()
	}

	private func offer() {
		guard let manager = manager, manager.state == .poweredOn, let psm = psm, let key = key else { return }
		manager.stopAdvertising()
		manager.removeAllServices()
		let service = CBMutableService(type: Bluetooth.service, primary: true)
		service.characteristics = [CBMutableCharacteristic(type: Bluetooth.card, properties: .read,
		                                                   value: Bluetooth.card(key, psm), permissions: .readable)]
		manager.add(service)
	}

	func peripheralManager(_ manager: CBPeripheralManager, didAdd service: CBService, error: Error?) {
		guard error == nil else { return }
		manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Bluetooth.service]])
	}

	func peripheralManager(_ manager: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
		guard let channel = channel, let input = channel.inputStream, let output = channel.outputStream else { return }
		onCarrier(StreamCarrier(input, output, owner: channel))
	}
}

/// The parent unit's end: looks for child units it has a key for, and calls them.
final class BluetoothFinder: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
	/// On the main queue: ids of the paired child units in reach, and what's wrong if something is.
	var onChange: (Set<String>, String?) -> Void = { _, _ in }
	private let queue: DispatchQueue
	private var manager: CBCentralManager?
	private var keys: [String: Data] = [:]
	private var scanning = false
	private var found: [String: (peripheral: CBPeripheral, psm: CBL2CAPPSM)] = [:]
	/// Connected just to read the card.
	private var asking: [UUID: CBPeripheral] = [:]
	private var calls: [UUID: Call] = [:]

	init(queue: DispatchQueue) { self.queue = queue }

	/// Main queue. Scanning costs battery, so only while this route is needed.
	func run(_ on: Bool, keys: [String: Data]) {
		queue.async {
			if keys != self.keys {
				self.keys = keys
				self.found = self.found.filter { keys[$0.key] != nil }
				self.tell()
				if on && self.scanning { self.scan() }   // ask everybody again
			}
			guard on != self.scanning else { return }
			self.scanning = on
			if on {
				if self.manager == nil {
					self.manager = CBCentralManager(delegate: self, queue: self.queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
				} else {
					self.scan()
				}
			} else if let manager = self.manager, manager.state == .poweredOn {
				manager.stopScan()
				self.asking.values.forEach(manager.cancelPeripheralConnection)
				self.asking = [:]
			}
		}
	}

	/// A way to the child unit `id`. Fails when it isn't in reach any more.
	func call(_ id: String) -> Carrier { Call(self, id) }

	private func tell() {
		let ids = Set(found.keys), problem = manager.flatMap { Bluetooth.problem($0.state) }
		DispatchQueue.main.async { self.onChange(ids, problem) }
	}

	private func scan() {
		guard scanning, let manager = manager, manager.state == .poweredOn else { return }
		manager.stopScan()   // a new scan reports devices again that were reported before
		manager.scanForPeripherals(withServices: [Bluetooth.service])
	}

	func centralManagerDidUpdateState(_ manager: CBCentralManager) {
		if manager.state != .poweredOn {
			found = [:]
			asking = [:]
			calls.values.forEach { $0.end() }
			calls = [:]
		}
		tell()
		scan()
	}

	func centralManager(_ manager: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
		guard asking[peripheral.identifier] == nil, calls[peripheral.identifier] == nil,
		      !found.values.contains(where: { $0.peripheral.identifier == peripheral.identifier }) else { return }
		asking[peripheral.identifier] = peripheral
		peripheral.delegate = self
		manager.connect(peripheral)
	}

	func centralManager(_ manager: CBCentralManager, didConnect peripheral: CBPeripheral) {
		if let call = calls[peripheral.identifier] { peripheral.openL2CAPChannel(call.psm) } else { peripheral.discoverServices([Bluetooth.service]) }
	}

	func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
		guard let service = peripheral.services?.first(where: { $0.uuid == Bluetooth.service }) else { gone(peripheral); return }
		peripheral.discoverCharacteristics([Bluetooth.card], for: service)
	}

	func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
		guard let card = service.characteristics?.first(where: { $0.uuid == Bluetooth.card }) else { gone(peripheral); return }
		peripheral.readValue(for: card)
	}

	func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
		asking[peripheral.identifier] = nil
		if let value = characteristic.value, let (id, psm) = Bluetooth.read(value, keys) {
			found[id] = (peripheral, psm)
			tell()
		}
		if calls[peripheral.identifier] == nil { manager?.cancelPeripheralConnection(peripheral) }
	}

	func centralManager(_ manager: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) { gone(peripheral) }

	func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
		asking[peripheral.identifier] = nil
		if let call = calls.removeValue(forKey: peripheral.identifier) {
			forget(peripheral)
			call.end()
		}
	}

	func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
		guard let call = calls[peripheral.identifier] else { return }
		if let channel = channel, let input = channel.inputStream, let output = channel.outputStream {
			call.connected(StreamCarrier(input, output, owner: channel))
		} else {
			gone(peripheral)   // the child unit started again and has another channel now
		}
	}

	private func gone(_ peripheral: CBPeripheral) {
		asking[peripheral.identifier] = nil
		let call = calls.removeValue(forKey: peripheral.identifier)
		manager?.cancelPeripheralConnection(peripheral)
		forget(peripheral)
		call?.end()
	}

	/// Look for it again, it may be back under another address.
	private func forget(_ peripheral: CBPeripheral) {
		found = found.filter { $0.value.peripheral.identifier != peripheral.identifier }
		tell()
		scan()
	}

	/// The time until there is a channel, and then the channel.
	private final class Call: Carrier {
		var onOpen: () -> Void = {}
		var onMessage: (Data) -> Void = { _ in }
		var onClosed: (String?) -> Void = { _ in }
		private weak var finder: BluetoothFinder?
		private let id: String
		private var queue: DispatchQueue?
		private var peripheral: CBPeripheral?
		private var channel: StreamCarrier?
		private(set) var psm: CBL2CAPPSM = 0
		private var closed = false

		init(_ finder: BluetoothFinder, _ id: String) {
			self.finder = finder
			self.id = id
		}

		func start(on queue: DispatchQueue) {
			self.queue = queue
			queue.async { [self] in
				guard !closed, let finder = finder, let manager = finder.manager, let child = finder.found[id],
				      finder.calls[child.peripheral.identifier] == nil else { end(); return }
				peripheral = child.peripheral
				psm = child.psm
				finder.calls[child.peripheral.identifier] = self
				child.peripheral.delegate = finder
				manager.connect(child.peripheral)
			}
		}

		func connected(_ channel: StreamCarrier) {
			guard !closed, let queue = queue else { return }
			self.channel = channel
			channel.onOpen = onOpen
			channel.onMessage = onMessage
			channel.onClosed = { [weak self] _ in self?.hangUp(tell: true) }
			channel.start(on: queue)
		}

		func send(_ message: Data) { channel?.send(message) }
		func close() { hangUp(tell: false) }
		func end() { hangUp(tell: true) }

		private func hangUp(tell: Bool) {
			guard !closed else { return }
			closed = true
			channel?.close()
			if let peripheral = peripheral, let finder = finder {
				if finder.calls[peripheral.identifier] === self { finder.calls[peripheral.identifier] = nil }
				finder.manager?.cancelPeripheralConnection(peripheral)
				// It may have been out of reach all along, so don't rely on the old sighting.
				finder.forget(peripheral)
			}
			if tell { onClosed(nil) }
		}
	}
}
