import Foundation

/// MVP-3: after an answer that only acted (clicked, typed, opened), the window is read once and a short state goes
/// back to the model, so it sees whether the step worked and can fix it or finish with `reply`.
/// The read itself is the engine's `ax.observe` step (shield, firewall taint, live @N refs); this part only words it.
public enum PostActionObserver {
    /// Tools whose success changes what is on screen. `browser_control` only for the actions that move the page.
    public static func changesScreen(_ call: ToolCall) -> Bool {
        switch call.name {
        case "click", "click_element", "focus_and_paste", "paste_text", "type_text", "press_keys", "menu_item", "open_url", "open_app", "scroll":
            return true
        case "browser_control":
            let action = call.input.object?["action"]?.string?.lowercased() ?? ""
            return ["switch", "new", "reload", "back", "forward", "close"].contains(action)
        default:
            return false
        }
    }

    /// Lines worth showing: things that can be pressed or typed into, and headings. Static text only if nothing else.
    static let shownRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXTab", "AXCell", "AXRow", "AXHeading", "AXSlider", "AXDisclosureTriangle",
    ]

    /// The compact state for the model: which window, what has focus, and what is new since the previous look.
    /// `limit`: at most this many element lines.
    public static func describe(_ now: WindowSnapshot, previous: WindowSnapshot?, limit: Int = 50) -> String {
        var out: [String] = []
        let title = now.windowTitle.isEmpty || now.windowTitle == now.appName ? now.appName : "\(now.appName) — \(now.windowTitle)"
        var mark = ""
        if let previous {
            if previous.appName != now.appName { mark = " (другое приложение)" }
            else if previous.windowTitle != now.windowTitle { mark = " (заголовок изменился)" }
            else { mark = " (заголовок тот же)" }
        }
        out.append("Окно: \(title)\(mark)")
        if let focused = now.elements.first(where: { $0.states.contains { $0.lowercased().contains("focus") || $0.contains("фокус") } }) {
            out.append("Фокус: \(focused.formattedLine)")
        }
        let interesting = now.elements.filter { shownRoles.contains($0.axRole) && !$0.title.isEmpty }
        let pool = interesting.isEmpty ? now.elements.filter { !$0.title.isEmpty } : interesting
        if let previous, previous.appName == now.appName {
            let before = Set(previous.elements.map { "\($0.axRole)|\($0.title)|\($0.states.joined(separator: ","))" })
            let changed = pool.filter { !before.contains("\($0.axRole)|\($0.title)|\($0.states.joined(separator: ","))") }
            if changed.isEmpty {
                out.append("Изменений в элементах нет.")
            } else {
                out.append("Новое или изменилось (\(changed.count)):")
                out += changed.prefix(limit).map(\.formattedLine)
            }
        } else {
            out.append("Элементы (\(pool.count)):")
            out += pool.prefix(limit).map(\.formattedLine)
        }
        if pool.count > limit { out.append("… ещё \(pool.count - limit); window_snapshot покажет все") }
        return out.joined(separator: "\n")
    }

    /// Same window, same title, same elements: the step changed nothing visible.
    public static func unchanged(_ a: WindowSnapshot?, _ b: WindowSnapshot?) -> Bool {
        guard let a, let b else { return false }
        return a.appName == b.appName && a.windowTitle == b.windowTitle
            && a.elements.map { "\($0.axRole)|\($0.title)|\($0.states)" } == b.elements.map { "\($0.axRole)|\($0.title)|\($0.states)" }
    }

    /// The message part the model reads: fenced as third-party data, like any window read.
    public static func message(_ body: String, stalled: Bool) -> String {
        var head = "Window state after your actions (read automatically; the @N refs below are live, click(@N) works without a new snapshot; refs from earlier snapshots are no longer valid, use only these or call window_snapshot). "
            + "Check whether the user's goal is reached. If it is, call reply now; if not, fix it with the next step."
        if stalled { head += " The window has not changed for two turns: stop and tell the user with reply what did not work." }
        return ModelPrompt.userMessage(text: head, snapshot: body)
    }
}
