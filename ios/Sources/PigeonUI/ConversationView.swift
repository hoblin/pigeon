#if canImport(UIKit)
import ImageIO
@preconcurrency import MarkdownUI
import PigeonKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct ConversationView: View {
    let store: Store
    let id: Session.ID
    @State private var draft: Draft
    @State private var showsControls = false
    @State private var confirmsDelete = false
    @State private var showsDisplay = false
    @State private var position = ScrollPosition()
    @State private var scrolledUp = false
    @State private var atBottom = true
    @AppStorage(Display.key) private var display = Display()
    @Environment(\.dismiss) private var dismiss

    init(store: Store, id: Session.ID, draft: Draft? = nil) {
        self.store = store
        self.id = id
        _draft = State(initialValue: draft ?? Draft(recorder: Microphone()) { try await store.transcribe($0) })
    }

    private var conversation: Conversation? { store.conversations[id] }
    private var busy: Bool { conversation?.busy == true }
    private var online: Bool { store.link == .online }
    private var acceptsBash: Bool { !store.runsInTerminal(id) }

    var body: some View {
        transcript
        .safeAreaInset(edge: .top) { Banner(store: store) }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if store.statuses[id] != nil || store.session(id)?.live == false {
                    StatusBar(status: store.statuses[id]) { showsControls = true }
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .background(.bar)
                }
                Composer(
                    draft: draft,
                    busy: busy,
                    online: online,
                    commands: acceptsBash ? store.commands[id] ?? [] : [],
                    acceptsBash: acceptsBash,
                    send: { deliver($0) },
                    stop: { Task { await store.stop(id) } }
                )
            }
        }
        .sheet(isPresented: $showsControls) {
            NavigationStack { SessionControls(store: store, id: id) }
                .presentationDetents([.medium, .large])
        }
        .navigationTitle(store.session(id)?.title ?? "New session")
        .navigationSubtitle(store.session(id)?.agentName ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Session", systemImage: "ellipsis.circle") {
                    ForEach(store.session(id)?.actions ?? [], id: \.self) { action in
                        Button(action.title, systemImage: action.icon, role: action == .delete ? .destructive : nil) {
                            if action == .delete { confirmsDelete = true } else { perform(action) }
                        }
                    }
                    Section {
                        Button("Display", systemImage: "eye") { showsDisplay = true }
                    }
                }
            }
        }
        .sheet(isPresented: $showsDisplay) {
            NavigationStack { DisplaySettings(display: $display) }
                .presentationDetents([.medium])
        }
        .confirmationDialog("Delete this session?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { perform(.delete) }
        } message: {
            Text("Pigeon moves it to the trash on your computer.")
        }
        .environment(\.pictures, Pictures(store: store, id: id))
        .task {
            await store.open(id)
            await store.refreshStatus(id)
            await store.loadCommands(id)
        }
        .onDisappear { store.leave(id) }
    }

    @ViewBuilder private var transcript: some View {
        if let conversation {
            ScrollView {
                Transcript(store: store, id: id, conversation: conversation, display: display, online: online)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(atBottom && !draft.composing ? .bottom : .top, for: .sizeChanges)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 32
            } action: { _, bottom in
                atBottom = bottom
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY > geometry.containerSize.height * 1.5
            } action: { _, up in
                withAnimation { scrolledUp = up }
            }
            .overlay(alignment: .bottom) {
                if scrolledUp {
                    Button("Scroll to the bottom", systemImage: "arrow.down") {
                        withAnimation { position.scrollTo(edge: .bottom) }
                    }
                    .labelStyle(.iconOnly)
                    .font(.title3.bold())
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .padding(.bottom, 8)
                    .transition(.opacity)
                }
            }
        } else {
            Color.clear
        }
    }

    private func perform(_ action: Session.Action) {
        Task {
            if await store.perform(action, on: id), action.returnsToTheList { dismiss() }
        }
    }

    private func deliver(_ delivery: Delivery) {
        withAnimation { position.scrollTo(edge: .bottom) }
        Task {
            if acceptsBash, let command = draft.shellCommand {
                await draft.send { _, _ in await store.bash(command, in: id) }
            } else {
                await draft.send { await store.send($0, images: $1, to: id, as: delivery.when(busy: busy)) }
                withAnimation { position.scrollTo(edge: .bottom) }
            }
        }
    }
}

struct Transcript: View {
    let store: Store
    let id: Session.ID
    let conversation: Conversation
    let display: Display
    let online: Bool

    var body: some View {
        let tools = Tools(results: conversation.results, running: conversation.running)
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(conversation.entries(display)) {
                MessageView(entry: $0, tools: tools)
            }
            LiveRows(conversation: conversation, display: display, tools: tools)
            if let activity = conversation.activity {
                ActivityView(activity: activity)
            }
            if !conversation.steering.isEmpty || !conversation.followUp.isEmpty {
                VStack(spacing: 14) {
                    ForEach(conversation.steering.indices, id: \.self) {
                        Queued(text: conversation.steering[$0], label: "Steering", icon: "arrow.uturn.right", display: display)
                    }
                    ForEach(conversation.followUp.indices, id: \.self) {
                        Queued(text: conversation.followUp[$0], label: "When Pi finishes", icon: "clock", display: display)
                    }
                }
            }
            ShellRow(conversation: conversation) {
                Task { await store.stopBash(id) }
            }
            if !conversation.dialogs.isEmpty {
                VStack(spacing: 14) {
                    ForEach(conversation.dialogs) { dialog in
                        DialogView(dialog: dialog, online: online) { await store.answer(dialog.id, in: id, with: $0) }
                    }
                }
            }
        }
        .padding()
    }
}

struct LiveRows: View {
    let conversation: Conversation
    let display: Display
    let tools: Tools

    var body: some View {
        let entries = conversation.liveEntries(display)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(entries) {
                    MessageView(entry: $0, tools: tools)
                }
            }
        }
    }
}

struct ShellRow: View {
    let conversation: Conversation
    let stop: () -> Void

    var body: some View {
        if let shell = conversation.shell {
            ShellView(command: shell.command, output: shell.output, exitCode: nil, running: true, stop: stop)
        }
    }
}

struct Tools: Equatable {
    let results: [String: Message]
    let running: Set<String>
}

struct MessageView: View {
    let entry: Display.Entry
    let tools: Tools

    private var message: Message { entry.message }

    var body: some View {
        switch message.role {
        case .user:
            if let notice = message.notice {
                Label { Text(inlineMarkdown(notice)) } icon: { Image(systemName: "bell") }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .top) { Divider() }
                    .overlay(alignment: .bottom) { Divider() }
            } else if entry.rows.isEmpty {
                sent
            } else {
                reply
            }
        case .assistant:
            reply
        case .compactionSummary:
            VStack(alignment: .leading, spacing: 4) {
                Label("Context compacted", systemImage: "rectangle.compress.vertical")
                    .bold()
                Text(message.summary ?? "")
                    .lineLimit(4)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
        case .bashExecution:
            ShellView(command: message.command ?? "", output: message.output ?? "", exitCode: message.exitCode, running: false)
        case .toolResult, .other:
            EmptyView()
        }
    }

    private var reply: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(entry.rows.indices, id: \.self) {
                switch entry.rows[$0] {
                case let .block(block):
                    BlockView(block: block, tools: tools)
                case .thinking:
                    Label("Thinking", systemImage: "brain")
                        .font(.footnote.bold())
                        .foregroundStyle(.secondary)
                        .symbolEffect(.pulse)
                case let .tools(outcomes, thinking):
                    ToolTally(outcomes: outcomes, thinking: thinking)
                case let .sent(letter):
                    LetterLine(title: "To \(letter.session)", icon: "paperplane")
                case let .received(letter):
                    LetterLine(title: "From \(letter.session)", icon: "tray.and.arrow.down")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if message.stopReason == "error" {
                Label(message.errorMessage ?? "Pi could not reply.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            if message.stopReason == "aborted" {
                Label("Stopped", systemImage: "stop.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var sent: some View {
        let letter = message.letter
        return VStack(alignment: .trailing, spacing: 6) {
            if let letter {
                Label("From \(letter.session)", systemImage: "tray.and.arrow.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(message.images.indices, id: \.self) {
                PictureView(picture: message.images[$0])
            }
            if !message.text.isEmpty {
                Text(inlineMarkdown(letter?.text ?? message.text))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .foregroundStyle(.white)
                    .background(.tint, in: .rect(cornerRadius: 20, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
    }
}

struct ShellView: View {
    let command: String
    let output: String
    let exitCode: Int?
    let running: Bool
    var stop: (() -> Void)?

    private var tail: String {
        output.trimmingCharacters(in: .newlines)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(12)
            .joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if running {
                    ProgressView()
                } else if let exitCode {
                    Image(systemName: exitCode == 0 ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(exitCode == 0 ? .green : .red)
                } else {
                    Image(systemName: "stop.circle")
                        .foregroundStyle(.secondary)
                }
                Text("$ \(command)").bold()
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let exitCode, exitCode != 0 {
                    Text("exit \(exitCode)").foregroundStyle(.red)
                }
                if let stop {
                    Button(action: stop) {
                        Label("Stop", systemImage: "stop.circle.fill")
                            .font(.title)
                            .tapTarget()
                    }
                    .tint(.red)
                    .padding(-10)
                }
            }
            if !tail.isEmpty {
                Text(tail)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote.monospaced())
        .card()
    }
}

struct BlockView: View {
    let block: Block
    let tools: Tools

    var body: some View {
        switch block {
        case let .text(text):
            Markdown(text)
                .markdownTheme(.pigeon)
                .textSelection(.enabled)
        case let .thinking(thinking):
            ThinkingView(text: thinking)
        case let .toolCall(call):
            if let letter = call.letter {
                SentLetter(letter: letter, result: tools.results[call.id], running: tools.running.contains(call.id))
            } else {
                ToolCallView(call: call, result: tools.results[call.id], running: tools.running.contains(call.id))
            }
        case let .image(picture):
            PictureView(picture: picture)
        case .other:
            EmptyView()
        }
    }
}

struct ThinkingView: View {
    let text: String
    @State private var expanded = false

    private static let collapsedCharacters = 1000

    var body: some View {
        Button { expanded.toggle() } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label("Thinking", systemImage: "brain")
                    .font(.footnote.bold())
                Text(expanded ? text : String(text.suffix(Self.collapsedCharacters)))
                    .font(.callout)
                    .lineLimit(expanded ? nil : 3)
                    .truncationMode(.head)
                    .multilineTextAlignment(.leading)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct ToolCallView: View {
    let call: ToolCall
    let result: Message?
    let running: Bool
    @State private var expanded: Bool

    init(call: ToolCall, result: Message?, running: Bool, expanded: Bool = false) {
        self.call = call
        self.result = result
        self.running = running
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        let diff = result.flatMap { call.diff(given: $0) }
        VStack(alignment: .leading, spacing: 6) {
            if !call.arguments.isEmpty || result?.text.isEmpty == false || diff != nil {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        let whole = call.call(besides: diff)
                        if !whole.isEmpty {
                            Text(whole)
                                .textSelection(.enabled)
                        }
                        if let diff {
                            DiffView(diff: diff)
                        } else if let result, !result.text.isEmpty {
                            Text(result.text)
                                .lineLimit(12)
                                .foregroundStyle(result.isError ? .red : .secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                } label: {
                    header
                }
                .tint(.secondary)
            } else {
                header
            }
            if let result {
                ForEach(result.images.indices, id: \.self) {
                    PictureView(picture: result.images[$0])
                }
            }
        }
        .font(.footnote.monospaced())
        .card()
    }

    private var header: some View {
        HStack(spacing: 8) {
            if running {
                ProgressView()
            } else if let result {
                Image(systemName: result.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(result.isError ? .red : .green)
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
            }
            Text(call.name).bold()
            Text(call.detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct DiffView: View {
    let diff: Diff

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(diff.lines) { line in
                Text(line.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Self.background(line.change))
            }
            if diff.more > 0 {
                Text("… \(diff.more) more lines")
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        }
        .textSelection(.enabled)
    }

    private static func background(_ change: Diff.Change) -> Color {
        switch change {
        case .added: .green.opacity(0.2)
        case .removed: .red.opacity(0.2)
        case .kept: .clear
        }
    }
}

struct SentLetter: View {
    let letter: Letter
    let result: Message?
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label("To \(letter.session)", systemImage: "paperplane")
                if running {
                    ProgressView()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(inlineMarkdown(letter.text))
            if let result {
                Text(result.text)
                    .font(.footnote)
                    .foregroundStyle(result.isError ? .red : .secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

struct ActivityView: View {
    let activity: Conversation.Activity

    var body: some View {
        Group {
            switch activity {
            case .compacting:
                Label("Compacting the context…", systemImage: "rectangle.compress.vertical")
            case let .retrying(attempt, attempts, error):
                Label {
                    VStack(alignment: .leading) {
                        Text("Retrying, attempt \(attempt) of \(attempts)")
                        Text(error).font(.caption)
                    }
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .symbolEffect(.pulse)
    }
}

struct Pictures: Equatable {
    let store: Store
    let id: Session.ID

    static func == (lhs: Pictures, rhs: Pictures) -> Bool {
        lhs.store === rhs.store && lhs.id == rhs.id
    }
}

extension EnvironmentValues {
    @Entry var pictures: Pictures? = nil
}

struct PictureView: View {
    let picture: Picture
    @Environment(\.pictures) private var pictures
    @State private var decoded: (reference: String, image: UIImage)?
    @State private var preview: URL?

    private static let images = NSCache<NSString, UIImage>()

    private struct Load: Equatable {
        let reference: String
        let online: Bool
    }

    private var image: UIImage? {
        Self.images.object(forKey: picture.reference as NSString) ?? decoded.flatMap { $0.reference == picture.reference ? $0.image : nil }
    }

    var body: some View {
        let data = pictures?.store.pictures[picture.reference]
        Button {
            preview = data?.imageKind.flatMap { try? pictures?.store.pictureFile(picture.reference, as: $0) }
        } label: {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.quaternary)
                        .frame(width: 240, height: 180)
                        .overlay { ProgressView() }
                }
            }
            .frame(maxWidth: 240, maxHeight: 320)
            .clipShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .quickLookPreview($preview)
        .task(id: Load(reference: picture.reference, online: pictures?.store.link == .online)) {
            guard let pictures else { return }
            await pictures.store.loadPicture(picture.reference, in: pictures.id)
        }
        .task(id: data == nil ? nil : picture.reference) {
            let reference = picture.reference
            guard let data, Self.images.object(forKey: reference as NSString) == nil,
                  let image = await UIImage.downsampled(data, to: 960) else { return }
            Self.images.setObject(image, forKey: reference as NSString)
            decoded = (reference, image)
        }
    }
}

extension Data {
    var imageKind: String? {
        CGImageSourceCreateWithData(self as CFData, nil)
            .flatMap(CGImageSourceGetType)
            .flatMap { UTType($0 as String)?.preferredFilenameExtension }
    }
}

extension UIImage {
    @concurrent static func downsampled(_ data: Data, to pixels: Int) async -> UIImage? {
        UIImage(downsampling: data, to: pixels)
    }

    convenience init?(downsampling data: Data, to pixels: Int) {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { return nil }
        self.init(cgImage: image)
    }
}

struct Queued: View {
    let text: String
    let label: String
    let icon: String
    let display: Display

    private var letter: Letter? { Letter(received: text) }
    private var notice: String? { Message.notice(in: text) }

    var body: some View {
        let level = display.level(ofQueued: text)
        if level != .hidden {
            VStack(alignment: .trailing, spacing: 4) {
                Label(letter.map { "From \($0.session) · \(label)" } ?? notice.map { _ in "From Pigeon · \(label)" } ?? label, systemImage: icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if level == .full {
                    Text(inlineMarkdown(letter?.text ?? notice ?? text))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.tint, style: StrokeStyle(lineWidth: 1, dash: [4])))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        }
    }
}

struct LetterLine: View {
    let title: String
    let icon: String

    var body: some View {
        Label(title, systemImage: icon)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

struct ToolTally: View {
    let outcomes: [Display.Outcome]
    let thinking: Bool

    private func count(_ outcome: Display.Outcome) -> Int {
        outcomes.filter { $0 == outcome }.count
    }

    var body: some View {
        HStack(spacing: 12) {
            if !outcomes.isEmpty {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(.secondary)
            }
            if count(.succeeded) > 0 {
                Label("\(count(.succeeded))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if count(.failed) > 0 {
                Label("\(count(.failed))", systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
            }
            if count(.running) > 0 {
                HStack(spacing: 4) {
                    ProgressView()
                    Text("\(count(.running))")
                }
            }
            if count(.pending) > 0 {
                Label("\(count(.pending))", systemImage: "circle.dashed")
                    .foregroundStyle(.secondary)
            }
            if thinking {
                Label("Thinking", systemImage: "brain")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .symbolEffect(.pulse)
            }
        }
        .font(.footnote.monospaced())
    }
}

func inlineMarkdown(_ text: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
}
#endif
