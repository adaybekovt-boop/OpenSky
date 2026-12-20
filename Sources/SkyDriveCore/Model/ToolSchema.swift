import Foundation

/// Tool schemas differ in what a host accepts; this adapts one schema to a provider.
public enum ToolSchema {
    /// The same schema without `additionalProperties` anywhere (Gemini's validator answers 400 to it).
    public static func withoutAdditionalProperties(_ schema: JSONValue) -> JSONValue {
        switch schema {
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, v) in o where k != "additionalProperties" { out[k] = withoutAdditionalProperties(v) }
            return .object(out)
        case .array(let a):
            return .array(a.map(withoutAdditionalProperties))
        default:
            return schema
        }
    }

    public static func adapt(_ schema: JSONValue, for caps: ProviderCapabilities) -> JSONValue {
        caps.allowsAdditionalProperties ? schema : withoutAdditionalProperties(schema)
    }
}
