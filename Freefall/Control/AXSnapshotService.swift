import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct AXNodeSummary: Identifiable, Sendable {
    let id: String
    let depth: Int
    let role: String
    let title: String
    let valuePreview: String
    let frame: CGRect?
    let actions: [String]
    let enabled: Bool
    let focused: Bool

    var formattedLine: String {
        let indent = String(repeating: "  ", count: min(depth, 10))
        var parts: [String] = ["[\(id)]", role]
        if !title.isEmpty {
            parts.append("\"\(title)\"")
        } else if !valuePreview.isEmpty {
            parts.append("val=\"\(valuePreview)\"")
        }
        if let frame {
            parts.append(
                String(
                    format: "(x=%d,y=%d,w=%d,h=%d)",
                    Int(frame.origin.x.rounded()),
                    Int(frame.origin.y.rounded()),
                    Int(frame.size.width.rounded()),
                    Int(frame.size.height.rounded())
                )
            )
        }
        if focused {
            parts.append("[focused]")
        }
        if !enabled {
            parts.append("[disabled]")
        }
        if !actions.isEmpty {
            parts.append("actions=[\(actions.joined(separator: ","))]")
        }
        return indent + parts.joined(separator: " ")
    }
}

struct AXSnapshot: Sendable {
    let appName: String
    let bundleID: String
    let pid: pid_t
    let windowTitle: String
    let focusedRole: String
    let selectedText: String
    let nodes: [AXNodeSummary]
    let durationMs: Double
    let truncated: Bool

    var compactTree: String {
        var header = "App: \(appName) (\(bundleID))"
        if !windowTitle.isEmpty {
            header += " | Window: \"\(windowTitle)\""
        }
        if !focusedRole.isEmpty {
            header += " | Focused: \(focusedRole)"
        }
        header += String(format: " | %d nodes in %.1f ms%@", nodes.count, durationMs, truncated ? " (truncated)" : "")
        if !selectedText.isEmpty {
            header += "\nSelected: \"\(selectedText)\""
        }
        guard !nodes.isEmpty else {
            return header + "\n(no accessible nodes captured)"
        }
        return header + "\n" + nodes.map(\.formattedLine).joined(separator: "\n")
    }
}

struct VisibleYouTubeVideo: Sendable, Equatable {
    let index: Int
    let videoID: String
    let title: String
    let position: String
    let frame: CGRect?
}

@MainActor
final class AXSnapshotService {
    private let maxDepth = 25
    private let maxNodes = 600
    private let maxWebNodes = 300
    private let timeBudgetSeconds: TimeInterval = 0.150

    private var elementMap: [String: AXUIElement] = [:]
    private(set) var lastSnapshot: AXSnapshot?
    private(set) var lastExternalApp: NSRunningApplication?
    private(set) var lastVisibleYouTubeVideos: [VisibleYouTubeVideo] = []
    private(set) var lastVisibleVideosPID: pid_t = 0
    private(set) var lastVisibleVideosAt: Date = .distantPast
    private var activationObserver: NSObjectProtocol?

    init() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPID {
            lastExternalApp = front
        }

        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            guard app.processIdentifier != ownPID else { return }
            Task { @MainActor [weak self] in
                self?.lastExternalApp = app
            }
        }
    }

    func stopObserving() {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    func element(for id: String) -> AXUIElement? {
        elementMap[id]
    }

    func rememberExternalApp(_ app: NSRunningApplication) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard app.processIdentifier != ownPID else { return }
        lastExternalApp = app
    }

    func captureLastExternalApp() -> AXSnapshot? {
        guard let target = lastExternalApp ?? NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return capture(app: target)
    }

    func captureFrontmostApp() -> AXSnapshot? {
        guard let target = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return capture(app: target)
    }

    /// Captures a viewport-aware, privacy-safe summary of the user's active external app/screen
    /// (app, window title, browser URL, focused control, selected text, scroll %, headings,
    /// key buttons, AND visibly on-screen YouTube videos sorted top-to-bottom / left-to-right
    /// with spatial position tags like [top-left], [top-right], [bottom-left] and video IDs).
    /// Also caches the exact visible video list so `openYouTubeSearchResult(index:)` matches 1-to-1.
    func captureScreenContextAsync() async -> (context: String?, appName: String, durationMs: Double) {
        guard AccessibilityPermissions.isTrusted else {
            return (nil, "none", 0)
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let target: NSRunningApplication? = {
            if let last = lastExternalApp, !last.isTerminated, last.processIdentifier != ownPID {
                return last
            }
            if let front = NSWorkspace.shared.frontmostApplication, !front.isTerminated, front.processIdentifier != ownPID {
                return front
            }
            return nil
        }()
        guard let target else {
            return (nil, "none", 0)
        }

        let pid = target.processIdentifier
        let appName = target.localizedName ?? "App"
        let bundleID = target.bundleIdentifier ?? "unknown"

        let result = await Task.detached(priority: .userInitiated) {
            let start = ProcessInfo.processInfo.systemUptime
            let built = Self.buildCompactScreenContext(pid: pid, appName: appName, bundleID: bundleID)
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
            return (built.context, built.videos, ms)
        }.value

        if !result.1.isEmpty {
            lastVisibleYouTubeVideos = result.1
            lastVisibleVideosPID = pid
            lastVisibleVideosAt = Date()
        } else if lastVisibleVideosPID == pid {
            lastVisibleYouTubeVideos = []
        }

        return (result.0, appName, result.2)
    }

    func cachedVisibleVideo(index: Int, maxAgeSeconds: TimeInterval = 30.0) -> VisibleYouTubeVideo? {
        guard index >= 1,
              Date().timeIntervalSince(lastVisibleVideosAt) <= maxAgeSeconds,
              index <= lastVisibleYouTubeVideos.count else {
            return nil
        }
        return lastVisibleYouTubeVideos[index - 1]
    }

    private nonisolated static let browserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "org.mozilla.firefox"
    ]

    private nonisolated static func buildCompactScreenContext(
        pid: pid_t,
        appName: String,
        bundleID: String
    ) -> (context: String?, videos: [VisibleYouTubeVideo]) {
        guard AXIsProcessTrusted() else { return (nil, []) }
        let isBrowser = browserBundleIDs.contains(bundleID)
        let deadline = ProcessInfo.processInfo.systemUptime + (isBrowser ? 0.22 : 0.10)
        let maxVisited = isBrowser ? 2800 : 600

        let appElement = AXUIElementCreateApplication(pid)
        var winVal: CFTypeRef?
        let rootElement: AXUIElement
        var windowTitle = ""
        var winFrame: CGRect?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
           let winVal,
           CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            rootElement = winVal as! AXUIElement
            windowTitle = axString(rootElement, kAXTitleAttribute as CFString)
            winFrame = axFrame(rootElement)
        } else {
            rootElement = appElement
        }

        // Exclude browser tab bar / toolbar / sticky header from the visible content viewport.
        let viewportRect: CGRect? = winFrame.map { wf in
            let topInset = isBrowser ? min(115.0, max(72.0, wf.height * 0.14)) : 28.0
            let h = max(120.0, wf.height - topInset)
            return CGRect(x: wf.origin.x, y: wf.origin.y + topInset, width: wf.width, height: h)
        }

        // Focused element metadata (strictly skip secure/password fields!)
        var focusedDesc = ""
        var selectedText = ""
        var focusedVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedVal) == .success,
           let focusedVal,
           CFGetTypeID(focusedVal) == AXUIElementGetTypeID() {
            let fEl = focusedVal as! AXUIElement
            let fRole = axString(fEl, kAXRoleAttribute as CFString)
            let fSubrole = axString(fEl, kAXSubroleAttribute as CFString)
            let isSecure = fRole == "AXSecureTextField" || fSubrole == "AXSecureTextField"
            let fLabel = firstNonEmptyStatic(
                axString(fEl, kAXTitleAttribute as CFString),
                axString(fEl, kAXDescriptionAttribute as CFString)
            )
            if !fRole.isEmpty {
                focusedDesc = isSecure
                    ? "AXSecureTextField (redacted)"
                    : (fLabel.isEmpty ? fRole : "\(fRole) \"\(truncateStatic(fLabel, limit: 50))\"")
            }
            if !isSecure {
                selectedText = truncateStatic(axString(fEl, kAXSelectedTextAttribute as CFString), limit: 240)
            }
        }

        struct RawVideoEntry {
            var videoID: String
            var title: String
            var frame: CGRect?
            var area: CGFloat
        }

        var pageURL = ""
        var scrollPct: Int?
        var headings: [String] = []
        var buttons: [String] = []
        var textSnippets: [String] = []
        var seenHeadings = Set<String>()
        var seenButtons = Set<String>()
        var seenText = Set<String>()
        var videoByID: [String: RawVideoEntry] = [:]
        var videoOrder: [String] = []
        var totalTextChars = 0
        var visited = 0

        let skipButtonNoise: Set<String> = [
            "close", "minimize", "zoom", "full screen button", "close button", "minimize button", "zoom button"
        ]

        func isVisibleInViewport(_ rect: CGRect?) -> Bool {
            guard let vp = viewportRect, let r = rect else { return true }
            guard r.width >= 12, r.height >= 8 else { return false }
            let inter = r.intersection(vp)
            return !inter.isNull && inter.height >= 6 && inter.width >= 20
        }

        func walk(_ el: AXUIElement, depth: Int, inWebArea: Bool) {
            guard depth <= 40, visited < maxVisited, ProcessInfo.processInfo.systemUptime < deadline else { return }
            visited += 1

            let role = axString(el, kAXRoleAttribute as CFString)
            if role == "AXSecureTextField" { return }
            let nextInWeb = inWebArea || role == "AXWebArea"

            if role == "AXWebArea", pageURL.isEmpty {
                let u = axURLString(el, kAXURLAttribute as CFString)
                if !u.isEmpty { pageURL = u }
            }

            if isBrowser && pageURL.isEmpty && !inWebArea && (role == "AXTextField" || role == "AXComboBox") {
                let desc = axString(el, kAXDescriptionAttribute as CFString).lowercased()
                let ident = axString(el, kAXIdentifierAttribute as CFString).lowercased()
                if desc.contains("address") || desc.contains("location") || ident.contains("address") || ident.contains("url") {
                    let val = axString(el, kAXValueAttribute as CFString)
                    if val.hasPrefix("http://") || val.hasPrefix("https://") || val.contains(".") {
                        pageURL = val
                    }
                }
            }

            if scrollPct == nil && role == "AXScrollArea" && (!isBrowser || nextInWeb) {
                var sbVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXVerticalScrollBarAttribute as CFString, &sbVal) == .success,
                   let sbVal,
                   CFGetTypeID(sbVal) == AXUIElementGetTypeID() {
                    var vRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(sbVal as! AXUIElement, kAXValueAttribute as CFString, &vRef) == .success,
                       let num = vRef as? NSNumber {
                        scrollPct = Int((min(1.0, max(0.0, num.doubleValue)) * 100.0).rounded())
                    }
                }
            }

            if role == "AXLink", isBrowser {
                let u = axURLString(el, kAXURLAttribute as CFString)
                if let vid = extractYouTubeIDStatic(from: u) {
                    let rawTitle = truncateStatic(firstNonEmptyStatic(
                        axString(el, kAXTitleAttribute as CFString),
                        axString(el, kAXDescriptionAttribute as CFString)
                    ), limit: 95)
                    let rect = axFrame(el)
                    let area = (rect?.width ?? 0) * (rect?.height ?? 0)
                    if var existing = videoByID[vid] {
                        // Prefer the cleaner/longer human title (avoid bare timestamps like "12:34").
                        if isBetterVideoTitle(rawTitle, than: existing.title) {
                            existing.title = rawTitle
                        }
                        if area > existing.area {
                            existing.frame = rect
                            existing.area = area
                        }
                        videoByID[vid] = existing
                    } else {
                        videoByID[vid] = RawVideoEntry(videoID: vid, title: rawTitle, frame: rect, area: area)
                        videoOrder.append(vid)
                    }
                }
            } else if role == "AXHeading", headings.count < 5 {
                let rect = axFrame(el)
                if !isBrowser || isVisibleInViewport(rect) {
                    let h = truncateStatic(firstNonEmptyStatic(
                        axString(el, kAXTitleAttribute as CFString),
                        axString(el, kAXValueAttribute as CFString)
                    ), limit: 90)
                    let key = h.lowercased()
                    if h.count >= 2 && seenHeadings.insert(key).inserted {
                        headings.append(h)
                    }
                }
            } else if role == "AXButton", buttons.count < 12 && (!isBrowser || nextInWeb || buttons.count < 6) {
                let b = truncateStatic(firstNonEmptyStatic(
                    axString(el, kAXTitleAttribute as CFString),
                    axString(el, kAXDescriptionAttribute as CFString)
                ), limit: 50)
                let key = b.lowercased()
                let isPlayerBtn = key.contains("pause") || key.contains("play") || key.contains("mute") || key.contains("skip") || key.contains("full screen") || key.contains("caption")
                if b.count >= 2 && !skipButtonNoise.contains(key) && seenButtons.insert(key).inserted {
                    if isPlayerBtn || !isBrowser || isVisibleInViewport(axFrame(el)) {
                        buttons.append(b)
                    }
                }
            } else if role == "AXStaticText", textSnippets.count < 6, totalTextChars < 420 {
                let rect = axFrame(el)
                if !isBrowser || isVisibleInViewport(rect) {
                    let txt = truncateStatic(axString(el, kAXValueAttribute as CFString), limit: 120)
                    let key = txt.lowercased()
                    if txt.count >= 8 && !seenHeadings.contains(key) && seenText.insert(key).inserted {
                        textSnippets.append(txt)
                        totalTextChars += txt.count
                    }
                }
            } else if !isBrowser && (role == "AXTextArea" || role == "AXTextField"), textSnippets.count < 5, totalTextChars < 400 {
                let subrole = axString(el, kAXSubroleAttribute as CFString)
                if subrole != "AXSecureTextField" {
                    let txt = truncateStatic(axString(el, kAXValueAttribute as CFString), limit: 160)
                    let key = txt.lowercased()
                    if txt.count >= 4 && seenText.insert(key).inserted {
                        textSnippets.append(txt)
                        totalTextChars += txt.count
                    }
                }
            }

            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else {
                return
            }
            for child in children {
                if visited >= maxVisited || ProcessInfo.processInfo.systemUptime >= deadline { return }
                walk(child, depth: depth + 1, inWebArea: nextInWeb)
            }
        }

        walk(rootElement, depth: 0, inWebArea: false)

        // Build spatially sorted list of visibly on-screen YouTube videos.
        let rawAll = videoOrder.compactMap { videoByID[$0] }.filter { !$0.title.isEmpty && !isTimestampOnly($0.title) }
        let visibleVideosRaw: [RawVideoEntry]
        if let vp = viewportRect {
            let onScreen = rawAll.filter { entry in
                guard let r = entry.frame else { return false }
                guard r.width >= 30, r.height >= 12 else { return false }
                let inter = r.intersection(vp)
                return !inter.isNull && inter.height >= 10 && inter.width >= 30
            }
            visibleVideosRaw = onScreen.isEmpty ? Array(rawAll.prefix(10)) : onScreen
        } else {
            visibleVideosRaw = Array(rawAll.prefix(10))
        }

        let sortedRaw = visibleVideosRaw.sorted { a, b in
            guard let fa = a.frame, let fb = b.frame else { return false }
            if abs(fa.midY - fb.midY) < 90 {
                return fa.minX < fb.minX
            }
            return fa.minY < fb.minY
        }

        let visibleVideos: [VisibleYouTubeVideo] = sortedRaw.prefix(12).enumerated().map { idx, entry in
            let pos = spatialLabel(for: entry.frame, in: viewportRect)
            return VisibleYouTubeVideo(
                index: idx + 1,
                videoID: entry.videoID,
                title: entry.title,
                position: pos,
                frame: entry.frame
            )
        }

        var lines: [String] = []
        lines.append("App: \(appName) (\(bundleID))")
        if !windowTitle.isEmpty {
            lines.append("Window: \(truncateStatic(windowTitle, limit: 120))")
        }
        if !pageURL.isEmpty {
            lines.append("URL: \(truncateStatic(pageURL, limit: 160))")
        }
        if !focusedDesc.isEmpty {
            lines.append("Focused: \(focusedDesc)")
        }
        if let scrollPct {
            lines.append("Scroll: \(scrollPct)%")
        }
        if !selectedText.isEmpty {
            lines.append("Selected text: \"\(selectedText)\"")
        }
        if !headings.isEmpty {
            lines.append("Headings: " + headings.joined(separator: " | "))
        }
        if !visibleVideos.isEmpty {
            lines.append("Visible videos (on screen right now):")
            for v in visibleVideos {
                let tag = v.position.isEmpty ? "" : "[\(v.position)] "
                lines.append("#\(v.index) \(tag)\(v.title) (id=\(v.videoID))")
            }
        }
        if !buttons.isEmpty {
            lines.append("Buttons: " + buttons.joined(separator: " | "))
        }
        if !textSnippets.isEmpty {
            lines.append("Visible text: " + textSnippets.joined(separator: " / "))
        }
        return (lines.joined(separator: "\n"), visibleVideos)
    }

    /// Public helper used by ActionExecutor so video selection by 1-based index matches the
    /// exact viewport-sorted list shown to Gemma.
    nonisolated static func collectVisibleYouTubeVideos(
        pid: pid_t,
        maxVisited: Int = 2800,
        timeoutSeconds: TimeInterval = 0.45
    ) -> [VisibleYouTubeVideo] {
        guard AXIsProcessTrusted() else { return [] }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        let appElement = AXUIElementCreateApplication(pid)
        var winVal: CFTypeRef?
        let rootElement: AXUIElement
        var winFrame: CGRect?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
           let winVal,
           CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            rootElement = winVal as! AXUIElement
            winFrame = axFrame(rootElement)
        } else {
            rootElement = appElement
        }
        let viewportRect: CGRect? = winFrame.map { wf in
            let topInset = min(115.0, max(72.0, wf.height * 0.14))
            return CGRect(x: wf.origin.x, y: wf.origin.y + topInset, width: wf.width, height: max(120.0, wf.height - topInset))
        }

        var visited = 0
        var videoByID: [String: (title: String, frame: CGRect?, area: CGFloat)] = [:]
        var videoOrder: [String] = []

        func walk(_ el: AXUIElement, depth: Int) {
            guard depth <= 40, visited < maxVisited, ProcessInfo.processInfo.systemUptime < deadline else { return }
            visited += 1
            let role = axString(el, kAXRoleAttribute as CFString)
            if role == "AXLink" {
                let u = axURLString(el, kAXURLAttribute as CFString)
                if let vid = extractYouTubeIDStatic(from: u) {
                    let rawTitle = truncateStatic(firstNonEmptyStatic(
                        axString(el, kAXTitleAttribute as CFString),
                        axString(el, kAXDescriptionAttribute as CFString)
                    ), limit: 95)
                    let rect = axFrame(el)
                    let area = (rect?.width ?? 0) * (rect?.height ?? 0)
                    if var existing = videoByID[vid] {
                        if isBetterVideoTitle(rawTitle, than: existing.title) { existing.title = rawTitle }
                        if area > existing.area { existing.frame = rect; existing.area = area }
                        videoByID[vid] = existing
                    } else {
                        videoByID[vid] = (rawTitle, rect, area)
                        videoOrder.append(vid)
                    }
                }
            }
            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else { return }
            for child in children {
                if visited >= maxVisited || ProcessInfo.processInfo.systemUptime >= deadline { return }
                walk(child, depth: depth + 1)
            }
        }

        walk(rootElement, depth: 0)
        let rawAll = videoOrder.compactMap { vid -> (String, String, CGRect?)? in
            guard let item = videoByID[vid], !item.title.isEmpty, !isTimestampOnly(item.title) else { return nil }
            return (vid, item.title, item.frame)
        }
        let filtered: [(String, String, CGRect?)]
        if let vp = viewportRect {
            let onScreen = rawAll.filter { _, _, frame in
                guard let r = frame, r.width >= 30, r.height >= 12 else { return false }
                let inter = r.intersection(vp)
                return !inter.isNull && inter.height >= 10 && inter.width >= 30
            }
            filtered = onScreen.isEmpty ? rawAll : onScreen
        } else {
            filtered = rawAll
        }
        let sorted = filtered.sorted { a, b in
            guard let fa = a.2, let fb = b.2 else { return false }
            if abs(fa.midY - fb.midY) < 90 { return fa.minX < fb.minX }
            return fa.minY < fb.minY
        }
        return sorted.prefix(15).enumerated().map { idx, item in
            VisibleYouTubeVideo(
                index: idx + 1,
                videoID: item.0,
                title: item.1,
                position: spatialLabel(for: item.2, in: viewportRect),
                frame: item.2
            )
        }
    }

    private nonisolated static func spatialLabel(for frame: CGRect?, in viewport: CGRect?) -> String {
        guard let r = frame, let vp = viewport, vp.width > 0, vp.height > 0 else { return "" }
        let relX = min(1.0, max(0.0, (r.midX - vp.minX) / vp.width))
        let relY = min(1.0, max(0.0, (r.midY - vp.minY) / vp.height))
        let row = relY < 0.36 ? "top" : (relY < 0.68 ? "middle" : "bottom")
        let col = relX < 0.34 ? "left" : (relX < 0.67 ? "center" : "right")
        return "\(row)-\(col)"
    }

    private nonisolated static func extractYouTubeIDStatic(from rawURL: String) -> String? {
        guard !rawURL.isEmpty,
              let comps = URLComponents(string: rawURL),
              let host = comps.host?.lowercased(),
              host.contains("youtube.com") || host.contains("youtu.be") else { return nil }
        if comps.path == "/watch",
           let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
           v.count >= 6 {
            return v
        }
        if host.contains("youtu.be") {
            let trimmed = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed.count >= 6 { return trimmed }
        }
        return nil
    }

    private nonisolated static func isTimestampOnly(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return true }
        return t.range(of: #"^\d{1,2}:\d{2}(?::\d{2})?$"#, options: .regularExpression) != nil
    }

    private nonisolated static func isBetterVideoTitle(_ candidate: String, than existing: String) -> Bool {
        if candidate.isEmpty || isTimestampOnly(candidate) { return false }
        if existing.isEmpty || isTimestampOnly(existing) { return true }
        return candidate.count > existing.count
    }

    private nonisolated static func axFrame(_ element: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posVal, let sizeVal,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private nonisolated static func axString(_ element: AXUIElement, _ attr: CFString) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success,
              let s = value as? String else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func axURLString(_ element: AXUIElement, _ attr: CFString) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success, let value else { return "" }
        if let url = value as? URL { return url.absoluteString }
        if let nsURL = value as? NSURL { return nsURL.absoluteString ?? "" }
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ""
    }

    private nonisolated static func firstNonEmptyStatic(_ values: String...) -> String {
        for v in values where !v.isEmpty { return v }
        return ""
    }

    private nonisolated static func truncateStatic(_ s: String, limit: Int) -> String {
        let single = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > limit else { return single }
        return String(single.prefix(limit)) + "…"
    }

    func capture(app: NSRunningApplication) -> AXSnapshot? {
        guard AccessibilityPermissions.isTrusted else {
            return nil
        }

        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + timeBudgetSeconds
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        var windowTitle = ""
        let rootElement: AXUIElement
        if let focusedWindow = copyElementAttribute(appElement, kAXFocusedWindowAttribute as CFString) {
            rootElement = focusedWindow
            windowTitle = copyStringAttribute(focusedWindow, kAXTitleAttribute as CFString)
        } else {
            rootElement = appElement
        }

        var focusedRole = ""
        var selectedText = ""
        if let focusedEl = copyElementAttribute(appElement, kAXFocusedUIElementAttribute as CFString) {
            focusedRole = copyStringAttribute(focusedEl, kAXRoleAttribute as CFString)
            selectedText = truncate(copyStringAttribute(focusedEl, kAXSelectedTextAttribute as CFString), limit: 120)
        }

        var nodes: [AXNodeSummary] = []
        nodes.reserveCapacity(128)
        var newMap: [String: AXUIElement] = [:]
        newMap.reserveCapacity(128)
        var truncated = false
        var webNodeCount = 0

        walk(
            element: rootElement,
            depth: 0,
            inWebArea: false,
            deadline: deadline,
            nodes: &nodes,
            elementMap: &newMap,
            webNodeCount: &webNodeCount,
            truncated: &truncated
        )

        let durationMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
        let snapshot = AXSnapshot(
            appName: app.localizedName ?? "Unknown",
            bundleID: app.bundleIdentifier ?? "unknown",
            pid: pid,
            windowTitle: windowTitle,
            focusedRole: focusedRole,
            selectedText: selectedText,
            nodes: nodes,
            durationMs: durationMs,
            truncated: truncated
        )

        elementMap = newMap
        lastSnapshot = snapshot
        return snapshot
    }

    private func walk(
        element: AXUIElement,
        depth: Int,
        inWebArea: Bool,
        deadline: TimeInterval,
        nodes: inout [AXNodeSummary],
        elementMap: inout [String: AXUIElement],
        webNodeCount: inout Int,
        truncated: inout Bool
    ) {
        guard depth <= maxDepth else {
            truncated = true
            return
        }
        if nodes.count >= maxNodes || ProcessInfo.processInfo.systemUptime >= deadline {
            truncated = true
            return
        }
        if inWebArea && webNodeCount >= maxWebNodes {
            truncated = true
            return
        }

        let role = copyStringAttribute(element, kAXRoleAttribute as CFString)
        let frame = copyFrame(element)
        if let frame, (frame.width <= 0 || frame.height <= 0), depth > 0 {
            return
        }

        let title = firstNonEmpty(
            copyStringAttribute(element, kAXTitleAttribute as CFString),
            copyStringAttribute(element, kAXDescriptionAttribute as CFString),
            copyStringAttribute(element, kAXIdentifierAttribute as CFString)
        )
        let rawValue = copyStringAttribute(element, kAXValueAttribute as CFString)
        let valuePreview = truncate(rawValue, limit: 80)
        let actions = copyActionNames(element)
        let enabled = copyBoolAttribute(element, kAXEnabledAttribute as CFString) ?? true
        let focused = copyBoolAttribute(element, kAXFocusedAttribute as CFString) ?? false

        let isLayoutContainer = role == "AXGroup" || role == "AXScrollArea" || role == "AXSplitGroup" || role == "AXLayoutArea"
        let hasSignal = !title.isEmpty || !valuePreview.isEmpty || !actions.isEmpty || focused
        let shouldEmit = !role.isEmpty && (!isLayoutContainer || hasSignal)

        if shouldEmit {
            let id = "e\(nodes.count + 1)"
            let summary = AXNodeSummary(
                id: id,
                depth: depth,
                role: role,
                title: truncate(title, limit: 80),
                valuePreview: valuePreview,
                frame: frame,
                actions: actions,
                enabled: enabled,
                focused: focused
            )
            nodes.append(summary)
            elementMap[id] = element
            if inWebArea {
                webNodeCount += 1
            }
        }

        let nextInWeb = inWebArea || role == "AXWebArea"
        guard let children = copyChildren(element), !children.isEmpty else { return }
        for child in children {
            if nodes.count >= maxNodes || ProcessInfo.processInfo.systemUptime >= deadline {
                truncated = true
                return
            }
            if nextInWeb && webNodeCount >= maxWebNodes {
                truncated = true
                return
            }
            walk(
                element: child,
                depth: depth + 1,
                inWebArea: nextInWeb,
                deadline: deadline,
                nodes: &nodes,
                elementMap: &elementMap,
                webNodeCount: &webNodeCount,
                truncated: &truncated
            )
        }
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attr: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &value)
        guard err == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func copyChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        guard err == .success, let arr = value as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attr: CFString) -> String {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &value)
        guard err == .success, let value else { return "" }
        if let s = value as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private func copyBoolAttribute(_ element: AXUIElement, _ attr: CFString) -> Bool? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr, &value)
        guard err == .success, let num = value as? Bool else { return nil }
        return num
    }

    private func copyActionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(element, &names)
        guard err == .success, let arr = names as? [String] else { return [] }
        return arr
            .filter { $0 != "AXShowMenu" }
            .map { $0.hasPrefix("AX") ? String($0.dropFirst(2)).lowercased() : $0.lowercased() }
            .prefix(4)
            .map { $0 }
    }

    private func copyFrame(_ element: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        let pErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal)
        let sErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal)
        guard pErr == .success, sErr == .success,
              let posVal, let sizeVal,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        let okPos = AXValueGetValue(posVal as! AXValue, .cgPoint, &origin)
        let okSize = AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        guard okPos && okSize else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func firstNonEmpty(_ values: String...) -> String {
        for v in values where !v.isEmpty {
            return v
        }
        return ""
    }

    private func truncate(_ s: String, limit: Int) -> String {
        let single = s.replacingOccurrences(of: "\n", with: " ")
        guard single.count > limit else { return single }
        return String(single.prefix(limit)) + "…"
    }
}
