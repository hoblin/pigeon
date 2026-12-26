#if canImport(UIKit)
import PhotosUI
import PigeonKit
import SwiftUI

struct Composer: View {
    let draft: Draft
    let busy: Bool
    let online: Bool
    let commands: [SlashCommand]
    let acceptsBash: Bool
    let send: (Delivery) -> Void
    let stop: () -> Void

    @State private var showsLibrary = false
    @State private var showsCamera = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var problem: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let suggestions = draft.suggestions(from: commands)
            if !suggestions.isEmpty {
                Suggestions(commands: suggestions) { draft.choose($0) }
            }
            if !draft.images.isEmpty {
                Attachments(draft: draft)
            }
            VStack(alignment: .leading, spacing: 0) {
                field
                controls
            }
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .photosPicker(isPresented: $showsLibrary, selection: $picked, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: picked) { Task { await load(picked) } }
        .onChange(of: draft.sending) { if draft.sending { focused = false } }
        .fullScreenCover(isPresented: $showsCamera) {
            Camera { image in
                if let jpeg = image.jpegData(compressionQuality: 0.8) { add(jpeg) }
            }
                .ignoresSafeArea()
        }
        .alert(
            "Pigeon cannot attach this",
            isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } },
            presenting: problem
        ) { _ in
            Button("OK") {}
        } message: { Text($0) }
    }

    private var attachMenu: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { showsLibrary = true }
            if Camera.available {
                Button("Camera", systemImage: "camera") { showsCamera = true }
            }
        } label: {
            Label("Attach", systemImage: "plus")
                .font(.title3.weight(.medium))
                .tapTarget()
        }
        .tint(.gray)
    }

    private var commandsButton: some View {
        Button {
            draft.text = "/"
            focused = true
        } label: {
            Label {
                Text("Commands")
            } icon: {
                Text("/").font(.title3.monospaced().weight(.medium))
            }
            .tapTarget()
        }
        .tint(.gray)
        .disabled(!draft.text.isEmpty)
    }

    private var field: some View {
        Group {
            switch draft.voice {
            case .idle:
                TextField("Message Pi", text: Bindable(draft).text, axis: .vertical)
                    .lineLimit(1 ... 6)
                    .focused($focused)
                    .disabled(!online)
            case .recording:
                Label {
                    Text("Recording…")
                } icon: {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative)
                        .foregroundStyle(.red)
                }
            case .transcribing:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Transcribing…")
                }
            case let .failed(error):
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 12)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            switch draft.voice {
            case .idle:
                Group {
                    attachMenu
                    if !commands.isEmpty {
                        commandsButton
                    }
                    Spacer()
                    if busy {
                        Button(action: stop) { Label("Stop", systemImage: "stop.circle.fill").tapTarget() }
                            .tint(.red)
                    }
                    primaryButton
                }
                .disabled(!online)
            case .recording:
                cancelButton
                Spacer()
                Button { Task { await draft.finish() } } label: { Label("Stop Recording", systemImage: "stop.circle.fill").tapTarget() }
                    .tint(.red)
                Button { Task { await draft.finish { send(.prompt) } } } label: { Label(busy ? "Steer" : "Send", systemImage: "arrow.up.circle.fill").tapTarget() }
                    .tint(busy ? .orange : .accentColor)
            case .transcribing:
                Spacer()
            case .failed:
                cancelButton
                Spacer()
                Button { Task { await draft.retry() } } label: { Label("Try Again", systemImage: "arrow.clockwise.circle.fill").tapTarget() }
            }
        }
        .font(.title)
        .frame(minHeight: 44)
        .padding(4)
    }

    @ViewBuilder
    private var primaryButton: some View {
        if draft.isEmpty {
            Button { Task { await draft.record() } } label: { Label("Dictate", systemImage: "mic.circle.fill").tapTarget() }
        } else if acceptsBash, draft.shellCommand != nil {
            Button { send(.prompt) } label: { Label("Run", systemImage: "apple.terminal.circle.fill").tapTarget() }
                .tint(.green)
                .disabled(draft.sending)
        } else if busy {
            Menu {
                Button("Steer Now", systemImage: "arrow.uturn.right") { send(.steer) }
                Button("Send When Pi Finishes", systemImage: "clock") { send(.followUp) }
            } label: {
                Label("Steer", systemImage: "arrow.up.circle.fill").tapTarget()
            } primaryAction: {
                send(.steer)
            }
            .tint(.orange)
            .disabled(draft.sending)
        } else {
            Button { send(.prompt) } label: { Label("Send", systemImage: "arrow.up.circle.fill").tapTarget() }
                .disabled(draft.sending)
        }
    }

    private var cancelButton: some View {
        Button(action: draft.discard) { Label("Cancel", systemImage: "xmark.circle.fill").tapTarget() }
            .tint(.gray)
    }

    private func load(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        picked = []
        for item in items {
            do {
                guard let image = try await item.loadTransferable(type: Data.self) else {
                    throw CoreError("Pigeon cannot read this image.")
                }
                try draft.attach(image)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func add(_ image: Data) {
        do {
            try draft.attach(image)
        } catch {
            problem = error.localizedDescription
        }
    }
}

struct Suggestions: View {
    let commands: [SlashCommand]
    let choose: (SlashCommand) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(commands.prefix(6)) { command in
                Button { choose(command) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("/\(command.name)")
                            .font(.callout.monospaced().bold())
                            .foregroundStyle(Color.primary)
                        Text(command.description ?? command.source)
                            .font(.caption)
                            .foregroundStyle(Color.gray)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16, style: .continuous))
    }
}

struct Attachments: View {
    let draft: Draft

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(draft.images.indices, id: \.self) { index in
                    Thumbnail(data: draft.images[index])
                        .overlay(alignment: .topTrailing) {
                            Button { draft.detach(at: index) } label: {
                                Label("Remove", systemImage: "xmark.circle.fill")
                                    .font(.title3)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                                    .tapTarget()
                            }
                            .disabled(draft.sending)
                        }
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}

struct Thumbnail: View {
    let data: Data

    var body: some View {
        Color.clear
            .frame(width: 72, height: 72)
            .overlay {
                if let image = UIImage(downsampling: data, to: 240) {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipShape(.rect(cornerRadius: 10))
    }
}
#endif
