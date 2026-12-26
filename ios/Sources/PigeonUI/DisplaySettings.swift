#if canImport(UIKit)
import PigeonKit
import SwiftUI

struct DisplaySettings: View {
    @Binding var display: Display
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            level("Thinking", $display.thinking)
            level("Tool calls", $display.tools)
            level("Messages between agents", $display.letters)
        }
        .navigationTitle("Display")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
    }

    private func level(_ title: String, _ selection: Binding<Display.Level>) -> some View {
        Section(title) {
            Picker(title, selection: selection) {
                ForEach(Display.Level.allCases, id: \.self) {
                    Text($0.rawValue.capitalized).tag($0)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}
#endif
