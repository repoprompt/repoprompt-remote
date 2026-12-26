import SwiftUI
import UIKit

enum RemoteAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "remoteAppearance"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

struct RemoteWindowAppearance: UIViewRepresentable {
    @AppStorage(RemoteAppearance.storageKey) private var appearance = RemoteAppearance.system

    func makeUIView(context: Context) -> WindowAppearanceView {
        let view = WindowAppearanceView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: WindowAppearanceView, context: Context) {
        view.interfaceStyle = appearance.interfaceStyle
    }

    final class WindowAppearanceView: UIView {
        var interfaceStyle: UIUserInterfaceStyle = .unspecified {
            didSet { applyAppearance() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyAppearance()
        }

        private func applyAppearance() {
            // Apply at the window so an already presented sheet updates with the chat.
            guard let window, window.overrideUserInterfaceStyle != interfaceStyle else { return }
            window.overrideUserInterfaceStyle = interfaceStyle
        }
    }
}

extension View {
    func remoteInputPrompt(_ title: LocalizedStringKey, isEmpty: Bool, leadingPadding: CGFloat = 0) -> some View {
        overlay(alignment: .leading) {
            if isEmpty {
                Text(title)
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .lineLimit(1)
                    .padding(.leading, leadingPadding)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(Text(title))
    }
}

extension Color {
    static let remoteWarmOrange = Color(uiColor: .remoteAdaptive(light: 0xA1420D, dark: 0xFF9A57))
    static let remoteOrangeFill = Color(red: 1, green: 0.60, blue: 0.34)
    static let remoteWarning = Color(uiColor: .remoteAdaptive(light: 0xB85C00, dark: 0xFFCC4D))
    static let remoteFailure = Color(uiColor: .remoteAdaptive(light: 0xA82524, dark: 0xFF7776))
    static let remoteSuccess = Color(uiColor: .remoteAdaptive(light: 0x176838, dark: 0x72D997))
    static let remoteChatBackground = Color(uiColor: .systemBackground)
    static let remoteUserBubble = Color(uiColor: .remoteAdaptive(light: 0xDCEEFF, dark: 0x234761))
}

extension UIColor {
    static let remoteLink = UIColor.remoteAdaptive(light: 0x004B98, dark: 0x9BD3FF)

    fileprivate static func remoteAdaptive(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}

struct RemoteErrorBanner: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.remoteFailure)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 4, y: 2)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

private struct ConditionalCommandFShortcut: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.keyboardShortcut("f", modifiers: .command)
        } else {
            content
        }
    }
}

/// A shared search field keeps text, icons and hit areas consistent in narrow panes.
struct RemoteSearchField: View {
    let title: String
    @Binding var text: String
    let focus: FocusState<Bool>.Binding
    var singleMatch = false
    var registerKeyboardShortcut = true
    var onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                Button { focus.wrappedValue = true } label: {
                    Image(systemName: "magnifyingglass")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Focus \(title.lowercased())")
                .modifier(ConditionalCommandFShortcut(isEnabled: registerKeyboardShortcut))

                TextField(title, text: $text)
                    .focused(focus)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(singleMatch ? .go : .search)
                    .onSubmit(onSubmit)
                    .accessibilityLabel(title)
                    .foregroundStyle(.primary)
                    .frame(minHeight: 44)

                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .buttonStyle(.plain)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

            if focus.wrappedValue {
                Button("Cancel") {
                    text = ""
                    focus.wrappedValue = false
                }
                .buttonStyle(.plain)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.remoteWarmOrange)
                .padding(.horizontal, 6)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityLabel("Cancel search")
            }
        }
    }
}

extension View {
    func remoteCompactList() -> some View {
        self.font(.footnote)
            .controlSize(.small)
            .environment(\.defaultMinListRowHeight, 44)
            .environment(\.defaultMinListHeaderHeight, 20)
            .listSectionSpacing(6)
            .contentMargins(.vertical, 4, for: .scrollContent)
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct RemoteCompactList<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        List {
            content()
                .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
                .listRowSeparator(.hidden)
                .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .remoteCompactList()
    }
}
