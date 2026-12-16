import CraCore
import Foundation
import Testing

/// The events the WebKit bridge fires into an extension's worker for a fake tab: one test for each row of the table.
struct WebKitBridgeEventsTests {
    private let window = WebKitBridgeValue(WebKitBridgeTabs.fakeWindow)
    private let ext = "cfdcdhemkbdfjenokhedcbijbbcjbheg"

    private func page() throws -> (WebKitBridgeTabs, Int) {
        var tabs = WebKitBridgeTabs()
        let id = try tabs.open(url: "https://a.example/login", title: "", width: 1280, height: 800, realIds: [1391656222], now: 0)
        return (tabs, id)
    }

    private func names(_ fires: [WebKitBridgeEvents.Fire]) -> [String] { fires.map(\.event) }

    private func fires(_ change: WebKitBridgeEvents.Change, _ id: Int, _ tabs: inout WebKitBridgeTabs, now: Double = 5) -> [WebKitBridgeEvents.Fire] {
        WebKitBridgeEvents.fires(change, tab: id, extensionId: ext, in: &tabs, now: now)
    }

    /// The page gets its fake tab: tabs.onCreated with the tab.
    @Test func preparedFiresOnCreated() throws {
        var (tabs, id) = try page()
        let tab = tabs.tab(id)!
        #expect(fires(.prepared, id, &tabs) == [.init(event: "tabs.onCreated", args: [tab])])
    }

    /// A page that loaded before the first worker attached gets its tab late: tabs.onCreated, then the commit's events,
    /// then the finish's, in Chrome's order, and frame 0's onCommitted only once. A page that committed and still loads
    /// gets the commit's tabs.onUpdated, and frame 0's onCommitted waits for its document or its finish.
    @Test func preparedAfterTheLoadFiresTheCommitAndTheFinish() throws {
        var (tabs, id) = try page()
        tabs.committed(id, url: "https://a.example/login")
        tabs.finished(id, title: "Sign in")
        let f = fires(.prepared, id, &tabs)
        #expect(names(f) == ["tabs.onCreated", "tabs.onUpdated", "webNavigation.onCommitted", "tabs.onUpdated"])
        #expect(f[1].args[1] == .object(["status": .string("loading"), "url": .string("https://a.example/login")]))
        #expect(f[3].args[1] == .object(["status": .string("complete")]))
        tabs.document(id, extensionId: ext, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        #expect(fires(.mainDocument, id, &tabs).isEmpty, "frame 0's commit was told already")

        var (loading, other) = try page()
        loading.committed(other, url: "https://a.example/login")
        #expect(names(fires(.prepared, other, &loading)) == ["tabs.onCreated", "tabs.onUpdated"])
        #expect(names(fires(.finished, other, &loading)) == ["webNavigation.onCommitted", "tabs.onUpdated"])
    }

    /// A main-frame load starts: webNavigation.onBeforeNavigate for frame 0 and the new address, with no document yet.
    /// The tab keeps its address until the commit.
    @Test func aLoadStartFiresOnBeforeNavigate() throws {
        var (tabs, id) = try page()
        tabs.loadStarted(id)
        #expect(tabs.tab(id)?["url"] == .string("https://a.example/login") && tabs.tab(id)?["status"] == .string("loading"))
        let f = fires(.loadStarted(url: "https://a.example/next"), id, &tabs)
        #expect(names(f) == ["webNavigation.onBeforeNavigate"])
        let d = f[0].args[0]
        #expect(d["tabId"] == .init(id) && d["frameId"] == .init(0) && d["parentFrameId"] == .init(-1) && d["timeStamp"] == .number(5))
        #expect(d["url"] == .string("https://a.example/next") && d["documentId"] == nil)
    }

    /// The main frame commits: tabs.onUpdated with status loading and the url. Frame 0's webNavigation.onCommitted comes
    /// with the new document's first message, and carries the new document's id, once.
    @Test func aCommitFiresOnUpdatedAndTheNewDocumentOnCommitted() throws {
        var (tabs, id) = try page()
        tabs.document(id, extensionId: ext, documentId: "OLD", url: "https://a.example/login", isMain: true)
        tabs.committed(id, url: "https://a.example/next")
        let f = fires(.committed, id, &tabs)
        #expect(names(f) == ["tabs.onUpdated"])
        #expect(f[0].args[0] == .init(id) && f[0].args[1] == .object(["status": .string("loading"), "url": .string("https://a.example/next")]))
        #expect(f[0].args[2]["id"] == .init(id))
        tabs.document(id, extensionId: ext, documentId: "NEW", url: "https://a.example/next", isMain: true)
        let c = fires(.mainDocument, id, &tabs)
        #expect(names(c) == ["webNavigation.onCommitted"])
        #expect(c[0].args[0]["frameId"] == .init(0) && c[0].args[0]["documentId"] == .string("NEW"))
        #expect(c[0].args[0]["transitionType"] == .string("link") && c[0].args[0]["frameType"] == .string("outermost_frame"))
        #expect(fires(.mainDocument, id, &tabs).isEmpty, "once per commit")
        tabs.finished(id, title: "Next")
        #expect(names(fires(.finished, id, &tabs)) == ["tabs.onUpdated"])
    }

    /// A subframe's document posts its first message: webNavigation.onCommitted for that frame, under frame 0.
    @Test func aSubframesFirstMessageFiresOnCommitted() throws {
        var (tabs, id) = try page()
        tabs.document(id, extensionId: ext, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        let frame = tabs.document(id, extensionId: ext, documentId: "SUB", url: "https://frame.example/", isMain: false)!.frameId
        let f = fires(.subframeCommitted(frameId: frame), id, &tabs)
        #expect(names(f) == ["webNavigation.onCommitted"])
        let d = f[0].args[0]
        #expect(d["frameId"] == .init(1) && d["parentFrameId"] == .init(0) && d["url"] == .string("https://frame.example/"))
        #expect(d["documentId"] == .string("SUB") && d["parentDocumentId"] == .string("DOC0") && d["frameType"] == .string("sub_frame"))
    }

    /// DOMContentLoaded in a frame: webNavigation.onDOMContentLoaded for that frame.
    @Test func domLoadedFiresOnDOMContentLoaded() throws {
        var (tabs, id) = try page()
        tabs.document(id, extensionId: ext, documentId: "DOC0", url: "https://a.example/login", isMain: true)
        let f = fires(.domLoaded(frameId: 0), id, &tabs)
        #expect(names(f) == ["webNavigation.onDOMContentLoaded"] && f[0].args[0]["documentId"] == .string("DOC0"))
    }

    /// The main frame finishes: tabs.onUpdated with status complete, and the tab says complete too. A commit whose
    /// document never posted in the extension's world gets frame 0's onCommitted first, with no document id.
    @Test func finishedFiresOnUpdatedComplete() throws {
        var (tabs, id) = try page()
        tabs.finished(id, title: "Sign in")
        let f = fires(.finished, id, &tabs)
        #expect(f == [.init(event: "tabs.onUpdated", args: [.init(id), .object(["status": .string("complete")]), tabs.tab(id)!])])
        #expect(f[0].args[2]["status"] == .string("complete") && f[0].args[2]["title"] == .string("Sign in"))
        tabs.committed(id, url: "https://a.example/next")
        tabs.finished(id, title: "Next")
        let late = fires(.finished, id, &tabs)
        #expect(names(late) == ["webNavigation.onCommitted", "tabs.onUpdated"] && late[0].args[0]["documentId"] == nil)
    }

    /// Another bridged page comes in front: tabs.onActivated, and windows.onFocusChanged for the fake window when it was
    /// not focused. The same page again fires nothing.
    @Test func comingInFrontFiresOnActivatedAndOnFocusChanged() throws {
        var (tabs, id) = try page()
        let other = try tabs.open(url: "https://b.example/", width: 1, height: 1, realIds: [], now: 0)
        let b1 = tabs.front(id, now: 1)
        let first = fires(.inFront(before: .init(active: b1.active, inFront: b1.inFront)), id, &tabs, now: 1)
        #expect(first == [.init(event: "tabs.onActivated", args: [.object(["tabId": .init(id), "windowId": window])]),
                          .init(event: "windows.onFocusChanged", args: [window])])
        let b2 = tabs.front(other, now: 2)
        #expect(names(fires(.inFront(before: .init(active: b2.active, inFront: b2.inFront)), other, &tabs, now: 2)) == ["tabs.onActivated"])
        let b3 = tabs.front(other, now: 3)
        #expect(fires(.inFront(before: .init(active: b3.active, inFront: b3.inFront)), other, &tabs, now: 3).isEmpty)
    }

    /// Cra stops being the active app with a bridged page in front: windows.onFocusChanged(-1). Without one, nothing.
    @Test func leavingTheAppFiresOnFocusChangedNone() throws {
        var (tabs, id) = try page()
        tabs.front(id, now: 1)
        let before = WebKitBridgeEvents.Front(active: tabs.active, inFront: tabs.inFront)
        tabs.appInactive()
        #expect(fires(.appInactive(before: before), id, &tabs, now: 2) == [.init(event: "windows.onFocusChanged", args: [.init(-1)])])
        #expect(fires(.appInactive(before: .init(active: id, inFront: false)), id, &tabs, now: 3).isEmpty)
    }

    /// The page closes: tabs.onRemoved with the fake window, also once the tab has left the list.
    @Test func closingFiresOnRemoved() throws {
        var (tabs, id) = try page()
        tabs.close(id)
        let f = fires(.closed, id, &tabs)
        #expect(f == [.init(event: "tabs.onRemoved", args: [.init(id), .object(["isWindowClosing": .bool(false), "windowId": window])])])
        #expect(f[0].body == #"[2147483646,{"isWindowClosing":false,"windowId":2147483647}]"#)
    }

    /// An extension that may not see the tab's address gets its events without it: no url or title in the tab, and no
    /// url in tabs.onUpdated's changes.
    @Test func eventsLeaveTheAddressOutForAnExtensionThatMayNotSeeIt() throws {
        var (tabs, id) = try page()
        tabs.permissions[ext] = WebKitBridgePermissions(manifest: .object(["permissions": .array([.string("storage")])]))
        let created = fires(.prepared, id, &tabs)
        #expect(created[0].args[0]["url"] == nil && created[0].args[0]["title"] == nil && created[0].args[0]["id"] == .init(id))
        tabs.committed(id, url: "https://a.example/next")
        #expect(fires(.committed, id, &tabs)[0].args[1] == .object(["status": .string("loading")]))
    }

    /// Every event of the table is one of the eight the shim fires.
    @Test func theTableUsesTheEightEvents() {
        #expect(Set(WebKitBridgeEvents.names).count == 8)
    }
}
