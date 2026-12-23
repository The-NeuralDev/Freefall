import Foundation

enum MacIntent: Sendable, Equatable {
    case startDictation(appName: String?, createNew: Bool)
    case newNote
    case shortcut(keys: String, appName: String?, label: String)
    case openURL(url: String, appName: String?, label: String, newTab: Bool)
    case openSearchResult(index: Int, newTab: Bool)
    case scroll(direction: String, amount: String?)
    case scrollMore(amount: String?)
    case repeatLast
    case media(action: String, appName: String?)
    case window(action: String, appName: String?)
    case clickLabel(label: String)
    case openApp(name: String)
}

enum DictationCommand: Sendable, Equatable {
    case stop(leadingText: String)
    case newLine(leadingText: String)
    case newParagraph(leadingText: String)
    case typeText(String)
}

enum MacIntentRouter {
    /// Parses clear, direct Mac-control / dictation utterances so Freefall can
    /// execute them immediately (< 1 ms) and silently without hitting the LLM or TTS.
    /// More nuanced or multi-step phrases fall through to Gemma 4 E4B with `mac_*` tools.
    static func parse(_ rawText: String) -> MacIntent? {
        var text = rawText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
        guard !text.isEmpty else { return nil }

        // Strip common conversational lead-ins, polite requests, and filler words (allowing punctuation)
        if let leadInRegex = try? NSRegularExpression(
            pattern: #"^(?:(?:hey|ok|okay)\s+freefall|freefall|okay|ok|please|pls|plz|kindly|can\s+(?:you|u)|could\s+(?:you|u)|would\s+(?:you|u)(?:\s+mind)?|will\s+(?:you|u)|go\s+ahead\s+and|hey|just|uh+|um+|er+)[\s,.;:!?-]+"#
        ) {
            while let match = leadInRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 0), in: text) {
                text = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Strip polite trailing modifiers like "open mail please" / "open the mail for me"
        text = text.replacingOccurrences(
            of: #"\s+(?:please|pls|plz|for\s+me|right\s+now|now)$"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        // Collapse inline spoken fillers like "open uh notes" -> "open notes"
        text = text.replacingOccurrences(
            of: #"\b(?:uh+|um+|er+)\b\s*"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        // Collapse immediate stutter duplicates like "switch switch to a new tab" -> "switch to a new tab"
        text = text.replacingOccurrences(
            of: #"\b([a-z]+)\s+\1\b"#,
            with: "$1",
            options: .regularExpression
        )

        // Normalize trailing punctuation after lead-in stripping
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))

        // 0) Instant repeat ("again", "do it again", "one more time")
        let repeatPhrases: Set<String> = [
            "again", "do it again", "do that again", "one more time", "once more", "repeat", "same again", "more"
        ]
        if repeatPhrases.contains(text) {
            return .repeatLast
        }

        // 1) "open [app] ... and start typing/dictating ..."
        let dictationVerbs = [
            "start typing",
            "start dictating",
            "begin dictating",
            "dictate",
            "type whatever i say",
            "type what i say",
            "type everything i say",
            "write whatever i say",
            "write what i say",
            "take dictation",
            "listen and type"
        ]
        if dictationVerbs.contains(where: { text.contains($0) }) {
            let wantsNew = text.contains("new note") || text.contains("new document") || text.contains("new doc") || text.contains("create a new") || text.contains("blank note")
            if let appName = extractAppName(from: text) {
                return .startDictation(appName: appName, createNew: wantsNew || appName.lowercased() == "notes")
            }
            if text.contains("new note") || text.contains("notes") {
                return .startDictation(appName: "Notes", createNew: true)
            }
            return .startDictation(appName: nil, createNew: wantsNew)
        }

        // Extract optional "in a new tab" / "new tab" modifier for navigation commands
        let (textWithoutNewTab, wantsNewTab) = stripNewTabSuffix(text)

        // 2) Direct browser search intents (YouTube / Google / Safari)
        if let searchIntent = parseBrowserSearch(textWithoutNewTab, newTab: wantsNewTab) {
            return searchIntent
        }

        // 2b) "play the first video" / "open the second result" on YouTube (must precede media "play"!)
        if let resultIntent = parsePlayVideoResult(textWithoutNewTab, newTab: wantsNewTab) {
            return resultIntent
        }

        // 2c) Instant Skip Ad
        if text.contains("skip ad") || text.contains("skip the ad") || text == "click skip" || text == "skip" {
            return .clickLabel(label: "Skip Ad")
        }

        // 2d) Instant media / video playback controls (pause, resume, mute, fullscreen, seek, volume, captions)
        if let mediaIntent = parseMediaIntent(text) {
            return mediaIntent
        }

        // 2e) Instant scrolling (with small/medium/large + contextual "scroll it a bit")
        if let scrollIntent = parseScrollIntent(text) {
            return scrollIntent
        }

        // 2f) Instant window / tab / browser history controls (minimize, hide, quit, back, forward, next/prev tab)
        if let windowIntent = parseWindowIntent(text) {
            return windowIntent
        }

        // 3) Common instant browser/window shortcuts
        let newTabPhrases: Set<String> = [
            "new tab", "open a new tab", "open new tab", "create a new tab", "create new tab",
            "add a new tab", "switch to a new tab", "switch to new tab", "go to a new tab",
            "go to new tab", "make a new tab", "start a new tab"
        ]
        if newTabPhrases.contains(text) {
            return .shortcut(keys: "cmd+t", appName: nil, label: "New tab")
        }

        let closeTabPhrases: Set<String> = [
            "close tab", "close this tab", "close the tab"
        ]
        if closeTabPhrases.contains(text) {
            return .shortcut(keys: "cmd+w", appName: nil, label: "Closed tab")
        }

        let reloadPhrases: Set<String> = [
            "reload", "reload page", "reload this page", "refresh", "refresh page", "refresh this page"
        ]
        if reloadPhrases.contains(text) {
            return .shortcut(keys: "cmd+r", appName: nil, label: "Reloaded page")
        }

        // 4) "create a new note" / "new note" / "make a note"
        let newNotePhrases: Set<String> = [
            "new note",
            "create a new note",
            "create new note",
            "open a new note",
            "open new note",
            "make a new note",
            "make a note",
            "start a new note"
        ]
        if newNotePhrases.contains(text) {
            return .newNote
        }

        // 5) Simple "open <site or app>" / "opening <app>" / "launch <app>" / "switch to <app>" / "get back to <app>"
        for verb in ["get back to ", "go back to ", "back to ", "bring up ", "switch to ", "go to ", "opening ", "open ", "launching ", "launch ", "focusing ", "focus ", "showing ", "show "] where textWithoutNewTab.hasPrefix(verb) {
            let candidate = String(textWithoutNewTab.dropFirst(verb.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
            guard !candidate.isEmpty, candidate.split(separator: " ").count <= 4 else { return nil }
            let cleanName = stripAppNoise(candidate)
            if let siteURL = knownWebsites[cleanName] {
                return .openURL(url: siteURL, appName: nil, label: "Opened \(cleanName.capitalized)", newTab: wantsNewTab)
            }
            if !cleanName.isEmpty {
                return .openApp(name: cleanName)
            }
        }

        return nil
    }

    private static let knownWebsites: [String: String] = [
        "youtube": "https://www.youtube.com",
        "google": "https://www.google.com",
        "github": "https://github.com",
        "linkedin": "https://www.linkedin.com",
        "instagram": "https://www.instagram.com",
        "reddit": "https://www.reddit.com",
        "twitter": "https://x.com",
        "x": "https://x.com",
        "gmail": "https://mail.google.com",
        "netflix": "https://www.netflix.com",
        "chatgpt": "https://chatgpt.com"
    ]

    private static func stripNewTabSuffix(_ text: String) -> (String, Bool) {
        let pattern = #"\s+(?:in|on|into)\s+(?:a\s+)?new\s+tab$"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 0), in: text) {
            let stripped = String(text[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
            return (stripped, true)
        }
        return (text, false)
    }

    private static func parseBrowserSearch(_ text: String, newTab: Bool) -> MacIntent? {
        let patterns: [(String, (String) -> String, String)] = [
            (
                #"^(?:in|on)\s+youtube[,\s]+search(?:\s+for)?\s+(.+)$"#,
                { "https://www.youtube.com/results?search_query=\($0)" },
                "YouTube search"
            ),
            (
                #"^search(?:\s+(?:a\s+)?videos?)?\s+(?:on|in|and)\s+youtube\s+(?:for\s+)?(.+)$"#,
                { "https://www.youtube.com/results?search_query=\($0)" },
                "YouTube search"
            ),
            (
                #"^(?:search\s+youtube|youtube\s+search)(?:\s+for)?\s+(.+)$"#,
                { "https://www.youtube.com/results?search_query=\($0)" },
                "YouTube search"
            ),
            (
                #"^play\s+(.+?)\s+on\s+youtube$"#,
                { "https://www.youtube.com/results?search_query=\($0)" },
                "YouTube search"
            ),
            (
                #"^(?:in|on)\s+(?:google|safari)[,\s]+search(?:\s+for)?\s+(.+)$"#,
                { "https://www.google.com/search?q=\($0)" },
                "Google search"
            ),
            (
                #"^search\s+(?:on\s+|in\s+)?(?:google|safari)\s+(?:for\s+)?(.+)$"#,
                { "https://www.google.com/search?q=\($0)" },
                "Google search"
            ),
            (
                #"^google\s+(.+)$"#,
                { "https://www.google.com/search?q=\($0)" },
                "Google search"
            )
        ]

        for (pattern, urlBuilder, labelPrefix) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else {
                continue
            }
            let rawQuery = String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:"))
            guard !rawQuery.isEmpty else { continue }
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&+=?#")
            guard let encoded = rawQuery.addingPercentEncoding(withAllowedCharacters: allowed) else { continue }
            let urlStr = urlBuilder(encoded)
            return .openURL(url: urlStr, appName: nil, label: "\(labelPrefix): \(rawQuery)", newTab: newTab)
        }
        return nil
    }

    private static func parsePlayVideoResult(_ text: String, newTab: Bool) -> MacIntent? {
        // Strip leading "no", "nope", "actually" correction words for follow-ups like
        // "no play the first video which is being shown in youtube"
        let cleaned = text.replacingOccurrences(
            of: #"^(?:no|nope|actually|instead)[\s,]+"#,
            with: "",
            options: .regularExpression
        )

        let pattern = #"^(?:play|open|click|watch|select)\s+(?:the\s+)?(first|1st|second|2nd|third|3rd|fourth|4th|fifth|5th|one|top)\s+(?:video|result|link|one)(?:\b.*)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
              let range = Range(match.range(at: 1), in: cleaned) else {
            return nil
        }

        let token = cleaned[range].lowercased()
        let index: Int
        switch token {
        case "first", "1st", "top", "one": index = 1
        case "second", "2nd": index = 2
        case "third", "3rd": index = 3
        case "fourth", "4th": index = 4
        case "fifth", "5th": index = 5
        default: return nil
        }
        return .openSearchResult(index: index, newTab: newTab)
    }

    private static func parseScrollIntent(_ text: String) -> MacIntent? {
        // Contextual "scroll it a bit" / "scroll more" repeats last direction in AppState
        let smallMorePhrases: Set<String> = [
            "scroll a bit", "scroll it a bit", "scroll slightly", "scroll a little", "scroll it a little",
            "scroll a little bit", "scroll just a bit", "scroll bit"
        ]
        if smallMorePhrases.contains(text) {
            return .scrollMore(amount: "small")
        }
        let morePhrases: Set<String> = [
            "scroll more", "scroll further", "keep scrolling", "scroll again", "scroll some more", "scroll it more"
        ]
        if morePhrases.contains(text) {
            return .scrollMore(amount: "medium")
        }

        // Top / bottom
        if ["scroll to top", "scroll to the top", "go to top", "go to the top", "top of the page", "scroll all the way up"].contains(text) {
            return .scroll(direction: "top", amount: nil)
        }
        if ["scroll to bottom", "scroll to the bottom", "go to bottom", "go to the bottom", "bottom of the page", "scroll all the way down"].contains(text) {
            return .scroll(direction: "bottom", amount: nil)
        }

        // Directional scroll with optional object ("the page", "the screen", "it") and optional amount
        let pattern = #"^(?:scroll|move|page)\s+(?:(?:the\s+)?(?:page|screen|window|it)\s+)?(down|up)(?:\s+(a\s+(?:little\s+)?bit(?:\s+more)?|a\s+little(?:\s+more)?|slightly(?:\s+more)?|a\s+lot(?:\s+more)?|some\s+more|more|further|fast|far))?$"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let dirRange = Range(match.range(at: 1), in: text) {
            let dir = text[dirRange].lowercased()
            var amount: String? = "medium"
            if let amtRange = Range(match.range(at: 2), in: text) {
                let mod = text[amtRange].lowercased()
                if mod.contains("bit") || mod.contains("little") || mod.contains("slight") {
                    amount = "small"
                } else if mod.contains("lot") || mod.contains("fast") || mod.contains("far") {
                    amount = "large"
                }
            }
            return .scroll(direction: dir, amount: amount)
        }

        if ["go down", "scroll further down"].contains(text) {
            return .scroll(direction: "down", amount: "medium")
        }
        if ["go up", "scroll back up"].contains(text) {
            return .scroll(direction: "up", amount: "medium")
        }
        return nil
    }

    private static func parseMediaIntent(_ text: String) -> MacIntent? {
        // Explicit app extraction for "pause the video in safari" / "pause safari" (including common STT typo "sapari")
        let normalized = text.replacingOccurrences(of: #"\bsapari\b"#, with: "safari", options: .regularExpression)
        let targetApp: String? = {
            if normalized.contains("safari") { return "Safari" }
            if normalized.contains("chrome") { return "Chrome" }
            if normalized.contains("arc") && normalized.split(separator: " ").contains("arc") { return "Arc" }
            if normalized.contains("brave") { return "Brave" }
            if normalized.contains("firefox") { return "Firefox" }
            if normalized.contains("spotify") { return "Spotify" }
            if normalized.contains("apple music") || normalized.contains(" music") { return "Music" }
            return nil
        }()

        // Pause
        let pauseExact: Set<String> = [
            "pause", "pause it", "pause video", "pause the video", "pause this video",
            "pause youtube", "pause safari", "pause music", "pause the music",
            "pause song", "pause the song", "pause playback", "stop the video", "stop video"
        ]
        if pauseExact.contains(normalized)
            || normalized.range(of: #"^pause\s+(?:the\s+|this\s+)?(?:video|youtube|safari|music|song|track|playback|audio)\b.*$"#, options: .regularExpression) != nil {
            return .media(action: "pause", appName: targetApp)
        }

        // Play / Resume / Unpause
        let playExact: Set<String> = [
            "play", "resume", "unpause", "continue", "play it", "resume it",
            "play video", "play the video", "play this video", "resume video", "resume the video",
            "resume this video", "continue video", "continue the video", "continue watching",
            "resume playback", "resume music", "resume the music", "unpause the video", "unpause video"
        ]
        if playExact.contains(normalized)
            || normalized.range(of: #"^(?:resume|unpause)\s+(?:the\s+|this\s+)?(?:video|youtube|safari|music|song|track|playback|audio)\b.*$"#, options: .regularExpression) != nil {
            return .media(action: "play", appName: targetApp)
        }

        // Mute / Unmute
        if ["mute", "mute it", "mute video", "mute the video", "mute this video", "mute youtube", "mute safari", "mute tab", "mute the tab", "mute this tab", "silence video"].contains(normalized) {
            return .media(action: "mute", appName: targetApp)
        }
        if ["unmute", "unmute it", "unmute video", "unmute the video", "unmute this video", "unmute youtube", "unmute safari", "unmute tab", "unmute the tab", "unmute this tab"].contains(normalized) {
            return .media(action: "unmute", appName: targetApp)
        }

        // Fullscreen (video / player)
        if ["fullscreen", "full screen", "make it full screen", "make it fullscreen", "enter full screen", "enter fullscreen", "go full screen", "go fullscreen", "fullscreen the video", "full screen the video"].contains(normalized) {
            return .media(action: "fullscreen", appName: targetApp)
        }
        if ["exit full screen", "exit fullscreen", "leave full screen", "leave fullscreen", "quit full screen", "close full screen"].contains(normalized) {
            return .media(action: "exit_fullscreen", appName: targetApp)
        }

        // Seek forward / backward
        if ["skip forward", "forward 10 seconds", "skip ahead", "fast forward", "seek forward", "forward ten seconds", "jump forward", "go forward 10 seconds"].contains(normalized) {
            return .media(action: "forward", appName: targetApp)
        }
        if ["rewind", "rewind 10 seconds", "go back 10 seconds", "skip back", "skip backward", "seek backward", "back 10 seconds", "jump back", "rewind ten seconds"].contains(normalized) {
            return .media(action: "backward", appName: targetApp)
        }

        // Next / Previous video
        if ["next video", "play next video", "play the next video", "skip video", "skip this video", "next song", "next track"].contains(normalized) {
            return .media(action: "next", appName: targetApp)
        }
        if ["previous video", "previous song", "previous track", "last video"].contains(normalized) {
            return .media(action: "previous", appName: targetApp)
        }

        // Captions / subtitles
        if ["captions", "subtitles", "turn on captions", "turn off captions", "toggle captions", "turn on subtitles", "turn off subtitles", "closed captions", "cc"].contains(normalized) {
            return .media(action: "captions", appName: targetApp)
        }

        // System volume
        if ["volume up", "turn up volume", "turn up the volume", "turn the volume up", "louder", "increase volume", "increase the volume"].contains(normalized) {
            return .media(action: "volume_up", appName: nil)
        }
        if ["volume down", "turn down volume", "turn down the volume", "turn the volume down", "quieter", "decrease volume", "decrease the volume", "lower volume", "lower the volume"].contains(normalized) {
            return .media(action: "volume_down", appName: nil)
        }

        return nil
    }

    private static func parseWindowIntent(_ text: String) -> MacIntent? {
        // Minimize / Hide / Quit / Close window
        let windowPatterns: [(String, String)] = [
            (#"^(?:minimize|minimise)(?:\s+(?:the\s+|this\s+)?window|\s+(.+))?$"#, "minimize"),
            (#"^hide(?:\s+(?:the\s+|this\s+)?window|\s+(.+))?$"#, "hide"),
            (#"^quit\s+(.+)$"#, "quit"),
            (#"^close\s+(?:the\s+|this\s+)?window$"#, "close_window"),
            (#"^close\s+(.+)$"#, "close_window")
        ]
        for (pattern, action) in windowPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
                continue
            }
            var appName: String? = nil
            if match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) {
                let candidate = stripAppNoise(String(text[r]))
                if !candidate.isEmpty && !["tab", "this tab", "the tab", "it", "window"].contains(candidate) {
                    appName = candidate
                }
            }
            // Don't intercept "close tab" / "close this tab" / "close the tab" here.
            if action == "close_window" && (text == "close tab" || text == "close this tab" || text == "close the tab") {
                continue
            }
            if action == "close_window", let appName, appName.contains("tab") {
                continue
            }
            return .window(action: action, appName: appName)
        }

        // Browser history & tabs (careful: "go back to safari" is handled by openApp, NOT here!)
        if ["go back", "navigate back", "back a page", "previous page", "go back a page"].contains(text) {
            return .window(action: "back", appName: nil)
        }
        if ["go forward", "navigate forward", "forward a page", "next page"].contains(text) {
            return .window(action: "forward", appName: nil)
        }
        if ["next tab", "switch to next tab", "switch to the next tab", "go to next tab", "go to the next tab"].contains(text) {
            return .window(action: "next_tab", appName: nil)
        }
        if ["previous tab", "prev tab", "switch to previous tab", "switch to the previous tab", "go to previous tab", "go to the previous tab", "last tab"].contains(text) {
            return .window(action: "prev_tab", appName: nil)
        }
        return nil
    }

    /// Parses finalized STT phrases while already inside Dictation Mode.
    /// Voice exit/editing commands require the "freefall" wake prefix so normal
    /// dictated prose like "he told me to stop typing" is typed verbatim.
    static func parseDictationCommand(_ rawText: String) -> DictationCommand {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .typeText("") }

        let pattern = #"(?i)(?:^|[\s,.;:!?])freefall[\s,.:;!?-]+(stop typing|stop dictating|stop dictation|end dictation|exit dictation|i'?m done|done typing|that'?s all|new paragraph|new line|next line|press enter|press return)[\s.,!?;:]*$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let fullRange = Range(match.range(at: 0), in: trimmed),
           let cmdRange = Range(match.range(at: 1), in: trimmed) {
            let leading = String(trimmed[..<fullRange.lowerBound])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
            let cmd = trimmed[cmdRange].lowercased()

            if cmd == "new paragraph" {
                return .newParagraph(leadingText: leading)
            }
            if cmd == "new line" || cmd == "next line" || cmd == "press enter" || cmd == "press return" {
                return .newLine(leadingText: leading)
            }
            return .stop(leadingText: leading)
        }

        return .typeText(trimmed)
    }

    private static func extractAppName(from text: String) -> String? {
        let patterns = [
            #"(?:open|launch|switch to|go to|get back to|back to)\s+([a-z0-9 ]+?)(?:\s+app)?(?:\s+and\b|\s+then\b|\s+to\b|\s*,|$)"#,
            #"\bin\s+([a-z0-9 ]+?)(?:\s+app)?(?:\s+and\b|\s+then\b|\s*,|$)"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            let candidate = stripAppNoise(String(text[range]))
            if !candidate.isEmpty && candidate.split(separator: " ").count <= 3 {
                return candidate
            }
        }
        return nil
    }

    private static func stripAppNoise(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:\"'"))
        if s.hasPrefix("the ") { s = String(s.dropFirst(4)) }
        if s.hasSuffix(" app") {
            s = String(s.dropLast(4))
        } else if s.count > 4 && s.hasSuffix("app") && !["whatsapp"].contains(s) {
            let trimmedApp = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedApp.isEmpty && ["notes", "safari", "finder", "mail", "messages", "music", "calendar", "reminders", "calculator", "terminal", "textedit", "preview", "photos", "chrome", "arc", "brave", "firefox", "slack", "discord", "spotify", "xcode", "notion", "obsidian", "vscode"].contains(trimmedApp) {
                s = trimmedApp
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
