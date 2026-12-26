#if canImport(UIKit)
import PigeonKit
import SwiftUI

struct StatusBar: View {
    let status: Status?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Group {
                if let status {
                    read(status)
                } else {
                    Label("Asleep · tap to wake", systemImage: "moon.zzz.fill")
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .tint(.gray)
        .padding(.vertical, -14)
    }

    private func read(_ status: Status) -> some View {
        HStack(spacing: 12) {
            if let model = status.model {
                Label(model.title, systemImage: "cpu")
                    .lineLimit(1)
            }
            if let level = status.thinkingLevel {
                Label(level, systemImage: "brain")
            }
            Spacer()
            if let fill = status.contextFill {
                Label(fill, systemImage: "gauge.with.dots.needle.33percent")
            }
            if let spent = status.spent {
                Text(spent)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity)
    }
}

struct SessionControls: View {
    let store: Store
    let id: Session.ID

    @State private var instructions = ""
    @Environment(\.dismiss) private var dismiss

    private var status: Status { store.statuses[id] ?? Status() }

    var body: some View {
        Form {
            if store.runsInTerminal(id) {
                Section {
                    Text("This session runs in a terminal. Change its model, thinking level and compaction there.")
                }
            } else {
                controls
            }
        }
        .navigationTitle("Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .task {
            await store.loadModels(id)
            await store.refreshStatus(id)
        }
    }

    @ViewBuilder
    private var controls: some View {
        Section("Model") {
            Picker("Model", selection: Binding(get: { status.model }, set: { model in
                if let model { Task { await store.setModel(model, in: id) } }
            })) {
                ForEach(status.models, id: \.self) { model in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.title)
                        Text("\(model.provider) · \(model.id)")
                            .font(.caption)
                            .foregroundStyle(Color.gray)
                    }
                    .tag(Optional(model))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Section("Thinking") {
            Picker("Thinking", selection: Binding(get: { status.thinkingLevel }, set: { level in
                if let level { Task { await store.setThinkingLevel(level, in: id) } }
            })) {
                ForEach(status.levels, id: \.self) { level in
                    Text(level).tag(Optional(level))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        Section("Session") {
            if let percent = status.contextPercent {
                LabeledContent("Context", value: status.contextFill ?? "")
                ProgressView(value: min(percent, 100), total: 100)
            }
            if let spent = status.spent {
                LabeledContent("Cost", value: spent)
            }
            TextField("What the summary should keep (optional)", text: $instructions, axis: .vertical)
            Button("Compact Now", systemImage: "rectangle.compress.vertical") {
                Task { await store.compact(id, instructions: instructions.isEmpty ? nil : instructions) }
            }
        }
    }
}
#endif
