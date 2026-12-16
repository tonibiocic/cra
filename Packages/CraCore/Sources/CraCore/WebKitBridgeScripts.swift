import Foundation

/// How an extension's `content_scripts` become WebKit user scripts on a bridged page (the WebKit bridge, a spike).
/// An ISOLATED script runs in the world "cra-bridge-<id>" after the bridge's bootstrap, a MAIN one in the page's world.
/// `document_start` runs at document start; `document_end` and `document_idle` at document end. `all_frames` false is
/// the main frame only. A WebKit user script has no match patterns, so each file starts with a guard made from
/// `matches`, `exclude_matches`, the globs and `match_about_blank`, by Chrome's rules with the port ignored. The guard
/// throws before the file's first line, which keeps the file's own top-level declarations as they are (`Boost.script`).
/// Scripts that an extension registers at run time are not carried.
public enum WebKitBridgeScripts {
    /// The content world of an extension's bridged scripts. The bridge's handler lives only there.
    public static func worldName(_ id: String) -> String { "cra-bridge-\(id)" }

    /// One `content_scripts` entry of a manifest.
    public struct Group: Equatable, Sendable {
        public var matches: [String]
        public var excludeMatches: [String] = []
        public var includeGlobs: [String] = []
        public var excludeGlobs: [String] = []
        public var js: [String] = []
        public var css: [String] = []
        public var runAt: String?
        public var allFrames = false
        public var matchAboutBlank = false
        public var world: String?

        public init(matches: [String], excludeMatches: [String] = [], includeGlobs: [String] = [], excludeGlobs: [String] = [],
                    js: [String] = [], css: [String] = [], runAt: String? = nil, allFrames: Bool = false,
                    matchAboutBlank: Bool = false, world: String? = nil) {
            self.matches = matches
            self.excludeMatches = excludeMatches
            self.includeGlobs = includeGlobs
            self.excludeGlobs = excludeGlobs
            self.js = js
            self.css = css
            self.runAt = runAt
            self.allFrames = allFrames
            self.matchAboutBlank = matchAboutBlank
            self.world = world
        }
    }

    /// The `content_scripts` of a manifest.json; empty when it has none or is not JSON.
    public static func groups(manifest: Data) -> [Group] {
        guard let root = WebKitBridgeValue.parse(String(decoding: manifest, as: UTF8.self)),
              let list = root["content_scripts"]?.array else { return [] }
        let strings = { (v: WebKitBridgeValue?) in (v?.array ?? []).compactMap(\.string) }
        return list.map { g in
            Group(matches: strings(g["matches"]), excludeMatches: strings(g["exclude_matches"]),
                  includeGlobs: strings(g["include_globs"]), excludeGlobs: strings(g["exclude_globs"]),
                  js: strings(g["js"]), css: strings(g["css"]), runAt: g["run_at"]?.string,
                  allFrames: g["all_frames"]?.bool ?? false, matchAboutBlank: g["match_about_blank"]?.bool ?? false,
                  world: g["world"]?.string)
        }
    }

    /// One user script: one file of a group.
    public struct Plan: Equatable, Sendable {
        public enum World: Equatable, Sendable { case bridge, page }
        public enum Time: Equatable, Sendable { case documentStart, documentEnd }
        public enum Kind: Equatable, Sendable { case script, style }

        public let file: String
        public let kind: Kind
        public let world: World
        public let time: Time
        public let mainFrameOnly: Bool
        public let matcher: Matcher
        /// The file of a known dynamic import, which the bridge loads itself (`imports`).
        public let preload: Bool
    }

    /// A dynamic `import()` of a file of the extension, which cannot load on a bridged page: no handler serves
    /// `chrome-extension://`, and a script from it does not load under https in WebKit. The bridge adds the file as a
    /// user script in the importer's world and frames, at document end.
    public struct Import: Equatable, Sendable {
        public let extensionId: String
        public let importer: String
        public let file: String

        public init(extensionId: String, importer: String, file: String) {
            self.extensionId = extensionId
            self.importer = importer
            self.file = file
        }
    }

    /// 1Password's content script for every page imports its page code when the DOM has loaded. `injected.js` is a
    /// classic script (no export, no import.meta), so it runs as a user script.
    public static let imports = [
        Import(extensionId: WebKitBridgeSwitch.onePassword, importer: "inline/inject-content-scripts.js", file: "inline/injected.js"),
    ]

    /// The user scripts of an extension, in the manifest's order (each group's CSS before its JavaScript, as Chrome),
    /// then the preloads of its known imports.
    public static func plans(id: String, groups: [Group]) -> [Plan] {
        var out: [Plan] = []
        var preloads: [Plan] = []
        for g in groups {
            let world: Plan.World = g.world?.uppercased() == "MAIN" ? .page : .bridge
            let time: Plan.Time = g.runAt == "document_start" ? .documentStart : .documentEnd
            let m = matcher(g)
            out += g.css.map { Plan(file: $0, kind: .style, world: world, time: time, mainFrameOnly: !g.allFrames, matcher: m, preload: false) }
            for file in g.js {
                out.append(Plan(file: file, kind: .script, world: world, time: time, mainFrameOnly: !g.allFrames, matcher: m, preload: false))
                for i in imports where i.extensionId == id && i.importer == file && world == .bridge {
                    preloads.append(Plan(file: i.file, kind: .script, world: world, time: .documentEnd, mainFrameOnly: !g.allFrames,
                                         matcher: m, preload: true))
                }
            }
        }
        return out + preloads
    }

    /// The text of one user script: the guard, then the file (a style goes in through a style element), and a
    /// sourceURL so that the page's console names the file.
    public static func source(_ plan: Plan, fileText: String, extensionId: String) -> String {
        let check = "if (!(\(plan.matcher.guardExpression))) throw new Error(\(quoted("Cra: \(plan.file) is not for this page")));\n"
        let body: String
        switch plan.kind {
        case .script: body = fileText
        case .style:
            body = "(css => { const s = document.createElement('style'); s.textContent = css; "
                + "(document.head || document.documentElement).appendChild(s); })(\(quoted(fileText)));"
        }
        return check + body + "\n//# sourceURL=chrome-extension://\(extensionId)/\(plan.file)\n"
    }

    // MARK: - The extension's own files

    /// Chrome's error for a file that an injection names and the extension does not hold.
    public static func couldNotLoad(_ path: String) -> String { "Could not load file: '\(path)'." }

    /// The file that `scripting.executeScript`, `insertCSS` or `removeCSS` names, by Chrome's rule: a path in the
    /// extension's folder, where a leading "/" is that folder. Nil for a missing file or a folder, and for a path that
    /// leaves the extension's folder through ".." or through a symbolic link; the caller answers `couldNotLoad`. The path
    /// is a file path, not a URL, as in Chrome: "%2e%2e" is a name, not "..".
    public static func file(_ path: String, in folder: URL) -> URL? {
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = parts.reduce(root) { $0.appendingPathComponent($1) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        // Symbolic links resolve only for a file that exists, so the check comes after the one above.
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return resolved.path.hasPrefix(base) ? resolved : nil
    }

    // MARK: - Chrome's match rules

    /// A group's patterns as regular expressions over `normalized(_:)`, which mean the same in Swift and in JavaScript.
    public struct Matcher: Codable, Equatable, Sendable {
        public var include: [String]
        public var exclude: [String]
        public var globs: [String]
        public var notGlobs: [String]
        public var aboutBlank: Bool

        /// Whether a script of the group runs on `url`. `parentURL` is the parent's or opener's address of an
        /// about:blank or about:srcdoc frame.
        public func matches(_ url: String, parentURL: String? = nil) -> Bool {
            var address = url
            if url.hasPrefix("about:") {
                guard aboutBlank, let parentURL else { return false }
                address = parentURL
            }
            guard let u = WebKitBridgeScripts.normalized(address) else { return false }
            let any = { (patterns: [String]) in patterns.contains { WebKitBridgeScripts.test($0, u) } }
            return any(include) && !any(exclude) && (globs.isEmpty || any(globs)) && !any(notGlobs)
        }

        /// The same rule as a JavaScript expression on the frame's `location`.
        public var guardExpression: String {
            let json = (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return "((m) => { const n = (l) => l.protocol + '//' + l.hostname + l.pathname + l.search; "
                + "let u; if (location.protocol === 'about:') { if (!m.aboutBlank) return false; "
                + "try { u = n((window.parent !== window ? window.parent : window.opener).location); } catch (e) { return false; } } "
                + "else u = n(location); "
                + "const any = (rs) => rs.some((r) => new RegExp(r).test(u)); "
                + "return any(m.include) && !any(m.exclude) && (m.globs.length === 0 || any(m.globs)) && !any(m.notGlobs); })(\(json))"
        }
    }

    public static func matcher(_ g: Group) -> Matcher {
        Matcher(include: g.matches.compactMap(patternRegex), exclude: g.excludeMatches.compactMap(patternRegex),
                globs: g.includeGlobs.map(globRegex), notGlobs: g.excludeGlobs.map(globRegex), aboutBlank: g.matchAboutBlank)
    }

    /// An address as the rules see it: scheme://host/path?query, the host in lower case, no port, no fragment. nil for
    /// an address without a host part.
    public static func normalized(_ url: String) -> String? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased() else { return nil }
        guard url.dropFirst(scheme.count).hasPrefix("://") else { return nil }
        let host = (c.percentEncodedHost ?? "").lowercased()
        let path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        return "\(scheme)://\(host)\(path)" + (c.percentEncodedQuery.map { "?\($0)" } ?? "")
    }

    /// A match pattern as a regular expression; nil for a pattern Chrome refuses.
    public static func patternRegex(_ pattern: String) -> String? {
        if pattern == "<all_urls>" { return "^(?:https?|wss?|ftp|file)://.*$" }
        guard let sep = pattern.range(of: "://") else { return nil }
        let scheme = String(pattern[..<sep.lowerBound])
        let rest = pattern[sep.upperBound...]
        let schemeRegex: String
        switch scheme {
        case "*": schemeRegex = "https?"
        case "http", "https", "ws", "wss", "ftp", "file": schemeRegex = scheme
        default: return nil
        }
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var host = String(rest[..<slash]).lowercased()
        let path = String(rest[slash...])
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") { host = String(host[..<colon]) }
        let hostRegex: String
        if scheme == "file" {
            guard host.isEmpty else { return nil }
            hostRegex = ""
        } else if host == "*" {
            hostRegex = "[^/]*"
        } else if host.hasPrefix("*.") {
            let base = String(host.dropFirst(2))
            guard !base.isEmpty, !base.contains("*") else { return nil }
            hostRegex = "(?:[^/]*\\.)?" + escape(base)
        } else {
            guard !host.isEmpty, !host.contains("*") else { return nil }
            hostRegex = escape(host)
        }
        return "^\(schemeRegex)://\(hostRegex)\(path.map { $0 == "*" ? ".*" : escape(String($0)) }.joined())$"
    }

    /// An include or exclude glob: `*` any text, `?` one character, over the whole address.
    public static func globRegex(_ glob: String) -> String {
        "^" + glob.map { $0 == "*" ? ".*" : $0 == "?" ? "." : escape(String($0)) }.joined() + "$"
    }

    private static func escape(_ s: String) -> String {
        s.map { "\\^$.|?*+()[]{}".contains($0) ? "\\\($0)" : String($0) }.joined()
    }

    private static func quoted(_ s: String) -> String {
        (try? JSONEncoder().encode(s)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    static func test(_ regex: String, _ s: String) -> Bool {
        guard let r = try? NSRegularExpression(pattern: regex) else { return false }
        return r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}
