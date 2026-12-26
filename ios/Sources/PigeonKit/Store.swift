import Foundation
import Observation

@MainActor
@Observable
public final class Store {
    public enum Link: Equatable, Sendable {
        case connecting
        case online
        case offline
        case mismatched
    }

    public private(set) var link = Link.connecting
    public private(set) var directories: [Directory] = []
    public private(set) var conversations: [Session.ID: Conversation] = [:]
    public private(set) var statuses: [Session.ID: Status] = [:]
    public private(set) var commands: [Session.ID: [SlashCommand]] = [:]
    public private(set) var pictures: [String: Data] = [:]
    public private(set) var error: String?
    public private(set) var failure: String?

    private static let picturesPerRequest = 8
    private static let retry = Duration.seconds(1)
    private static let longestRetry = Duration.seconds(60)

    private let core: CoreClient
    private let clock: any Clock<Duration>
    private var opened: Set<Session.ID> = []
    private var buffered: [Session.ID: [(record: Record, seq: Int?)]] = [:]
    private var wanted: [Session.ID: [String]] = [:]
    private var listings = 0
    private var changes: [(id: Session.ID, change: (inout Session) -> Void)] = []

    public init(core: CoreClient, clock: any Clock<Duration> = ContinuousClock()) {
        self.core = core
        self.clock = clock
        core.onEvent = { [weak self] event in self?.handle(event) }
    }

    public func run() async {
        await withTaskCancellationHandler {
            var pause = Self.retry
            while !Task.isCancelled {
                var lost = Link.offline
                do {
                    try await core.connect()
                    try await core.greet()
                    directories = try await listDirectories()
                    error = nil
                    failure = nil
                    for id in opened { await open(id) }
                    link = .online
                    for id in opened {
                        Task {
                            await refreshStatus(id)
                            await loadCommands(id)
                        }
                    }
                    failure = await core.untilDisconnected()?.localizedDescription
                } catch {
                    failure = error.localizedDescription
                    if error is ProtocolMismatch { lost = .mismatched }
                    core.disconnect()
                }
                link = lost
                if lost == .offline { pause = Self.retry }
                try? await clock.sleep(for: pause)
                if lost == .mismatched { pause = min(pause * 2, Self.longestRetry) }
            }
        } onCancel: {
            Task { @MainActor in self.core.disconnect() }
        }
    }

    public func session(_ id: Session.ID) -> Session? {
        directories.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    public func runsInTerminal(_ id: Session.ID) -> Bool {
        session(id)?.terminal == true
    }

    public func directories(archived: Bool) -> [Directory] {
        directories.compactMap { directory in
            var filtered = directory
            filtered.sessions = directory.sessions.filter { $0.archived == archived }
            return filtered.sessions.isEmpty ? nil : filtered
        }
    }

    public func loadSessions() async {
        await attempt {
            directories = try await listDirectories()
        }
    }

    @discardableResult
    public func perform(_ action: Session.Action, on id: Session.ID) async -> Bool {
        switch action {
        case .archive: await relist(after: .archive(sessionID: id))
        case .restore: await relist(after: .restore(sessionID: id))
        case .delete: await relist(after: .delete(sessionID: id))
        case .close: await attempt { _ = try await core.request(.close(sessionID: id)) }
        }
    }

    private func relist(after command: Command) async -> Bool {
        await attempt {
            _ = try await core.request(command)
            directories = try await listDirectories()
        }
    }

    public func start(in cwd: String) async -> Session.ID? {
        var started: Session.ID?
        await attempt {
            started = try await core.request(.start(cwd: cwd), as: SessionReply.self).session.id
        }
        return started
    }

    public func open(_ id: Session.ID) async {
        opened.insert(id)
        guard buffered[id] == nil else { return }
        buffered[id] = []
        await attempt {
            let resumed = try await core.request(.resume(sessionID: id), as: SessionReply.self).session
            if resumed.terminal != runsInTerminal(id) {
                directories = try await listDirectories()
            }
            let conversation = try await Conversation(core.request(.history(sessionID: id), as: HistoryReply.self))
            conversation.shell = conversations[id]?.shell
            for (record, seq) in buffered[id] ?? [] { conversation.apply(record, seq: seq) }
            if opened.contains(id) { conversations[id] = conversation }
        }
        buffered[id] = nil
    }

    public func leave(_ id: Session.ID) {
        opened.remove(id)
    }

    @discardableResult
    public func send(
        _ text: String, images: [Data] = [], to id: Session.ID, as delivery: Delivery = .prompt
    ) async -> Bool {
        await attempt {
            let sent = try await core.request(.send(delivery, sessionID: id, text: text, images: images), as: SentReply.self)
            for (reference, data) in zip(sent.images ?? [], images) { pictures[reference] = data }
        }
    }

    public func loadPicture(_ reference: String, in id: Session.ID) async {
        guard pictures[reference] == nil, wanted[id]?.contains(reference) != true else { return }
        if wanted[id] != nil {
            wanted[id]?.append(reference)
            return
        }
        wanted[id] = [reference]
        await Task.yield()
        while let next = wanted[id], !next.isEmpty {
            let batch = next.prefix(Self.picturesPerRequest).filter { pictures[$0] == nil }
            if !batch.isEmpty,
               let loaded = try? await core.request(.images(sessionID: id, images: batch), as: ImagesReply.self) {
                for (reference, picture) in loaded.images { pictures[reference] = picture.data }
            }
            wanted[id]?.removeFirst(min(Self.picturesPerRequest, next.count))
        }
        wanted[id] = nil
    }

    public func pictureFile(_ reference: String, as kind: String) throws -> URL? {
        guard let picture = pictures[reference] else { return nil }
        let file = URL.temporaryDirectory.appending(path: reference).appendingPathExtension(kind)
        try picture.write(to: file, options: .atomic)
        return file
    }

    public func stop(_ id: Session.ID) async {
        await attempt { _ = try await core.request(.abort(sessionID: id)) }
    }

    public func transcribe(_ audio: Data) async throws -> String {
        try await core.request(.transcribe(audio: audio), as: TranscriptReply.self).text
    }

    public func answer(_ dialogID: Dialog.ID, in id: Session.ID, with answer: Answer) async {
        let answered = await attempt { _ = try await core.request(.answer(sessionID: id, dialogID: dialogID, answer)) }
        if !answered { apply(Record(type: "dialog_closed", id: dialogID), to: id) }
    }

    public func refreshStatus(_ id: Session.ID) async {
        async let state = try? await core.request(.state(sessionID: id), as: StateReply.self)
        async let stats = try? await core.request(.stats(sessionID: id), as: StatsReply.self)
        let (read, counted) = await (state, stats)
        guard read != nil || counted != nil else { return }
        var status = statuses[id] ?? Status()
        if let read {
            status.model = read.model
            status.thinkingLevel = read.thinkingLevel
        }
        if let counted {
            status.cost = counted.cost
            status.contextPercent = counted.contextUsage?.percent
        }
        statuses[id] = status
    }

    public func loadModels(_ id: Session.ID) async {
        guard !runsInTerminal(id) else { return }
        let loaded = await attempt {
            async let models = core.request(.models(sessionID: id), as: ModelsReply.self)
            async let levels = core.request(.thinkingLevels(sessionID: id), as: LevelsReply.self)
            statuses[id, default: Status()].models = try await models.models
            statuses[id, default: Status()].levels = try await levels.levels
        }
        if loaded, session(id)?.live == false {
            await loadSessions()
            await loadCommands(id)
        }
    }

    public func setModel(_ model: Model, in id: Session.ID) async {
        await attempt {
            statuses[id, default: Status()].model = try await core.request(.setModel(sessionID: id, model), as: ModelReply.self).model
            statuses[id, default: Status()].levels = try await core.request(.thinkingLevels(sessionID: id), as: LevelsReply.self).levels
        }
    }

    public func setThinkingLevel(_ level: String, in id: Session.ID) async {
        await attempt {
            _ = try await core.request(.setThinkingLevel(sessionID: id, level: level))
            statuses[id, default: Status()].thinkingLevel = level
        }
    }

    public func compact(_ id: Session.ID, instructions: String? = nil) async {
        await attempt { _ = try await core.request(.compact(sessionID: id, instructions: instructions)) }
    }

    public func loadCommands(_ id: Session.ID) async {
        guard commands[id] == nil, !runsInTerminal(id) else { return }
        commands[id] = try? await core.request(.commands(sessionID: id), as: CommandsReply.self).commands
    }

    @discardableResult
    public func bash(_ command: String, in id: Session.ID) async -> Bool {
        guard !runsInTerminal(id) else { return false }
        guard conversations[id]?.shell == nil else {
            error = "A shell command is already running here."
            return false
        }
        conversations[id]?.shell = Shell(command: command)
        var result: BashReply?
        let ran = await attempt { result = try await core.request(.bash(sessionID: id, command: command), as: BashReply.self) }
        conversations[id]?.finishShell(result)
        if ran { await refreshStatus(id) }
        return ran
    }

    public func stopBash(_ id: Session.ID) async {
        await attempt { _ = try await core.request(.abortBash(sessionID: id)) }
    }

    private func handle(_ event: Event) {
        let id = event.sessionId
        switch event.event {
        case "pi":
            guard let record = event.pi else { return }
            apply(record, seq: event.seq, to: id)
            switch record.type {
            case "compaction_end":
                Task {
                    guard opened.contains(id) else { return }
                    await open(id)
                    await refreshStatus(id)
                }
            case "agent_start":
                mark(id) { $0.working = true }
                if session(id)?.live == false, listings == 0 { Task { await loadSessions() } }
            case "agent_settled":
                let now = Date.now
                mark(id) {
                    $0.working = false
                    $0.activeAt = now
                }
                Task {
                    guard opened.contains(id) else { return }
                    await refreshStatus(id)
                    await loadCommands(id)
                }
            case "extension_ui_request":
                if let dialog = record.dialog {
                    let now = Date.now
                    mark(id) {
                        $0.dialogs.insert(dialog.id)
                        $0.activeAt = now
                    }
                }
            case "thinking_level_changed": statuses[id]?.thinkingLevel = record.level
            case "session_info_changed": Task { await loadSessions() }
            default: break
            }
        case "closed":
            apply(Record(type: "closed"), to: id)
            Task { await loadSessions() }
        case "dialog_closed":
            apply(Record(type: "dialog_closed", id: event.dialogId), to: id)
            if let dialog = event.dialogId { mark(id) { $0.dialogs.remove(dialog) } }
        default:
            break
        }
    }

    private func listDirectories() async throws -> [Directory] {
        listings += 1
        let start = changes.count
        defer {
            listings -= 1
            if listings == 0 { changes = [] }
        }
        var listed = try await core.request(.sessions, as: SessionsReply.self).directories
        for (id, change) in changes[start...] { Self.change(id, in: &listed, change) }
        return listed
    }

    private func mark(_ id: Session.ID, _ change: @escaping (inout Session) -> Void) {
        Self.change(id, in: &directories, change)
        if listings > 0 { changes.append((id, change)) }
    }

    private static func change(_ id: Session.ID, in directories: inout [Directory], _ change: (inout Session) -> Void) {
        for directory in directories.indices {
            if let index = directories[directory].sessions.firstIndex(where: { $0.id == id }) {
                change(&directories[directory].sessions[index])
                return
            }
        }
    }

    private func apply(_ record: Record, seq: Int? = nil, to id: Session.ID) {
        if buffered[id] != nil { buffered[id]?.append((record, seq)) }
        else { conversations[id]?.apply(record, seq: seq) }
    }

    @discardableResult
    private func attempt(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
