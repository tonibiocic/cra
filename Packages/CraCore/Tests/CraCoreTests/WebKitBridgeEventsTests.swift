import CraCore
import Foundation
import Testing

/// The events the WebKit bridge fires into an extension's worker for a fake tab: one test for each row of the table.
struct WebKitBridgeEventsTests {
    private let window = WebKitBridgeValue(WebKitBridgeTabs.fakeWindow)

    private func page() throws -> (WebKitBridgeTabs, Int) {
        var tabs = WebKitBridgeTabs()
        let id = try tabs.open(url: "https://a.example/login", title: "", width: 1280, height: 800, realIds: [1391656222], now: 0)
        return (tabs, id)
    }

    private func names(_ fires: [WebKitBridgeEvents.Fire]) -> [String] { fires.map(\.event) }

    /// The page gets its fake tab: tabs.onCreated with the tab.
    @Test func preparedFiresOnCreated() throws {
        let (tabs, id) = try page()
        #expect(WebKitBridgeEvents.fires(.prepared, tab: id, in: tabs, now: 5) == [.init(event: "tabs.onCreated", args: [tabs.tab(id)!])])
    }

    /// A main-frame load starts: webNavigation.onBeforeNavigate for frame 0 and the new address, with no document yet.
    /// The tab keeps its address until the commit.
    @Test func aLoadStartFiresOnBeforeNavigate() throws {
        var (tabs, id) = try page()
        tabs.loadStarted(id)
        #expect(tabs.tab(id)?["url"] == .string("https://a.example/login") && tabs.tab(id)?["status"] == .string("loading"))
        let f = WebKitBridgeEvents.fires(.loadStarted(url: "https://a.example/next"), tab: id, in: tabs, now: 5)
        #expect(names(f) == ["webNavigation.onBeforeNavigate"])
        let d = f[0].args[0]
        #expect(d["tabId"] == .init(id) && d["frameId"] == .init(0) && d["parentFrameId"] == .init(-1) && d["timeStamp"] == .number(5))
        #expect(d["url"] == .string("https://a.example/next") && d["documentId"] == nil)
    }

    /// The main frame commits: tabs.onUpdated with status loading and the url, and webNavigation.onCommitted for frame 0.
    @Test func aCommitFiresOnUpdatedAndOnCommitted() throws {
        var (tabs, id) = try page()
        tabs.committed(id, url: "https://a.example/login")
        tabs.document(id, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        let f = WebKitBridgeEvents.fires(.committed, tab: id, in: tabs, now: 5)
        #expect(names(f) == ["tabs.onUpdated", "webNavigation.onCommitted"])
        #expect(f[0].args[0] == .init(id) && f[0].args[1] == .object(["status": .string("loading"), "url": .string("https://a.example/login")]))
        #expect(f[0].args[2]["id"] == .init(id))
        #expect(f[1].args[0]["frameId"] == .init(0) && f[1].args[0]["documentId"] == .string("DOC0"))
        #expect(f[1].args[0]["transitionType"] == .string("link") && f[1].args[0]["frameType"] == .string("outermost_frame"))
    }

    /// A subframe's document posts its first message: webNavigation.onCommitted for that frame, under frame 0.
    @Test func aSubframesFirstMessageFiresOnCommitted() throws {
        var (tabs, id) = try page()
        tabs.document(id, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        let frame = tabs.document(id, documentId: "SUB", url: "https://frame.example/", isMain: false)!.frameId
        let f = WebKitBridgeEvents.fires(.subframeCommitted(frameId: frame), tab: id, in: tabs, now: 5)
        #expect(names(f) == ["webNavigation.onCommitted"])
        let d = f[0].args[0]
        #expect(d["frameId"] == .init(1) && d["parentFrameId"] == .init(0) && d["url"] == .string("https://frame.example/"))
        #expect(d["documentId"] == .string("SUB") && d["parentDocumentId"] == .string("DOC0") && d["frameType"] == .string("sub_frame"))
    }

    /// DOMContentLoaded in a frame: webNavigation.onDOMContentLoaded for that frame.
    @Test func domLoadedFiresOnDOMContentLoaded() throws {
        var (tabs, id) = try page()
        tabs.document(id, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        let f = WebKitBridgeEvents.fires(.domLoaded(frameId: 0), tab: id, in: tabs, now: 5)
        #expect(names(f) == ["webNavigation.onDOMContentLoaded"] && f[0].args[0]["documentId"] == .string("DOC0"))
    }

    /// The main frame finishes: tabs.onUpdated with status complete, and the tab says complete too.
    @Test func finishedFiresOnUpdatedComplete() throws {
        var (tabs, id) = try page()
        tabs.finished(id, title: "Sign in")
        let f = WebKitBridgeEvents.fires(.finished, tab: id, in: tabs, now: 5)
        #expect(f == [.init(event: "tabs.onUpdated", args: [.init(id), .object(["status": .string("complete")]), tabs.tab(id)!])])
        #expect(f[0].args[2]["status"] == .string("complete") && f[0].args[2]["title"] == .string("Sign in"))
    }

    /// Another bridged page comes in front: tabs.onActivated, and windows.onFocusChanged for the fake window when it was
    /// not focused. The same page again fires nothing.
    @Test func comingInFrontFiresOnActivatedAndOnFocusChanged() throws {
        var (tabs, id) = try page()
        let other = try tabs.open(url: "https://b.example/", width: 1, height: 1, realIds: [], now: 0)
        let b1 = tabs.front(id, now: 1)
        let first = WebKitBridgeEvents.fires(.inFront(before: .init(active: b1.active, inFront: b1.inFront)), tab: id, in: tabs, now: 1)
        #expect(first == [.init(event: "tabs.onActivated", args: [.object(["tabId": .init(id), "windowId": window])]),
                          .init(event: "windows.onFocusChanged", args: [window])])
        let b2 = tabs.front(other, now: 2)
        #expect(names(WebKitBridgeEvents.fires(.inFront(before: .init(active: b2.active, inFront: b2.inFront)), tab: other, in: tabs, now: 2))
            == ["tabs.onActivated"])
        let b3 = tabs.front(other, now: 3)
        #expect(WebKitBridgeEvents.fires(.inFront(before: .init(active: b3.active, inFront: b3.inFront)), tab: other, in: tabs, now: 3).isEmpty)
    }

    /// Cra stops being the active app with a bridged page in front: windows.onFocusChanged(-1). Without one, nothing.
    @Test func leavingTheAppFiresOnFocusChangedNone() throws {
        var (tabs, id) = try page()
        tabs.front(id, now: 1)
        let before = WebKitBridgeEvents.Front(active: tabs.active, inFront: tabs.inFront)
        tabs.appInactive()
        #expect(WebKitBridgeEvents.fires(.appInactive(before: before), tab: id, in: tabs, now: 2)
            == [.init(event: "windows.onFocusChanged", args: [.init(-1)])])
        #expect(WebKitBridgeEvents.fires(.appInactive(before: .init(active: id, inFront: false)), tab: id, in: tabs, now: 3).isEmpty)
    }

    /// The page closes: tabs.onRemoved with the fake window, also once the tab has left the list.
    @Test func closingFiresOnRemoved() throws {
        var (tabs, id) = try page()
        tabs.close(id)
        let f = WebKitBridgeEvents.fires(.closed, tab: id, in: tabs, now: 5)
        #expect(f == [.init(event: "tabs.onRemoved", args: [.init(id), .object(["isWindowClosing": .bool(false), "windowId": window])])])
        #expect(f[0].body == #"[2147483646,{"isWindowClosing":false,"windowId":2147483647}]"#)
    }

    /// Every event of the table is one of the eight the shim fires.
    @Test func theTableUsesTheEightEvents() {
        #expect(Set(WebKitBridgeEvents.names).count == 8)
    }
}
