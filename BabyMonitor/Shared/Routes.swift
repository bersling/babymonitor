import Foundation
import Network

/// The ways two units can reach each other, best one first.
enum Route: String, CaseIterable {
	case wifi, direct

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

	var title: String { self == .wifi ? "Wi-Fi" : "Direct Wi-Fi" }

	var detail: String {
		switch self {
		case .wifi: return "Both units on the same network. A phone's hotspot counts too."
		case .direct: return "From device to device without a router, like AirDrop. Reaches a few rooms and uses more battery."
		}
	}

	var icon: String { self == .wifi ? "wifi" : "arrow.left.arrow.right" }
}

/// Which routes are switched on. A route only works when both units have it on, so they keep the same
/// choice: it's in the pairing code, they tell each other while connected, and the latest change wins.
struct RouteChoice: Codable, Equatable {
	/// Raw names, so that a route only a newer version knows isn't lost on the way through this one.
	private(set) var on: Set<String> = [Route.wifi.rawValue]
	/// When someone last changed it, in seconds since 1970. 0 for never.
	private(set) var changed = 0

	init() {}

	init(on: Set<String>, changed: Int) {
		self.on = on
		self.changed = changed
	}

	/// Never empty, or the units could not find each other any more.
	var routes: [Route] {
		let known = Route.allCases.filter { on.contains($0.rawValue) }
		return known.isEmpty ? [.wifi] : known
	}

	func has(_ route: Route) -> Bool { routes.contains(route) }

	func setting(_ route: Route, _ value: Bool) -> RouteChoice {
		var next = Set(routes.map(\.rawValue)).union(on)
		if value { next.insert(route.rawValue) } else { next.remove(route.rawValue) }
		// Later than the last change even if that came from a unit whose clock is ahead.
		return RouteChoice(on: next, changed: max(Int(Date().timeIntervalSince1970), changed + 1))
	}

	static func load() -> RouteChoice {
		#if DEBUG
		// Simulators can't flip a switch: `SIMCTL_CHILD_BABYPHONE_ROUTES=wifi,direct xcrun simctl launch …`
		if let text = ProcessInfo.processInfo.environment["BABYPHONE_ROUTES"] {
			return RouteChoice(on: Set(text.components(separatedBy: ",")), changed: Int(Date().timeIntervalSince1970))
		}
		#endif
		return UserDefaults.standard.data(forKey: "routes").flatMap { try? JSONDecoder().decode(RouteChoice.self, from: $0) }
			?? RouteChoice()
	}

	func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "routes") }
}
