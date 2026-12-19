import Foundation

public enum RiskClass: String, Codable, Sendable, Equatable {
    case reversible
    case requiresConfirmation = "requires_confirmation"
    case forbidden
}

public enum StepAction: Sendable, Equatable {
    case openApp(AppEntry)
    case hideApp(AppEntry)
    case openURL(URL, inApp: AppEntry?)
    case runScript(ScriptTemplate)
    case captureWindowSnapshot(maxElements: Int)
    case clickElementRef(Int)
    case clickElementByName(String, preferredRole: String?)
    case blockedAction(reason: String)
    case confirmableAction(summary: String)

    public var tier: HandTier {
        switch self {
        case .openApp, .hideApp, .openURL:
            return .urlAndWorkspace
        case .runScript:
            return .appScript
        case .captureWindowSnapshot, .clickElementRef, .clickElementByName:
            return .accessibility
        case .blockedAction, .confirmableAction:
            return .urlAndWorkspace
        }
    }
}

public struct PlanStep: Sendable, Identifiable, Equatable {
    public let id: String
    public let action: StepAction
    public let dependsOn: [String]
    public let description: String

    public init(
        id: String = UUID().uuidString,
        action: StepAction,
        dependsOn: [String] = [],
        description: String
    ) {
        self.id = id
        self.action = action
        self.dependsOn = dependsOn
        self.description = description
    }
}

public struct ExecutionPlan: Sendable, Equatable {
    public let inputText: String
    public let routeName: String
    public let confidence: Double
    public let steps: [PlanStep]

    public init(inputText: String, routeName: String, confidence: Double, steps: [PlanStep]) {
        self.inputText = inputText
        self.routeName = routeName
        self.confidence = confidence
        self.steps = steps
    }

    public var primaryTier: Int? {
        steps.first?.action.tier.rawValue
    }
}
