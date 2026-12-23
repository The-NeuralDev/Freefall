import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

@MainActor
enum ActionExecutor {
    /// Custom marker stamped onto synthetic events so TakeoverMonitor can distinguish
    /// Freefall actions from real user mouse/keyboard input.
    static let agentEventTag: Int64 = 0xF7EE_FA11

    private static let knownBundleIDs: [String: String] = [
        "notes": "com.apple.Notes",
        "apple notes": "com.apple.Notes",
        "safari": "com.apple.Safari",
        "finder": "com.apple.finder",
        "mail": "com.apple.mail",
        "messages": "com.apple.MobileSMS",
        "music": "com.apple.Music",
        "calendar": "com.apple.iCal",
        "reminders": "com.apple.reminders",
        "calculator": "com.apple.calculator",
        "terminal": "com.apple.Terminal",
        "textedit": "com.apple.TextEdit",
        "text edit": "com.apple.TextEdit",
        "preview": "com.apple.Preview",
        "photos": "com.apple.Photos",
        "settings": "com.apple.systempreferences",
        "system settings": "com.apple.systempreferences",
        "system preferences": "com.apple.systempreferences",
        "pages": "com.apple.iWork.Pages",
        "numbers": "com.apple.iWork.Numbers",
        "keynote": "com.apple.iWork.Keynote",
        "vscode": "com.microsoft.VSCode",
        "vs code": "com.microsoft.VSCode",
        "visual studio code": "com.microsoft.VSCode",
        "chrome": "com.google.Chrome",
        "google chrome": "com.google.Chrome",
        "arc": "company.thebrowser.Browser",
        "brave": "com.brave.Browser",
        "firefox": "org.mozilla.firefox",
        "slack": "com.tinyspeck.slackmacgap",
        "discord": "com.hnc.Discord",
        "spotify": "com.spotify.client",
        "xcode": "com.apple.dt.Xcode",
        "notion": "notion.id",
        "obsidian": "md.obsidian"
    ]

    private static let knownBrowserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "org.mozilla.firefox"
    ]

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "escape": CGKeyCode(kVK_Escape), "esc": CGKeyCode(kVK_Escape),
        "delete": CGKeyCode(kVK_Delete), "backspace": CGKeyCode(kVK_Delete),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "[": CGKeyCode(kVK_ANSI_LeftBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        "-": CGKeyCode(kVK_ANSI_Minus), "=": CGKeyCode(kVK_ANSI_Equal),
        "+": CGKeyCode(kVK_ANSI_Equal), ",": CGKeyCode(kVK_ANSI_Comma),
        ".": CGKeyCode(kVK_ANSI_Period), "/": CGKeyCode(kVK_ANSI_Slash)
    ]

    static func resolveAppURL(for rawName: String) -> URL? {
        let cleaned = normalizeAppName(rawName)
        guard !cleaned.isEmpty else { return nil }

        if let bundleID = knownBundleIDs[cleaned],
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url
        }

        let searchRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        let fm = FileManager.default
        let targetCompact = cleaned.replacingOccurrences(of: " ", with: "")
        var partialMatch: URL?

        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.pathExtension.lowercased() == "app" {
                let stem = url.deletingPathExtension().lastPathComponent.lowercased()
                let stemCompact = stem.replacingOccurrences(of: " ", with: "")
                if stem == cleaned || stemCompact == targetCompact {
                    return url
                }
                if partialMatch == nil && (stem.contains(cleaned) || stemCompact.contains(targetCompact)) {
                    partialMatch = url
                }
            }
        }
        return partialMatch
    }

    static func isKnownAppName(_ rawName: String) -> Bool {
        resolveAppURL(for: rawName) != nil
    }

    static func openApp(named rawName: String) async -> NSRunningApplication? {
        guard let url = resolveAppURL(for: rawName) else {
            return nil
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
        if let app {
            _ = await waitForFrontmost(app: app, timeoutMs: 650)
        }
        return app
    }

    @discardableResult
    static func activate(app: NSRunningApplication) -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            return true
        }
        let ok = app.activate(options: [])
        if !ok, let bundleURL = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
        }
        return ok
    }

    static func waitForFrontmost(app: NSRunningApplication, timeoutMs: Int = 600) async -> Bool {
        let stepMs = 40
        var elapsed = 0
        while elapsed <= timeoutMs {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                return true
            }
            if elapsed == 120 {
                activate(app: app)
            }
            try? await Task.sleep(for: .milliseconds(stepMs))
            elapsed += stepMs
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }

    static func focusTargetApp(named appName: String?, fallback: NSRunningApplication?) async -> NSRunningApplication? {
        if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let app = await openApp(named: appName) else { return nil }
            _ = await waitForFrontmost(app: app, timeoutMs: 650)
            return app
        }
        if let fallback, !fallback.isTerminated {
            activate(app: fallback)
            _ = await waitForFrontmost(app: fallback, timeoutMs: 550)
            return fallback
        }
        return NSWorkspace.shared.frontmostApplication
    }

    static func openURL(
        _ rawURL: String,
        in appName: String?,
        preferredBrowser: NSRunningApplication? = nil,
        newTab: Bool = false
    ) async -> (Bool, String) {
        var trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty URL.") }
        if !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        guard var url = URL(string: trimmed) else {
            return (false, "Invalid URL: \(rawURL)")
        }
        // Normalize mistaken youtube.com/search?q=... -> youtube.com/results?search_query=...
        if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let host = comps.host?.lowercased(),
           host.contains("youtube.com"),
           comps.path == "/search",
           let qVal = comps.queryItems?.first(where: { $0.name == "q" || $0.name == "search_query" })?.value {
            comps.path = "/results"
            comps.queryItems = [URLQueryItem(name: "search_query", value: qVal)]
            if let fixed = comps.url {
                url = fixed
                trimmed = fixed.absoluteString
            }
        }

        let targetAppURL: URL?
        if let appName, !appName.isEmpty {
            targetAppURL = resolveAppURL(for: appName)
        } else if let preferredBrowser,
                  !preferredBrowser.isTerminated,
                  let bid = preferredBrowser.bundleIdentifier,
                  knownBrowserBundleIDs.contains(bid) {
            targetAppURL = preferredBrowser.bundleURL
        } else {
            targetAppURL = nil
        }

        // Reuse the active tab by default when targeting an already-running browser.
        if !newTab,
           AccessibilityPermissions.isTrusted,
           AccessibilityPermissions.canPostEvents,
           let runningBrowser = resolveRunningBrowser(
               forAppName: appName,
               targetAppURL: targetAppURL,
               url: url,
               preferredBrowser: preferredBrowser
           ) {
            let navigated = await navigateInActiveTab(urlString: trimmed, browser: runningBrowser)
            if navigated {
                let bName = runningBrowser.localizedName ?? "browser"
                return (true, "Navigated to \(trimmed) in current \(bName) tab.")
            }
        }

        if let appURL = targetAppURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
                let label = appURL.deletingPathExtension().lastPathComponent
                let tabSuffix = newTab ? " (new tab)" : ""
                return (true, "Opened \(trimmed) in \(label)\(tabSuffix).")
            } catch {
                return (false, "Failed to open URL in \(appURL.deletingPathExtension().lastPathComponent): \(error.localizedDescription)")
            }
        }

        let ok = NSWorkspace.shared.open(url)
        return (ok, ok ? "Opened \(trimmed)." : "Failed to open \(trimmed).")
    }

    private static func resolveRunningBrowser(
        forAppName appName: String?,
        targetAppURL: URL?,
        url: URL,
        preferredBrowser: NSRunningApplication?
    ) -> NSRunningApplication? {
        if let appURL = targetAppURL,
           let bid = Bundle(url: appURL)?.bundleIdentifier,
           knownBrowserBundleIDs.contains(bid) {
            return NSWorkspace.shared.runningApplications.first {
                $0.bundleIdentifier == bid && !$0.isTerminated
            }
        }
        if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        if let preferredBrowser,
           !preferredBrowser.isTerminated,
           let bid = preferredBrowser.bundleIdentifier,
           knownBrowserBundleIDs.contains(bid) {
            return preferredBrowser
        }
        if let defaultURL = NSWorkspace.shared.urlForApplication(toOpen: url),
           let bid = Bundle(url: defaultURL)?.bundleIdentifier,
           knownBrowserBundleIDs.contains(bid) {
            return NSWorkspace.shared.runningApplications.first {
                $0.bundleIdentifier == bid && !$0.isTerminated
            }
        }
        return nil
    }

    private static func navigateInActiveTab(urlString: String, browser: NSRunningApplication) async -> Bool {
        activate(app: browser)
        let isFront = await waitForFrontmost(app: browser, timeoutMs: 650)
        guard isFront else { return false }

        // Ensure the browser actually has an open window before trying cmd+l.
        let appEl = AXUIElementCreateApplication(browser.processIdentifier)
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              winVal != nil else {
            return false
        }

        // Open Location (cmd+l) focuses and selects the URL bar across Safari/Chrome/Arc/Brave/Firefox.
        let (focusedOK, _) = await performShortcut("cmd+l", in: nil, fallback: browser)
        guard focusedOK else { return false }
        try? await Task.sleep(for: .milliseconds(90))

        // Verify focus really moved into an address bar text control so we never type a URL into a webpage field.
        let role = focusedRole(in: browser) ?? ""
        let addressBarRoles: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]
        guard addressBarRoles.contains(role) else {
            return false
        }

        // Select all defensively in case a browser kept the caret unhighlighted.
        _ = sendShortcut(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
        try? await Task.sleep(for: .milliseconds(20))

        guard typeText(urlString) else { return false }
        try? await Task.sleep(for: .milliseconds(35))
        return pressReturn(count: 1)
    }

    /// Finds and presses a menu bar item in `app` matching one of the candidate titles (exact first, then prefix/contains).
    static func pressMenuItem(
        matchingTitles titles: [String],
        in app: NSRunningApplication
    ) -> MenuShortcutResult {
        guard AccessibilityPermissions.isTrusted else {
            return .failed("Accessibility permission is required.")
        }
        let lowered = titles.map { $0.lowercased() }.filter { !$0.isEmpty }
        guard !lowered.isEmpty else { return .notFound }

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var menuBarVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &menuBarVal) == .success,
              let menuBarVal,
              CFGetTypeID(menuBarVal) == AXUIElementGetTypeID() else {
            return .notFound
        }

        let menuBar = menuBarVal as! AXUIElement
        let appName = app.localizedName ?? "App"
        var disabledHit: (AXUIElement, String)?
        var partialHit: (AXUIElement, String)?

        func walk(_ element: AXUIElement, depth: Int) -> (AXUIElement, String)? {
            guard depth <= 4 else { return nil }
            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else {
                return nil
            }
            for child in children {
                let role = copyStringAttr(child, kAXRoleAttribute as CFString)
                if role == "AXMenuItem" {
                    let title = copyStringAttr(child, kAXTitleAttribute as CFString)
                    let tLower = title.lowercased()
                    if !tLower.isEmpty {
                        let enabled = copyBoolAttr(child, kAXEnabledAttribute as CFString) ?? true
                        if lowered.contains(tLower) {
                            if enabled { return (child, title) }
                            if disabledHit == nil { disabledHit = (child, title) }
                        } else if partialHit == nil && enabled && lowered.contains(where: { tLower.hasPrefix($0) }) {
                            partialHit = (child, title)
                        }
                    }
                }
                if let exact = walk(child, depth: depth + 1) {
                    return exact
                }
            }
            return nil
        }

        if let (el, title) = walk(menuBar, depth: 0) ?? partialHit {
            let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
            if err == .success {
                return .clicked("Clicked \"\(title)\" in \(appName).")
            }
            return .failed("Found menu item \"\(title)\" in \(appName) but AX press failed (\(err.rawValue)).")
        }
        if let (_, title) = disabledHit {
            return .foundDisabled("\"\(title)\" in \(appName) is currently disabled.")
        }
        return .notFound
    }

    // MARK: - Native AX Menu Bar Shortcut Trigger (Primary Path)

    /// Finds and presses a menu bar item in `app` whose keyboard shortcut matches `keyToken` + `flags`.
    /// Works natively on macOS apps (Safari, Notes, Finder, Chrome, etc.) even when synthetic CGEvents
    /// are dropped or modifier state disagrees.
    enum MenuShortcutResult {
        case clicked(String)
        case foundDisabled(String)
        case failed(String)
        case notFound
    }

    static func pressMenuItem(
        matchingKey keyToken: String,
        flags: CGEventFlags,
        in app: NSRunningApplication
    ) -> MenuShortcutResult {
        guard AccessibilityPermissions.isTrusted else {
            return .failed("Accessibility permission is required.")
        }

        // Only match standard single-character menu shortcuts.
        guard keyToken.count == 1 else {
            return .notFound
        }

        let wantCmd = flags.contains(.maskCommand)
        let wantShift = flags.contains(.maskShift)
        let wantOpt = flags.contains(.maskAlternate)
        let wantCtrl = flags.contains(.maskControl)

        // AXMenuItemModifiers bitmask from HIServices/AXAttributeConstants.h
        let expectedMods: UInt32 = {
            var m: UInt32 = 0
            if wantShift { m |= 1 << 0 }  // shift
            if wantOpt { m |= 1 << 1 }    // option
            if wantCtrl { m |= 1 << 2 }   // control
            if !wantCmd { m |= 1 << 3 }   // noCommand (Command is default when unset)
            return m
        }()

        let targetChar = keyToken.lowercased()
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var menuBarVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &menuBarVal) == .success,
              let menuBarVal,
              CFGetTypeID(menuBarVal) == AXUIElementGetTypeID() else {
            return .notFound
        }

        let menuBar = menuBarVal as! AXUIElement
        let appName = app.localizedName ?? "App"
        guard let (menuItem, title, enabled) = findMenuItem(
            in: menuBar,
            targetChar: targetChar,
            expectedMods: expectedMods,
            depth: 0
        ) else {
            return .notFound
        }

        if !enabled {
            let label = title.isEmpty ? "menu item" : "\"\(title)\""
            return .foundDisabled("\(label) in \(appName) is currently disabled.")
        }

        let err = AXUIElementPerformAction(menuItem, kAXPressAction as CFString)
        if err == .success {
            let label = title.isEmpty ? "menu item" : "\"\(title)\""
            return .clicked("Clicked \(label) in \(appName).")
        }
        return .failed("Found menu item \"\(title)\" in \(appName) but AX press failed (\(err.rawValue)).")
    }

    private static func findMenuItem(
        in element: AXUIElement,
        targetChar: String,
        expectedMods: UInt32,
        depth: Int
    ) -> (AXUIElement, String, Bool)? {
        guard depth <= 4 else { return nil }

        var childrenVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
              let children = childrenVal as? [AXUIElement] else {
            return nil
        }

        var disabledHit: (AXUIElement, String, Bool)?
        for child in children {
            let role = copyStringAttr(child, kAXRoleAttribute as CFString)
            if role == "AXMenuItem" {
                let cmdChar = copyStringAttr(child, kAXMenuItemCmdCharAttribute as CFString).lowercased()
                if cmdChar == targetChar {
                    let mods = copyUInt32Attr(child, kAXMenuItemCmdModifiersAttribute as CFString) ?? 0
                    if mods == expectedMods {
                        let enabled = copyBoolAttr(child, kAXEnabledAttribute as CFString) ?? true
                        let title = copyStringAttr(child, kAXTitleAttribute as CFString)
                        if enabled {
                            return (child, title, true)
                        }
                        if disabledHit == nil {
                            disabledHit = (child, title, false)
                        }
                    }
                }
            }
            if let hit = findMenuItem(in: child, targetChar: targetChar, expectedMods: expectedMods, depth: depth + 1) {
                if hit.2 {
                    return hit
                }
                if disabledHit == nil {
                    disabledHit = hit
                }
            }
        }
        return disabledHit
    }

    // MARK: - CGEvent Shortcut Fallback

    @discardableResult
    static func sendShortcut(keyCode: CGKeyCode, flags: CGEventFlags, targetPID: pid_t? = nil) -> Bool {
        guard AccessibilityPermissions.isTrusted, AccessibilityPermissions.canPostEvents else {
            return false
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }

        let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
            (.maskCommand, CGKeyCode(kVK_Command)),
            (.maskShift, CGKeyCode(kVK_Shift)),
            (.maskAlternate, CGKeyCode(kVK_Option)),
            (.maskControl, CGKeyCode(kVK_Control))
        ].filter { flags.contains($0.0) }

        func postEvent(_ event: CGEvent) {
            event.setIntegerValueField(.eventSourceUserData, value: agentEventTag)
            if let targetPID {
                event.postToPid(targetPID)
            } else {
                event.post(tap: .cghidEventTap)
            }
        }

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags

        var heldFlags: CGEventFlags = []
        for (flag, modCode) in modifierKeys {
            heldFlags.insert(flag)
            if let modDown = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: true) {
                modDown.flags = heldFlags
                postEvent(modDown)
            }
        }
        if !modifierKeys.isEmpty {
            usleep(12_000)
        }

        postEvent(down)
        usleep(25_000)
        postEvent(up)

        if !modifierKeys.isEmpty {
            usleep(12_000)
            for (flag, modCode) in modifierKeys.reversed() {
                heldFlags.remove(flag)
                if let modUp = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: false) {
                    modUp.flags = heldFlags
                    postEvent(modUp)
                }
            }
        }
        return true
    }

    static func performShortcut(_ spec: String, in appName: String?, fallback: NSRunningApplication?) async -> (Bool, String) {
        guard AccessibilityPermissions.isTrusted else {
            return (false, "Accessibility permission is required to press shortcuts.")
        }
        let parts = spec
            .lowercased()
            .replacingOccurrences(of: "command", with: "cmd")
            .replacingOccurrences(of: "control", with: "ctrl")
            .replacingOccurrences(of: "option", with: "opt")
            .replacingOccurrences(of: "alt", with: "opt")
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        guard !parts.isEmpty else {
            return (false, "Empty shortcut specification.")
        }

        var flags: CGEventFlags = []
        var keyToken: String?
        for token in parts {
            switch token {
            case "cmd", "super", "meta":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt":
                flags.insert(.maskAlternate)
            case "ctrl":
                flags.insert(.maskControl)
            default:
                keyToken = token
            }
        }

        guard let keyToken, let code = keyCodeMap[keyToken] else {
            return (false, "Unsupported shortcut key: \(spec)")
        }

        let targetApp = await focusTargetApp(named: appName, fallback: fallback)
        if let targetApp {
            // 1) Primary: press the real macOS AX menu item matching this shortcut.
            switch pressMenuItem(matchingKey: keyToken, flags: flags, in: targetApp) {
            case .clicked(let detail):
                return (true, detail)
            case .foundDisabled(let detail):
                return (false, detail)
            case .failed(let detail):
                if !AccessibilityPermissions.canPostEvents {
                    return (false, detail)
                }
            case .notFound:
                break
            }
        }

        // 2) Fallback: CGEvent with explicit modifier key down/up via HID state.
        guard AccessibilityPermissions.canPostEvents else {
            return (false, "Post Event access is not granted in System Settings → Privacy & Security → \(AccessibilityPermissions.settingsPaneName).")
        }

        let isFrontmost: Bool = {
            guard let targetApp else { return true }
            return NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp.processIdentifier
        }()

        // If target app still isn't frontmost, send directly to its PID so we don't hit the wrong app.
        let pidOverride: pid_t? = isFrontmost ? nil : targetApp?.processIdentifier
        let ok = sendShortcut(keyCode: code, flags: flags, targetPID: pidOverride)
        let targetName = targetApp?.localizedName ?? "frontmost app"
        if ok {
            return (true, "Sent \(spec) to \(targetName)\(isFrontmost ? "" : " (by PID)").")
        }
        return (false, "Failed to send shortcut \(spec) to \(targetName).")
    }

    @discardableResult
    static func pressReturn(count: Int = 1) -> Bool {
        guard count > 0 else { return true }
        var ok = true
        for _ in 0..<count {
            ok = sendShortcut(keyCode: CGKeyCode(kVK_Return), flags: []) && ok
        }
        return ok
    }

    @discardableResult
    static func typeText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        guard AccessibilityPermissions.isTrusted,
              AccessibilityPermissions.canPostEvents,
              let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }

        let units = Array(text.utf16)
        let chunkSize = 20
        var index = 0
        while index < units.count {
            let end = min(index + chunkSize, units.count)
            var slice = Array(units[index..<end])
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            down.setIntegerValueField(.eventSourceUserData, value: agentEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: agentEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            index = end
            if index < units.count {
                usleep(8_000)
            }
        }
        return true
    }

    @discardableResult
    static func pressAXElement(_ element: AXUIElement) -> Bool {
        guard AccessibilityPermissions.isTrusted else { return false }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    static func clickElement(id: String?, label: String?, using axSnapshot: AXSnapshotService) -> (Bool, String) {
        guard AccessibilityPermissions.isTrusted else {
            return (false, "Accessibility permission is required to click UI elements.")
        }

        if let id, !id.isEmpty, let el = axSnapshot.element(for: id) {
            let ok = pressAXElement(el)
            return (ok, ok ? "Clicked element \(id)." : "Element \(id) could not be pressed.")
        }

        guard let target = label?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
            return (false, "Provide either element_id or label to click.")
        }

        guard let snap = axSnapshot.captureLastExternalApp() else {
            return (false, "No accessible app window found.")
        }

        let exact = snap.nodes.first {
            $0.title.lowercased() == target || $0.valuePreview.lowercased() == target
        }
        let partial = snap.nodes.first {
            $0.title.lowercased().contains(target) || $0.valuePreview.lowercased().contains(target)
        }
        if let node = exact ?? partial, let el = axSnapshot.element(for: node.id) {
            let ok = pressAXElement(el)
            let name = node.title.isEmpty ? node.id : node.title
            return (ok, ok ? "Clicked \"\(name)\" in \(snap.appName)." : "Found \"\(name)\" but press action failed.")
        }

        // Deep targeted search (bypasses the 300-web-node snapshot cap for controls like YouTube's Skip button).
        if let app = axSnapshot.lastExternalApp ?? NSWorkspace.shared.frontmostApplication {
            var candidates: [String] = [target]
            if target.contains("skip") {
                candidates.append(contentsOf: ["skip ads", "skip ad", "skip"])
            }
            if let (deepEl, deepName) = findClickableElement(in: app, targets: candidates) {
                let ok = pressAXElement(deepEl)
                let name = deepName.isEmpty ? target : deepName
                return (ok, ok ? "Clicked \"\(name)\" in \(snap.appName)." : "Found \"\(name)\" but press action failed.")
            }
        }

        return (false, "Couldn't find UI element matching \"\(target)\" in \(snap.appName).")
    }

    private static func findClickableElement(in app: NSRunningApplication, targets: [String]) -> (AXUIElement, String)? {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var winVal: CFTypeRef?
        let root: AXUIElement
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
           let winVal,
           CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            root = winVal as! AXUIElement
        } else {
            root = appEl
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 0.65
        var visited = 0
        var partialHit: (AXUIElement, String)?
        let clickableRoles: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton"]

        func walk(_ el: AXUIElement, depth: Int) -> (AXUIElement, String)? {
            guard depth <= 35, visited < 2200, ProcessInfo.processInfo.systemUptime < deadline else {
                return nil
            }
            visited += 1
            let role = copyStringAttr(el, kAXRoleAttribute as CFString)
            if clickableRoles.contains(role) {
                let title = copyStringAttr(el, kAXTitleAttribute as CFString)
                let desc = copyStringAttr(el, kAXDescriptionAttribute as CFString)
                let ident = copyStringAttr(el, kAXIdentifierAttribute as CFString)
                let haystack = [title, desc, ident].filter { !$0.isEmpty }
                for t in targets {
                    if haystack.contains(where: { $0.lowercased() == t }) {
                        return (el, !title.isEmpty ? title : desc)
                    }
                    if partialHit == nil && haystack.contains(where: { $0.lowercased().contains(t) }) {
                        partialHit = (el, !title.isEmpty ? title : desc)
                    }
                }
            }
            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else {
                return nil
            }
            for child in children {
                if let exact = walk(child, depth: depth + 1) {
                    return exact
                }
                if visited >= 2200 || ProcessInfo.processInfo.systemUptime >= deadline {
                    return nil
                }
            }
            return nil
        }

        return walk(root, depth: 0) ?? partialHit
    }

    // MARK: - Scrolling (AXScrollBar primary, CGEvent scrollWheel fallback)

    static func scroll(
        direction: String,
        amount: String? = nil,
        in appName: String?,
        fallback: NSRunningApplication?
    ) async -> (Bool, String) {
        guard AccessibilityPermissions.isTrusted else {
            return (false, "Accessibility permission is required to scroll.")
        }
        let dir = direction.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let amt = (amount ?? "medium").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let stepFraction: Double
        let wheelPixels: Int32
        switch amt {
        case "small", "bit", "little", "slightly", "short":
            stepFraction = 0.12
            wheelPixels = 300
        case "large", "lot", "far", "big", "full":
            stepFraction = 0.45
            wheelPixels = 1050
        default:
            stepFraction = 0.25
            wheelPixels = 600
        }

        guard let targetApp = await focusTargetApp(named: appName, fallback: fallback) else {
            return (false, "No target app found to scroll.")
        }
        let appLabel = targetApp.localizedName ?? "app"

        let appEl = AXUIElementCreateApplication(targetApp.processIdentifier)
        var winVal: CFTypeRef?
        let root: AXUIElement
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
           let winVal,
           CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            root = winVal as! AXUIElement
        } else {
            root = appEl
        }

        // 1) Primary: move the main content AXScrollBar directly (works even when postEvents=false!)
        if let (scrollBar, currentVal) = findMainVerticalScrollBar(in: root) {
            let newVal: Double
            let verb: String
            switch dir {
            case "up":
                newVal = max(0.0, currentVal - stepFraction)
                verb = "Scrolled up"
            case "top":
                newVal = 0.0
                verb = "Scrolled to top"
            case "bottom":
                newVal = 1.0
                verb = "Scrolled to bottom"
            default:
                newVal = min(1.0, currentVal + stepFraction)
                verb = "Scrolled down"
            }
            let num = NSNumber(value: newVal)
            let err = AXUIElementSetAttributeValue(scrollBar, kAXValueAttribute as CFString, num)
            if err == .success {
                let pct = Int((newVal * 100.0).rounded())
                return (true, "\(verb) in \(appLabel) (\(pct)%).")
            }
        }

        // 2) Fallback: real scroll-wheel CGEvent centered in the focused window (requires Post Events).
        if AccessibilityPermissions.canPostEvents,
           let source = CGEventSource(stateID: .hidSystemState) {
            let deltaY: Int32
            switch dir {
            case "up": deltaY = wheelPixels
            case "top": deltaY = 4000
            case "bottom": deltaY = -4000
            default: deltaY = -wheelPixels
            }
            if let center = windowCenter(of: root),
               let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
                move.setIntegerValueField(.eventSourceUserData, value: agentEventTag)
                move.post(tap: .cghidEventTap)
                usleep(10_000)
            }
            if let wheel = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 1,
                wheel1: deltaY,
                wheel2: 0,
                wheel3: 0
            ) {
                wheel.setIntegerValueField(.eventSourceUserData, value: agentEventTag)
                wheel.post(tap: .cghidEventTap)
                return (true, "Scrolled \(dir) in \(appLabel).")
            }
        }

        return (false, "Couldn't scroll \(appLabel) via Accessibility, and Post Event access is off.")
    }

    // MARK: - Media / Video Playback Control

    static func controlMedia(
        action rawAction: String,
        appName: String?,
        fallback: NSRunningApplication?
    ) async -> (Bool, String) {
        let action = normalizeMediaAction(rawAction)

        // System volume controls always use hardware media keys.
        if action == "volume_up" || action == "volume_down" {
            let keyType: Int32 = (action == "volume_up") ? 0 : 1
            let ok = postMediaKey(keyType)
            return (ok, ok ? (action == "volume_up" ? "Turned volume up." : "Turned volume down.") : "Post Event permission is required to adjust volume.")
        }

        let cleanedApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isGenericWebApp = ["youtube", "video", "browser", "web", "page", "tab"].contains(cleanedApp.lowercased())

        let targetApp: NSRunningApplication? = {
            if !cleanedApp.isEmpty && !isGenericWebApp {
                return resolveRunningApp(named: cleanedApp)
            }
            if let fallback, !fallback.isTerminated {
                return fallback
            }
            if let front = NSWorkspace.shared.frontmostApplication,
               let bid = front.bundleIdentifier,
               knownBrowserBundleIDs.contains(bid) {
                return front
            }
            return NSWorkspace.shared.runningApplications.first {
                guard let bid = $0.bundleIdentifier else { return false }
                return knownBrowserBundleIDs.contains(bid) && !$0.isTerminated
            } ?? NSWorkspace.shared.frontmostApplication
        }()

        // If a specific non-running app was requested, fall through to hardware media key if none found.
        if let app = targetApp {
            let appLabel = app.localizedName ?? "app"
            let bid = app.bundleIdentifier ?? ""
            let isBrowser = knownBrowserBundleIDs.contains(bid)

            if isBrowser && AccessibilityPermissions.isTrusted {
                activate(app: app)
                _ = await waitForFrontmost(app: app, timeoutMs: 450)

                // Path A: Click the exact player AXButton (avoids accidentally toggling state!).
                if let buttonResult = tryClickPlayerButton(action: action, in: app, appLabel: appLabel) {
                    return buttonResult
                }

                // Path B: Standard YouTube/HTML5 keyboard shortcut fallback (when Post Events is granted).
                if AccessibilityPermissions.canPostEvents,
                   let (keyCode, flags, okLabel) = youtubeShortcut(for: action) {
                    ensureFocusNotInTextInput(in: app)
                    let ok = sendShortcut(keyCode: keyCode, flags: flags)
                    if ok {
                        return (true, "\(okLabel) in \(appLabel).")
                    }
                }
            }
        }

        // Path C: Global macOS media key fallback (Music, Spotify, YouTube Now Playing, etc.).
        if AccessibilityPermissions.canPostEvents {
            switch action {
            case "pause", "play", "toggle":
                if postMediaKey(16) { // NX_KEYTYPE_PLAY
                    let label = action == "pause" ? "Sent pause/play media key." : (action == "play" ? "Sent play/pause media key." : "Toggled media playback.")
                    return (true, label)
                }
            case "next":
                if postMediaKey(17) { return (true, "Skipped to next track/video.") }
            case "previous":
                if postMediaKey(18) { return (true, "Went to previous track/video.") }
            case "mute", "unmute", "toggle_mute":
                if postMediaKey(7) { return (true, "Toggled system mute.") }
            default:
                break
            }
        }

        return (false, "Couldn't control playback for \"\(rawAction)\". Make sure a video or media app is open.")
    }

    private static func normalizeMediaAction(_ raw: String) -> String {
        let s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch s {
        case "pause", "stop", "hold": return "pause"
        case "play", "resume", "unpause", "continue": return "play"
        case "toggle", "play_pause", "play/pause": return "toggle"
        case "mute", "silence": return "mute"
        case "unmute", "sound_on": return "unmute"
        case "toggle_mute": return "toggle_mute"
        case "fullscreen", "full_screen", "enter_fullscreen": return "fullscreen"
        case "exit_fullscreen", "leave_fullscreen": return "exit_fullscreen"
        case "forward", "seek_forward", "fast_forward", "skip_forward": return "forward"
        case "backward", "rewind", "seek_backward", "back", "skip_backward": return "backward"
        case "next", "next_video", "next_track": return "next"
        case "previous", "prev", "previous_video", "previous_track": return "previous"
        case "captions", "subtitles", "cc": return "captions"
        case "volume_up", "louder", "vol_up": return "volume_up"
        case "volume_down", "quieter", "vol_down", "softer": return "volume_down"
        default: return s
        }
    }

    private static func youtubeShortcut(for action: String) -> (CGKeyCode, CGEventFlags, String)? {
        switch action {
        case "pause": return (CGKeyCode(kVK_ANSI_K), [], "Paused video")
        case "play": return (CGKeyCode(kVK_ANSI_K), [], "Resumed video")
        case "toggle": return (CGKeyCode(kVK_ANSI_K), [], "Toggled playback")
        case "mute": return (CGKeyCode(kVK_ANSI_M), [], "Muted video")
        case "unmute": return (CGKeyCode(kVK_ANSI_M), [], "Unmuted video")
        case "toggle_mute": return (CGKeyCode(kVK_ANSI_M), [], "Toggled mute")
        case "fullscreen": return (CGKeyCode(kVK_ANSI_F), [], "Toggled full screen")
        case "exit_fullscreen": return (CGKeyCode(kVK_ANSI_F), [], "Exited full screen")
        case "forward": return (CGKeyCode(kVK_ANSI_L), [], "Skipped forward 10s")
        case "backward": return (CGKeyCode(kVK_ANSI_J), [], "Rewound 10s")
        case "next": return (CGKeyCode(kVK_ANSI_N), .maskShift, "Skipped to next video")
        case "captions": return (CGKeyCode(kVK_ANSI_C), [], "Toggled captions")
        default: return nil
        }
    }

    private static func tryClickPlayerButton(
        action: String,
        in browser: NSRunningApplication,
        appLabel: String
    ) -> (Bool, String)? {
        let targets: [String]
        let excludes: [String]
        let oppositeTargets: [String]
        let alreadyMsg: String?
        let doneVerb: String

        switch action {
        case "pause":
            targets = ["pause (k)", "pause keyboard shortcut k", "pause video", "pause"]
            excludes = ["unpause", "autoplay"]
            oppositeTargets = ["play (k)", "play keyboard shortcut k", "play video"]
            alreadyMsg = "Video is already paused in \(appLabel)."
            doneVerb = "Paused video"
        case "play":
            targets = ["play (k)", "play keyboard shortcut k", "play video", "play"]
            excludes = ["autoplay", "replay", "playlist", "playing", "player"]
            oppositeTargets = ["pause (k)", "pause keyboard shortcut k", "pause video"]
            alreadyMsg = "Video is already playing in \(appLabel)."
            doneVerb = "Resumed video"
        case "toggle":
            targets = ["pause (k)", "play (k)", "pause keyboard shortcut k", "play keyboard shortcut k", "pause", "play"]
            excludes = ["autoplay", "replay", "playlist", "playing", "player"]
            oppositeTargets = []
            alreadyMsg = nil
            doneVerb = "Toggled playback"
        case "mute":
            targets = ["mute (m)", "mute keyboard shortcut m", "mute this tab", "mute"]
            excludes = ["unmute"]
            oppositeTargets = ["unmute (m)", "unmute keyboard shortcut m", "unmute this tab"]
            alreadyMsg = "Video is already muted in \(appLabel)."
            doneVerb = "Muted video"
        case "unmute":
            targets = ["unmute (m)", "unmute keyboard shortcut m", "unmute this tab", "unmute"]
            excludes = []
            oppositeTargets = ["mute (m)", "mute keyboard shortcut m", "mute this tab"]
            alreadyMsg = "Video is already unmuted in \(appLabel)."
            doneVerb = "Unmuted video"
        case "fullscreen":
            targets = ["full screen (f)", "full screen keyboard shortcut f", "enter full screen", "full screen"]
            excludes = ["exit full screen"]
            oppositeTargets = ["exit full screen (f)", "exit full screen keyboard shortcut f", "exit full screen"]
            alreadyMsg = "Video is already in full screen in \(appLabel)."
            doneVerb = "Entered full screen"
        case "exit_fullscreen":
            targets = ["exit full screen (f)", "exit full screen keyboard shortcut f", "exit full screen"]
            excludes = []
            oppositeTargets = []
            alreadyMsg = nil
            doneVerb = "Exited full screen"
        case "next":
            targets = ["next (shift+n)", "next video", "next"]
            excludes = ["previous", "next page", "next slide"]
            oppositeTargets = []
            alreadyMsg = nil
            doneVerb = "Skipped to next video"
        case "captions":
            targets = ["subtitles/closed captions (c)", "subtitles/closed captions", "captions", "subtitles"]
            excludes = []
            oppositeTargets = []
            alreadyMsg = nil
            doneVerb = "Toggled captions"
        default:
            return nil
        }

        let appEl = AXUIElementCreateApplication(browser.processIdentifier)
        var winVal: CFTypeRef?
        let root: AXUIElement
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
           let winVal,
           CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            root = winVal as! AXUIElement
        } else {
            root = appEl
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 0.65
        var visited = 0
        var bestWebExact: (AXUIElement, String)?
        var bestWebPartial: (AXUIElement, String)?
        var bestOuter: (AXUIElement, String)?
        var foundOppositeInWeb = false

        func matches(_ text: String, list: [String], excluding: [String]) -> (exact: Bool, partial: Bool) {
            let l = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !l.isEmpty else { return (false, false) }
            if excluding.contains(where: { l.contains($0) }) { return (false, false) }
            if list.contains(l) { return (true, true) }
            for t in list where t.count >= 4 {
                if l.hasPrefix(t + " ") || l.hasPrefix(t + "(") || l.contains(t) {
                    return (false, true)
                }
            }
            return (false, false)
        }

        func walk(_ el: AXUIElement, depth: Int, inWebArea: Bool) {
            guard depth <= 35, visited < 2400, ProcessInfo.processInfo.systemUptime < deadline else { return }
            visited += 1
            let role = copyStringAttr(el, kAXRoleAttribute as CFString)
            let nextInWeb = inWebArea || role == "AXWebArea"

            if role == "AXButton" {
                let title = copyStringAttr(el, kAXTitleAttribute as CFString)
                let desc = copyStringAttr(el, kAXDescriptionAttribute as CFString)
                let labels = [title, desc].filter { !$0.isEmpty }
                for lbl in labels {
                    let hit = matches(lbl, list: targets, excluding: excludes)
                    if hit.exact {
                        if nextInWeb {
                            bestWebExact = (el, lbl)
                            return
                        } else if bestOuter == nil {
                            bestOuter = (el, lbl)
                        }
                    } else if hit.partial {
                        if nextInWeb && bestWebPartial == nil {
                            bestWebPartial = (el, lbl)
                        } else if !nextInWeb && bestOuter == nil {
                            bestOuter = (el, lbl)
                        }
                    }
                    if nextInWeb && !oppositeTargets.isEmpty {
                        let opp = matches(lbl, list: oppositeTargets, excluding: [])
                        if opp.exact {
                            foundOppositeInWeb = true
                        }
                    }
                }
            }

            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else {
                return
            }
            for child in children {
                if bestWebExact != nil || visited >= 2400 || ProcessInfo.processInfo.systemUptime >= deadline {
                    return
                }
                walk(child, depth: depth + 1, inWebArea: nextInWeb)
            }
        }

        walk(root, depth: 0, inWebArea: false)

        if let (el, lbl) = bestWebExact ?? bestWebPartial ?? bestOuter {
            if pressAXElement(el) {
                return (true, "\(doneVerb) in \(appLabel) (\"\(lbl)\").")
            }
        }
        if foundOppositeInWeb, let alreadyMsg {
            return (true, alreadyMsg)
        }
        return nil
    }

    private static func ensureFocusNotInTextInput(in app: NSRunningApplication) {
        let inputRoles: Set<String> = ["AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"]
        guard let role = focusedRole(in: app), inputRoles.contains(role) else { return }
        // Escape blurs search bars on YouTube; fall back to focusing AXWebArea directly.
        _ = sendShortcut(keyCode: CGKeyCode(kVK_Escape), flags: [])
        usleep(40_000)
        if let after = focusedRole(in: app), inputRoles.contains(after) {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            var winVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
               let winVal,
               CFGetTypeID(winVal) == AXUIElementGetTypeID() {
                if let web = findElement(withRole: "AXWebArea", in: winVal as! AXUIElement, maxDepth: 12) {
                    _ = AXUIElementSetAttributeValue(web, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    usleep(30_000)
                }
            }
        }
    }

    private static func findElement(withRole targetRole: String, in root: AXUIElement, maxDepth: Int) -> AXUIElement? {
        var visited = 0
        func walk(_ el: AXUIElement, depth: Int) -> AXUIElement? {
            guard depth <= maxDepth, visited < 400 else { return nil }
            visited += 1
            if copyStringAttr(el, kAXRoleAttribute as CFString) == targetRole {
                return el
            }
            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else {
                return nil
            }
            for child in children {
                if let hit = walk(child, depth: depth + 1) { return hit }
            }
            return nil
        }
        return walk(root, depth: 0)
    }

    @discardableResult
    private static func postMediaKey(_ keyType: Int32) -> Bool {
        guard AccessibilityPermissions.canPostEvents else { return false }
        func post(isDown: Bool) -> Bool {
            let state: Int32 = isDown ? 0xa : 0xb
            let data1 = Int((keyType << 16) | (state << 8))
            guard let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: isDown ? 0xa00 : 0xb00),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )?.cgEvent else { return false }
            ev.setIntegerValueField(.eventSourceUserData, value: agentEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        }
        let d = post(isDown: true)
        usleep(12_000)
        let u = post(isDown: false)
        return d && u
    }

    private static func resolveRunningApp(named rawName: String) -> NSRunningApplication? {
        if let url = resolveAppURL(for: rawName),
           let bid = Bundle(url: url)?.bundleIdentifier,
           let match = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bid && !$0.isTerminated }) {
            return match
        }
        let lower = normalizeAppName(rawName)
        return NSWorkspace.shared.runningApplications.first {
            !$0.isTerminated && ($0.localizedName?.lowercased() == lower)
        }
    }

    // MARK: - Window & Tab Control

    static func controlWindow(
        action rawAction: String,
        appName: String?,
        fallback: NSRunningApplication?
    ) async -> (Bool, String) {
        let action = rawAction.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetApp: NSRunningApplication? = {
            if !cleanedApp.isEmpty {
                return resolveRunningApp(named: cleanedApp)
            }
            if let fallback, !fallback.isTerminated {
                return fallback
            }
            return NSWorkspace.shared.frontmostApplication
        }()

        guard let app = targetApp else {
            let label = cleanedApp.isEmpty ? "target app" : cleanedApp
            return (false, "No running window found for \(label).")
        }
        let appLabel = app.localizedName ?? "App"

        switch action {
        case "hide":
            let ok = app.hide()
            return (ok, ok ? "Hid \(appLabel)." : "Couldn't hide \(appLabel).")

        case "quit":
            guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                return (false, "Refusing to quit Freefall.")
            }
            let ok = app.terminate()
            return (ok, ok ? "Quit \(appLabel)." : "Couldn't quit \(appLabel).")

        case "minimize":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to minimize windows.")
            }
            // Prefer direct AX window minimize (instant, works even if app is in background).
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            var winVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
               let winVal,
               CFGetTypeID(winVal) == AXUIElementGetTypeID() {
                let win = winVal as! AXUIElement
                if AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                    return (true, "Minimized \(appLabel).")
                }
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Minimize"], in: app) {
                return (true, msg)
            }
            return await performShortcut("cmd+m", in: nil, fallback: app)

        case "close_window":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to close windows.")
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Close Window", "Close"], in: app) {
                return (true, msg)
            }
            return await performShortcut("cmd+shift+w", in: nil, fallback: app)

        case "close_tab":
            return await performShortcut("cmd+w", in: nil, fallback: app)

        case "new_tab":
            return await performShortcut("cmd+t", in: nil, fallback: app)

        case "reload":
            return await performShortcut("cmd+r", in: nil, fallback: app)

        case "fullscreen", "enter_fullscreen", "exit_fullscreen":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to toggle full screen.")
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Enter Full Screen", "Exit Full Screen", "Toggle Full Screen"], in: app) {
                return (true, msg)
            }
            return await performShortcut("ctrl+cmd+f", in: nil, fallback: app)

        case "next_tab":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to switch tabs.")
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Show Next Tab", "Next Tab", "Select Next Tab"], in: app) {
                return (true, msg)
            }
            return await performShortcut("cmd+shift+]", in: nil, fallback: app)

        case "prev_tab", "previous_tab":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to switch tabs.")
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Show Previous Tab", "Previous Tab", "Select Previous Tab"], in: app) {
                return (true, msg)
            }
            return await performShortcut("cmd+shift+[", in: nil, fallback: app)

        case "back":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to navigate back.")
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Back", "Go Back"], in: app) {
                return (true, msg)
            }
            return await performShortcut("cmd+[", in: nil, fallback: app)

        case "forward":
            guard AccessibilityPermissions.isTrusted else {
                return (false, "Accessibility permission is required to navigate forward.")
            }
            activate(app: app)
            _ = await waitForFrontmost(app: app, timeoutMs: 450)
            if case .clicked(let msg) = pressMenuItem(matchingTitles: ["Forward", "Go Forward"], in: app) {
                return (true, msg)
            }
            return await performShortcut("cmd+]", in: nil, fallback: app)

        default:
            return (false, "Unsupported window action: \(rawAction).")
        }
    }

    private static func findMainVerticalScrollBar(in root: AXUIElement) -> (AXUIElement, Double)? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.4
        var visited = 0
        var best: (bar: AXUIElement, val: Double, score: Double)?

        func scoreElement(_ el: AXUIElement, inWebArea: Bool) -> Double {
            var sizeVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
                  let sizeVal,
                  CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
                return inWebArea ? 1000 : 1
            }
            var size = CGSize.zero
            guard AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
                return inWebArea ? 1000 : 1
            }
            let area = Double(max(0, size.width * size.height))
            return inWebArea ? area + 1_000_000 : area
        }

        func walk(_ el: AXUIElement, depth: Int, inWebArea: Bool) {
            guard depth <= 20, visited < 600, ProcessInfo.processInfo.systemUptime < deadline else {
                return
            }
            visited += 1
            let role = copyStringAttr(el, kAXRoleAttribute as CFString)
            let nextInWeb = inWebArea || role == "AXWebArea"

            if role == "AXScrollArea" {
                var sbVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXVerticalScrollBarAttribute as CFString, &sbVal) == .success,
                   let sbVal,
                   CFGetTypeID(sbVal) == AXUIElementGetTypeID() {
                    let sb = sbVal as! AXUIElement
                    var vRef: CFTypeRef?
                    let cur = (AXUIElementCopyAttributeValue(sb, kAXValueAttribute as CFString, &vRef) == .success)
                        ? ((vRef as? NSNumber)?.doubleValue ?? 0.0)
                        : 0.0
                    let sc = scoreElement(el, inWebArea: nextInWeb)
                    if best == nil || sc > best!.score {
                        best = (sb, cur, sc)
                    }
                }
            }

            var childrenVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
                  let children = childrenVal as? [AXUIElement] else {
                return
            }
            for child in children {
                walk(child, depth: depth + 1, inWebArea: nextInWeb)
                if visited >= 600 || ProcessInfo.processInfo.systemUptime >= deadline {
                    return
                }
            }
        }

        walk(root, depth: 0, inWebArea: false)
        guard let best else { return nil }
        return (best.bar, best.val)
    }

    private static func windowCenter(of root: AXUIElement) -> CGPoint? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(root, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posVal, let sizeVal,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return CGPoint(x: origin.x + size.width * 0.5, y: origin.y + size.height * 0.5)
    }

    // MARK: - Browser Search Result Opening (AXURL lookup)

    /// Finds the Nth (1-based) unique YouTube `/watch?v=...` link in the active browser window
    /// via macOS Accessibility (`kAXURLAttribute`) and opens it directly in that browser.
    /// Zero screenshots, zero AppleScript prompts, works even when `postEvents` is blocked.
    static func openYouTubeSearchResult(
        index: Int,
        preferredBrowser: NSRunningApplication?,
        newTab: Bool = false,
        axSnapshot: AXSnapshotService? = nil
    ) async -> (Bool, String) {
        guard AccessibilityPermissions.isTrusted else {
            return (false, "Accessibility permission is required to read browser links.")
        }
        guard index >= 1 else {
            return (false, "Result index must be 1 or greater.")
        }

        let browser: NSRunningApplication? = {
            if let preferredBrowser,
               !preferredBrowser.isTerminated,
               let bid = preferredBrowser.bundleIdentifier,
               knownBrowserBundleIDs.contains(bid) {
                return preferredBrowser
            }
            if let front = NSWorkspace.shared.frontmostApplication,
               let bid = front.bundleIdentifier,
               knownBrowserBundleIDs.contains(bid) {
                return front
            }
            return NSWorkspace.shared.runningApplications.first {
                guard let bid = $0.bundleIdentifier else { return false }
                return knownBrowserBundleIDs.contains(bid) && !$0.isTerminated
            }
        }()

        guard let browser else {
            return (false, "No open browser window found.")
        }

        // 1) Prefer the exact cached viewport-visible video list shown to the LLM this turn.
        if let cached = axSnapshot?.cachedVisibleVideo(index: index) {
            let url = "https://www.youtube.com/watch?v=\(cached.videoID)"
            let (ok, detail) = await openURL(url, in: nil, preferredBrowser: browser, newTab: newTab)
            if ok {
                let pos = cached.position.isEmpty ? "" : " [\(cached.position)]"
                return (true, "Playing video #\(index)\(pos): \(cached.title)")
            }
            return (false, detail)
        }

        activate(app: browser)
        _ = await waitForFrontmost(app: browser, timeoutMs: 450)

        // 2) Live fallback: use the exact same viewport-aware collector as AXSnapshotService.
        let pid = browser.processIdentifier
        let visible = await Task.detached(priority: .userInitiated) {
            AXSnapshotService.collectVisibleYouTubeVideos(pid: pid, maxVisited: 2800, timeoutSeconds: 0.65)
        }.value

        guard visible.count >= index else {
            let bName = browser.localizedName ?? "browser"
            return (false, "Found only \(visible.count) visible YouTube video(s) in \(bName).")
        }

        let pick = visible[index - 1]
        let url = "https://www.youtube.com/watch?v=\(pick.videoID)"
        let (ok, detail) = await openURL(url, in: nil, preferredBrowser: browser, newTab: newTab)
        if ok {
            let pos = pick.position.isEmpty ? "" : " [\(pick.position)]"
            return (true, "Playing video #\(index)\(pos): \(pick.title)")
        }
        return (false, detail)
    }

    private static func collectYouTubeLinks(
        in element: AXUIElement,
        depth: Int,
        deadline: TimeInterval,
        targetCount: Int,
        visited: inout Int,
        seenVideoIDs: inout Set<String>,
        hits: inout [(url: String, title: String)]
    ) {
        guard depth <= 35,
              visited < 2200,
              hits.count < targetCount,
              ProcessInfo.processInfo.systemUptime < deadline else {
            return
        }
        visited += 1

        let role = copyStringAttr(element, kAXRoleAttribute as CFString)
        if role == "AXLink", let rawURL = copyURLStringAttr(element, kAXURLAttribute as CFString) {
            if let videoID = extractYouTubeVideoID(from: rawURL),
               !seenVideoIDs.contains(videoID) {
                seenVideoIDs.insert(videoID)
                let title = copyStringAttr(element, kAXTitleAttribute as CFString)
                let desc = copyStringAttr(element, kAXDescriptionAttribute as CFString)
                let label = !title.isEmpty ? title : desc
                hits.append((url: "https://www.youtube.com/watch?v=\(videoID)", title: label))
                if hits.count >= targetCount {
                    return
                }
            }
        }

        var childrenVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
              let children = childrenVal as? [AXUIElement] else {
            return
        }
        for child in children {
            if hits.count >= targetCount || visited >= 2200 || ProcessInfo.processInfo.systemUptime >= deadline {
                return
            }
            collectYouTubeLinks(
                in: child,
                depth: depth + 1,
                deadline: deadline,
                targetCount: targetCount,
                visited: &visited,
                seenVideoIDs: &seenVideoIDs,
                hits: &hits
            )
        }
    }

    private static func extractYouTubeVideoID(from rawURL: String) -> String? {
        guard let comps = URLComponents(string: rawURL),
              let host = comps.host?.lowercased(),
              host.contains("youtube.com") || host.contains("youtu.be") else {
            return nil
        }
        if comps.path == "/watch",
           let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
           v.count >= 6 {
            return v
        }
        if host.contains("youtu.be") {
            let trimmed = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed.count >= 6 {
                return trimmed
            }
        }
        return nil
    }

    private static func copyURLStringAttr(_ element: AXUIElement, _ attr: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success, let value else {
            return nil
        }
        if let url = value as? URL {
            return url.absoluteString
        }
        if let nsURL = value as? NSURL {
            return nsURL.absoluteString
        }
        if let str = value as? String, !str.isEmpty {
            return str
        }
        return nil
    }

    static func focusedRole(in app: NSRunningApplication) -> String? {
        guard AccessibilityPermissions.isTrusted else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var focusedVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedVal) == .success,
              let focusedVal,
              CFGetTypeID(focusedVal) == AXUIElementGetTypeID() else {
            return nil
        }
        let focusedEl = focusedVal as! AXUIElement
        let role = copyStringAttr(focusedEl, kAXRoleAttribute as CFString)
        return role.isEmpty ? nil : role
    }

    static func isTextInputFocused(in app: NSRunningApplication) -> Bool {
        guard let role = focusedRole(in: app) else { return false }
        let editableRoles: Set<String> = [
            "AXTextArea",
            "AXTextField",
            "AXSearchField",
            "AXComboBox",
            "AXWebArea"
        ]
        return editableRoles.contains(role)
    }

    /// Best-effort: finds the largest/first `AXTextArea` inside the app's focused window and sets AX focus.
    @discardableResult
    static func focusEditableArea(in app: NSRunningApplication) -> Bool {
        guard AccessibilityPermissions.isTrusted else { return false }
        if isTextInputFocused(in: app) { return true }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              let winVal,
              CFGetTypeID(winVal) == AXUIElementGetTypeID() else {
            return false
        }
        guard let area = findFirstTextArea(in: winVal as! AXUIElement, depth: 0) else {
            return false
        }
        let setRes = AXUIElementSetAttributeValue(area, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if setRes == .success {
            return true
        }
        return AXUIElementPerformAction(area, kAXPressAction as CFString) == .success
    }

    private static func findFirstTextArea(in element: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth <= 12 else { return nil }
        let role = copyStringAttr(element, kAXRoleAttribute as CFString)
        if role == "AXTextArea" || role == "AXTextField" {
            return element
        }
        var childrenVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
              let children = childrenVal as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let found = findFirstTextArea(in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func copyStringAttr(_ element: AXUIElement, _ attr: CFString) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success,
              let str = value as? String else {
            return ""
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func copyUInt32Attr(_ element: AXUIElement, _ attr: CFString) -> UInt32? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success,
              let num = value as? NSNumber else {
            return nil
        }
        return num.uint32Value
    }

    private static func copyBoolAttr(_ element: AXUIElement, _ attr: CFString) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success,
              let num = value as? Bool else {
            return nil
        }
        return num
    }

    private static func normalizeAppName(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let trimSet = CharacterSet(charactersIn: ".,!?;:\"'")
        s = s.trimmingCharacters(in: trimSet)
        if s.hasPrefix("the ") {
            s = String(s.dropFirst(4))
        }
        if s.hasSuffix(" app") {
            s = String(s.dropLast(4))
        } else if s.count > 4 && s.hasSuffix("app") && !knownBundleIDs.keys.contains(s) {
            let stripped = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if knownBundleIDs.keys.contains(stripped) {
                s = stripped
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
