import CraCore
import Foundation
import Testing

/// The fake tabs of the WebKit bridge: ids from the top of the 32-bit range, their fields, and the answers.
struct WebKitBridgeTabsTests {
    /// The ids measured on Chrome 159 when the plan was written: a real tab and its window.
    private let realTab = 1391656222
    private let realWindow = 1391656221
    private let fakeWindow = 2147483647
    private let ext = "cfdcdhemkbdfjenokhedcbijbbcjbheg"
    private let other = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"

    private func opened(_ urls: [String] = ["https://a.example/login"]) throws -> (WebKitBridgeTabs, [Int]) {
        var tabs = WebKitBridgeTabs()
        var ids: [Int] = []
        for url in urls { ids.append(try tabs.open(url: url, title: "A", width: 1280, height: 800, realIds: [realTab, realWindow], now: 1000)) }
        return (tabs, ids)
    }

    /// The first fake tab is just below the fake window, whatever real ids Chromium uses lower down.
    @Test func theFirstFakeTabIsBelowTheFakeWindow() throws {
        let (tabs, ids) = try opened()
        #expect(ids == [2147483646])
        #expect(tabs.isFake(2147483646) && tabs.isFake(fakeWindow) && !tabs.isFake(realTab))
    }

    /// After the start, a real id where the next fake id would be is skipped, and so is every id already given out.
    @Test func aRealIdIsSkipped() throws {
        var tabs = WebKitBridgeTabs()
        try tabs.start(realIds: [realTab, realWindow])
        #expect(try tabs.open(url: "https://a/", width: 1, height: 1, realIds: [realTab, 2147483646], now: 0) == 2147483645)
        #expect(try tabs.open(url: "https://b/", width: 1, height: 1, realIds: [], now: 0) == 2147483644)
        tabs.close(2147483645)
        #expect(try tabs.open(url: "https://c/", width: 1, height: 1, realIds: [], now: 0) == 2147483643, "a closed tab's id is never reused")
    }

    /// A real id within 1,000,000 of the top before the first fake id makes the bridge refuse: the counter, which counts
    /// up, could reach the fake ids.
    @Test func aRealIdNearTheTopIsRefused() {
        var tabs = WebKitBridgeTabs()
        #expect(throws: WebKitBridgeTabs.Failure.realIdsNearTheFakeRange(2146500000)) {
            try tabs.start(realIds: [realTab, 2146500000])
        }
        #expect(throws: WebKitBridgeTabs.Failure.realIdsNearTheFakeRange(2146500000)) {
            try tabs.open(url: "https://a/", width: 1, height: 1, realIds: [2146500000], now: 0)
        }
        #expect(tabs.given.isEmpty)
        #expect((try? tabs.open(url: "https://a/", width: 1, height: 1, realIds: [2146483647], now: 0)) == 2147483646)
    }

    /// A fake tab has the fields of a real tab outside a group and a split, as Chrome 159 gave them: frozen false,
    /// groupId -1, selected true for the active tab, splitViewId -1. openerTabId only when it has an opener.
    @Test func aFakeTabHasARealTabsFields() throws {
        var (tabs, ids) = try opened()
        tabs.front(ids[0], now: 2000)
        let t = try #require(tabs.tab(ids[0]))
        guard case .object(let fields) = t else { Issue.record("not an object"); return }
        #expect(fields.keys.sorted() == ["active", "audible", "autoDiscardable", "discarded", "frozen", "groupId", "height",
                                          "highlighted", "id", "incognito", "index", "lastAccessed", "mutedInfo", "pinned",
                                          "selected", "splitViewId", "status", "title", "url", "width", "windowId"])
        #expect(t["frozen"] == .bool(false) && t["groupId"] == .init(-1) && t["selected"] == .bool(true) && t["splitViewId"] == .init(-1))
        #expect(t["windowId"] == .init(fakeWindow) && t["lastAccessed"] == .number(2000) && t["status"] == .string("loading"))
        let popup = try tabs.open(url: "https://a.example/pop", width: 400, height: 300, opener: ids[0], realIds: [], now: 3000)
        #expect(tabs.tab(popup)?["openerTabId"] == .init(ids[0]), "with an opener, 22 fields")
    }

    /// With a bridged page in front, `active` and the current or last focused window give that page alone, in place of
    /// Chromium's tabs; `active` alone adds it to Chromium's answer.
    @Test func queryWithABridgedPageInFront() throws {
        var (tabs, ids) = try opened(["https://a.example/login", "https://b.example/"])
        tabs.front(ids[0], now: 2000)
        let chromium: [WebKitBridgeValue] = [.object(["id": .init(realTab), "active": .bool(true)])]
        let ask = { (q: [String: WebKitBridgeValue]) in tabs.query(.object(q), chromium: chromium, extensionId: ext).compactMap { $0["id"]?.int } }
        #expect(ask(["active": .bool(true), "currentWindow": .bool(true)]) == [ids[0]])
        #expect(ask(["active": .bool(true), "lastFocusedWindow": .bool(true)]) == [ids[0]])
        #expect(ask(["active": .bool(true)]) == [realTab, ids[0]])
        #expect(ask(["currentWindow": .bool(true)]) == [realTab, ids[0], ids[1]])
        #expect(ask(["url": .string("https://*.example/*")]) == [realTab, ids[0], ids[1]], "Chromium filtered its own; the fake tabs match")
        #expect(ask(["url": .array([.string("https://b.example/*")])]) == [realTab, ids[1]])
        #expect(ask(["windowId": .init(fakeWindow)]) == [realTab, ids[0], ids[1]])
        #expect(ask(["windowId": .init(realWindow)]) == [realTab])
        #expect(ask(["windowId": .init(WebKitBridgeTabs.currentWindowId)]) == [realTab, ids[0], ids[1]])
    }

    /// With a Chromium tab in front, the current window is Chromium's, and the fake tabs join only queries they match.
    @Test func queryWithNoBridgedPageInFront() throws {
        var (tabs, ids) = try opened(["https://a.example/login", "https://b.example/"])
        tabs.front(ids[0], now: 2000)
        tabs.front(nil, now: 3000)
        let chromium: [WebKitBridgeValue] = [.object(["id": .init(realTab)])]
        let ask = { (q: [String: WebKitBridgeValue]) in tabs.query(.object(q), chromium: chromium, extensionId: ext).compactMap { $0["id"]?.int } }
        #expect(ask(["active": .bool(true), "currentWindow": .bool(true)]) == [realTab])
        #expect(ask(["lastFocusedWindow": .bool(true)]) == [realTab])
        #expect(ask(["currentWindow": .bool(false)]) == [realTab, ids[0], ids[1]])
        #expect(ask(["active": .bool(true)]) == [realTab, ids[0]], "the fake window keeps its active tab")
        #expect(ask(["windowId": .init(WebKitBridgeTabs.currentWindowId)]) == [realTab])
        #expect(ask([:]) == [realTab, ids[0], ids[1]])
    }

    /// A popup that opened over bridged page A gets A as its active tab and the fake window as its current window,
    /// also when B is in front, or no bridged page is (its own window has the keys, or Cra is not the active app). Once
    /// A is closed, the popup gets B1's answer.
    @Test func aPopupGetsThePageItOpenedOver() throws {
        var (tabs, ids) = try opened(["http://localhost/page.html?label=A", "http://localhost/page.html?label=B"])
        let (a, b) = (ids[0], ids[1])
        let chromium = WebKitBridgeValue.object(["value": .array([.object(["id": .init(realTab), "active": .bool(true)])])])
        let chromiumWindow = WebKitBridgeValue.object(["value": .object(["id": .init(realWindow)])])
        let active: [WebKitBridgeValue] = [.object(["active": .bool(true), "currentWindow": .bool(true)])]
        let ask = { (tabs: WebKitBridgeTabs, under: Int?) -> [Int?] in
            guard case .value(.array(let list)) = tabs.answer(extensionId: ext, api: "tabs.query", tabId: nil, args: active, chromium: chromium,
                                                              under: under)
            else { return [] }
            return list.map { $0["id"]?.int }
        }
        tabs.front(b, now: 2000)
        #expect(ask(tabs, a) == [a], "B in front")
        #expect(ask(tabs, nil) == [b], "the same call from the worker: the page in front")
        guard case .value(.array(let list)) = tabs.answer(extensionId: ext, api: "tabs.query", tabId: nil, args: active, chromium: chromium,
                                                          under: a) else {
            Issue.record("no answer"); return
        }
        #expect(list.first?["active"] == .bool(true) && list.first?["url"] == .string("http://localhost/page.html?label=A"))
        tabs.front(nil, now: 3000)
        #expect(ask(tabs, a) == [a], "a Chromium page in front")
        #expect(ask(tabs, nil) == [realTab])
        guard case .value(let window) = tabs.answer(extensionId: ext, api: "windows.getCurrent", tabId: nil, args: [], chromium: chromiumWindow,
                                                    under: a) else {
            Issue.record("no window"); return
        }
        #expect(window["id"] == .init(fakeWindow) && window["focused"] == .bool(true), "the fake window")
        #expect(tabs.answer(extensionId: ext, api: "windows.getCurrent", tabId: nil, args: [], chromium: chromiumWindow) == .value(.object(["id": .init(realWindow)])))
        tabs.appInactive()
        #expect(ask(tabs, a) == [a], "Cra not the active app")
        #expect(tabs.active == b && !tabs.inFront, "the popup's answer changes no state")
        tabs.close(a)
        #expect(ask(tabs, a) == [realTab], "the page under the popup is closed")
    }

    /// The calls on a fake id that B1 answers, and the ones it refuses as Chrome does for a missing tab.
    @Test func answersForTheWorkersCalls() throws {
        var (tabs, ids) = try opened()
        let id = ids[0]
        tabs.document(id, extensionId: ext, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        tabs.document(id, extensionId: ext, documentId: "DOC1", url: "https://frame.example/", isMain: false)
        #expect(tabs.answer(extensionId: ext, api: "tabs.get", tabId: id, args: [.init(id)]) == .value(tabs.tab(id)!))
        #expect(tabs.answer(extensionId: ext, api: "tabs.sendMessage", tabId: id, args: []) == .page)
        #expect(tabs.answer(extensionId: ext, api: "scripting.executeScript", tabId: id, args: []) == .page)
        #expect(tabs.answer(extensionId: ext, api: "tabs.reload", tabId: id, args: []) == .unsupported("No tab with id: \(id)."))
        #expect(tabs.answer(extensionId: ext, api: "tabs.get", tabId: 2147483640, args: []) == .error("No tab with id: 2147483640."))
        #expect(tabs.answer(extensionId: ext, api: "windows.get", tabId: fakeWindow, args: []) == .value(tabs.window()))
        guard case .value(.array(let frames)) = tabs.answer(extensionId: ext, api: "webNavigation.getAllFrames", tabId: id, args: []) else {
            Issue.record("no frames"); return
        }
        #expect(frames.map { $0["frameId"]?.int } == [0, 1])
        #expect(frames[1]["parentDocumentId"] == .string("DOC0") && frames[1]["frameType"] == .string("sub_frame"))
        let frame1 = tabs.answer(extensionId: ext, api: "webNavigation.getFrame", tabId: id, args: [.object(["tabId": .init(id), "frameId": .init(1)])])
        #expect(frame1 == .value(tabs.frame(id, extensionId: ext, frameId: 1)!))
        // windows.getCurrent: the fake window while a bridged page is in front, else Chromium's own answer
        let chromiumWindow = WebKitBridgeValue.object(["value": .object(["id": .init(realWindow)])])
        #expect(tabs.answer(extensionId: ext, api: "windows.getCurrent", tabId: nil, args: [], chromium: chromiumWindow) == .value(.object(["id": .init(realWindow)])))
        tabs.front(id, now: 1)
        #expect(tabs.answer(extensionId: ext, api: "windows.getLastFocused", tabId: nil, args: [], chromium: chromiumWindow) == .value(tabs.window()))
        #expect(tabs.window()["focused"] == .bool(true))
    }

    /// Frame 0 is the main frame; a subframe gets an id at its document's first message, and a new document a new id.
    /// A main-frame commit drops every document: frame 0 has none until the new one posts, so nothing for frame 0 can
    /// reach the old document.
    @Test func framesAndDocuments() throws {
        var (tabs, ids) = try opened()
        let id = ids[0]
        #expect(tabs.document(id, extensionId: ext, documentId: "M1", url: "https://a.example/", isMain: true)! == (0, true))
        #expect(tabs.document(id, extensionId: ext, documentId: "S1", url: "https://f.example/", isMain: false)! == (1, true))
        #expect(tabs.document(id, extensionId: ext, documentId: "S1", url: "https://f.example/", isMain: false)! == (1, false))
        #expect(tabs.document(id, extensionId: ext, documentId: "S2", url: "https://g.example/", isMain: false)! == (2, true))
        #expect(tabs.documentId(tab: id, extensionId: ext, frameId: 1) == "S1" && tabs.frameId(tab: id, extensionId: ext, documentId: "S2") == 2)
        tabs.documentGone(id, extensionId: ext, documentId: "S1")
        #expect(tabs.documentId(tab: id, extensionId: ext, frameId: 1) == nil, "a delivery to a frame whose document left finds none")
        let gone = tabs.committed(id, url: "https://a.example/next")
        #expect(gone.map(\.documentId) == ["M1", "S2"])
        #expect(tabs.frames(id, extensionId: ext).map(\.frameId) == [0])
        #expect(tabs.documentId(tab: id, extensionId: ext, frameId: 0) == nil, "after the commit, frame 0 has no document yet")
        #expect(tabs.frames(id, extensionId: ext).first?.url == "https://a.example/next")
        #expect(tabs.document(id, extensionId: ext, documentId: "M2", url: "https://a.example/next", isMain: true)! == (0, true))
        #expect(tabs.documentId(tab: id, extensionId: ext, frameId: 0) == "M2")
        #expect(tabs.sender(tab: id, frameId: 0, documentId: "M2", url: "https://a.example/next", origin: "https://a.example",
                            extensionId: ext)?["tab"]?["id"] == .init(id))
    }

    /// Two extensions on one page: each world makes its own document ids, so neither overwrites the other's frame 0, and
    /// each sees only its own frames.
    @Test func twoExtensionsKeepTheirOwnDocuments() throws {
        var (tabs, ids) = try opened()
        let id = ids[0]
        tabs.document(id, extensionId: ext, documentId: "A0", url: "https://a.example/login", isMain: true)
        tabs.document(id, extensionId: other, documentId: "B0", url: "https://a.example/login", isMain: true)
        tabs.document(id, extensionId: ext, documentId: "A1", url: "https://f.example/", isMain: false)
        #expect(tabs.documentId(tab: id, extensionId: ext, frameId: 0) == "A0")
        #expect(tabs.documentId(tab: id, extensionId: other, frameId: 0) == "B0")
        #expect(tabs.frames(id, extensionId: ext).map(\.documentId) == ["A0", "A1"])
        #expect(tabs.frames(id, extensionId: other).map(\.documentId) == ["B0"])
        #expect(tabs.frameId(tab: id, extensionId: other, documentId: "A1") == nil, "another extension's document is not this one's")
        guard case .value(.array(let frames)) = tabs.answer(extensionId: other, api: "webNavigation.getAllFrames", tabId: id, args: []) else {
            Issue.record("no frames"); return
        }
        #expect(frames.map { $0["documentId"] } == [.string("B0")])
    }

    /// A tab's url and title need `tabs`, a host permission (host_permissions, an MV2 host in permissions, or a content
    /// script's matches, its path ignored), or activeTab; scripting needs a host permission or activeTab. activeTab comes
    /// from the button or the popup, and ends when the page commits another origin.
    @Test func permissionsDecideWhatAnExtensionSeesAndRuns() throws {
        var (tabs, ids) = try opened(["https://a.example/login"])
        let id = ids[0]
        tabs.permissions[ext] = WebKitBridgePermissions(manifest: .object([
            "permissions": .array([.string("activeTab"), .string("scripting")]),
            "content_scripts": .array([.object(["matches": .array([.string("https://b.example/only/*")])])]),
        ]))
        tabs.permissions[other] = WebKitBridgePermissions(manifest: .object(["permissions": .array([.string("tabs")])]))
        #expect(tabs.tab(id, for: ext)?["url"] == nil && tabs.tab(id, for: ext)?["title"] == nil && tabs.tab(id, for: ext)?["id"] == .init(id))
        #expect(tabs.tab(id, for: other)?["url"] == .string("https://a.example/login"), "tabs sees every address")
        #expect(tabs.query(.object(["url": .string("https://a.example/*")]), chromium: [], extensionId: ext).isEmpty)
        #expect(tabs.query(.object([:]), chromium: [], extensionId: ext).count == 1, "the tab is there, without its address")
        #expect(tabs.answer(extensionId: ext, api: "scripting.executeScript", tabId: id, args: []) == .error(WebKitBridgePermissions.cannotAccess))
        #expect(tabs.answer(extensionId: other, api: "scripting.insertCSS", tabId: id, args: []) == .error(WebKitBridgePermissions.cannotAccess),
                "tabs alone runs nothing")
        tabs.grantActiveTab(id, extensionId: other)
        #expect(tabs.pages[id]?.activeTab.isEmpty == true, "no activeTab without the permission")
        tabs.grantActiveTab(id, extensionId: ext)
        #expect(tabs.tab(id, for: ext)?["url"] == .string("https://a.example/login"))
        #expect(tabs.answer(extensionId: ext, api: "scripting.executeScript", tabId: id, args: []) == .page)
        #expect(tabs.mayScript(id, extensionId: ext, url: "https://a.example/frame") && !tabs.mayScript(id, extensionId: ext, url: "https://c.example/"),
                "activeTab covers the tab's origin only")
        tabs.committed(id, url: "https://a.example/next")
        #expect(tabs.answer(extensionId: ext, api: "scripting.executeScript", tabId: id, args: []) == .page, "the same origin keeps it")
        tabs.committed(id, url: "https://b.example/only/x")
        #expect(tabs.pages[id]?.activeTab.isEmpty == true, "another origin ends it")
        #expect(tabs.answer(extensionId: ext, api: "scripting.executeScript", tabId: id, args: []) == .page,
                "a content script's match is a host permission, for the whole host")
        #expect(tabs.mayScript(id, extensionId: ext, url: "https://b.example/elsewhere"))
        let manifest = WebKitBridgePermissions(manifest: .object(["host_permissions": .array([.string("http://localhost/*")]),
                                                                  "permissions": .array([.string("https://*.mv2.example/x")])]))
        #expect(manifest.hasHost("http://localhost:8080/page.html") && manifest.hasHost("https://a.mv2.example/y") && !manifest.hasHost("https://c.example/"))
        #expect(WebKitBridgePermissions(manifest: .object(["host_permissions": .array([.string("<all_urls>")])])).hasHost("https://any.example/"))
    }
}
