import Foundation

public enum PlanSource: String, Codable, Sendable, Equatable {
    case reflex
    case memory
    case model
}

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
    /// Generic operation from the op catalog (library commands, model tools).
    case op(OpCall)

    public var tier: HandTier {
        switch self {
        case .op(let call):
            if ["telegram.send", "telegram.draft", "ax.play_result", "ax.observe"].contains(call.name) { return .accessibility }
            return OpRegistry.standard.tier(of: call)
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
    // Runtime-only, never serialised or restored from command data or tool arguments.
    var observation: ObservedWindow?
    /// The prior step must have focused this field in the same window.
    var needsFocusFrom: String?
    /// The mapper will target this app's active window immediately after activation.
    var bindsNextTarget = false
    var observesAfterTurn = false
    var searchGoal: PlaybackGoal?
    var playbackTarget: PlaybackTarget?
    var message: TelegramIntent?
    var translation: PageTranslation?
    // Only a trusted mapper can attach the resolved steps. Tool arguments never grant consent.
    var consentSteps: [PlanStep] = []
    /// Exact library entry expanded by the mapper. Never infer it from the
    /// resulting operation (several entries can use the same one).
    package internal(set) var invokedCommandID: String?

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
    /// Library command id (nil for legacy hard-coded routes).
    public let commandID: String?
    /// Reply template resolved with slot values, shown in the panel after success.
    public let say: String?
    /// Risk declared by the data; the engine's table may only raise it.
    public let declaredRisk: RiskClass?
    /// Where the plan came from.
    public let source: PlanSource

    public init(
        inputText: String, routeName: String, confidence: Double, steps: [PlanStep],
        commandID: String? = nil, say: String? = nil, declaredRisk: RiskClass? = nil, source: PlanSource = .reflex
    ) {
        self.inputText = inputText
        self.routeName = routeName
        self.confidence = confidence
        self.steps = steps
        self.commandID = commandID
        self.say = say
        self.declaredRisk = declaredRisk
        self.source = source
    }

    public var primaryTier: Int? {
        steps.first?.action.tier.rawValue
    }
}
