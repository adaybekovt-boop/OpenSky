import CoreGraphics
import Foundation

public struct SnapshotElement: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { ref }
    public let ref: Int
    public let axRole: String
    public let russianRole: String
    public let title: String
    public let states: [String]
    public let frame: CGRect?

    public init(
        ref: Int,
        axRole: String,
        russianRole: String,
        title: String,
        states: [String] = [],
        frame: CGRect? = nil
    ) {
        self.ref = ref
        self.axRole = axRole
        self.russianRole = russianRole
        self.title = title
        self.states = states
        self.frame = frame
    }

    public var formattedLine: String {
        let stateSuffix = states.isEmpty ? "" : " " + states.map { "[\($0)]" }.joined(separator: " ")
        return "@\(ref) \(russianRole) «\(title)»\(stateSuffix)"
    }
}

public struct WindowSnapshot: Codable, Sendable, Equatable {
    public let appName: String
    public let bundleID: String?
    public let windowTitle: String
    public let elements: [SnapshotElement]
    public let durationMs: Double
    public let visitedNodeCount: Int
    public let truncated: Bool
    public let engineName: String
    public let enhancedFlagToggled: String?

    public init(
        appName: String,
        bundleID: String?,
        windowTitle: String,
        elements: [SnapshotElement],
        durationMs: Double,
        visitedNodeCount: Int,
        truncated: Bool,
        engineName: String,
        enhancedFlagToggled: String? = nil
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.elements = elements
        self.durationMs = durationMs
        self.visitedNodeCount = visitedNodeCount
        self.truncated = truncated
        self.engineName = engineName
        self.enhancedFlagToggled = enhancedFlagToggled
    }

    public var formattedText: String {
        let header: String
        if windowTitle.isEmpty || windowTitle == appName {
            header = "Окно: \(appName)"
        } else {
            header = "Окно: \(appName), \(windowTitle)"
        }
        let body = elements.map(\.formattedLine)
        return ([header] + body).joined(separator: "\n")
    }
}

public struct ClickedElementInfo: Codable, Sendable, Equatable {
    public let ref: Int
    public let russianRole: String
    public let title: String
    public let actionUsed: String
    public let durationMs: Double

    public init(ref: Int, russianRole: String, title: String, actionUsed: String, durationMs: Double) {
        self.ref = ref
        self.russianRole = russianRole
        self.title = title
        self.actionUsed = actionUsed
        self.durationMs = durationMs
    }
}

/// Common interface behind which SwiftAXSnapshotEngine and future Rust engines (agent-desktop / AXTerminator) sit.
public protocol WindowSnapshotEngine: Sendable {
    var engineName: String { get }
    func isAccessibilityTrusted() -> Bool
    func captureActiveWindow(maxElements: Int) throws -> WindowSnapshot
    func captureApplication(pid: pid_t, appName: String, bundleID: String?, maxElements: Int) throws -> WindowSnapshot
    func click(ref: Int) throws -> ClickedElementInfo
    func clickByName(_ query: String, preferredRole: String?) throws -> ClickedElementInfo
    func latestSnapshot() -> WindowSnapshot?
    /// A read made while the user is still speaking: it must not replace the snapshot that refs, clicks and the
    /// risk check on button labels use. It is kept aside under an id until the final command adopts it.
    func stageActiveWindow(maxElements: Int) throws -> StagedSnapshot
    /// Publishes a staged read as the live snapshot, only if it is still of the same app, window and title.
    /// nil ⇒ the window changed (or the read is gone): read it again.
    func adoptStaged(_ id: UUID) -> WindowSnapshot?
    /// Puts the keyboard focus into element `ref` (a text field); engines that cannot, press it instead.
    func focus(ref: Int) throws -> ClickedElementInfo
}

public struct StagedSnapshot: Sendable {
    public let id: UUID
    public let snapshot: WindowSnapshot
    public init(id: UUID = UUID(), snapshot: WindowSnapshot) { self.id = id; self.snapshot = snapshot }
}

public extension WindowSnapshotEngine {
    /// Engines without a separate live table (test mocks) simply read; adopting returns what they read.
    func stageActiveWindow(maxElements: Int) throws -> StagedSnapshot { StagedSnapshot(snapshot: try captureActiveWindow(maxElements: maxElements)) }
    func adoptStaged(_ id: UUID) -> WindowSnapshot? { latestSnapshot() }
    func focus(ref: Int) throws -> ClickedElementInfo { try click(ref: ref) }
}

public enum AXRoleMapper {
    public static func russianRole(for axRole: String, subrole: String? = nil) -> String {
        if let subrole {
            switch subrole {
            case "AXSearchField": return "поле поиска"
            case "AXSecureTextField": return "поле пароля"
            case "AXCloseButton": return "кнопка закрытия"
            case "AXMinimizeButton": return "кнопка сворачивания"
            case "AXFullScreenButton", "AXZoomButton": return "кнопка масштаба"
            case "AXTabButton": return "вкладка"
            default: break
            }
        }
        switch axRole {
        case "AXButton": return "кнопка"
        case "AXLink": return "ссылка"
        case "AXTextField", "AXTextArea", "AXComboBox": return "поле"
        case "AXCheckBox": return "флажок"
        case "AXRadioButton": return "переключатель"
        case "AXTab", "AXTabGroup": return "вкладка"
        case "AXPopUpButton", "AXMenuButton": return "список"
        case "AXMenuItem", "AXMenuBarItem": return "пункт меню"
        case "AXSlider": return "ползунок"
        case "AXDisclosureTriangle": return "раскрытие"
        case "AXSegmentedControl": return "переключатель"
        case "AXStaticText": return "текст"
        case "AXHeading": return "заголовок"
        case "AXRow", "AXCell": return "строка"
        case "AXOutline": return "дерево"
        case "AXImage": return "картинка"
        case "AXToolbar": return "панель"
        default:
            return axRole.hasPrefix("AX") ? String(axRole.dropFirst(2)).lowercased() : axRole.lowercased()
        }
    }

    public static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXLink",
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXCheckBox",
        "AXRadioButton",
        "AXTab",
        "AXPopUpButton",
        "AXMenuButton",
        "AXMenuItem",
        "AXMenuBarItem",
        "AXSlider",
        "AXDisclosureTriangle",
        "AXIncrementor",
        "AXColorWell",
        "AXSwitch",
        "AXSearchField",
    ]

    public static let textInputRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXSecureTextField",
    ]
}
