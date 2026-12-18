import Foundation

/// Only direct user input enters this grammar. Content from the screen and model stays display-only.
enum DesktopIntent: Equatable {
    enum NoteColor: String, CaseIterable { case white, mint, amber, blue, pink }

    enum Folder: String, CaseIterable {
        case home = "Home", applications = "Applications", desktop = "Desktop"
        case downloads = "Downloads", documents = "Documents", pictures = "Pictures"
        case movies = "Movies", music = "Music"
    }

    case app(String, runningOnly: Bool)
    case folder(Folder)
    case website(URL)
    case githubLogoScreenshot
    case wallpaperSettings
    case changeWallpaper(filename: String?, openSettings: Bool)
    case window
    case locate(String)
    case press(String)
    case type(String, into: String)
    case screenNote(String)
    case screenNoteColor(NoteColor)
    case clearScreenNote
    case cancel

    static func parse(_ input: String) -> DesktopIntent? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 2048, raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        // Parse quoted text before collapsing whitespace. Smart quotes are common on macOS.
        if let match = raw.wholeMatch(of: #/(?i)(?:please +)?type +(?:"([^"]+)"|“([^”]+)”) +into +(?:"([^"]+)"|“([^”]+)”)[.?!]?/#),
           let literal = match.1 ?? match.2, let field = match.3 ?? match.4 {
            let label = field.trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, label.count <= 160, raw.rangeOfCharacter(from: .newlines) == nil,
                  !literal.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return .type(String(literal), into: label)
        }
        if let note = raw.wholeMatch(of: #/(?i)(?:please +)?(?:write|show(?! +me +)) +(.+?),? +on +(?:top +of +)?(?:(?:the|my) +)?screen[.?!]?/#)?.1
            ?? raw.wholeMatch(of: #/(?i)(?:please +)?overlay *: *(.+)/#)?.1 {
            guard raw.rangeOfCharacter(from: .newlines) == nil else { return nil }
            let literal: String
            if let quoted = note.wholeMatch(of: #/(?:"([^"]+)"|“([^”]+)”)[.?!]?/#),
               let contents = quoted.1 ?? quoted.2 {
                literal = String(contents)
            } else {
                // Only a quoted note can contain words that look like another instruction.
                guard note.firstMatch(of: #/(?i)["“”]| +(?:into|then) +|(?: +and +|[,;.!?] *)(?:open|launch|show|write|type|press|click|clear|hide|remove|stop|set|make|change|send|delete)\b/#) == nil
                else { return nil }
                literal = note.trimmingCharacters(in: .whitespaces)
            }
            guard literal.count <= 140, !literal.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return .screenNote(literal)
        }
        // Preserve the filename's case and internal spaces before normalizing the rest of the command.
        let settings = raw.prefixMatch(of: #/(?i)(?:please +)?open +(?:up +)?(?:(?:my|the) +)?(?:system +)?settings,? +(?:and +(?:then +)?|then +|to +)/#)
        let action = raw[(settings?.range.upperBound ?? raw.startIndex)...]
        if let change = action.wholeMatch(of: #/(?i)(?:please +)?(?:set|change) +(?:(?:my|the) +)?(?:wallpaper|desktop +background)(?: +to +(?:"([^"]+)"|“([^”]+)”|(.+?)))?[.?!]?/#) {
            let filename = (change.1 ?? change.2 ?? change.3).map(String.init)
            if let filename {
                guard filename.utf8.count <= 255,
                      filename.wholeMatch(of: #/(?i)[\p{L}\p{N}_-][\p{L}\p{N}_ .'’()-]*\.(?:jpe?g|png|heic|heif|tiff?|webp)/#) != nil,
                      filename.firstMatch(of: #/(?i) +(?:then|and +(?:then|open|set|change|press|click|type)) +/#) == nil
                else { return nil }
            }
            return .changeWallpaper(filename: filename, openSettings: settings != nil)
        }
        let phrase = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var request = phrase.lowercased().hasPrefix("please ") ? String(phrase.dropFirst(7)) : phrase
        if request.lowercased().hasPrefix("open up ") {
            request = "Open " + String(request.dropFirst("open up ".count))
        }
        var text = request
        if let last = text.last, ".?!".contains(last) { text.removeLast() }
        let key = text.lowercased()
        if ["stop", "cancel", "never mind"].contains(key) { return .cancel }
        if key.wholeMatch(of: #/(?:clear|hide|remove) (?:(?:the|my) )?(?:overlay|screen note)/#) != nil {
            return .clearScreenNote
        }
        if let name = key.wholeMatch(of: #/(?:make|set|change) (?:(?:the|my) )?(?:overlay|screen note|note)(?: text)?(?: colou?r)? (?:to )?([a-z]+)/#)?.1,
           let color = NoteColor(rawValue: String(name)) {
            return .screenNoteColor(color)
        }
        if ["what window is active", "what app is active", "active window",
            "what's the active window", "which window is active"].contains(key) { return .window }

        // Match the complete spoken destination before the generic app fallback.
        // “Open up my wallpaper settings” should never look for an app with that name.
        let navigation = #/(?:(?:can|could|would|will) you,? )?(?:please,? )?(?:open(?: up)?|go to|take me to|launch) (?:(?:my|the) )?(.+?)(?: for me)?(?:,? please)?[,.?!]*/#
        if let destination = key.wholeMatch(of: navigation)?.1 {
            if destination.wholeMatch(of: #/(?:wall ?paper|desktop background) settings?(?: in (?:system )?settings)?/#) != nil ||
               destination.wholeMatch(of: #/(?:system )?settings (?:to|for) (?:(?:my|the) )?(?:wall ?paper|desktop background)/#) != nil {
                return .wallpaperSettings
            }
            if destination == "system settings" || destination == "settings" {
                return .app("System Settings", runningOnly: false)
            }
            // Reject incomplete settings requests and unrelated follow-up actions.
            if destination.prefixMatch(of: #/(?:(?:wall ?paper|desktop background) settings?|(?:system )?settings)\b/#) != nil {
                return nil
            }
        }
        if settings != nil { return nil }

        // Treat the entire Safari demonstration as one fixed intent. A partial match
        // must not fall through and launch an app named after the remaining words.
        let spoken = key.replacingOccurrences(of: #" *, *|\. +"#, with: " ", options: .regularExpression)
        if spoken.range(of: #"^(?:open|launch) .+ (?:go to |visit |circle |take (?:a )?screen ?shot\b)"#,
                        options: .regularExpression) != nil {
            let steps = [
                #"(?:open|launch) safari"#,
                #"(?:go to|visit) (?:git ?hub(?: dot com)?|(?:https://)?(?:www\.)?github\.com/?)"#,
                #"circle (?:the git ?hub |git ?hub |the |its )?logo"#,
                #"take (?:a )?screen ?shot(?: of (?:it|the logo|the page))?"#
            ]
            let command = steps.joined(separator: #" (?:and then |and |then )?"#)
            guard spoken.range(of: "^" + command + "$", options: .regularExpression) != nil else { return nil }
            return .githubLogoScreenshot
        }

        // Keep URL case, query, fragment and punctuation exactly as supplied.
        if request.lowercased().hasPrefix("open ") {
            let argument = String(request.dropFirst(5))
            if argument.contains("://") {
                guard !argument.contains(where: { $0.isWhitespace }), !argument.contains("\\"),
                      let url = URL(string: argument, encodingInvalidCharacters: false),
                      let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
                else { return nil }
                return .website(url)
            }
        }

        for verb in ["show me ", "highlight ", "press ", "click ", "switch to ", "open ", "launch "]
            where key.hasPrefix(verb) {
            var target = String(text.dropFirst(verb.count))
            if target.first == "\"", target.last == "\"", target.count >= 2 {
                target = String(target.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
            guard !target.isEmpty, target.count <= 160,
                  ![" and then ", " then ", " and press ", " and click ", " and open ", " and type "]
                    .contains(where: { target.lowercased().contains($0) }) else { return nil }
            switch verb {
            case "highlight ", "show me ": return .locate(target)
            case "press ", "click ": return .press(target)
            default:
                if verb == "open " {
                    var name = target.lowercased()
                    if name.hasPrefix("my ") { name.removeFirst(3) }
                    if name.hasSuffix(" folder") { name.removeLast(7) }
                    if let folder = Folder.allCases.first(where: { $0.rawValue.lowercased() == name }) {
                        return .folder(folder)
                    }
                }
                if target.lowercased().hasSuffix(".app") { target.removeLast(4) }
                guard !target.isEmpty, !target.hasPrefix("."),
                      target.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:;`$|<>*?\"")) == nil
                else { return nil }
                return .app(target, runningOnly: verb == "switch to ")
            }
        }
        return nil
    }

    /// Exact, case-insensitive label comparison. No fuzzy match or first-result selection.
    static func matches(_ label: String, _ requested: String) -> Bool {
        label.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(requested) == .orderedSame
    }
}
