import AppKit
import ApplicationServices
import Foundation

/// Music / Spotify through their scripting dictionaries; plain media keys when no player app is running.
struct MediaOps: OperationHandler {
    let ops = ["media.control", "media.now_playing", "media.search"]

    func tier(of op: OpCall) -> HandTier {
        op.name == "media.search" ? .urlAndWorkspace : .appScript
    }

    private static let players: [(id: String, name: String, scriptName: String)] = [
        ("com.spotify.client", "Spotify", "Spotify"),
        ("com.apple.Music", "Музыка", "Music"),
    ]

    private func runningPlayer(_ preferred: String?) -> (id: String, name: String, scriptName: String)? {
        let running = Self.players.filter { p in NSRunningApplication.runningApplications(withBundleIdentifier: p.id).contains(where: { !$0.isTerminated }) }
        if let preferred, !preferred.isEmpty, preferred != "auto", let m = running.first(where: { $0.id == preferred || $0.scriptName.lowercased() == preferred.lowercased() }) { return m }
        return running.first
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        switch op.name {
        case "media.control":
            let action = try OpArgs.string(op, "action")
            if let p = runningPlayer(op.args["player"]) {
                let verb: String
                switch action {
                case "play": verb = "play"
                case "pause": verb = "pause"
                case "toggle": verb = "playpause"
                case "next": verb = "next track"
                case "previous": verb = "previous track"
                default: throw HandError.unsupported("Неизвестная команда плеера: \(action)")
                }
                _ = try await ctx.hands.script.runSource("tell application id \"\(p.id)\" to \(verb)", onFirstAction: ctx.onFirstAction)
                return HandActionResult(tier: .appScript, summary: "\(p.name): \(action)")
            }
            // No scriptable player: system media keys (NX_KEYTYPE_*), needs event-posting permission.
            try KeyOps.requirePosting()
            let keyType: Int32
            switch action {
            case "play", "pause", "toggle": keyType = 16
            case "next": keyType = 17
            case "previous": keyType = 18
            default: throw HandError.unsupported("Неизвестная команда плеера: \(action)")
            }
            ctx.markFirst()
            Self.postMediaKey(keyType)
            return HandActionResult(tier: .keyEvents, summary: "Медиа-клавиша: \(action)")

        case "media.now_playing":
            guard let p = runningPlayer(op.args["player"]) else {
                return HandActionResult(tier: .appScript, summary: "Плеер не запущен", reply: "Сейчас ничего не играет")
            }
            let src = """
            tell application id "\(p.id)"
              if player state is stopped then return ""
              return (name of current track) & " — " & (artist of current track)
            end tell
            """
            let t = try await ctx.hands.script.runSource(src, onFirstAction: ctx.onFirstAction)
            let text = t.isEmpty ? "Ничего не играет" : t
            return HandActionResult(tier: .appScript, summary: text, reply: text)

        case "media.search":
            let q = try OpArgs.string(op, "query")
            let service = op.args["service"] ?? "youtube_music"
            let enc = CommandLibrary.percentEncode(q)
            let url: String
            switch service {
            case "apple_music": url = "music://music.apple.com/search?term=\(enc)"
            case "spotify": url = "spotify:search:\(enc)"
            default: url = "https://music.youtube.com/search?q=\(enc)"
            }
            guard let u = URL(string: url) else { throw HandError.invalidURL(url) }
            let r = try await ctx.hands.url.openURL(u, inApp: nil, activates: true, onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Музыка: \(q)", visibleConfirmed: r.visibleConfirmed, visualEvidence: r.visualEvidence)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    static func postMediaKey(_ key: Int32) {
        func send(down: Bool) {
            let flags: Int = down ? 0xA00 : 0xB00
            let data1 = Int((key << 16) | Int32(down ? 0xA << 8 : 0xB << 8))
            guard let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                                             timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?.cgEvent else { return }
            SyntheticEvent.tag(e)
            e.post(tap: .cghidEventTap)
        }
        send(down: true)
        send(down: false)
    }
}

/// Notes, Reminders, Calendar, Mail, Messages.
struct PIMOps: OperationHandler {
    let ops = ["notes.new", "reminders.add", "calendar.new_event", "mail.compose", "msg.compose", "msg.send"]

    func tier(of op: OpCall) -> HandTier {
        switch op.name {
        case "mail.compose", "msg.compose": return .urlAndWorkspace
        default: return .appScript
        }
    }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        if op.name == "msg.send" {
            let to = op.args["to"] ?? "—"
            return .confirm(ConfirmationRequest(action: "Отправить сообщение: «\((op.args["text"] ?? "").prefix(80))»", recipient: to))
        }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        switch op.name {
        case "notes.new":
            let text = op.args["text"] ?? ""
            let title = text.split(separator: "\n").first.map(String.init) ?? "Заметка"
            let body = "<div><b>\(Self.html(title))</b></div>" + (text.contains("\n") ? "<div>\(Self.html(String(text.drop(while: { $0 != "\n" }).dropFirst())))</div>" : "")
            _ = try await ctx.hands.script.runSource("""
            tell application "Notes"
              activate
              make new note at default account with properties {body:\(quoteAS(text.isEmpty ? "<div><br></div>" : body))}
            end tell
            """, onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .appScript, summary: text.isEmpty ? "Новая заметка" : "Заметка: \(title.prefix(40))")
        case "reminders.add":
            let text = try OpArgs.string(op, "text")
            var due = ""
            var stamp = ""
            if op["hour"] != nil {
                guard let date = SpokenReminder.due(op) else {
                    throw HandError.actionFailed("Это время уже прошло или недоступно. Назови другое время.")
                }
                let seconds = max(1, Int(date.timeIntervalSinceNow.rounded()))
                due = ", due date:((current date) + \(seconds))"
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "ru_RU")
                formatter.dateFormat = "d MMM, HH:mm"
                stamp = formatter.string(from: date) + " · "
            } else if let secs = op.args["in_seconds"].flatMap(Int.init) {
                due = ", due date:((current date) + \(secs))"
                stamp = "Через \(SlotResolver.formatDuration(secs)) · "
            }
            _ = try await ctx.hands.script.runSource("""
            tell application "Reminders"
              make new reminder with properties {name:\(quoteAS(text))\(due)}
            end tell
            """, onFirstAction: ctx.onFirstAction)
            let message = "Напоминание: \(stamp)\(text.prefix(90))"
            var result = HandActionResult(tier: .appScript, summary: message, reply: message)
            result.keepNote = true
            return result
        case "calendar.new_event":
            let title = try OpArgs.string(op, "title")
            let startIn: Int
            if op["hour"] != nil {
                guard let date = SpokenReminder.due(op) else {
                    throw HandError.actionFailed("Это время уже прошло или недоступно. Назови другое время.")
                }
                startIn = max(1, Int(date.timeIntervalSinceNow.rounded()))
            } else if let seconds = op["in_seconds"].flatMap(Int.init), (1...31_622_400).contains(seconds) {
                startIn = seconds
            } else { throw HandError.actionFailed("Уточни дату и время встречи.") }
            let dur = op.args["duration"].flatMap(Int.init) ?? 3600
            guard (1...86400).contains(dur) else { throw HandError.actionFailed("Уточни длительность встречи.") }
            let start = Date().addingTimeInterval(Double(startIn))
            _ = try await ctx.hands.script.runSource("""
            tell application "Calendar"
              tell (first calendar whose writable is true)
                set s to (current date) + \(startIn)
                make new event with properties {summary:\(quoteAS(title)), start date:s, end date:(s + \(dur))}
              end tell
              activate
            end tell
            """, onFirstAction: ctx.onFirstAction)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ru_RU")
            formatter.dateFormat = "d MMM, HH:mm"
            let message = "\(formatter.string(from: start)) · \(title.prefix(72)) · \(SlotResolver.formatDuration(dur))"
            var result = HandActionResult(tier: .appScript, summary: message, reply: message)
            result.keepNote = true
            return result
        case "mail.compose":
            var comps = URLComponents()
            comps.scheme = "mailto"
            comps.path = op.args["to"] ?? ""
            var items: [URLQueryItem] = []
            if let s = op.args["subject"], !s.isEmpty { items.append(URLQueryItem(name: "subject", value: s)) }
            if let b = op.args["body"], !b.isEmpty { items.append(URLQueryItem(name: "body", value: b)) }
            if !items.isEmpty { comps.queryItems = items }
            guard let url = comps.url else { throw HandError.invalidURL("mailto") }
            let r = try await ctx.hands.url.openURL(url, inApp: nil, activates: true, onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Новое письмо", visibleConfirmed: r.visibleConfirmed, visualEvidence: r.visualEvidence)
        case "msg.compose":
            let to = op.args["to"] ?? ""
            var comps = URLComponents()
            comps.scheme = "sms"
            comps.path = to
            if let b = op.args["text"], !b.isEmpty { comps.queryItems = [URLQueryItem(name: "body", value: b)] }
            guard let url = comps.url else { throw HandError.invalidURL("sms") }
            let r = try await ctx.hands.url.openURL(url, inApp: nil, activates: true, onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Новое сообщение", visibleConfirmed: r.visibleConfirmed, visualEvidence: r.visualEvidence)
        case "msg.send":
            let to = try OpArgs.string(op, "to"), text = try OpArgs.string(op, "text")
            if !ctx.confirmed { throw HandError.actionFailed("Отправка требует подтверждения") }
            // Only to someone Messages already knows (or a real phone number / e-mail): never to a new «contact» made of
            // a misheard word («чату», «еще»), which iMessage would create and try to reach.
            guard let handle = try await Self.knownHandle(for: to, ctx: ctx) else {
                throw HandError.actionFailed("В Сообщениях нет контакта «\(to)». Ничего не отправлено.")
            }
            _ = try await ctx.hands.script.runSource("""
            tell application "Messages"
              set svc to 1st account whose service type = iMessage
              send \(quoteAS(text)) to participant \(quoteAS(handle)) of svc
            end tell
            """, onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .appScript, summary: "Отправлено: \(to)")
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    /// A phone number or e-mail as given, or the handle of a Messages participant whose name matches `to`.
    static func knownHandle(for to: String, ctx: ExecContext) async throws -> String? {
        let t = to.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("@"), t.contains(".") { return t }
        let digits = t.filter(\.isNumber)
        if digits.count >= 7, t.allSatisfy({ $0.isNumber || " +-()".contains($0) }) { return t }
        let out = try await ctx.hands.script.runSource("""
        tell application "Messages"
          set out to ""
          repeat with p in participants
            try
              set out to out & (name of p) & tab & (handle of p) & linefeed
            end try
          end repeat
          return out
        end tell
        """, onFirstAction: nil)
        let want = t.lowercased().replacingOccurrences(of: "ё", with: "е")
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let name = parts[0].lowercased().replacingOccurrences(of: "ё", with: "е")
            // «Маше» finds «Маша Иванова»: the first word's stem, at least 3 letters.
            let stem = String(want.prefix(max(3, want.count - 1)))
            if name == want || name.split(separator: " ").contains(where: { $0.hasPrefix(stem) }) { return parts[1] }
        }
        return nil
    }

    static func html(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
