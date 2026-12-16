import CraCore
import Foundation
import JavaScriptCore
import Testing

/// How content_scripts become WebKit user scripts on a bridged page, and Chrome's match rules for them.
struct WebKitBridgeScriptsTests {
    private let onePassword = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"
    private let fixture = "kbfnbcaeplbcioakkpcpgfkobkghlhen"

    private func matcher(_ matches: [String], exclude: [String] = [], globs: [String] = [], notGlobs: [String] = [],
                         aboutBlank: Bool = false) -> WebKitBridgeScripts.Matcher {
        WebKitBridgeScripts.matcher(.init(matches: matches, excludeMatches: exclude, includeGlobs: globs, excludeGlobs: notGlobs,
                                          matchAboutBlank: aboutBlank))
    }

    /// Runs a matcher's guard expression as a frame at `url` would; `parent` is the parent frame's address.
    private func guardRuns(_ m: WebKitBridgeScripts.Matcher, at url: String, parent: String? = nil) -> Bool {
        let context = JSContext()!
        func location(_ u: String) -> String {
            let c = URLComponents(string: u)!
            let fields = ["protocol": "\(c.scheme!):", "hostname": (c.host ?? "").lowercased(), "pathname": c.percentEncodedPath,
                          "search": c.percentEncodedQuery.map { "?\($0)" } ?? ""]
            return String(decoding: try! JSONEncoder().encode(fields), as: UTF8.self)
        }
        context.evaluateScript("var location = \(location(url));")
        if let parent {
            context.evaluateScript("var window = { parent: { location: \(location(parent)) } };")
        } else {
            context.evaluateScript("var window = {}; window.parent = window;")
        }
        return context.evaluateScript(m.guardExpression).toBool()
    }

    /// Swift and the page's guard give the same answer.
    private func both(_ m: WebKitBridgeScripts.Matcher, _ url: String, parent: String? = nil) -> Bool {
        let swift = m.matches(url, parentURL: parent)
        let js = guardRuns(m, at: url, parent: parent)
        #expect(swift == js, "Swift and JavaScript disagree on \(url)")
        return swift
    }

    /// The port is ignored, in the pattern and in the address.
    @Test func thePortIsIgnored() {
        let m = matcher(["http://localhost/*"])
        #expect(both(m, "http://localhost:47711/page.html"))
        #expect(both(m, "http://localhost/"))
        #expect(both(matcher(["http://localhost:8080/*"]), "http://localhost:9000/a"))
        #expect(!both(m, "https://localhost/"))
    }

    /// `*.` takes the host and every subdomain, a host in any case; `*` as the scheme is http and https.
    @Test func starDotHostsAndStarSchemes() {
        let m = matcher(["*://*.Example.com/*"])
        #expect(both(m, "https://example.com/"))
        #expect(both(m, "http://a.b.example.com/x?y=1"))
        #expect(both(m, "https://WWW.EXAMPLE.COM/"))
        #expect(!both(m, "https://notexample.com/"))
        #expect(!both(m, "ftp://example.com/"))
        #expect(WebKitBridgeScripts.patternRegex("https://*foo.com/*") == nil, "a star inside a host is refused, as Chrome refuses it")
        #expect(WebKitBridgeScripts.patternRegex("chrome://settings/*") == nil)
        #expect(WebKitBridgeScripts.patternRegex("https://example.com") == nil, "a pattern needs a path")
    }

    /// `<all_urls>` is every web and file address; a path pattern sees the query, never the fragment.
    @Test func allURLsAndPaths() {
        let all = matcher(["<all_urls>"])
        #expect(both(all, "https://www.netflix.com/login"))
        #expect(both(all, "file:///Users/x/a.html"))
        let path = matcher(["https://example.com/foo*"])
        #expect(both(path, "https://example.com/foo?x=1"))
        #expect(both(path, "https://example.com/foobar#frag"))
        #expect(!both(path, "https://example.com/bar?foo"))
        #expect(both(matcher(["https://example.com/a?b"]), "https://example.com/a?b"), "a ? in a pattern is a plain character")
    }

    /// exclude_matches wins; include_globs narrow; exclude_globs remove.
    @Test func excludesAndGlobs() {
        let m = matcher(["https://*/*"], exclude: ["https://*.bank.com/*"], globs: ["*login*", "*sign?in*"], notGlobs: ["*/admin/*"])
        #expect(both(m, "https://example.com/login"))
        #expect(both(m, "https://example.com/sign_in"))
        #expect(!both(m, "https://example.com/home"))
        #expect(!both(m, "https://my.bank.com/login"))
        #expect(!both(m, "https://example.com/admin/login"))
    }

    /// An about:blank frame runs a group's scripts only with match_about_blank, by its parent's address.
    @Test func aboutBlankFollowsItsParent() {
        let on = matcher(["https://example.com/*"], aboutBlank: true)
        let off = matcher(["https://example.com/*"])
        #expect(both(on, "about:blank", parent: "https://example.com/page"))
        #expect(!both(on, "about:blank", parent: "https://other.com/page"))
        #expect(!both(off, "about:blank", parent: "https://example.com/page"))
    }

    /// ISOLATED in the bridge's world, MAIN in the page's; start or end of the document; all frames or the main one.
    @Test func groupsBecomePlans() {
        let manifest = Data("""
        {"content_scripts": [
          {"matches": ["<all_urls>"], "js": ["a.js", "b.js"], "css": ["a.css"], "run_at": "document_start", "all_frames": true},
          {"matches": ["https://*/*"], "js": ["main.js"], "world": "MAIN", "run_at": "document_start", "all_frames": true},
          {"matches": ["https://x.com/*"], "js": ["idle.js"]},
          {"matches": ["https://x.com/*"], "js": ["end.js"], "run_at": "document_end"}
        ]}
        """.utf8)
        let plans = WebKitBridgeScripts.plans(id: fixture, groups: WebKitBridgeScripts.groups(manifest: manifest))
        #expect(plans.map(\.file) == ["a.css", "a.js", "b.js", "main.js", "idle.js", "end.js"])
        #expect(plans.map(\.kind) == [.style, .script, .script, .script, .script, .script])
        #expect(plans.map(\.world) == [.bridge, .bridge, .bridge, .page, .bridge, .bridge])
        #expect(plans.map(\.time) == [.documentStart, .documentStart, .documentStart, .documentStart, .documentEnd, .documentEnd])
        #expect(plans.map(\.mainFrameOnly) == [false, false, false, false, true, true])
        #expect(WebKitBridgeScripts.worldName(fixture) == "cra-bridge-\(fixture)")
        #expect(WebKitBridgeScripts.groups(manifest: Data("{}".utf8)).isEmpty)
    }

    /// 1Password's page code arrives by a dynamic import, which cannot load on a bridged page: the bridge preloads the
    /// file in the importer's world and frames, at document end. No other extension has a row.
    @Test func theImportTableHasOnePasswordsRowOnly() {
        #expect(WebKitBridgeScripts.imports == [.init(extensionId: onePassword, importer: "inline/inject-content-scripts.js", file: "inline/injected.js")])
        let groups = [WebKitBridgeScripts.Group(matches: ["<all_urls>"], js: ["inline/inject-content-scripts.js"], runAt: "document_start", allFrames: true)]
        let plans = WebKitBridgeScripts.plans(id: onePassword, groups: groups)
        #expect(plans.map(\.file) == ["inline/inject-content-scripts.js", "inline/injected.js"])
        let preload = plans.last
        #expect(preload?.preload == true && preload?.time == .documentEnd && preload?.world == .bridge && preload?.mainFrameOnly == false)
        #expect(WebKitBridgeScripts.plans(id: fixture, groups: groups).map(\.file) == ["inline/inject-content-scripts.js"],
                "the fixture's file of the same name has no row")
    }

    /// The guard throws before the file's first line, so the file's own top-level names stay top-level when it runs.
    @Test func theGuardThrowsBeforeTheFile() throws {
        let plan = try #require(WebKitBridgeScripts.plans(id: fixture, groups: [.init(matches: ["https://x.com/*"], js: ["f.js"])]).first)
        let source = WebKitBridgeScripts.source(plan, fileText: "var ran = 1; const kept = 2;", extensionId: fixture)
        #expect(source.hasSuffix("//# sourceURL=chrome-extension://\(fixture)/f.js\n"))
        let here = JSContext()!
        here.evaluateScript("var location = {protocol: 'https:', hostname: 'x.com', pathname: '/', search: ''}; var window = {};")
        here.evaluateScript(source)
        #expect(here.evaluateScript("ran + kept").toInt32() == 3)
        let elsewhere = JSContext()!
        elsewhere.evaluateScript("var location = {protocol: 'https:', hostname: 'y.com', pathname: '/', search: ''}; var window = {};")
        elsewhere.evaluateScript(source)
        #expect(elsewhere.exception?.toString().contains("Cra: f.js is not for this page") == true)
        #expect(elsewhere.evaluateScript("typeof ran").toString() == "undefined")
    }

    /// A file that executeScript or insertCSS names stays in the extension's folder: "..", an absolute path, a
    /// percent-encoded "..", and a symbolic link out all fail as a missing file does, with Chrome's error; a nested file
    /// of the extension loads, also with a leading "/".
    @Test func anInjectedFileStaysInTheExtensionsFolder() throws {
        let fm = FileManager.default
        let top = fm.temporaryDirectory.appendingPathComponent("cra-bridge-files-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: top) }
        let folder = top.appendingPathComponent("ext")
        let outside = top.appendingPathComponent("outside")
        try fm.createDirectory(at: folder.appendingPathComponent("inline"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret".write(to: outside.appendingPathComponent("id_ed25519"), atomically: true, encoding: .utf8)
        try "a {}".write(to: folder.appendingPathComponent("inline/x.css"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: outside)

        let nested = try #require(WebKitBridgeScripts.file("inline/x.css", in: folder))
        #expect(try String(contentsOf: nested, encoding: .utf8) == "a {}")
        #expect(WebKitBridgeScripts.file("/inline/x.css", in: folder) == nested, "a leading / is the extension's folder")
        #expect(WebKitBridgeScripts.file("../outside/id_ed25519", in: folder) == nil)
        #expect(WebKitBridgeScripts.file("inline/../../outside/id_ed25519", in: folder) == nil)
        #expect(WebKitBridgeScripts.file(outside.appendingPathComponent("id_ed25519").path, in: folder) == nil,
                "an absolute path is a path in the extension's folder")
        #expect(WebKitBridgeScripts.file("%2e%2e/outside/id_ed25519", in: folder) == nil)
        #expect(WebKitBridgeScripts.file("link/id_ed25519", in: folder) == nil, "a symbolic link out of the folder")
        #expect(WebKitBridgeScripts.file("inline", in: folder) == nil, "a folder")
        #expect(WebKitBridgeScripts.file("", in: folder) == nil)
        #expect(WebKitBridgeScripts.couldNotLoad("../x.js") == "Could not load file: '../x.js'.")
    }
}
