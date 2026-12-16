import CraCore
import Testing

/// Which extensions the WebKit bridge serves, read together with the other spike's CRA_WEBKIT_EXTENSIONS.
struct WebKitBridgeSwitchTests {
    private let onePassword = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"
    private let uBOLite = "ddkjiahejlhfcafbddmgiahcphecmpfh"
    private let fixture = "kbfnbcaeplbcioakkpcpgfkobkghlhen"

    /// Unset, empty or "0" is off; "1" is 1Password alone; "all"; anything else is a list of ids.
    @Test func theSwitchReadsItsVariable() {
        #expect(WebKitBridgeSwitch.parse(nil) == .off)
        #expect(WebKitBridgeSwitch.parse("") == .off)
        #expect(WebKitBridgeSwitch.parse(" 0 ") == .off)
        #expect(WebKitBridgeSwitch.parse("1") == .only([onePassword]))
        #expect(WebKitBridgeSwitch.parse("all") == .all)
        #expect(WebKitBridgeSwitch.parse(" \(fixture) , \(onePassword),") == .only([onePassword, fixture]))
        #expect(WebKitBridgeSwitch.parse(",,") == .off)
        #expect(WebKitBridgeSwitch.parseWebKitExtensions("1") == .only([onePassword, uBOLite]), "the other spike's 1 is its pair")
    }

    /// Off is off whatever the other switch says, and names itself.
    @Test func offServesNothing() {
        let d = WebKitBridgeSwitch.resolve(bridge: nil, webKitExtensions: "1", candidates: [onePassword])
        #expect(d.ids.isEmpty && d.lines == ["webkit bridge: off"])
    }

    /// "1" alone serves 1Password, when it is turned on with content scripts.
    @Test func oneServesOnePassword() {
        #expect(WebKitBridgeSwitch.resolve(bridge: "1", webKitExtensions: nil, candidates: [fixture, onePassword]).ids == [onePassword])
        let none = WebKitBridgeSwitch.resolve(bridge: "1", webKitExtensions: nil, candidates: [fixture])
        #expect(none.ids.isEmpty && none.lines == ["webkit bridge: skips \(onePassword), which is not turned on or has no content scripts"])
    }

    /// "all" serves every candidate; a list serves the candidates it names.
    @Test func allAndAListServeTheirCandidates() {
        #expect(WebKitBridgeSwitch.resolve(bridge: "all", webKitExtensions: "0", candidates: [onePassword, fixture]).ids == [onePassword, fixture])
        #expect(WebKitBridgeSwitch.resolve(bridge: fixture, webKitExtensions: nil, candidates: [onePassword, fixture]).ids == [fixture])
    }

    /// An id the other spike loads into WebKit is not bridged too, and a line names it: the hybrid of the plan, where W
    /// blocks with uBlock Origin Lite and the bridge fills with 1Password.
    @Test func anIdTheOtherWayTakesIsSkipped() {
        let both = WebKitBridgeSwitch.resolve(bridge: "all", webKitExtensions: "1", candidates: [onePassword, fixture])
        #expect(both.ids == [fixture])
        #expect(both.lines == ["webkit bridge: skips \(onePassword), which CRA_WEBKIT_EXTENSIONS loads in WebKit"])
        let hybrid = WebKitBridgeSwitch.resolve(bridge: "1", webKitExtensions: uBOLite, candidates: [onePassword, uBOLite])
        #expect(hybrid.ids == [onePassword] && hybrid.lines.isEmpty)
    }

    /// The other spike's "all" takes every extension, so the bridge is off.
    @Test func theOtherWaysAllTurnsTheBridgeOff() {
        let d = WebKitBridgeSwitch.resolve(bridge: "1", webKitExtensions: "all", candidates: [onePassword])
        #expect(d.ids.isEmpty)
        #expect(d.lines == ["webkit bridge: off, because CRA_WEBKIT_EXTENSIONS=all loads every extension in WebKit"])
    }
}
