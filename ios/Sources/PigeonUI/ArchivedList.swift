#if canImport(UIKit)
import PigeonKit
import SwiftUI

struct ArchivedList: View {
    let store: Store
    let seen: Seen

    var body: some View {
        let directories = store.directories(archived: true)
        List {
            ForEach(directories) { directory in
                Section {
                    ForEach(directory.sessions) { session in
                        NavigationLink(value: Route.session(session.id)) {
                            SessionRow(session: session, unseen: seen.unseen(session))
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            ForEach(session.actions, id: \.self) { action in
                                Button(action.title, systemImage: action.icon) {
                                    Task { await store.perform(action, on: session.id) }
                                }
                                .tint(action.tint)
                            }
                        }
                    }
                } header: {
                    Text(URL(filePath: directory.cwd).lastPathComponent)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .textCase(nil)
                        .lineLimit(1)
                }
            }
        }
        .overlay {
            if store.link == .online && directories.isEmpty {
                ContentUnavailableView("No archived sessions", systemImage: "archivebox")
            }
        }
        .safeAreaInset(edge: .top) { Banner(store: store) }
        .navigationTitle("Archived")
        .refreshable { await store.loadSessions() }
    }
}
#endif
