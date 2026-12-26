#if canImport(UIKit)
@preconcurrency import MarkdownUI
import SwiftUI

extension Color {
    static let pigeon = Color(red: 0.18, green: 0.48, blue: 0.65)
}

extension MarkdownUI.Theme {
    @MainActor static let pigeon = Theme.basic
        .heading1 { configuration in
            configuration.label
                .markdownMargin(top: .rem(0.5), bottom: .rem(0.5))
                .markdownTextStyle {
                    FontWeight(.bold)
                    FontSize(.em(1.3))
                }
        }
        .heading2 { configuration in
            configuration.label
                .markdownMargin(top: .rem(0.5), bottom: .rem(0.5))
                .markdownTextStyle {
                    FontWeight(.bold)
                    FontSize(.em(1.18))
                }
        }
        .heading3 { configuration in
            configuration.label
                .markdownMargin(top: .rem(0.5), bottom: .rem(0.5))
                .markdownTextStyle {
                    FontWeight(.bold)
                }
        }
        .paragraph { configuration in
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .markdownMargin(top: .zero, bottom: .rem(0.5))
        }
        .blockquote { configuration in
            configuration.label
                .markdownTextStyle {
                    ForegroundColor(.secondary)
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.gray.opacity(0.5))
                        .frame(width: 3)
                }
        }
        .codeBlock { configuration in
            ScrollView(.horizontal) {
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .markdownTextStyle {
                        FontFamilyVariant(.monospaced)
                        FontSize(.em(0.94))
                    }
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 10))
            .markdownMargin(top: .zero, bottom: .rem(0.5))
        }
}

extension View {
    func card() -> some View {
        padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
    }

    func tapTarget() -> some View {
        labelStyle(.iconOnly)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
    }
}

struct NameMark: View {
    let size: CGFloat

    var body: some View {
        VStack(spacing: 12) {
            if let icon = UIImage(named: "AppIcon", in: .module, with: nil) {
                Image(uiImage: icon)
                    .resizable()
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
                    .accessibilityHidden(true)
            }
            Text("Pigeon")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
