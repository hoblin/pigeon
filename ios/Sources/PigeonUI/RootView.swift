#if canImport(UIKit)
import PigeonKit
import SwiftUI

public struct AppView: View {
    @AppStorage("pairings") private var pairings = Pairings()
    @State private var stranger: Computer?

    public init() {}

    public var body: some View {
        Group {
            if let computer = pairings.current {
                RootView(store: Store(core: CoreClient(transport: Socket(url: computer.url))), computer: computer, pairings: $pairings, stranger: $stranger)
                    .id(computer.url)
            } else {
                NavigationStack { Welcome { pairings.pair($0) } }
            }
        }
        .onOpenURL { link in
            if let computer = Computer(pairing: link) { stranger = pairings.follow(computer) }
        }
        .asksToPair($stranger, into: $pairings)
        .tint(.pigeon)
        .environment(\.provision, Provision.installed)
    }
}

struct RootView: View {
    @State private var store: Store
    @State private var path: [Route] = []
    @State private var showsComputers = false
    @AppStorage private var seen: Seen?
    @Binding var pairings: Pairings
    @Binding var stranger: Computer?

    init(store: Store, computer: Computer, pairings: Binding<Pairings>, stranger: Binding<Computer?>) {
        _store = State(initialValue: store)
        _seen = AppStorage("seen-\(computer.id)")
        _pairings = pairings
        _stranger = stranger
    }

    var body: some View {
        NavigationStack(path: $path) {
            SessionList(store: store, seen: seen ?? Seen(), open: { path.append(.session($0)) }, showComputers: { showsComputers = true })
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .archived:
                        ArchivedList(store: store, seen: seen ?? Seen())
                    case .session(let id):
                        ConversationView(store: store, id: id)
                            .onAppear { seen?.look(at: id) }
                            .onDisappear { seen?.look(at: id) }
                    }
                }
        }
        .onAppear { seen = seen ?? Seen() }
        .sheet(isPresented: $showsComputers) {
            NavigationStack { ComputerList(pairings: $pairings) }
                .asksToPair($stranger, into: $pairings)
        }
        .task { await store.run() }
    }
}

enum Route: Hashable {
    case archived
    case session(Session.ID)
}

extension View {
    func asksToPair(_ stranger: Binding<Computer?>, into pairings: Binding<Pairings>) -> some View {
        alert(
            "Pair with this computer?",
            isPresented: Binding { stranger.wrappedValue != nil } set: { if !$0 { stranger.wrappedValue = nil } },
            presenting: stranger.wrappedValue
        ) { computer in
            Button("Pair") { pairings.wrappedValue.pair(computer) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\($0.name) at \($0.address). Pigeon will send your prompts, photos and voice there.")
        }
    }
}

struct AddressForm: View {
    let connect: (Computer) -> Void
    @State private var address = ""

    var body: some View {
        Form {
            Section {
                TextField("100.101.102.103:8780", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("pigeond address")
            } footer: {
                Text("The Tailscale address of the computer running pigeond. The port is 8780 unless you changed it.")
            }
            Button("Connect") { Computer(address: address).map(connect) }
                .disabled(Computer(address: address) == nil)
        }
        .navigationTitle("Address")
    }
}

extension EnvironmentValues {
    private struct ProvisionKey: EnvironmentKey {
        static let defaultValue: Provision? = nil
    }

    var provision: Provision? {
        get { self[ProvisionKey.self] }
        set { self[ProvisionKey.self] = newValue }
    }
}

struct Banner: View {
    let store: Store
    @Environment(\.provision) private var provision

    var body: some View {
        VStack(spacing: 0) {
            if store.link == .offline {
                note(
                    ["No connection to pigeond. Reconnecting…", store.failure].compactMap(\.self).joined(separator: "\n"),
                    icon: "wifi.slash",
                    color: .red
                )
            } else if store.link == .mismatched, let failure = store.failure {
                note(failure, icon: "arrow.triangle.2.circlepath", color: .red)
            } else if let error = store.error {
                note(error, icon: "exclamationmark.triangle.fill", color: .orange)
            }
            if let warning = provision?.warning() {
                note(warning, icon: "clock.badge.exclamationmark", color: .orange)
            }
        }
    }

    private func note(_ text: String, icon: String, color: Color) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .padding(.horizontal)
        .padding(.top, 4)
    }
}
#endif
