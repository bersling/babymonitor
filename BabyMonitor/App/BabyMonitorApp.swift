import SwiftUI

@main
struct BabyMonitorApp: App {
	var body: some Scene {
		WindowGroup { RootView() }
	}
}

enum Role: String {
	case child, parent
}

/// One app, two roles. The choice sticks across launches.
struct RootView: View {
	@State private var role: Role? = UserDefaults.standard.string(forKey: "role").flatMap(Role.init)

	var body: some View {
		Group {
			switch role {
			case .child: ChildView(role: $role)
			case .parent: ParentView(role: $role)
			case nil: RolePicker(role: $role)
			}
		}
		.onAppear { StayAwake.set(role != nil) }
		.onChange(of: role) {
			UserDefaults.standard.set($0?.rawValue, forKey: "role")
			StayAwake.set($0 != nil)
		}
	}
}

/// An idle Mac goes to sleep, and a sleeping Mac neither listens nor plays. Phones stay awake
/// on their own: the child unit turns the idle timer off, the parent unit plays in the background.
enum StayAwake {
	private static var activity: NSObjectProtocol?

	static func set(_ on: Bool) {
		// Also true for the iPhone/iPad build running on an Apple-silicon Mac.
		guard ProcessInfo.processInfo.isMacCatalystApp else { return }
		if on, activity == nil {
			activity = ProcessInfo.processInfo.beginActivity(
				options: [.userInitiated, .idleSystemSleepDisabled], reason: "Moonwave is monitoring")
		} else if !on, let current = activity {
			ProcessInfo.processInfo.endActivity(current)
			activity = nil
		}
	}
}

struct RolePicker: View {
	@Binding var role: Role?
	/// The unit that starts next loads it.
	@State private var routes = RouteChoice.load()
	/// Whether there's an internet route to show.
	@State private var relayKnown = Route.relayKnown
	@State private var showConnections = ConnectionsView.openAtLaunch
	private let isPad = UIDevice.current.userInterfaceIdiom == .pad

	var body: some View {
		VStack(spacing: 24) {
			Spacer()
			Image(systemName: "moon.stars.fill").font(.system(size: 64)).foregroundColor(.indigo)
			Text("Moonwave").font(.largeTitle.bold())
			Text("What is this device for?").foregroundColor(.secondary)
			choice(.child, "Child unit", "Stays in the child's room and listens.", "bed.double.fill", suggested: isPad)
			choice(.parent, "Parent unit", "Comes with you and plays what the child unit hears.", "ear.fill", suggested: !isPad)
			Spacer()
			connections
		}
		.padding()
		.frame(maxWidth: 520)
		.animation(.default, value: relayKnown)
		.sheet(isPresented: $showConnections) {
			ConnectionsView(choice: routes, connected: false, other: "other device",
			                state: { routes.has($0) ? "On" : "Off" }, inUse: { _ in false },
			                set: { change(routes.setting($0, $1)) }, move: { change(routes.ordered($0)) })
		}
		.task {
			while !Task.isCancelled {
				Relay.look(routes.on.contains(Route.internet.rawValue), trouble: false) { relayKnown = Route.relayKnown }
				relayKnown = Route.relayKnown
				try? await Task.sleep(nanoseconds: 5_000_000_000)
			}
		}
	}

	private var connections: some View {
		Button { showConnections = true } label: {
			HStack(spacing: 12) {
				Text("Connections").font(.callout.weight(.semibold))
				Spacer()
				Text(routes.routes.map(\.title).joined(separator: ", ")).font(.callout).foregroundColor(.secondary)
					.multilineTextAlignment(.trailing)
				Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundColor(.secondary)
			}
			.padding()
			.contentShape(Rectangle())
			.overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(.separator)))
		}
		.buttonStyle(.plain)
	}

	private func change(_ choice: RouteChoice) {
		routes = choice
		choice.save()
	}

	private func choice(_ value: Role, _ title: String, _ detail: String, _ icon: String, suggested: Bool) -> some View {
		Button { role = value } label: {
			HStack(spacing: 16) {
				Image(systemName: icon).font(.title).frame(width: 44)
				VStack(alignment: .leading, spacing: 4) {
					Text(title).font(.title3.bold())
					Text(detail).font(.callout).multilineTextAlignment(.leading).opacity(0.8)
				}
				Spacer()
			}
			.padding()
			.frame(maxWidth: .infinity)
			.foregroundColor(suggested ? .white : .primary)
			.background(suggested ? Color.indigo : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
		}
		.buttonStyle(.plain)
	}
}
