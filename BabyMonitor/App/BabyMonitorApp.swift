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
			Text("Both devices need to be on the same Wi-Fi.")
				.font(.footnote).foregroundColor(.secondary)
		}
		.padding()
		.frame(maxWidth: 520)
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
