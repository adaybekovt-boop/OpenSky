import Foundation

/// Non-overridable engine-side risk table (SPEC.md: «риск решает движок, а не модель»).
public struct RiskPolicy: Sendable {
    public init() {}

    public func classify(_ action: StepAction) -> RiskClass {
        switch action {
        case .blockedAction:
            return .forbidden
        case .confirmableAction:
            return .requiresConfirmation
        case .openApp, .hideApp, .openURL, .captureWindowSnapshot, .clickElementRef, .clickElementByName:
            return .reversible
        case .op(let call):
            return RiskTable.classify(call)
        case .runScript(let template):
            switch template {
            case .finderOpenFolder, .finderNewWindow, .finderFrontFolderPath,
                 .finderStartupDiskName, .getFrontmostAppName, .getSystemVolume:
                return .reversible
            case .custom(let source, _):
                let lower = source.lowercased()
                if lower.contains("empty trash") || lower.contains("delete ") || lower.contains("rm -") {
                    return .forbidden
                }
                if lower.contains("send ") || lower.contains("quit") {
                    return .requiresConfirmation
                }
                return .reversible
            }
        }
    }
}
