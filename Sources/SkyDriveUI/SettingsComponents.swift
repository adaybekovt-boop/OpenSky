import AppKit
import SwiftUI

/// Shared controls for the settings window: warm white first, the same roles stay legible on a dark Mac.
/// Keep AppKit switches, pickers and text fields for keyboard interaction and VoiceOver.
enum SettingsInk {
    typealias RGB = (CGFloat, CGFloat, CGFloat)

    static let canvas = color((0.992, 0.988, 0.980), (0.110, 0.108, 0.104))
    static let sidebar = color((0.961, 0.953, 0.938), (0.145, 0.141, 0.134))
    static let card = color((1, 1, 1), (0.152, 0.149, 0.143))
    static let text = color((0.115, 0.110, 0.102), (0.925, 0.918, 0.902))
    static let muted = color((0.400, 0.388, 0.368), (0.665, 0.652, 0.628))
    static let border = color((0.898, 0.886, 0.866), (0.262, 0.256, 0.244))
    static let selected = color((0.912, 0.898, 0.874), (0.232, 0.226, 0.214))
    /// The one accent: switches, links, the selected page.
    static let accent = color((0.160, 0.360, 0.680), (0.540, 0.690, 0.960))
    static let good = color((0.090, 0.450, 0.300), (0.450, 0.800, 0.600))

    static func nsColor(_ light: RGB, _ dark: RGB) -> NSColor {
        NSColor(name: nil) { appearance in
            let v = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: v.0, green: v.1, blue: v.2, alpha: 1)
        }
    }

    private static func color(_ light: RGB, _ dark: RGB) -> Color { Color(nsColor: nsColor(light, dark)) }
}

struct SettingsNavigationRow: View {
    let tab: SettingsTab
    let selected: Bool
    let action: () -> Void
    private final class Hover: ObservableObject { @Published var active = false }
    @StateObject private var hover = Hover()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(selected ? SettingsInk.accent : SettingsInk.muted)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(tab.title)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .foregroundStyle(SettingsInk.text)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(selected ? SettingsInk.selected : hover.active ? SettingsInk.selected.opacity(0.5) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
                .background(SettingsInk.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                    .fixedSize(horizontal: false, vertical: true)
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
            .foregroundStyle(primary ? SettingsInk.canvas : SettingsInk.text)
            .padding(.horizontal, 12)
            .frame(minHeight: 28)
            .background(primary ? SettingsInk.text : SettingsInk.card,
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

