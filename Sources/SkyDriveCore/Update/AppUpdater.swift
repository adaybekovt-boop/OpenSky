import CryptoKit
import Foundation
import Security

/// Updates from GitHub Releases. A new build is installed only if it is signed by the same identity as the
/// running one (its designated requirement): a file swapped on the way, or a build from anyone else, is refused.
/// Same signature also keeps every macOS permission after the update.
public enum AppUpdater {
    public static let repository = "adaybekovt-boop/SKYNT"
    static let assetPrefix = "SkyDrive-"

    public struct Release: Sendable, Equatable {
        public let version: AppVersion
        public let tag: String
        public let assetName: String
        public let assetURL: URL
        public let notes: String
        /// The zip's SHA-256 when the release publishes one (asset digest or the notes).
        public var sha256: String? = nil
        /// A `<zip>.sha256` or `SHA256SUMS` asset to read the hash from.
        public var checksumURL: URL? = nil
    }

    public enum Failure: LocalizedError, Equatable {
        case unsignedBuild, notWritable(String), translocated, badArchive, signatureMismatch(String), wrongVersion(String), http(Int)
        case checksumMismatch, unsafeFolder(String)
        public var errorDescription: String? {
            switch self {
            case .unsignedBuild: return "Эта сборка подписана без постоянного сертификата: обновление ставится вручную."
            case .notWritable(let p): return "Нет права записи в \(p)."
            case .translocated: return "macOS запустила SkyDrive из временной папки. Перенесите его в «Программы»."
            case .badArchive: return "В архиве обновления нет SkyDrive.app."
            case .signatureMismatch(let why): return "Подпись обновления не совпадает с текущей: \(why)"
            case .wrongVersion(let v): return "В архиве другая версия: \(v)."
            case .http(let code): return "GitHub ответил \(code)."
            case .checksumMismatch: return "Контрольная сумма обновления не совпала: архив повреждён или подменён."
            case .unsafeFolder(let p): return "Папка для обновлений небезопасна: \(p)."
            }
        }
    }

    // MARK: choosing

    private struct APIRelease: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let body: String?
        let assets: [APIAsset]
    }
    private struct APIAsset: Decodable {
        let name: String
        let browser_download_url: URL
        /// «sha256:…», published by GitHub for newer uploads.
        let digest: String?
    }

    /// The newest release above `current` that has a SkyDrive zip. Pre-releases count while the app itself is one
    /// (an alpha follows alphas and betas), or when `includePrereleases` says so.
    public static func pick(from json: Data, current: AppVersion, includePrereleases: Bool? = nil) throws -> Release? {
        let all = try JSONDecoder().decode([APIRelease].self, from: json)
        let pre = includePrereleases ?? current.isPrerelease
        return all.compactMap { r -> Release? in
            guard !r.draft, pre || !r.prerelease, let v = AppVersion(r.tag_name), v > current,
                  let asset = r.assets.first(where: { $0.name.hasPrefix(assetPrefix) && $0.name.hasSuffix(".zip") }) else { return nil }
            var rel = Release(version: v, tag: r.tag_name, assetName: asset.name, assetURL: asset.browser_download_url, notes: r.body ?? "")
            rel.sha256 = ReleaseChecksum.fromDigest(asset.digest) ?? ReleaseChecksum.find(for: asset.name, in: r.body ?? "")
            rel.checksumURL = r.assets.first(where: { $0.name == asset.name + ".sha256" })?.browser_download_url
                ?? r.assets.first(where: { ["sha256sums", "sha256sums.txt", "checksums.txt"].contains($0.name.lowercased()) })?.browser_download_url
            return rel
        }.max { $0.version < $1.version }
    }

    public static func latest(current: AppVersion, session: URLSession = .shared) async throws -> Release? {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=20") ?? URL(fileURLWithPath: "/"))
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("SkyDrive-Updater", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Failure.http(code) }
        return try pick(from: data, current: current)
    }

    // MARK: checking the running copy

    /// Where the running app is, if it can be replaced in place.
    public static func installLocation(_ bundle: URL = Bundle.main.bundleURL) throws -> URL {
        if bundle.path.contains("/AppTranslocation/") { throw Failure.translocated }
        let parent = bundle.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parent), FileManager.default.isWritableFile(atPath: bundle.path) else {
            throw Failure.notWritable(parent)
        }
        return bundle
    }

    /// The running app's designated requirement. Nil for an ad-hoc build: its requirement is its own hash,
    /// which no other build can meet.
    static func selfRequirement() throws -> SecRequirement {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var req: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req else { throw Failure.unsignedBuild }
        var text: CFString?
        SecRequirementCopyString(req, [], &text)
        let s = (text as String?) ?? ""
        guard s.contains("certificate"), !s.contains("cdhash") else { throw Failure.unsignedBuild }
        return req
    }

    /// The new app must be valid, signed by the same identity, be SkyDrive, and be the version it claims.
    public static func verify(appAt url: URL, expected: AppVersion, requirement: SecRequirement? = nil) throws {
        let req = try requirement ?? selfRequirement()
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { throw Failure.badArchive }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, req, &error)
        guard status == errSecSuccess else {
            let why = error?.takeRetainedValue().localizedDescription ?? "код \(status)"
            throw Failure.signatureMismatch(why)
        }
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        guard info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier ?? "com.skydrive.app" else { throw Failure.badArchive }
        let found = (info["SKYNTVersion"] as? String).flatMap(AppVersion.init)
        guard found == expected else { throw Failure.wrongVersion(found?.description ?? "нет") }
    }

    // MARK: download and install

    /// ~/Library/Application Support/SkyDrive/Updates, only the user can enter it (0700), never a symlink:
    /// nobody else on the Mac can swap the archive or the install script between the check and the install.
    public static func updatesDirectory() throws -> URL {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { throw Failure.unsafeFolder("Application Support") }
        let dir = support.appendingPathComponent("SkyDrive", isDirectory: true).appendingPathComponent("Updates", isDirectory: true)
        try secureDirectory(dir)
        return dir
    }

    /// Creates `dir` with 0700, or makes an existing one 0700; refuses a symlink or a folder owned by someone else.
    static func secureDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: dir.path) {
            if attrs[.type] as? FileAttributeType == .typeSymbolicLink { throw Failure.unsafeFolder(dir.path) }
            if let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value != getuid() { throw Failure.unsafeFolder(dir.path) }
        } else {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    /// SHA-256 of a file, lowercase hex, read in 1 MB pieces.
    public static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The published hash: in the release itself, or in its checksum file.
    static func expectedHash(_ release: Release, session: URLSession) async -> String? {
        if let h = release.sha256 { return h }
        guard let url = release.checksumURL else { return nil }
        var req = URLRequest(url: url)
        req.setValue("SkyDrive-Updater", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let reply = try? await session.data(for: req), (reply.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return ReleaseChecksum.find(for: release.assetName, in: String(decoding: reply.0, as: UTF8.self))
    }

    /// Downloads the zip into the private Updates folder, checks its SHA-256 when the release publishes one,
    /// unpacks it and checks the signature. Returns the new SkyDrive.app.
    public static func prepare(_ release: Release, session: URLSession = .shared,
                               progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let stage = try updatesDirectory().appendingPathComponent("\(release.version)", isDirectory: true)
        try? FileManager.default.removeItem(at: stage)
        try secureDirectory(stage)
        var req = URLRequest(url: release.assetURL)
        req.setValue("SkyDrive-Updater", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 60
        progress(0.05)
        let (file, resp) = try await session.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Failure.http(code) }
        progress(0.8)
        let zip = stage.appendingPathComponent(URL(fileURLWithPath: release.assetName).lastPathComponent)
        try FileManager.default.moveItem(at: file, to: zip)
        if let expected = await expectedHash(release, session: session) {
            guard try sha256(of: zip) == expected.lowercased() else {
                try? FileManager.default.removeItem(at: stage)
                throw Failure.checksumMismatch
            }
        }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, stage.path]
        try unzip.run()
        unzip.waitUntilExit()
        let app = stage.appendingPathComponent("SkyDrive.app")
        guard unzip.terminationStatus == 0, FileManager.default.fileExists(atPath: app.path) else { throw Failure.badArchive }
        try verify(appAt: app, expected: release.version)
        progress(1)
        return app
    }

    /// Hands the swap to a small script that waits for this process to quit, replaces the bundle
    /// (putting the old one back if the copy fails) and opens the new one. The caller quits right after.
    public static func install(_ newApp: URL, over current: URL) throws {
        let script = newApp.deletingLastPathComponent().appendingPathComponent("install.sh")
        try """
        #!/bin/sh
        PID="$1"; DEST="$2"; NEW="$3"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done
        OLD="$DEST.previous"
        rm -rf "$OLD"
        if mv "$DEST" "$OLD"; then
          if /usr/bin/ditto "$NEW" "$DEST"; then rm -rf "$OLD"; else rm -rf "$DEST"; mv "$OLD" "$DEST"; fi
        fi
        /usr/bin/open "$DEST"
        rm -rf "$(dirname "$NEW")"

        """.write(to: script, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), current.path, newApp.path]
        try p.run()
    }
}
