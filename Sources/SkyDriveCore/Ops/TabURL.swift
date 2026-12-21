import Foundation

/// Tab addresses compared the way a person compares them: the same page with another «#якорь» or other tracking marks
/// is the same page. Pure functions, no browser and no AppKit.
public enum TabURL {
    /// Query parameters that only say where a visitor came from; they never change the page.
    static let tracking: Set<String> = [
        "gclid", "gclsrc", "dclid", "fbclid", "yclid", "ysclid", "msclkid", "mc_cid", "mc_eid", "_ga", "_gl", "igshid", "ref_src",
    ]

    /// The address a tab is compared by; nil for pages that are never duplicates of each other (blank tabs, browser pages,
    /// anything that is not a web or file address). Scheme and host are lowercase, the default port, the anchor and every
    /// `utm_…` mark and click id are dropped; the order of the other parameters is kept.
    public static func canonical(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https", "file", "ftp"].contains(scheme) else { return nil }
        parts.scheme = scheme
        parts.host = parts.host?.lowercased()
        if (scheme == "http" && parts.port == 80) || (scheme == "https" && parts.port == 443) { parts.port = nil }
        parts.fragment = nil
        if let items = parts.queryItems {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                return !name.hasPrefix("utm_") && !tracking.contains(name)
            }
            if kept.count != items.count { parts.queryItems = kept.isEmpty ? nil : kept }
        }
        if parts.path.isEmpty, parts.host != nil { parts.path = "/" }
        return parts.string
    }

    /// Positions of the tabs to close so that one tab of each page is left: the first, in the order given.
    public static func duplicateIndices(_ urls: [String]) -> [Int] {
        var seen = Set<String>()
        var out: [Int] = []
        for (i, url) in urls.enumerated() {
            guard let key = canonical(url) else { continue }
            if !seen.insert(key).inserted { out.append(i) }
        }
        return out
    }
}

/// The links of a window as a note: a title and a list.
public enum TabLinks {
    /// The web pages of a window for a note: only addresses a person can open again, each page once, a name for each.
    public static func pages(_ tabs: [(title: String, url: String)]) -> [(title: String, url: String)] {
        var seen = Set<String>()
        var out: [(title: String, url: String)] = []
        for tab in tabs {
            let url = tab.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let scheme = URLComponents(string: url)?.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let key = TabURL.canonical(url), seen.insert(key).inserted else { continue }
            let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append((title: title.isEmpty ? url : title, url: url))
        }
        return out
    }

    /// «Ссылки из Safari — 21.12.2026»
    public static func noteTitle(browser: String, date: Date, timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        func two(_ n: Int?) -> String { let v = max(0, n ?? 1); return v < 10 ? "0\(v)" : "\(v)" }
        return "Ссылки из \(browser) — \(two(c.day)).\(two(c.month)).\(c.year ?? 1970)"
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The body Notes takes: the title in bold, then the pages as a list, each «название — ссылка».
    public static func noteHTML(title: String, pages: [(title: String, url: String)]) -> String {
        let items = pages.map { "<li>\(escape($0.title)) — <a href=\"\(escape($0.url))\">\(escape($0.url))</a></li>" }
        return "<div><b>\(escape(title))</b></div><div><br></div><ul>" + items.joined() + "</ul>"
    }

    /// What the answer says.
    public static func summary(count: Int, browser: String) -> String {
        "Сохранил \(FileNaming.count(count, "ссылку", "ссылки", "ссылок")) из окна \(browser) в Заметки"
    }
}

/// Navigation evidence must be stricter than the similarity used to find duplicate tabs.
/// In particular a different search on the same host is a different destination.
enum TabDestination {
    static func allowed(_ raw: String) -> Bool {
        guard OpenTargetSafety.isAllowed(raw), let c = URLComponents(string: raw),
              ["http", "https"].contains(c.scheme?.lowercased()), c.host?.isEmpty == false,
              c.user == nil, c.password == nil else { return false }
        return true
    }

    static func matches(_ observed: String, requested: String?) -> Bool {
        guard let requested else {
            return ["", "about:blank", "about:newtab", "chrome://newtab/", "brave://newtab/",
                    "chrome://new-tab-page/", "edge://newtab/", "favorites://"].contains(observed.lowercased())
        }
        guard allowed(requested), allowed(observed), let a = URLComponents(string: requested),
              let b = URLComponents(string: observed), a.host?.lowercased() == b.host?.lowercased(),
              a.port == b.port, a.scheme == b.scheme || (a.scheme == "http" && b.scheme == "https") else { return false }
        func path(_ c: URLComponents) -> String { c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath }
        return path(a) == path(b) && a.queryItems == b.queryItems && a.fragment == b.fragment
    }
}
