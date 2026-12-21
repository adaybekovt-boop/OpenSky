import SwiftUI

/// Shared controls for the white settings window. Keep AppKit switches, pickers
/// and text fields for keyboard interaction and VoiceOver.
enum SettingsInk {
    static let text = Color(white: 0.115)
    static let muted = Color(white: 0.395)
    static let border = Color(white: 0.895)
    static let sidebar = Color(white: 0.968)
    static let selected = Color(white: 0.902)
}

struct SettingsNavigationRow: View {
    let tab: SettingsTab
    let selected: Bool
    let action: () -> Void
    private final class Hover: ObservableObject { @Published var active = false }
    @StateObject private var hover = Hover()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 15, weight: .regular))
                    .frame(width: 19)
                    .accessibilityHidden(true)
                Text(tab.title)
                    .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                Spacer(minLength: 0)
            }
            .foregroundStyle(SettingsInk.text)
            .padding(.horizontal, 12)
            .frame(height: 37)
            .background(selected ? SettingsInk.selected : hover.active ? Color.black.opacity(0.04) : .clear,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.active = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SettingsBlock<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 17)
                .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(SettingsInk.border, lineWidth: 1).allowsHitTesting(false))
        }
    }
}

struct SettingsLine<Control: View>: View {
    let title: String
    let detail: String?
    let control: Control

    init(_ title: String, _ detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13.5, weight: .medium))
                if let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsInk.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(1)
                }
            }
            Spacer(minLength: 0)
            control.fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 14)
        .frame(minHeight: 54)
        .accessibilityElement(children: .contain)
    }
}

struct SettingsSwitch: View {
    let title: String
    let detail: String
    @Binding var value: Bool

    init(_ title: String, _ detail: String, _ value: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._value = value
    }

    var body: some View {
        SettingsLine(title, detail) {
            Toggle(title, isOn: $value)
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityHint(detail)
        }
    }
}

/// A compact, high-contrast button that stays legible in an inactive window.
struct SettingsActionStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(primary ? Color.white : SettingsInk.text)
            .padding(.horizontal, 12)
            .frame(minHeight: 28)
            .background(primary ? SettingsInk.text : Color.white,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(primary ? Color.clear : SettingsInk.border))
            .opacity(enabled ? (configuration.isPressed ? 0.63 : 1) : 0.45)
            .contentShape(Rectangle())
    }
}

struct SettingsKey: View {
    let value: String
    init(_ value: String) { self.value = value }

    var body: some View {
        Text(value)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(SettingsInk.text)
            .padding(.horizontal, 9)
            .frame(minWidth: 24, minHeight: 25)
            .background(SettingsInk.sidebar, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(SettingsInk.border))
    }
}

