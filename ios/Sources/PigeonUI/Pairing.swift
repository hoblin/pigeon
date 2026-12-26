#if canImport(UIKit)
import PigeonKit
import SwiftUI

struct PairingSteps: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            step("On your computer, run `/pigeon` in pi, or `pigeond pair` in a terminal.", icon: "apple.terminal")
            step("Point the iPhone's Camera at the code it shows.", icon: "qrcode.viewfinder")
            step("Tap **Open in Pigeon**.", icon: "hand.tap")
        }
    }

    private func step(_ text: LocalizedStringKey, icon: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: icon).foregroundStyle(.tint)
        }
    }
}

struct Welcome: View {
    let pair: (Computer) -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private var content: some View {
        VStack(spacing: 36) {
            Spacer()
            VStack(spacing: 8) {
                NameMark(size: 96)
                Text("Pi in your pocket.")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 16) {
                Text("Pair with your computer")
                    .font(.title3.bold())
                PairingSteps()
            }
            .padding(20)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
            Spacer()
            NavigationLink { AddressForm(connect: pair) } label: {
                Text("Enter an address instead")
                    .font(.footnote)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
        }
        .padding()
    }
}

struct ComputerList: View {
    @Binding var pairings: Pairings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(pairings.computers) { computer in
                    Button {
                        pairings.select(computer)
                        dismiss()
                    } label: {
                        LabeledContent {
                            if computer == pairings.current { Image(systemName: "checkmark") }
                        } label: {
                            Text(computer.name)
                            Text(computer.address)
                        }
                    }
                    .tint(.primary)
                    .swipeActions {
                        Button("Forget", role: .destructive) { pairings.forget(computer) }
                    }
                }
            } footer: {
                PairingSteps()
            }
            NavigationLink("Enter an address") {
                AddressForm { computer in
                    pairings.pair(computer)
                    dismiss()
                }
            }
            .font(.footnote)
        }
        .navigationTitle("Computers")
    }
}
#endif
