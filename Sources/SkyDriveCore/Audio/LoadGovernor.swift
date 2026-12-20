import Foundation
import IOKit.ps

/// How much work the voice stack may do right now. Heat, battery and Low Power Mode lower it; the user never has to ask.
public struct LoadGovernor: Sendable, Equatable {
    public enum Level: Int, Sendable, Comparable {
        case full, light, minimal
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    public let level: Level

    public init(thermal: ProcessInfo.ThermalState, lowPower: Bool, onBattery: Bool) {
        switch thermal {
        case .serious, .critical: level = .minimal
        case .fair: level = lowPower ? .minimal : .light
        default: level = lowPower ? .minimal : (onBattery ? .light : .full)
        }
    }

    public static func now() -> LoadGovernor {
        LoadGovernor(thermal: ProcessInfo.processInfo.thermalState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, onBattery: isOnBattery())
    }

    /// Pause between live re-reads of the phrase while it is being spoken; nil ⇒ no live text, only the final read.
    public var interimIntervalMs: Double? {
        switch level {
        case .full: return 300
        case .light: return 600
        case .minimal: return nil
        }
    }

    /// Speech that must be buffered before the first live re-read.
    public var minInterimAudioMs: Double {
        switch level {
        case .full: return 700
        case .light: return 1000
        case .minimal: return .infinity
        }
    }

    /// How long the microphone engine stays running after the last use. The first press after that starts it cold.
    public var micHoldSeconds: TimeInterval {
        switch level {
        case .full: return 120
        case .light: return 45
        case .minimal: return 15
        }
    }

    public static func isOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }
}

/// «Микрофон»: «always» keeps the engine running (fastest start, the microphone indicator stays on); «auto» lets it rest.
public enum MicWarmPolicy: String, Sendable, CaseIterable {
    case auto, always

    public static var stored: MicWarmPolicy {
        MicWarmPolicy(rawValue: UserDefaults.standard.string(forKey: "skydrive.micWarm") ?? "") ?? .auto
    }
}
