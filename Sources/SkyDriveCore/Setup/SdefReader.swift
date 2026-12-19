import Foundation

/// What an app's scripting dictionary (.sdef) says it can do. Read straight from the bundle: the `sdef` tool needs Xcode.
public struct SdefSummary: Sendable, Equatable, Codable {
    public struct SdefClass: Sendable, Equatable, Codable {
        public var name: String
        public var plural: String?
        public var inherits: String?
    }
    public var file: String
    public var suites: [String] = []
    public var classes: [SdefClass] = []
    public var commands: [String] = []
    public var includesCocoaStandard = false

    public func hasClass(_ n: String) -> Bool { classes.contains { $0.name == n } }
    /// `make` is in the app's own suite or comes with the standard suite.
    public var canMake: Bool { commands.contains("make") || includesCocoaStandard }
}

public enum SdefReader {
    /// Location of the app's dictionary: `OSAScriptingDefinition` from Info.plist, resolved inside Resources.
    public static func sdefURL(forApp appURL: URL) -> URL? {
        let info = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: info),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var name = plist["OSAScriptingDefinition"] as? String, !name.isEmpty else { return nil }
        if !name.hasSuffix(".sdef") { name += ".sdef" }
        let url = appURL.appendingPathComponent("Contents/Resources/\(name)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public static func parse(fileURL: URL) -> SdefSummary? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return parse(data: data, file: fileURL.path)
    }

    public static func parse(data: Data, file: String = "") -> SdefSummary? {
        let delegate = Delegate(file: file)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() || !delegate.summary.classes.isEmpty || !delegate.summary.commands.isEmpty else { return nil }
        return delegate.summary
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var summary: SdefSummary
        init(file: String) { summary = SdefSummary(file: file) }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes a: [String: String] = [:]) {
            switch name {
            case "suite": if let n = a["name"] { summary.suites.append(n) }
            case "class": if let n = a["name"] { summary.classes.append(.init(name: n, plural: a["plural"], inherits: a["inherits"])) }
            case "command": if let n = a["name"] { summary.commands.append(n) }
            case "xi:include", "include":
                if (a["href"] ?? "").contains("CocoaStandard") { summary.includesCocoaStandard = true }
            default: break
            }
        }
    }
}
