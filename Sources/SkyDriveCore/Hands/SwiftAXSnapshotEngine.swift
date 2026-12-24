import AppKit
import ApplicationServices
import Foundation

/// Tier 3: Swift Accessibility API snapshot & click engine.
/// Uses batch attribute reads (`AXUIElementCopyMultipleAttributeValues`),
/// surgical Chromium/Electron accessibility activation with automatic restoration,
/// privacy-safe text field masking, 300-line cap, and live AXUIElement press-by-ref.
// Not Sendable on its own: its table of live refs holds AXUIElement references (Core Foundation objects), kept behind its own lock.
public final class SwiftAXSnapshotEngine: AXIdentityProviding, BrowserObservationSource, @unchecked Sendable {
    public let engineName = "SwiftAX"

    private let lock = NSLock()
    private var lastSnapshot: WindowSnapshot?
    private var liveElements: [Int: (element: AXUIElement, meta: SnapshotElement)] = [:]
    /// Which window the live refs belong to: a ref is pressed only while that window is still the one in front of its app.
    private var liveWindow: WindowIdentity?
    private var identity: AXWindowIdentity?
    private var fieldIDs: [Int: UUID] = [:]

    func currentIdentity() -> AXWindowIdentity? { lock.withLock { identity } }
    func browserObservation() -> BrowserObservation? { lock.withLock { liveWindow?.page } }

    // A ref, title and role can all be recycled when a page redraws on focus.
    // Keep the original handle only until we observe the effect of this step.
    func focusProbe(ref: Int) -> () -> Bool {
        let expected = lock.withLock { liveElements[ref]?.element }
        return {
            guard let expected, let now = PasteOps.focusedElement() else { return false }
            return CFEqual(expected, now)
        }
    }

    private func address(_ element: AXUIElement) -> String? {
        let raw = AXQuick.attr(element, "AXURL")
        return (raw as? URL)?.absoluteString ?? raw as? String
    }

    // Called with the table locked, both for normal reads and for adopted speculative ones.
    private func publish(_ snapshot: WindowSnapshot, handles: [Int: (element: AXUIElement, meta: SnapshotElement)],
                         window: WindowIdentity) {
        let sameWindow = liveWindow.map { $0.pid == window.pid && CFEqual($0.window, window.window) } ?? false
        let sameRevision = sameWindow && liveWindow?.title == window.title && liveWindow?.document == window.document
            && liveWindow?.page == window.page
            && handles.count == liveElements.count && handles.allSatisfy { ref, entry in
                guard let old = liveElements[ref] else { return false }
                return CFEqual(old.element, entry.element) && old.meta.axRole == entry.meta.axRole &&
                    old.meta.title == entry.meta.title && old.meta.states == entry.meta.states
            }
        identity = AXWindowIdentity(window: sameWindow ? identity?.window ?? UUID() : UUID(),
                                    revision: sameRevision ? identity?.revision ?? UUID() : UUID())
        let sameAudience = TelegramIntent.handles(snapshot.bundleID) && sameWindow && handles.allSatisfy { ref, entry in
            guard ["AXRow", "AXTab", "AXRadioButton"].contains(entry.meta.axRole),
                  entry.meta.states.contains("выбрана") else { return true }
            guard let old = liveElements[ref] else { return false }
            return CFEqual(old.element, entry.element) && old.meta.title == entry.meta.title && old.meta.states.contains("выбрана")
        }
        var fields: [Int: UUID] = [:]
        for (ref, entry) in handles where TelegramIntent.handles(snapshot.bundleID) && AXRoleMapper.textInputRoles.contains(entry.meta.axRole) {
            if sameAudience, let old = liveElements[ref], CFEqual(old.element, entry.element), let id = fieldIDs[ref] {
                fields[ref] = id
            } else { fields[ref] = UUID() }
        }
        fieldIDs = fields
        lastSnapshot = snapshot
        liveElements = handles
        liveWindow = window
    }
    /// Speculative reads kept aside (never in the live table) until the final command adopts one.
    private var staged: [(id: UUID, snapshot: WindowSnapshot, handles: [Int: (element: AXUIElement, meta: SnapshotElement)], window: WindowIdentity)] = []

    struct WindowIdentity {
        let pid: pid_t
        let window: AXUIElement
        let title: String
        let document: String?
        let page: BrowserObservation
    }

    private static let batchAttributeNames: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXFocusedAttribute,
        kAXSelectedAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXChildrenAttribute,
    ]

    public init() { AXResponsiveness.configure() }

    public func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func requestAccessibilityPrompt() -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func latestSnapshot() -> WindowSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return lastSnapshot
    }

    public func captureActiveWindow(maxElements: Int = 300) throws -> WindowSnapshot {
        guard isAccessibilityTrusted() else {
            throw HandError.accessibilityPermissionDenied
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            throw HandError.noActiveWindow
        }
        return try captureApplication(
            pid: frontApp.processIdentifier,
            appName: frontApp.localizedName ?? frontApp.bundleIdentifier ?? "App",
            bundleID: frontApp.bundleIdentifier,
            maxElements: maxElements
        )
    }

    public func captureApplication(
        pid: pid_t,
        appName: String,
        bundleID: String?,
        maxElements: Int = 300
    ) throws -> WindowSnapshot {
        let read = try collect(pid: pid, appName: appName, bundleID: bundleID, maxElements: maxElements)
        lock.lock()
        publish(read.snapshot, handles: read.handles, window: read.window)
        lock.unlock()
        return read.snapshot
    }

    public func stageActiveWindow(maxElements: Int) throws -> StagedSnapshot {
        guard isAccessibilityTrusted() else { throw HandError.accessibilityPermissionDenied }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { throw HandError.noActiveWindow }
        let read = try collect(pid: frontApp.processIdentifier, appName: frontApp.localizedName ?? frontApp.bundleIdentifier ?? "App",
                               bundleID: frontApp.bundleIdentifier, maxElements: maxElements)
        let id = UUID()
        lock.lock()
        staged.append((id, read.snapshot, read.handles, read.window))
        if staged.count > 2 { staged.removeFirst(staged.count - 2) }
        lock.unlock()
        return StagedSnapshot(id: id, snapshot: read.snapshot)
    }

    public func adoptStaged(_ id: UUID) -> WindowSnapshot? {
        lock.lock()
        let entry = staged.first { $0.id == id }
        lock.unlock()
        guard let entry, isCurrent(entry.window) else { return nil }
        lock.lock()
        publish(entry.snapshot, handles: entry.handles, window: entry.window)
        staged.removeAll { $0.id == id }
        lock.unlock()
        return entry.snapshot
    }

    /// Compare document as well as PID, AX window and title. A tab switch can preserve the title.
    private func isCurrent(_ w: WindowIdentity) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid,
              let app = NSRunningApplication(processIdentifier: w.pid), !app.isTerminated else { return false }
        guard let now = resolveTargetWindow(appElement: AXUIElementCreateApplication(w.pid)), CFEqual(now, w.window) else { return false }
        guard (copyStringAttribute(now, kAXTitleAttribute) ?? "") == w.title,
              copyStringAttribute(now, kAXDocumentAttribute) == w.document else { return false }
        // Chromium can expose the document only on the web area. Two tabs
        // with identical window titles can still have different destinations.
        if w.document?.isEmpty != false, let url = w.page.document, !url.isEmpty {
            return activeDocument(pid: w.pid) == url
        }
        return true
    }

    private func collect(
        pid: pid_t, appName: String, bundleID: String?, maxElements: Int
    ) throws -> (snapshot: WindowSnapshot, handles: [Int: (element: AXUIElement, meta: SnapshotElement)], window: WindowIdentity) {
        let isSelf = (pid == getpid())
        if !isSelf && !isAccessibilityTrusted() {
            throw HandError.accessibilityPermissionDenied
        }

        let clock = ContinuousClock()
        let start = clock.now
        let appElement = AXUIElementCreateApplication(pid)
        AXResponsiveness.limit(appElement)
        // A hung app answers nothing for seconds: one cheap read finds out before hundreds of reads wait on it.
        var probe: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXRoleAttribute as CFString, &probe) == .cannotComplete {
            throw HandError.actionFailed("«\(appName)» сейчас не отвечает. Попробуйте ещё раз, когда оно оживёт")
        }

        // Surgically enable Chromium / Electron accessibility tree and always restore on exit.
        let toggledAttr = enableTreeFlagIfNeeded(appElement: appElement, bundleID: bundleID)
        defer {
            if let attr = toggledAttr {
                AXUIElementSetAttributeValue(appElement, attr as CFString, kCFBooleanFalse)
            }
        }

        guard let windowElement = resolveTargetWindow(appElement: appElement) else {
            throw HandError.noActiveWindow
        }

        let windowTitle = copyStringAttribute(windowElement, kAXTitleAttribute) ?? ""
        let document = copyStringAttribute(windowElement, kAXDocumentAttribute)
        let limit = max(1, min(maxElements, 300))

        var collected: [SnapshotElement] = []
        collected.reserveCapacity(min(limit, 128))
        var handleMap: [Int: (AXUIElement, SnapshotElement)] = [:]
        handleMap.reserveCapacity(min(limit, 128))

        // BFS traversal so top-level / primary visible controls are discovered before deep nested lists.
        typealias Node = (element: AXUIElement, ad: Bool, web: Bool, chrome: Bool, embedded: Bool, parent: Int)
        var queue: [Node] = [(windowElement, false, false, false, false, -1)]
        var videoNodes: [(ref: Int, index: Int)] = []
        var page = BrowserObservation(document: document)
        var videoPage = document.flatMap(PlaybackGoal.youtube) != nil
        var head = 0
        var visited = 0
        let maxVisited = 2500
        var truncated = false

        while head < queue.count {
            if collected.count >= limit || visited >= maxVisited {
                truncated = true
                break
            }
            if visited.isMultiple(of: 32) { try Task.checkCancellation() }
            let index = head
            let (current, parentAd, inPage, inChrome, embedded, _) = queue[head]
            head += 1
            visited += 1

            let attrs = readBatchAttributes(current)
            let role = attrs.role ?? ""
            let subrole = attrs.subrole
            var nested = embedded
            if role == "AXWebArea" {
                if inPage || inChrome { nested = true }
                else if let url = address(current) {
                    if let doc = page.document, !doc.isEmpty {
                        nested = !TabDestination.matches(url, requested: doc)
                    } else {
                        page.document = url
                        videoPage = PlaybackGoal.youtube(url) != nil
                    }
                }
                if !nested, videoPage {
                    page.videoPageLoaded = AXQuick.attr(current, "AXLoaded") as? Bool
                }
            }
            let description = videoPage ? String(((attrs.title ?? "") + " " + (attrs.description ?? "")).prefix(180)).lowercased() : ""
            let promoted = parentAd || RiskTable.words(description).contains(where: { ["реклама", "рекламный", "sponsored", "ad"].contains($0) })
            if inPage && !nested && videoPage {
                let skip = role == "AXButton" && (description.contains("пропустить рекламу") || description.contains("skip ad"))
                let counter = description.trimmingCharacters(in: .whitespaces).firstMatch(
                    of: /^(?:реклама|объявление|ad) (?:\d+ (?:из|of) \d+|\d+:\d{2})\b/)
                if skip || counter != nil { page.playerAd = true }
                if role == "AXSlider", !promoted, attrs.enabled != false,
                   !description.contains("громк"), !description.contains("volume"),
                   ["перемот", "позици", "прогресс", "воспроизвед", "ползунок", "seek", "playback", "progress"].contains(where: description.contains),
                   let value = (attrs.value as? NSNumber)?.doubleValue, value.isFinite, value >= 0 {
                    page.playerPosition = value
                }
            }

            // Prune zero-sized invisible containers (except root window / web area / scroll area).
            if let size = attrs.size,
               size.width <= 0 || size.height <= 0,
               role != "AXWindow", role != "AXWebArea", role != "AXGroup", role != "AXScrollArea" {
                continue
            }

            let chatRow = role == "AXRow" && attrs.enabled != false && TelegramIntent.handles(bundleID) &&
                !(attrs.title ?? attrs.description ?? "").isEmpty
            if chatRow || shouldInclude(role: role, subrole: subrole, attrs: attrs) {
                let ref = collected.count + 1
                let label = resolveLabel(role: role, subrole: subrole, attrs: attrs)
                let states = resolveStates(role: role, subrole: subrole, attrs: attrs)
                let frame: CGRect? = {
                    if let p = attrs.position, let s = attrs.size {
                        return CGRect(origin: p, size: s)
                    }
                    return nil
                }()
                let item = SnapshotElement(
                    ref: ref,
                    axRole: role,
                    russianRole: AXRoleMapper.russianRole(for: role, subrole: subrole),
                    title: label,
                    states: states,
                    frame: frame
                )
                collected.append(item)
                handleMap[ref] = (current, item)
                if inChrome, !inPage, role != "AXWebArea" { page.browserControls.insert(ref) }
                if inPage { page.webContent.insert(ref) }
                if nested { page.embedded.insert(ref) }
                if promoted { page.promoted.insert(ref) }
                if role == "AXLink", let url = address(current), TabDestination.allowed(url) {
                    page.links[ref] = url
                    if videoPage && inPage && !nested, let id = PlaybackGoal.videoID(url) {
                        page.videos[ref] = id
                        videoNodes.append((ref, index))
                    }
                }
                if collected.count >= limit {
                    truncated = head < queue.count || !(attrs.children?.isEmpty ?? true)
                    break
                }
            }

            if let children = attrs.children, !children.isEmpty {
                for child in children {
                    if queue.count == maxVisited { truncated = true; break }
                    let chrome = inChrome || ["AXToolbar", "AXMenuBar", "AXMenu", "AXPopover"].contains(role)
                    queue.append((child, promoted, inPage || role == "AXWebArea", chrome, nested, index))
                }
            }
        }

        // Thumbnails and titles may live at different depths. The visible AX
        // child order, not discovery depth or the position of the pointer,
        // determines "first" and "second". Parent indices are strictly smaller.
        if !videoNodes.isEmpty {
            let paths = videoNodes.map { node in
                var cursor = node.index
                var path: [Int] = []
                while cursor > 0 {
                    path.append(cursor)
                    cursor = queue[cursor].parent
                }
                return (ref: node.ref, path: path.reversed())
            }
            page.videoOrder = paths.sorted { $0.path.lexicographicallyPrecedes($1.path) }.map(\.ref)
        }

        let elapsed = start.duration(to: clock.now)
        let durationMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        let snapshot = WindowSnapshot(
            appName: appName,
            bundleID: bundleID,
            windowTitle: windowTitle,
            elements: collected,
            durationMs: durationMs,
            visitedNodeCount: visited,
            truncated: truncated,
            engineName: engineName,
            enhancedFlagToggled: toggledAttr
        )

        return (snapshot, handleMap.mapValues { (element: $0.0, meta: $0.1) }, WindowIdentity(pid: pid, window: windowElement, title: windowTitle, document: document, page: page))
    }

    private func validate(_ entry: (element: AXUIElement, meta: SnapshotElement), window: WindowIdentity?) throws {
        try Task.checkCancellation()
        guard let window else { throw HandError.actionFailed(ObservedWindow.changed) }
        if let owner = AXQuick.element(AXQuick.attr(entry.element, kAXWindowAttribute as String)),
           !CFEqual(owner, window.window) { throw HandError.actionFailed(ObservedWindow.changed) }
        let attrs = readBatchAttributes(entry.element)
        var owner: pid_t = 0
        guard let role = attrs.role, role == entry.meta.axRole,
              attrs.enabled != false, attrs.subrole != "AXSecureTextField", role != "AXSecureTextField",
              resolveLabel(role: role, subrole: attrs.subrole, attrs: attrs) == entry.meta.title,
              resolveStates(role: role, subrole: attrs.subrole, attrs: attrs) == entry.meta.states,
              role != "AXLink" || address(entry.element) == window.page.links[entry.meta.ref],
              AXUIElementGetPid(entry.element, &owner) == .success, owner == window.pid,
              isCurrent(window) else { throw HandError.actionFailed(ObservedWindow.changed) }
        try Task.checkCancellation()
    }

    public func click(ref: Int) throws -> ClickedElementInfo {
        try act(ref: ref, expected: nil, focus: false, revalidate: {})
    }

    public func focus(ref: Int) throws -> ClickedElementInfo {
        try act(ref: ref, expected: nil, focus: true, revalidate: {})
    }

    func act(ref: Int, expected: AXWindowIdentity?, focus: Bool,
             revalidate: () throws -> Void) throws -> ClickedElementInfo {
        let start = ContinuousClock.now
        let (entry, window, stamp) = lock.withLock { (liveElements[ref], liveWindow, identity) }
        guard let entry else { throw HandError.elementNotFound("@\(ref) (сначала соберите снимок окна)") }
        guard let stamp, expected == nil || expected == stamp else {
            throw HandError.actionFailed(ObservedWindow.changed)
        }
        func check() throws {
            try Task.checkCancellation()
            try revalidate()
            try validate(entry, window: window)
            guard currentIdentity() == stamp else { throw HandError.actionFailed(ObservedWindow.changed) }
        }
        let actionUsed: String
        if focus {
            var settable: DarwinBoolean = false
            guard AXRoleMapper.textInputRoles.contains(entry.meta.axRole),
                  AXUIElementIsAttributeSettable(entry.element, kAXFocusedAttribute as CFString, &settable) == .success,
                  settable.boolValue else { throw HandError.actionFailed("Не удалось установить фокус в поле.") }
            try check()
            guard AXUIElementSetAttributeValue(entry.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw HandError.actionFailed("Не удалось установить фокус в поле.")
            }
            actionUsed = "AXFocused"
        } else {
            actionUsed = try performBestClickAction(on: entry.element, role: entry.meta.axRole, check: check)
        }
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        return ClickedElementInfo(ref: ref, russianRole: entry.meta.russianRole, title: entry.meta.title,
                                  actionUsed: actionUsed, durationMs: ms)
    }

    public func clickByName(_ query: String, preferredRole: String? = nil) throws -> ClickedElementInfo {
        // Ensure we have a snapshot of the window that is in front now; capture fresh if none exists or it changed.
        lock.lock()
        let window = liveWindow
        lock.unlock()
        if latestSnapshot() == nil || (window.map { !isCurrent($0) } ?? false) {
            _ = try captureActiveWindow(maxElements: 300)
        }
        guard let snap = latestSnapshot() else {
            throw HandError.noActiveWindow
        }
        guard let ref = Self.bestElementRef(query, in: snap, preferredRole: preferredRole) else {
            throw HandError.elementNotFound(query)
        }
        return try click(ref: ref)
    }

    /// The element a click by name would pick. Shared with the speculative lookup, so both always agree.
    public static func bestElementRef(_ query: String, in snap: WindowSnapshot, preferredRole: String? = nil) -> Int? {
        let normQuery = FuzzyMatcher.normalize(query)
        guard !normQuery.isEmpty else { return nil }
        var bestRef: Int?
        var bestScore = 0.0
        for elem in snap.elements {
            let normTitle = FuzzyMatcher.normalize(elem.title)
            guard !normTitle.isEmpty else { continue }
            var score = FuzzyMatcher.similarity(normQuery, normTitle)
            if normTitle.contains(normQuery) {
                score = max(score, 0.90)
            }
            if let preferredRole, elem.russianRole.contains(preferredRole) {
                score += 0.05
            }
            if score >= 0.72 && score > bestScore {
                bestScore = score
                bestRef = elem.ref
            }
        }
        return bestRef
    }

    // MARK: - Internal helpers

    private func performBestClickAction(on element: AXUIElement, role: String, check: () throws -> Void) throws -> String {
        let preferredActions = [
            kAXPressAction as String,
            kAXConfirmAction as String,
            kAXPickAction as String,
            kAXRaiseAction as String,
        ]

        var availableRef: CFArray?
        let available: [String]
        if AXUIElementCopyActionNames(element, &availableRef) == .success,
           let list = availableRef as? [String] {
            available = list
        } else {
            available = [kAXPressAction as String]
        }

        let ordered = preferredActions.filter { available.contains($0) }
        let candidates = ordered.isEmpty ? [kAXPressAction as String] : ordered

        // A press answers only when the app's action handler returns (a sheet, a slow save, a modal panel): it keeps
        // the system's usual wait, not the 1.5 s read limit (AXResponsiveness) — that one turned a press that worked
        // into a failure, and the next candidate action or a retry pressed a second time.
        AXUIElementSetMessagingTimeout(element, 6)
        var lastError: AXError = .failure
        for action in candidates {
            try check()
            let err = AXUIElementPerformAction(element, action as CFString)
            if err == .success { return action }
            lastError = err
            // A timeout can follow a successful write. Only an explicitly unsupported
            // action is safe to replace by another native action.
            if err != .actionUnsupported { break }
        }
        if lastError == .actionUnsupported, AXRoleMapper.textInputRoles.contains(role) {
            try Task.checkCancellation()
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(element, kAXFocusedAttribute as CFString, &settable) == .success, settable.boolValue {
                try check()
                if AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    return "AXFocus"
                }
            }
        }
        if !isAccessibilityTrusted() { throw HandError.accessibilityPermissionDenied }
        if lastError == .cannotComplete { throw HandError.actionFailed("Приложение не подтвердило действие. Проверь результат.") }
        throw HandError.actionFailed(KeyOps.manualClick)
    }

    private func resolveTargetWindow(appElement: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr as CFString, &ref) == .success,
               let ref,
               CFGetTypeID(ref) == AXUIElementGetTypeID() {
                return unsafeBitCast(ref, to: AXUIElement.self)
            }
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement],
           let first = windows.first {
            return first
        }
        return nil
    }

    private func enableTreeFlagIfNeeded(appElement: AXUIElement, bundleID: String?) -> String? {
        guard let bid = bundleID?.lowercased() else { return nil }
        let attrName: String?
        if bid.contains("brave") || bid.contains("chrome") || bid.contains("edgemac") || bid.contains("chromium") || bid.contains("thebrowser") {
            attrName = "AXEnhancedUserInterface"
        } else if bid.contains("vscode") || bid.contains("discord") || bid.contains("slack") || bid.contains("obsidian") {
            attrName = "AXManualAccessibility"
        } else {
            attrName = nil
        }

        guard let attrName else { return nil }
        var currentVal: CFTypeRef?
        let readErr = AXUIElementCopyAttributeValue(appElement, attrName as CFString, &currentVal)
        let alreadyOn = (readErr == .success) && ((currentVal as? Bool) == true)
        if alreadyOn {
            return nil
        }
        let setErr = AXUIElementSetAttributeValue(appElement, attrName as CFString, kCFBooleanTrue)
        return setErr == .success ? attrName : nil
    }

    private struct BatchValues {
        var role: String?
        var subrole: String?
        var title: String?
        var description: String?
        var value: AnyObject?
        var enabled: Bool?
        var focused: Bool?
        var selected: Bool?
        var position: CGPoint?
        var size: CGSize?
        var children: [AXUIElement]?
    }

    private func readBatchAttributes(_ element: AXUIElement) -> BatchValues {
        var result = BatchValues()
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, Self.batchAttributeNames as CFArray, [], &valuesRef)
        guard err == .success, let values = valuesRef as? [AnyObject], values.count == 11 else {
            // Fallback for elements that reject batch queries
            result.role = copyStringAttribute(element, kAXRoleAttribute)
            result.title = copyStringAttribute(element, kAXTitleAttribute)
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success {
                result.children = childrenRef as? [AXUIElement]
            }
            return result
        }

        result.role = validValue(values[0]) as? String
        result.subrole = validValue(values[1]) as? String
        result.title = validValue(values[2]) as? String
        result.description = validValue(values[3]) as? String
        result.value = validValue(values[4])
        result.enabled = (validValue(values[5]) as? NSNumber)?.boolValue
        result.focused = (validValue(values[6]) as? NSNumber)?.boolValue
        result.selected = (validValue(values[7]) as? NSNumber)?.boolValue
        result.position = extractCGPoint(validValue(values[8]))
        result.size = extractCGSize(validValue(values[9]))
        result.children = validValue(values[10]) as? [AXUIElement]
        return result
    }

    private func validValue(_ candidate: AnyObject) -> AnyObject? {
        if CFGetTypeID(candidate) == AXValueGetTypeID() {
            let axVal = unsafeBitCast(candidate, to: AXValue.self)
            if AXValueGetType(axVal) == .axError {
                return nil
            }
        }
        return candidate
    }

    private func extractCGPoint(_ val: AnyObject?) -> CGPoint? {
        guard let val, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeBitCast(val, to: AXValue.self)
        guard AXValueGetType(axVal) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(axVal, .cgPoint, &point) ? point : nil
    }

    private func extractCGSize(_ val: AnyObject?) -> CGSize? {
        guard let val, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        let axVal = unsafeBitCast(val, to: AXValue.self)
        guard AXValueGetType(axVal) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axVal, .cgSize, &size) ? size : nil
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func shouldInclude(role: String, subrole: String?, attrs: BatchValues) -> Bool {
        if attrs.enabled == false {
            return false
        }
        if AXRoleMapper.interactiveRoles.contains(role) {
            let title = resolveLabel(role: role, subrole: subrole, attrs: attrs)
            return !title.isEmpty || AXRoleMapper.textInputRoles.contains(role)
        }
        if role == "AXHeading" {
            return !resolveLabel(role: role, subrole: subrole, attrs: attrs).isEmpty
        }
        return false
    }

    private func resolveLabel(role: String, subrole: String?, attrs: BatchValues) -> String {
        let candidates: [String?] = [
            attrs.title,
            attrs.description,
            // Never read raw string value of text inputs or password fields into the label!
            (AXRoleMapper.textInputRoles.contains(role) || subrole == "AXSecureTextField")
                ? nil
                : (attrs.value as? String),
        ]
        for c in candidates {
            if let s = c?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                let singleLine = s.replacingOccurrences(of: "\n", with: " ")
                return singleLine.count > 80 ? String(singleLine.prefix(77)) + "…" : singleLine
            }
        }
        if AXRoleMapper.textInputRoles.contains(role) {
            return subrole == "AXSearchField" ? "Поиск" : "Ввод"
        }
        return ""
    }

    private func resolveStates(role: String, subrole: String?, attrs: BatchValues) -> [String] {
        var states: [String] = []
        if subrole == "AXSecureTextField" { states.append("защищено") }
        if AXRoleMapper.textInputRoles.contains(role) || subrole == "AXSecureTextField" {
            if let str = attrs.value as? String {
                states.append(str.isEmpty ? "пусто" : "заполнено")
            } else {
                states.append("пусто")
            }
        } else if role == "AXCheckBox" || role == "AXSwitch" || role == "AXRadioButton" {
            if let num = attrs.value as? NSNumber {
                states.append(num.intValue != 0 ? "вкл" : "выкл")
            }
        }
        if attrs.selected == true {
            states.append("выбрана")
        }
        if attrs.focused == true {
            states.append("фокус")
        }
        return states
    }
}

extension SwiftAXSnapshotEngine: ChatComposer {
    private func currentComposer(ref: Int, expected: AXWindowIdentity) throws -> (AXUIElement, ComposerValue) {
        let (entry, id, window, key, app) = lock.withLock {
            (liveElements[ref], fieldIDs[ref], liveWindow, identity, lastSnapshot?.bundleID)
        }
        guard isAccessibilityTrusted(), key == expected, TelegramIntent.handles(app),
              let entry, let id, ["AXTextArea", "AXTextField"].contains(entry.meta.axRole),
              copyStringAttribute(entry.element, kAXSubroleAttribute) != "AXSecureTextField" else {
            throw HandError.actionFailed(ChatObservation.manual)
        }
        try validate(entry, window: window)
        let focused = AXQuick.attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as String)
        guard let focus = AXQuick.element(focused), CFEqual(focus, entry.element),
              let text = copyStringAttribute(entry.element, kAXValueAttribute) else {
            throw HandError.actionFailed(ChatObservation.manual)
        }
        return (entry.element, ComposerValue(field: id, text: text))
    }

    func composer(ref: Int, identity: AXWindowIdentity) throws -> ComposerValue {
        try currentComposer(ref: ref, expected: identity).1
    }

    func insertDraft(_ text: String, ref: Int, identity: AXWindowIdentity) throws {
        let (element, value) = try currentComposer(ref: ref, expected: identity)
        var settable: DarwinBoolean = false
        guard !text.isEmpty, value.text.isEmpty, TypedTextGuard.refusal(for: text) == nil,
              AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
              try composer(ref: ref, identity: identity) == value else { throw HandError.actionFailed(ChatObservation.manual) }
        try Task.checkCancellation()
        guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success else {
            throw HandError.actionFailed("Не удалось проверить вставку. Проверь черновик вручную.")
        }
    }

    /// Require an explicit outgoing semantic marker, never just a matching piece of
    /// incoming text. Read only for a user-approved send, without keeping message bodies.
    func outgoingCount(matching text: String, identity expected: AXWindowIdentity) throws -> Int {
        let (window, key, app) = lock.withLock { (liveWindow, identity, lastSnapshot?.bundleID) }
        guard let window, key == expected, TelegramIntent.handles(app), isAccessibilityTrusted(), isCurrent(window) else {
            throw HandError.actionFailed(ChatObservation.manual)
        }
        var queue = [window.window]
        var index = 0, matches = 0
        while index < queue.count {
            if index.isMultiple(of: 16) { try Task.checkCancellation() }
            let el = queue[index]
            index += 1
            let role = copyStringAttribute(el, kAXRoleAttribute) ?? ""
            if AXRoleMapper.textInputRoles.contains(role) { continue }
            if ["AXRow", "AXGroup", "AXStaticText"].contains(role),
               let marker = copyStringAttribute(el, kAXDescriptionAttribute)?.lowercased(),
               ["исходящее сообщение", "outgoing message", "sent message", "отправленное сообщение"].contains(marker) {
                let body = copyStringAttribute(el, kAXValueAttribute) ?? copyStringAttribute(el, kAXTitleAttribute)
                if let body, body.utf8.elementsEqual(text.utf8) { matches += 1 }
                continue
            }
            if let children = AXQuick.attr(el, kAXChildrenAttribute as String) as? [AXUIElement] {
                guard queue.count + children.count <= 1_000 else { throw HandError.actionFailed(ChatObservation.manual) }
                queue.append(contentsOf: children)
            }
        }
        guard isCurrent(window) else { throw HandError.actionFailed(ChatObservation.changed) }
        return matches
    }
}

extension SwiftAXSnapshotEngine: ActiveDocumentProviding {
    func activeDocument(pid: pid_t) -> String? {
        guard !Task.isCancelled, isAccessibilityTrusted(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let window = AXQuick.element(AXQuick.attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as String))
        else { return nil }
        let doc = copyStringAttribute(window, kAXDocumentAttribute)
        if let doc, TabDestination.allowed(doc) || URL(string: doc)?.isFileURL == true { return doc }
        // Chromium may expose the address only on the top-level web area.
        var queue = [window]
        var i = 0
        while i < queue.count && i < 100 {
            guard !Task.isCancelled else { return nil }
            let element = queue[i]
            i += 1
            if copyStringAttribute(element, kAXRoleAttribute) == "AXWebArea" { return address(element) }
            if queue.count < 100 { queue.append(contentsOf: AXQuick.children(element).prefix(100 - queue.count)) }
        }
        return nil
    }
}
