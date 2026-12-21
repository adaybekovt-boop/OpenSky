import Foundation

/// The composer is accessed only for the foreground chat. Its unmasked value is
/// compared locally and never added to WindowSnapshot or model tool arguments.
struct ComposerValue: Equatable, Sendable {
    let field: UUID
    let text: String
}

protocol ChatComposer: AXIdentityProviding {
    func composer(ref: Int, identity: AXWindowIdentity) throws -> ComposerValue
    func insertDraft(_ text: String, ref: Int, identity: AXWindowIdentity) throws
    func outgoingCount(matching text: String, identity: AXWindowIdentity) throws -> Int
}

struct ChatObservation: Sendable, Equatable {
    let stamp: ObservedWindow
    let row: SnapshotElement
    let field: SnapshotElement
    let value: ComposerValue
    let sendRef: Int?

    static let manual = "Открой нужный чат в Telegram и выбери пустое поле сообщения."
    static let changed = "Изменился чат, окно или текст. Ничего не отправлено."

    static func recipient(_ intent: TelegramIntent, in snap: WindowSnapshot) throws -> SnapshotElement {
        guard !snap.truncated, TelegramIntent.handles(snap.bundleID),
              intent.app == nil || snap.bundleID == intent.app?.bundleID else { throw EngineError.refused(manual) }
        let rows = snap.elements.filter { ["AXRow", "AXTab", "AXRadioButton"].contains($0.axRole) }
        let possible = rows.filter { row in
            guard let first = row.title.split(whereSeparator: \.isWhitespace).first else { return false }
            return intent.matches(String(first))
        }
        guard possible.count == 1, let row = possible.first, intent.matches(row.title) else {
            throw EngineError.refused(possible.count > 1 ? "Вижу нескольких адресатов. Выбери нужный чат вручную." : manual)
        }
        return row
    }

    init(_ intent: TelegramIntent, snapshot snap: WindowSnapshot, stamp: ObservedWindow, surface: any ChatComposer) throws {
        let selected = try Self.recipient(intent, in: snap)
        let heading = snap.elements.contains { $0.axRole == "AXHeading" && $0.title == selected.title }
        guard selected.states.contains("выбрана"), heading || snap.windowTitle == selected.title,
              let identity = stamp.identity else { throw EngineError.refused(Self.manual) }
        let composers = snap.elements.filter { e in
            ["AXTextArea", "AXTextField"].contains(e.axRole) && !e.states.contains("защищено") &&
                ["сообщение", "написать сообщение", "message", "write a message"].contains(
                    e.title.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".… ")))
        }
        guard composers.count == 1, let field = composers.first, field.states.contains("фокус") else {
            throw EngineError.refused(Self.manual)
        }
        let send = snap.elements.filter { e in
            e.axRole == "AXButton" && !e.states.contains("disabled") &&
                ["отправить", "отправить сообщение", "send", "send message"].contains(e.title.lowercased())
        }
        self.stamp = stamp
        row = selected
        self.field = field
        value = try surface.composer(ref: field.ref, identity: identity)
        sendRef = send.count == 1 ? send.first?.ref : nil
    }

    func sameChat(as other: Self) -> Bool {
        stamp.pid == other.stamp.pid && stamp.bundle == other.stamp.bundle &&
            stamp.identity?.window == other.stamp.identity?.window && row.ref == other.row.ref &&
            row.title == other.row.title && value.field == other.value.field
    }
}
