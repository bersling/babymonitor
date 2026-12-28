import Foundation
import Network

/// The ways two units can reach each other, in the order they're tried unless someone changes it.
enum Route: String, CaseIterable {
	case wifi, bluetooth, direct, internet

	/// Peer-to-peer Wi-Fi has an interface of its own. Everything else is the network the device is
	/// on: Wi-Fi, a cable on a Mac, or the bridge of a phone's hotspot.
	init(_ interface: NWInterface) { self = interface.name.hasPrefix("awdl") ? .direct : .wifi }

	/// What an incoming connection runs over.
	init?(_ path: NWPath?) {
		guard let path = path else { return nil }
		if case .hostPort(.ipv6(let address), _)? = path.localEndpoint, let interface = address.interface, interface.type != .loopback {
			self.init(interface)
		} else if let interface = path.availableInterfaces.first(where: { $0.type != .loopback }) {
			self.init(interface)
		} else {
			return nil
		}
	}

	/// The internet route needs a relay. Until there is one, the app doesn't mention it.
	static var relayKnown = false
	static var usable: [Route] { allCases.filter { $0 != .internet || relayKnown } }

	/// Enough for pictures and uncompressed sound.
	var isFast: Bool { self == .wifi || self == .direct }

	var title: String {
		switch self {
		case .wifi: return "Wi-Fi"
		case .direct: return "Direct Wi-Fi"
		case .bluetooth: return "Bluetooth"
		case .internet: return "Internet"
		}
	}

	/// What it is.
	var detail: String {
		switch self {
		case .wifi: return "Both units on the same network. A phone's hotspot counts too."
		case .bluetooth: return "From device to device, a room or two. Sound only."
		case .direct: return "From device to device without a router, like AirDrop."
		case .internet: return "From anywhere, also on mobile data. Sound only."
		}
	}

	/// When to pick it.
	var bestFor: String {
		switch self {
		case .wifi: return "At home."
		case .bluetooth: return "Close by without internet, when sound is enough."
		case .direct: return "Without internet, when Bluetooth doesn't reach or you want video."
		case .internet: return "On the go, or when a Wi-Fi keeps the units apart."
		}
	}

	var pros: [String] {
		switch self {
		case .wifi: return [
			"Best sound, and video",
			"Reaches as far as your Wi-Fi does",
			"Works without internet",
		]
		case .bluetooth: return [
			"Needs no network and no internet",
			"Works with Wi-Fi switched off",
			"Uses less battery than direct Wi-Fi",
		]
		case .direct: return [
			"Needs no router and no internet",
			"Best sound, and video",
			"Reaches further than Bluetooth, about a few rooms",
		]
		case .internet: return [
			"Works from anywhere, also on mobile data",
			"Works when a Wi-Fi keeps the units apart",
			"End-to-end encrypted, so nobody can listen in",
		]
		}
	}

	var cons: [String] {
		switch self {
		case .wifi: return [
			"Both units need to be on the same network",
			"Many guest and hotel Wi-Fis keep devices apart",
		]
		case .bluetooth: return [
			"Reaches a room or two, less through thick walls",
			"No video, and the sound is compressed",
		]
		case .direct: return [
			"Uses more battery on both units",
			"Can slow down the normal Wi-Fi",
			"Wi-Fi has to be switched on, on both units",
		]
		case .internet: return [
			"Both units need internet",
			"No video, and the sound is compressed",
			"Uses up to 15 MB an hour",
			"Runs through Moonwave's relay, so it stops when the relay is down",
			"Slightly more delay",
		]
		}
	}

	var icon: String {
		switch self {
		case .wifi: return "wifi"
		case .direct: return "arrow.left.arrow.right"
		case .bluetooth: return "dot.radiowaves.right"
		case .internet: return "globe"
		}
	}
}

/// Which routes are switched on and in which order they're tried. A route only works when both units
/// have it on, so they keep the same choice: it's in the pairing code, they tell each other while
/// connected, and the latest change wins.
struct RouteChoice: Codable, Equatable {
	/// Every route, first choice first. Raw names, so that a route only a newer version knows isn't
	/// lost on the way through this one.
	private(set) var order: [String]
	private(set) var on: Set<String>
	/// When someone last changed it, in seconds since 1970. 0 for never.
	private(set) var changed: Int

	init(order: [String] = Route.allCases.map(\.rawValue), on: Set<String> = [Route.wifi.rawValue, Route.internet.rawValue], changed: Int = 0) {
		var seen = Set<String>()
		self.order = (order + Route.allCases.map(\.rawValue)).filter { seen.insert($0).inserted }
		self.on = on
		self.changed = changed
	}

	/// All routes of this version in the chosen order, on or off.
	var all: [Route] { order.compactMap(Route.init).filter(Route.usable.contains) }

	/// The ones to try, in this order. Never empty, or the units could not find each other any more.
	var routes: [Route] {
		let list = all.filter { on.contains($0.rawValue) }
		return list.isEmpty ? [.wifi] : list
	}

	func has(_ route: Route) -> Bool { routes.contains(route) }

	func setting(_ route: Route, _ value: Bool) -> RouteChoice {
		var next = on.union(routes.map(\.rawValue))
		if value { next.insert(route.rawValue) } else { next.remove(route.rawValue) }
		return RouteChoice(order: order, on: next, changed: later)
	}

	func ordered(_ routes: [Route]) -> RouteChoice {
		// Names this version doesn't know or show keep their place.
		var next = routes.map(\.rawValue).makeIterator()
		let moved = Set(routes.map(\.rawValue))
		return RouteChoice(order: order.map { moved.contains($0) ? next.next() ?? $0 : $0 }, on: on, changed: later)
	}

	/// Later than the last change even if that came from a unit whose clock is ahead.
	private var later: Int { max(Int(Date().timeIntervalSince1970), changed + 1) }

	/// For the pairing code: `wifi,-bluetooth,-direct,internet`, with a minus for the ones that are off.
	var text: String { order.map { on.contains($0) ? $0 : "-" + $0 }.joined(separator: ",") }

	init(text: String, changed: Int) {
		let names = text.components(separatedBy: ",").filter { !$0.isEmpty }
		self.init(order: names.map { $0.hasPrefix("-") ? String($0.dropFirst()) : $0 },
		          on: Set(names.filter { !$0.hasPrefix("-") }), changed: changed)
	}

	static func load() -> RouteChoice {
		#if DEBUG
		// Simulators can't flip a switch: `SIMCTL_CHILD_BABYPHONE_ROUTES=wifi,direct xcrun simctl launch …`
		if let text = ProcessInfo.processInfo.environment["BABYPHONE_ROUTES"] {
			return RouteChoice(text: text, changed: Int(Date().timeIntervalSince1970))
		}
		#endif
		return UserDefaults.standard.data(forKey: "routes").flatMap { try? JSONDecoder().decode(RouteChoice.self, from: $0) }
			?? RouteChoice()
	}

	func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "routes") }
}
