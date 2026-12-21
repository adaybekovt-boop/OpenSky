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
struct PIMOps: MessageAddressResolving {
    let ops = ["notes.new", "reminders.add", "calendar.new_event", "mail.compose", "msg.compose", "msg.send"]

    func tier(of op: OpCall) -> HandTier {
        switch op.name {
        case "mail.compose", "msg.compose": return .urlAndWorkspace
        default: return .appScript
        }
    }

    func address(for recipient: String, context ctx: ExecContext) async throws -> String? {
        try await Self.knownHandle(for: recipient, ctx: ctx)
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
            var stamp = ""
            var requested = ""
            if op["hour"] != nil {
                guard let date = SpokenReminder.due(op) else {
                    throw HandError.actionFailed("Это время уже прошло или недоступно. Назови другое время.")
                }
                // Resolve absolute wall time before the OS prompt. A slow permission decision must not
                // shift “tomorrow at nine”. Set the day to 1 before changing the month or year.
                let cal = Calendar(identifier: .gregorian)
                let seconds = cal.component(.hour, from: date) * 3600 + cal.component(.minute, from: date) * 60
                requested = """
                set requestedDate to current date
                set day of requestedDate to 1
                set year of requestedDate to \(cal.component(.year, from: date))
                set month of requestedDate to \(cal.component(.month, from: date))
                set day of requestedDate to \(cal.component(.day, from: date))
                set time of requestedDate to \(seconds)
                if requestedDate ≤ (current date) then return ""
                """
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "ru_RU")
                formatter.dateFormat = "d MMM, HH:mm"
                stamp = formatter.string(from: date) + " · "
            } else if op["in_seconds"] != nil {
                let secs = try OpArgs.int(op, "in_seconds")
                guard (1...31_622_400).contains(secs) else { throw HandError.actionFailed("Уточни время напоминания.") }
                requested = "set requestedDate to (current date) + \(secs)"
                stamp = "Через \(SlotResolver.formatDuration(secs)) · "
            }
            let due = requested.isEmpty ? "" : ", due date:requestedDate"
            let check = requested.isEmpty ? "" : """
              set observedDate to due date of createdReminder
              if observedDate is missing value then return ""
              if observedDate is not equal to requestedDate then return ""
            """
            let observed = try await ctx.hands.script.runSource("""
            \(requested)
            tell application "Reminders"
              set createdReminder to make new reminder with properties {name:\(quoteAS(text))\(due)}
              if (id of createdReminder) is missing value then return ""
              \(check)
              return name of createdReminder
            end tell
            """, onFirstAction: ctx.onFirstAction)
            guard observed.utf8.elementsEqual(text.utf8) else {
                throw HandError.actionFailed("Не удалось подтвердить текст и время. Проверь Напоминания.")
            }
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
            let text = try OpArgs.string(op, "text")
            guard ctx.confirmed, let handle = ctx.reviewedAddress,
                  TypedTextGuard.payloadRefusal(for: text) == nil else { throw HandError.actionFailed(MessageAddress.manual) }
            try Task.checkCancellation()
            _ = try await ctx.hands.script.runSource("""
            tell application "Messages"
              set matchedAccounts to every account whose service type = iMessage
              if (count of matchedAccounts) is not 1 then error "Неоднозначный аккаунт iMessage"
              set svc to item 1 of matchedAccounts
              send \(quoteAS(text)) to participant \(quoteAS(handle)) of svc
            end tell
            """, onFirstAction: ctx.onFirstAction)
            throw HandError.actionFailed("Запрос передан в Сообщения. Отправку подтвердить не удалось. Проверь чат.")
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    /// A phone number or e-mail as given, or the handle of a Messages participant whose name matches `to`.
    static func knownHandle(for to: String, ctx: ExecContext) async throws -> String? {
        if let handle = MessageAddress.explicit(to) { return handle }
        let out = try await ctx.hands.script.readSource("""
        tell application "Messages"
          if (count of participants) > 500 then return ""
          set resultLines to ""
          repeat with p in participants
            set resultLines to resultLines & (name of p) & tab & (handle of p) & linefeed
          end repeat
          return resultLines
        end tell
        """)
        try Task.checkCancellation()
        return MessageAddress.unique(to, among: out)
    }

    static func html(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
