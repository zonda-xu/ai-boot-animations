// GPT 开机动画 — Codex 对当前回复发出的屏幕阅读器状态通知。
import ApplicationServices
import Foundation

enum ResponseConnection: String {
    case permission = "需要辅助功能授权"
    case window = "等待当前 Codex 窗口"
    case connecting = "正在连接对话界面"
    case waiting = "已连接，等待新文字"
}

enum ResponseAnnouncement {
    case began, progress, finished, finishedWithText

    static func classify(_ label: String) -> Self? {
        switch label {
        case "Response started", "回复已开始", "回覆已開始", "已開始回覆":
            return .began
        case "Response complete", "回复已完成", "回覆已完成", "回覆完畢":
            return .finished
        default:
            for prefix in ["Response complete: ", "回复已完成：", "回覆完成："]
                where label.hasPrefix(prefix) && label.count > prefix.count {
                return .finishedWithText
            }
            for prefix in ["Response: ", "回复：", "回覆："]
                where label.hasPrefix(prefix) && label.count > prefix.count {
                return .progress
            }
            return nil
        }
    }

    static func read(_ attribute: (String) -> String?) -> (status: Self, hash: Int)? {
        for key in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let label = attribute(key), let status = classify(label) {
                return (status, label.hashValue)
            }
        }
        return nil
    }
}

// A persistent progress announcement is not evidence of additional text.
// Codex publishes fresh progress at five-second intervals.
struct ResponsePulse {
    private var currentRegion: Int?
    private var previousStatus: ResponseAnnouncement?
    private var previousRevision: Int?
    private var played = false
    private var lastProgress: TimeInterval?

    mutating func update(_ status: ResponseAnnouncement?, region: Int?, revision: Int?,
                         now: TimeInterval, liveChange: Bool = false) -> (active: Bool, started: Bool) {
        guard let status, let region else {
            self = Self()
            return (false, false)
        }
        let newRegion = region != currentRegion
        if newRegion {
            self = Self()
            currentRegion = region
        }
        var started = false
        // The poll and the AX observer can deliver the same revision in either order.
        // Consume the first live notification even if the poll already baselined it.
        if status != previousStatus || revision != previousRevision || (liveChange && !played) {
            switch status {
            case .began:
                played = false
                lastProgress = nil
            case .progress:
                if !newRegion || liveChange {
                    lastProgress = now
                    started = !played
                }
            case .finished, .finishedWithText:
                let sawNewText = liveChange || previousStatus == .began || previousStatus == .progress
                started = !played && sawNewText && status == .finishedWithText
                lastProgress = nil
            }
            if started { played = true }
            previousStatus = status
            previousRevision = revision
        }
        return (lastProgress.map { now - $0 <= 7 } ?? false, started)
    }
}

private struct ResponseTarget: Equatable {
    let pid: pid_t
    let number: Int
    let bounds: CGRect
}

// Chromium may post the announcement on its window instead of a change on the
// status element. Keep only a fingerprint to match to this document's live region.
private struct ResponseNotice {
    let source: AXUIElement
    let windowLabelHash: Int?
}

private func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
    return value
}

private func element(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

private func sameElement(_ lhs: AXUIElement?, _ rhs: AXUIElement) -> Bool {
    lhs.map { CFEqual($0, rhs) } ?? false
}

private func frame(of node: AXUIElement) -> CGRect? {
    guard let position = attribute(node, kAXPositionAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(),
          let size = attribute(node, kAXSizeAttribute),
          CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &p),
          AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
    return CGRect(origin: p, size: s)
}

private func matchesBounds(_ window: AXUIElement, _ bounds: CGRect) -> Bool {
    guard let actual = frame(of: window) else { return false }
    return abs(bounds.minX - actual.minX) < 2 && abs(bounds.minY - actual.minY) < 2 &&
           abs(bounds.width - actual.width) < 2 && abs(bounds.height - actual.height) < 2
}

// Confined to a serial worker. Only AX element identities and a process-local change
// fingerprint survive a sample; announcement strings are never logged or persisted.
private final class ResponseAXReader {
    private var pid: pid_t?
    private var application: AXUIElement?
    private var cachedWindow: AXUIElement?
    private var webArea: AXUIElement?
    private(set) var replayAnchor: AXUIElement?
    private var previousRegion: AXUIElement?
    private var previousText: AXUIElement?
    private var regionID = 0
    private var revision = 0
    private var previousHash: Int?
    private var pulse = ResponsePulse()
    private var recentReplays: [AXUIElement] = []
    private var observer: AXObserver?
    private let onEvent: (ResponseNotice) -> Void
    private var lastTrustCheck = -TimeInterval.infinity
    private var trusted = false
    private(set) var connection = ResponseConnection.window

    init(onEvent: @escaping (ResponseNotice) -> Void) { self.onEvent = onEvent }

    func reset() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        replayAnchor = nil
        recentReplays.removeAll()
        application = nil
        cachedWindow = nil
        webArea = nil
        pid = nil
        _ = clearSample()
    }

    private func clearSample() -> (Bool, Bool) {
        previousRegion = nil
        previousText = nil
        previousHash = nil
        pulse = ResponsePulse()
        return (false, false)
    }

    private func attach(_ newPID: pid_t) {
        reset()
        pid = newPID
        let app = AXUIElementCreateApplication(newPID)
        application = app
        AXUIElementSetMessagingTimeout(app, 0.12)
        // Electron's documented opt-in makes the rendered web accessibility tree available.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var ref: AXObserver?
        let result = AXObserverCreateWithInfoCallback(newPID, { _, source, name, info, context in
            guard let context else { return }
            let reader = Unmanaged<ResponseAXReader>.fromOpaque(context).takeUnretainedValue()
            var hash: Int?
            if name as String == kAXAnnouncementRequestedNotification {
                let value = (info as NSDictionary)[kAXAnnouncementKey]
                guard let label = (value as? String) ?? (value as? NSAttributedString)?.string,
                      ResponseAnnouncement.classify(label) != nil else { return }
                hash = label.hashValue
            }
            reader.onEvent(ResponseNotice(source: source, windowLabelHash: hash))
        }, &ref)
        guard result == .success, let ref else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let region = AXObserverAddNotification(ref, app, "AXLiveRegionChanged" as CFString, context)
        let window = AXObserverAddNotification(ref, app, kAXAnnouncementRequestedNotification as CFString, context)
        if region == .success || window == .success {
            observer = ref
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(ref), .commonModes)
        }
    }

    private func focusedTarget(_ app: AXUIElement, _ target: ResponseTarget) -> AXUIElement? {
        guard let window = element(attribute(app, kAXFocusedWindowAttribute)) else { return nil }
        if let number = attribute(window, "AXWindowNumber") as? NSNumber {
            return number.intValue == target.number ? window : nil
        }
        guard matchesBounds(window, target.bounds),
              let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              !windows.contains(where: { !CFEqual($0, window) && matchesBounds($0, target.bounds) })
        else { return nil }
        return window
    }

    // The installed Codex exposes a ProseMirror AXTextArea inside ComposerLayoutBody.
    // Inspect roles and DOM markers only on a click, never the editor's value.
    private func isComposerEditor(_ node: AXUIElement) -> Bool {
        let keys = [kAXRoleAttribute, "AXDOMClassList", "AXDOMIdentifier"] as CFArray
        var current = node
        var insideEditor = false
        for _ in 0..<10 {
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(current, keys, [], &raw) == .success,
                  let values = raw as? [Any], values.count == 3, let role = values[0] as? String else { break }
            let classes = values[1] as? [String] ?? []
            if role == kAXTextAreaRole || role == kAXTextFieldRole {
                if values[2] as? String == "prompt-textarea" { return true }
                insideEditor = role == kAXTextAreaRole || classes.contains("ProseMirror")
            }
            if insideEditor && classes.contains(where: { $0.hasPrefix("ComposerLayoutBody-") || $0 == "group/composer" }) { return true }
            guard role != "AXWebArea", role != kAXWindowRole,
                  let parent = element(attribute(current, kAXParentAttribute)), !CFEqual(current, parent) else { break }
            current = parent
        }
        return false
    }

    func clickedComposer(at point: CGPoint, in target: ResponseTarget) -> Bool {
        guard trusted, pid == target.pid, let app = application, let window = focusedTarget(app, target) else { return false }
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit {
            if belongsToWindow(hit, window) && isComposerEditor(hit) { return true }
            guard let role = attribute(hit, kAXRoleAttribute) as? String,
                  [kAXWindowRole, kAXGroupRole, "AXWebArea", kAXApplicationRole].contains(role) else { return false }
        }
        // Some Chromium views return the containing group when clicking empty editor space.
        guard let focused = element(attribute(app, kAXFocusedUIElementAttribute)),
              frame(of: focused)?.contains(point) == true, belongsToWindow(focused, window) else { return false }
        return isComposerEditor(focused)
    }

    private func locateWebArea(_ window: AXUIElement) -> AXUIElement? {
        // Search the Electron window chrome only. Never descend into the conversation.
        var pending = [window], index = 0
        while index < pending.count && index < 64 {
            let node = pending[index]
            index += 1
            if attribute(node, kAXRoleAttribute) as? String == "AXWebArea" { return node }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children.prefix(64 - pending.count))
            }
        }
        return nil
    }

    private func liveRegions(_ root: AXUIElement) -> [AXUIElement]? {
        // Chromium does not wrap a backward search started at the root. Begin
        // at the last accessible descendant without materializing its siblings.
        var end = root
        for _ in 0..<32 {
            var count = 0
            guard AXUIElementGetAttributeValueCount(end, kAXChildrenAttribute as CFString, &count) == .success,
                  count > 0 else { break }
            var children: CFArray?
            guard AXUIElementCopyAttributeValues(end, kAXChildrenAttribute as CFString,
                                                  count - 1, 1, &children) == .success,
                  let child = (children as? [AXUIElement])?.first else { break }
            end = child
        }
        let query: NSDictionary = ["AXSearchKey": "AXLiveRegionSearchKey", "AXStartElement": end,
                                   "AXDirection": "AXDirectionPrevious", "AXResultsLimit": 24]
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(root, "AXUIElementsForSearchPredicate" as CFString,
                                                         query, &result) == .success else { return nil }
        return result as? [AXUIElement]
    }

    // A live notification can arrive from the status itself or its static text.
    // Resolve only that element and its enclosing window, even when an Electron
    // view doesn't implement the optional AX search predicate.
    private func notifiedStatus(_ source: AXUIElement?, in window: AXUIElement) -> AXUIElement? {
        guard let source else { return nil }
        let node: AXUIElement
        if attribute(source, kAXRoleAttribute) as? String == kAXStaticTextRole {
            guard let parent = element(attribute(source, kAXParentAttribute)) else { return nil }
            node = parent
        } else {
            node = source
        }
        guard attribute(node, kAXSubroleAttribute) as? String == "AXApplicationStatus",
              belongsToWindow(node, window) else { return nil }
        return node
    }

    private func belongsToWindow(_ node: AXUIElement, _ window: AXUIElement) -> Bool {
        if let owner = element(attribute(node, kAXWindowAttribute)) { return CFEqual(owner, window) }
        var ancestor = node
        for _ in 0..<32 {
            guard let parent = element(attribute(ancestor, kAXParentAttribute)) else { break }
            if CFEqual(parent, window) { return true }
            if CFEqual(ancestor, parent) { break }
            ancestor = parent
        }
        return false
    }

    func sample(_ target: ResponseTarget, notices: [ResponseNotice]) -> (Bool, Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastTrustCheck > 2 {
            trusted = AXIsProcessTrusted()
            lastTrustCheck = now
        }
        guard trusted else {
            if application != nil { reset() }
            connection = .permission
            return (false, false)
        }
        if pid != target.pid { attach(target.pid) }
        guard let app = application, let window = focusedTarget(app, target) else {
            replayAnchor = nil
            connection = .window
            return clearSample()
        }
        if !sameElement(cachedWindow, window) {
            replayAnchor = nil
            cachedWindow = window
            webArea = nil
            _ = clearSample()
        }
        if webArea == nil { webArea = locateWebArea(window) }
        let searched = webArea.flatMap(liveRegions)
        if searched == nil { webArea = nil }
        var notifiedRegions: [AXUIElement] = []
        var windowLabels: Set<Int> = []
        for notice in notices.reversed() {
            if let hash = notice.windowLabelHash {
                if CFEqual(notice.source, window) || belongsToWindow(notice.source, window) {
                    windowLabels.insert(hash)
                }
            } else if let node = notifiedStatus(notice.source, in: window),
                      !notifiedRegions.contains(where: { CFEqual($0, node) }) {
                notifiedRegions.append(node)
            }
        }
        var regions = notifiedRegions + (searched ?? []).filter { node in
            !notifiedRegions.contains(where: { CFEqual($0, node) })
        }
        // Keep following a directly observed status when search is unavailable.
        // A detached element loses its AXWindow as soon as the chat is unmounted.
        if searched == nil, let previousRegion, !regions.contains(where: { CFEqual($0, previousRegion) }),
           belongsToWindow(previousRegion, window) {
            regions.append(previousRegion)
        }
        connection = searched != nil || !regions.isEmpty ? .waiting : .connecting
        if let anchor = replayAnchor, !regions.contains(where: { CFEqual($0, anchor) }),
           !belongsToWindow(anchor, window) {
            replayAnchor = nil
        }
        // Chromium returns the last (newest) live regions first. The assistant's
        // announcer is an atomic sr-only status whose only child is static text.
        let keys = [kAXSubroleAttribute, "AXDOMClassList", kAXChildrenAttribute] as CFArray
        var selected: (AXUIElement, AXUIElement, ResponseAnnouncement, Int)?
        for region in regions {
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(region, keys, [], &raw) == .success,
                  let values = raw as? [Any], values.count == 3,
                  values[0] as? String == "AXApplicationStatus" else { continue }
            if let classes = values[1] as? [String], !classes.isEmpty, !classes.contains("sr-only") { continue }
            let children = values[2] as? [AXUIElement] ?? []
            let child = children.first ?? region
            guard children.count <= 1, children.isEmpty || attribute(child, kAXRoleAttribute) as? String == kAXStaticTextRole else { continue }
            let childLabel = ResponseAnnouncement.read { attribute(child, $0) as? String }
            guard let (status, hash) = childLabel ?? (children.isEmpty ? nil : ResponseAnnouncement.read {
                attribute(region, $0) as? String
            }) else { continue }
            let matchesWindowNotice = windowLabels.contains(hash)
            if selected == nil || matchesWindowNotice { selected = (region, child, status, hash) }
            if windowLabels.isEmpty || matchesWindowNotice { break }
        }
        guard let (region, child, status, hash) = selected else { return clearSample() }
        if !sameElement(previousRegion, region) {
            regionID &+= 1
            previousRegion = region
        }
        if hash != previousHash || !sameElement(previousText, child) {
            revision &+= 1
            previousText = child
            previousHash = hash
        }
        let liveChange = windowLabels.contains(hash) || notifiedRegions.contains(where: { CFEqual($0, region) })
        let change = pulse.update(status, region: regionID, revision: revision, now: now, liveChange: liveChange)
        if status == .began && liveChange { recentReplays.removeAll { CFEqual($0, region) } }
        guard change.started, !recentReplays.contains(where: { CFEqual($0, region) }) else {
            return (change.active, false)
        }
        replayAnchor = region
        recentReplays.append(region)
        if recentReplays.count > 32 { recentReplays.removeFirst() }
        return change
    }
}

final class VisibleResponseMonitor {
    private let queue = DispatchQueue(label: "boot-animation.response-accessibility", qos: .utility)
    private let onChange: (Bool, Bool) -> Void
    var onSourceDetached: (() -> Void)?
    var onConnectionChange: ((ResponseConnection) -> Void)?
    private(set) var connection = ResponseConnection.window
    private var hasReplayAnchor = false
    private var pendingNotices: [ResponseNotice] = []
    private lazy var reader = ResponseAXReader { [weak self] notice in
        guard let self, self.target != nil else { return }
        self.pendingNotices.removeAll { CFEqual($0.source, notice.source) && $0.windowLabelHash == notice.windowLabelHash }
        if self.pendingNotices.count == 16 { self.pendingNotices.removeFirst() }
        self.pendingNotices.append(notice)
        self.poll(after: 0.08)
    }
    private var target: ResponseTarget?
    private var generation = 0
    private var inFlight = false
    private var lastPoll = -TimeInterval.infinity
    private var active = false

    init(onChange: @escaping (Bool, Bool) -> Void) { self.onChange = onChange }

    // Call on the main thread with the window's unflipped CG (top-left origin) bounds.
    func track(pid: pid_t, windowNumber: Int, frame: CGRect) {
        let next = ResponseTarget(pid: pid, number: windowNumber, bounds: frame)
        if target?.pid != pid || target?.number != windowNumber { stop() }
        target = next
        poll(after: 0.4)
    }

    func onComposerClick(at point: CGPoint, perform: @escaping () -> Void) {
        guard let target, target.bounds.contains(point) else { return }
        let generation = self.generation
        let reader = self.reader
        queue.async { [weak self] in
            guard reader.clickedComposer(at: point, in: target) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, self.target == target else { return }
                perform()
            }
        }
    }

    func stop() {
        guard target != nil else { return }
        target = nil
        pendingNotices.removeAll()
        generation &+= 1
        lastPoll = -.infinity
        let reader = self.reader
        queue.async { reader.reset() }
        if hasReplayAnchor { hasReplayAnchor = false; onSourceDetached?() }
        if active { active = false; onChange(false, false) }
    }

    private func poll(after interval: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let target, !inFlight, now - lastPoll >= interval else { return }
        inFlight = true
        lastPoll = now
        let generation = self.generation
        let reader = self.reader
        let notices = pendingNotices
        pendingNotices.removeAll(keepingCapacity: true)
        queue.async { [weak self] in
            let oldAnchor = reader.replayAnchor
            let (active, started) = reader.sample(target, notices: notices)
            let connection = reader.connection
            let hasAnchor = reader.replayAnchor != nil
            let detached = oldAnchor.map { !sameElement(reader.replayAnchor, $0) } ?? false
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.inFlight = false
                guard generation == self.generation else { return }
                if self.connection != connection {
                    self.connection = connection
                    self.onConnectionChange?(connection)
                }
                if self.hasReplayAnchor && detached { self.onSourceDetached?() }
                self.hasReplayAnchor = hasAnchor
                if self.active != active || started {
                    self.active = active
                    self.onChange(active, started)
                }
            }
        }
    }
}
