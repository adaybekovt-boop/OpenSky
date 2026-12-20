import Foundation

/// The SHA-256 a release publishes for its zip: an asset digest from GitHub («sha256:…»), a `<zip>.sha256` /
/// `SHA256SUMS` file, or a line in the release notes. Only a well-formed 64-hex value counts.
public enum ReleaseChecksum {
    static func isHex64(_ s: Substring) -> Bool {
        s.count == 64 && s.allSatisfy { $0.isHexDigit }
    }

    /// `sha256:abcd…` (GitHub's asset `digest`) or a bare hex value.
    public static func fromDigest(_ digest: String?) -> String? {
        guard var d = digest?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return nil }
        if d.lowercased().hasPrefix("sha256:") { d = String(d.dropFirst(7)) }
        return isHex64(Substring(d)) ? d.lowercased() : nil
    }

    /// The hash for `asset` in a checksum text: `hex  name`, `hex *name`, `SHA256 (name) = hex`, or a file with a
    /// single bare hash. A line for another file never counts.
    public static func find(for asset: String, in text: String) -> String? {
        var bare: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("SHA256 ("), let close = line.range(of: ") = ") {
                let name = line[line.index(line.startIndex, offsetBy: 8)..<close.lowerBound]
                let hex = line[close.upperBound...].trimmingCharacters(in: .whitespaces)
                if name == asset, isHex64(Substring(hex)) { return hex.lowercased() }
                continue
            }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            let hexCandidate = first.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            guard isHex64(Substring(hexCandidate)) else {
                // Release notes: «SkyDrive-1.0.zip — sha256 abcd…» in any order.
                if line.contains(asset), let h = parts.map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: "`:,;()")) }).first(where: { isHex64(Substring($0)) }) {
                    return h.lowercased()
                }
                continue
            }
            if parts.count == 1 { bare.append(hexCandidate.lowercased()); continue }
            let name = parts.dropFirst().joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "*` "))
            if name == asset || name.hasSuffix("/" + asset) { return hexCandidate.lowercased() }
        }
        return bare.count == 1 ? bare[0] : nil
    }
}
