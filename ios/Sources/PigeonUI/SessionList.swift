#if canImport(UIKit)
import PigeonKit
import SwiftUI

struct SessionList: View {
    let store: Store
    let seen: Seen
    let open: (Session.ID) -> Void
    var showComputers: () -> Void = {}
    @State private var directory = ""
    @State private var choosesDirectory = false

    var body: some View {
        List {
            ForEach(store.directories(archived: false)) { directory in
                Section {
                    ForEach(directory.sessions) { session in
                        NavigationLink(value: Route.session(session.id)) {
                            SessionRow(session: session, unseen: seen.unseen(session))
                        }
                        .swipeActions {
                            ForEach(session.actions, id: \.self) { action in
                                Button(action.title, systemImage: action.icon) {
                                    Task { await store.perform(action, on: session.id) }
                                }
                                .tint(action.tint)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(URL(filePath: directory.cwd).lastPathComponent)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .textCase(nil)
                            .lineLimit(1)
                        Spacer()
                        Button { start(in: directory.cwd) } label: {
                            Label("New Session in \(URL(filePath: directory.cwd).lastPathComponent)", systemImage: "plus")
                                .font(.title3.weight(.medium))
                                .tapTarget()
                        }
                        .padding(-10)
                        .disabled(store.link != .online)
                    }
                }
            }
        }
        .overlay {
            if store.link == .online && store.directories(archived: false).isEmpty {
                ContentUnavailableView {
                    Label("No sessions", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Start Pi in a folder on your computer.")
                } actions: {
                    Button("New Session") { choosesDirectory = true }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            }
        }
        .safeAreaInset(edge: .top) { Banner(store: store) }
        .navigationTitle("Sessions")
        .toolbar {
            Button("Computers", systemImage: "desktopcomputer", action: showComputers)
            NavigationLink(value: Route.archived) {
                Label("Archived", systemImage: "archivebox")
            }
            Button("New Session", systemImage: "square.and.pencil") { choosesDirectory = true }
                .disabled(store.link != .online)
        }
        .alert("New Session", isPresented: $choosesDirectory) {
            TextField("/path/to/project", text: $directory)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Start") { start(in: directory) }
                .disabled(directory.isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The folder on your computer where Pi works.")
        }
        .refreshable { await store.loadSessions() }
        .task { if store.link == .online { await store.loadSessions() } }
    }

    private func start(in cwd: String) {
        Task { if let id = await store.start(in: cwd) { open(id) } }
    }
}

struct SessionRow: View {
    let session: Session
    let unseen: Bool

    var body: some View {
        HStack {
            label
            Spacer()
            if unseen {
                Circle()
                    .fill(Color.pigeon)
                    .frame(width: 10, height: 10)
                    .accessibilityLabel("New activity")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var label: some View {
        Label {
            Text(session.title)
                .lineLimit(1)
        } icon: {
            Image(systemName: session.activity.icon)
                .symbolEffect(.variableColor.iterative, isActive: session.activity == .working)
                .foregroundStyle(session.activity.color)
                .overlay(alignment: .bottomTrailing) {
                    if session.terminal {
                        Image(systemName: "apple.terminal.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .background(Color(.systemBackground), in: .rect(cornerRadius: 3))
                            .offset(x: 6, y: 4)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel(session.terminal ? "\(session.activity.text), in a terminal" : session.activity.text)
        }
        .font(.body)
        .imageScale(.large)
    }
}

extension Session.Activity {
    var icon: String {
        switch self {
        case .stored: "moon.zzz.fill"
        case .ready: "sun.max.fill"
        case .working: "ellipsis.bubble.fill"
        case .asking: "questionmark.bubble.fill"
        }
    }

    var color: Color {
        switch self {
        case .stored: .gray
        case .ready: .yellow
        case .working: .pigeon
        case .asking: .orange
        }
    }

    var text: String {
        switch self {
        case .stored: "Asleep"
        case .ready: "Awake, waiting for you"
        case .working: "Working…"
        case .asking: "Asking you a question"
        }
    }
}

extension Session.Action {
    var title: String {
        switch self {
        case .archive: "Archive"
        case .restore: "Restore"
        case .delete: "Delete"
        case .close: "Close"
        }
    }

    var icon: String {
        switch self {
        case .archive: "archivebox"
        case .restore: "tray.and.arrow.up"
        case .delete: "trash"
        case .close: "moon.zzz"
        }
    }

    var tint: Color? {
        switch self {
        case .archive, .restore: .indigo
        case .delete: .red
        case .close: nil
        }
    }
}

extension Session {
    var title: String { name ?? "New session" }
}
#endif
