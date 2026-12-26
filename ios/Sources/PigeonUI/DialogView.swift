#if canImport(UIKit)
import PigeonKit
import SwiftUI

struct DialogView: View {
    let dialog: Dialog
    let online: Bool
    let answer: (Answer) async -> Void

    @State private var text: String
    @State private var answering = false

    init(dialog: Dialog, online: Bool, answer: @escaping (Answer) async -> Void) {
        self.dialog = dialog
        self.online = online
        self.answer = answer
        _text = State(initialValue: dialog.prefill ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label {
                    Text(dialog.title).bold()
                } icon: {
                    Image(systemName: "questionmark.bubble.fill").foregroundStyle(.tint)
                }
                Spacer()
                Button { reply(.cancelled) } label: {
                    Label("Cancel", systemImage: "xmark.circle.fill")
                        .font(.title)
                        .tapTarget()
                }
                .tint(.gray)
                .padding(-10)
            }
            if let message = dialog.message {
                Text(message)
                    .foregroundStyle(.secondary)
            }
            choices
                .controlSize(.large)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.tint, lineWidth: 1))
        .disabled(answering || !online)
    }

    @ViewBuilder
    private var choices: some View {
        switch dialog.kind {
        case .select:
            ForEach(dialog.options ?? [], id: \.self) { option in
                Button { reply(.value(option)) } label: {
                    Text(option).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        case .confirm:
            HStack {
                Button { reply(.confirmed(false)) } label: {
                    Text("No").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { reply(.confirmed(true)) } label: {
                    Text("Yes").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        case .input:
            TextField(dialog.placeholder ?? "", text: $text)
                .textFieldStyle(.roundedBorder)
            submit
        case .editor:
            TextField(dialog.placeholder ?? "", text: $text, axis: .vertical)
                .lineLimit(3 ... 12)
                .font(.callout.monospaced())
                .textFieldStyle(.roundedBorder)
            submit
        }
    }

    private var submit: some View {
        Button { reply(.value(text)) } label: {
            Text("Send").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }

    private func reply(_ choice: Answer) {
        answering = true
        Task {
            await answer(choice)
            answering = false
        }
    }
}
#endif
