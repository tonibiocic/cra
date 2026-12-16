import Foundation

/// The fake tabs of the WebKit bridge (a spike): each bridged WebKit page is a tab that only the extension's worker sees.
/// Chromium keeps one id counter for windows and tabs between runs, and real ids above 1000000000 were seen. So fake ids
/// count down from the top of the 32-bit range (the window 2147483647, then the tabs), skip every id given out and every
/// real id Chromium uses when a tab is made, and the bridge refuses to run when a real id comes within 1,000,000 of the
/// top. Assumption: Chromium's ids are positive 32-bit numbers that count up. A call is on a fake tab only when its id is
/// in the set of ids given out; no code tests a range.
public struct WebKitBridgeTabs: Equatable, Sendable {
    public static let fakeWindow = 2147483647
    /// The highest real id the bridge accepts.
    public static let realIdLimit = 2146483647
    /// chrome.windows.WINDOW_ID_NONE and WINDOW_ID_CURRENT.
    public static let noWindow = -1
    public static let currentWindowId = -2

    /// The calls the bridge answers for a fake id. Any other call on a fake id fails as for a missing tab.
    public static let answered: Set<String> = [
        "tabs.get", "tabs.query", "tabs.sendMessage", "tabs.connect", "scripting.executeScript", "scripting.insertCSS",
        "scripting.removeCSS", "webNavigation.getAllFrames", "webNavigation.getFrame", "windows.get", "windows.getCurrent",
        "windows.getLastFocused",
    ]

    public enum Failure: Error, Equatable, Sendable {
        case realIdsNearTheFakeRange(Int)
    }

    public struct Frame: Equatable, Sendable {
        public let frameId: Int
        public var documentId: String
        public var url: String
    }

    public struct Page: Equatable, Sendable {
        public let id: Int
        public var url: String
        public var title: String
        public var status = "loading"
        public var width: Int
        public var height: Int
        public var lastAccessed: Double
        public var openerTabId: Int?
        /// Frame 0 first, then each subframe document in the order it posted first.
        public var frames: [Frame]
        var nextFrameId = 1
    }

    /// Every id given out, the window included. A closed tab's id stays here and is never given out again.
    public private(set) var given: Set<Int> = []
    public private(set) var pages: [Int: Page] = [:]
    /// Fake tabs in the order they were made: a tab's index.
    public private(set) var order: [Int] = []
    /// The bridged page that came in front last.
    public private(set) var active: Int?
    /// Whether a bridged page is the page in front now.
    public private(set) var inFront = false
    /// The next fake tab id to try. It only goes down, so an id skipped for a real tab is never tried again.
    private var next = WebKitBridgeTabs.fakeWindow - 1

    public init() {}

    public func isFake(_ id: Int) -> Bool { given.contains(id) }

    /// Before the first fake id: refuses when a real id is within 1,000,000 of the top, else gives out the fake window.
    /// `realIds`: Chromium's tab and window ids now (the shim's `realIds()`).
    public mutating func start(realIds: Set<Int>) throws {
        guard given.isEmpty else { return }
        if let highest = realIds.max(), highest > Self.realIdLimit { throw Failure.realIdsNearTheFakeRange(highest) }
        given.insert(Self.fakeWindow)
    }

    /// A new fake tab for a bridged page: the next id down, past every id given out and every real id now. Starts first
    /// when nothing was given out yet.
    public mutating func open(url: String, title: String = "", width: Int, height: Int, opener: Int? = nil,
                              realIds: Set<Int>, now: Double) throws -> Int {
        try start(realIds: realIds)
        while given.contains(next) || realIds.contains(next) { next -= 1 }
        let id = next
        next -= 1
        given.insert(id)
        pages[id] = Page(id: id, url: url, title: title, width: width, height: height, lastAccessed: now,
                         openerTabId: opener.flatMap { pages[$0] != nil ? $0 : nil },
                         frames: [Frame(frameId: 0, documentId: "", url: url)])
        order.append(id)
        return id
    }

    public mutating func close(_ id: Int) {
        pages[id] = nil
        order.removeAll { $0 == id }
        if active == id { active = nil; inFront = false }
    }

    /// A main-frame load starts. The tab keeps its address until the commit, as Chrome's does.
    public mutating func loadStarted(_ id: Int) {
        pages[id]?.status = "loading"
    }

    /// The main frame commits a new document: its subframes are gone.
    public mutating func committed(_ id: Int, url: String) {
        guard var p = pages[id] else { return }
        p.status = "loading"
        p.url = url
        p.frames = [Frame(frameId: 0, documentId: p.frames.first?.documentId ?? "", url: url)]
        pages[id] = p
    }

    /// The main frame finished loading.
    public mutating func finished(_ id: Int, title: String) {
        pages[id]?.status = "complete"
        pages[id]?.title = title
    }

    public mutating func resized(_ id: Int, width: Int, height: Int) {
        pages[id]?.width = width
        pages[id]?.height = height
    }

    /// A document posts its first message: the main frame's document takes frame 0; a subframe's document gets the next
    /// id, and a new document in a subframe gets a new one (WebKit has no public frame handle). Returns the frame id, and
    /// whether the document is new.
    @discardableResult
    public mutating func document(_ id: Int, documentId: String, url: String, isMain: Bool) -> (frameId: Int, new: Bool)? {
        guard var p = pages[id] else { return nil }
        if let known = p.frames.first(where: { $0.documentId == documentId }) { return (known.frameId, false) }
        let frameId: Int
        if isMain {
            p.frames[0].documentId = documentId
            p.frames[0].url = url
            frameId = 0
        } else {
            frameId = p.nextFrameId
            p.nextFrameId += 1
            p.frames.append(Frame(frameId: frameId, documentId: documentId, url: url))
        }
        pages[id] = p
        return (frameId, true)
    }

    /// A subframe's document is gone (its `pagehide`).
    public mutating func documentGone(_ id: Int, documentId: String) {
        pages[id]?.frames.removeAll { $0.frameId != 0 && $0.documentId == documentId }
    }

    /// The document a delivery to a frame targets: the frame's document now.
    public func documentId(tab id: Int, frameId: Int) -> String? {
        pages[id]?.frames.first { $0.frameId == frameId }?.documentId
    }

    public func frameId(tab id: Int, documentId: String) -> Int? {
        pages[id]?.frames.first { $0.documentId == documentId }?.frameId
    }

    /// Which page is in front: a fake tab id, or nil for a Chromium tab or none. Returns the state before, for
    /// WebKitBridgeEvents.
    @discardableResult
    public mutating func front(_ id: Int?, now: Double) -> (active: Int?, inFront: Bool) {
        let before = (active, inFront)
        if let id, pages[id] != nil {
            active = id
            inFront = true
            pages[id]?.lastAccessed = now
        } else {
            inFront = false
        }
        return before
    }

    /// Cra stopped being the active app.
    public mutating func appInactive() { inFront = false }

    // MARK: - Answers

    /// A fake tab with the fields of a real tab outside a group and a split, as Chrome 159 gives them: `openerTabId` only when it has one,
    /// as Chrome leaves it out.
    public func tab(_ id: Int) -> WebKitBridgeValue? {
        guard let p = pages[id] else { return nil }
        let isActive = id == active
        var o: [String: WebKitBridgeValue] = [
            "active": .bool(isActive), "audible": .bool(false), "autoDiscardable": .bool(true), "discarded": .bool(false),
            "frozen": .bool(false), "groupId": .init(-1), "height": .init(p.height), "highlighted": .bool(isActive),
            "id": .init(id), "incognito": .bool(false), "index": .init(order.firstIndex(of: id) ?? 0),
            "lastAccessed": .number(p.lastAccessed), "mutedInfo": .object(["muted": .bool(false)]), "pinned": .bool(false),
            "selected": .bool(isActive), "splitViewId": .init(-1), "status": .string(p.status), "title": .string(p.title),
            "url": .string(p.url), "width": .init(p.width), "windowId": .init(Self.fakeWindow),
        ]
        if let opener = p.openerTabId { o["openerTabId"] = .init(opener) }
        return .object(o)
    }

    /// The fake window, which holds every fake tab.
    public func window() -> WebKitBridgeValue {
        let size = active.flatMap { pages[$0] }
        return .object([
            "alwaysOnTop": .bool(false), "focused": .bool(inFront), "height": .init(size?.height ?? 0), "id": .init(Self.fakeWindow),
            "incognito": .bool(false), "left": .init(0), "state": .string("normal"), "top": .init(0), "type": .string("normal"),
            "width": .init(size?.width ?? 0),
        ])
    }

    /// webNavigation's details of one frame.
    public func frame(_ id: Int, frameId: Int) -> WebKitBridgeValue? {
        guard let p = pages[id], let f = p.frames.first(where: { $0.frameId == frameId }) else { return nil }
        var o: [String: WebKitBridgeValue] = [
            "documentId": .string(f.documentId), "documentLifecycle": .string("active"), "errorOccurred": .bool(false),
            "frameId": .init(f.frameId), "frameType": .string(f.frameId == 0 ? "outermost_frame" : "sub_frame"),
            "parentFrameId": .init(f.frameId == 0 ? -1 : 0), "processId": .init(-1), "url": .string(f.url),
        ]
        if f.frameId != 0 { o["parentDocumentId"] = .string(p.frames[0].documentId) }
        return .object(o)
    }

    /// The `sender` of a message from a frame of a bridged page. `url` and `origin` come from the app's frame info,
    /// never from the page's message.
    public func sender(tab id: Int, frameId: Int, documentId: String, url: String, origin: String, extensionId: String) -> WebKitBridgeValue? {
        guard let t = tab(id) else { return nil }
        return .object([
            "documentId": .string(documentId), "documentLifecycle": .string("active"), "frameId": .init(frameId),
            "id": .string(extensionId), "origin": .string(origin), "tab": t, "url": .string(url),
        ])
    }

    /// What the bridge answers for a call from the worker. `.page`: the page itself answers (a message, a script, a
    /// style), through the app. `.unsupported`: the call fails as for a missing tab, and the app logs `unsupported <api>`.
    public enum Answer: Equatable, Sendable {
        case value(WebKitBridgeValue)
        case page
        case error(String)
        case unsupported(String)
    }

    /// `args`: the call's arguments; `chromium`: Chromium's own answer, {value} or {error}, for the calls that Chromium
    /// answers first (tabs.query, windows.getCurrent, windows.getLastFocused). `under`: for a call from an extension's
    /// popup, the fake tab of the page it opened over. A popup's window is the window of that page, so while the tab is
    /// open the answer is as if it were the page in front, whatever page is in front now: `tabs.query({active: true,
    /// currentWindow: true})` gives that tab, and `windows.getCurrent` the fake window.
    public func answer(api: String, tabId: Int?, args: [WebKitBridgeValue], chromium: WebKitBridgeValue? = nil, under: Int? = nil) -> Answer {
        if let under, pages[under] != nil, !(inFront && active == under) {
            var popup = self
            popup.active = under
            popup.inFront = true
            return popup.answer(api: api, tabId: tabId, args: args, chromium: chromium)
        }
        let missing = "No tab with id: \(tabId ?? -1)."
        guard Self.answered.contains(api) else { return .unsupported(missing) }
        switch api {
        case "tabs.query":
            if let error = chromium?["error"]?.string { return .error(error) }
            return .value(.array(query(args.first ?? .object([:]), chromium: chromium?["value"]?.array ?? [])))
        case "windows.getCurrent", "windows.getLastFocused":
            if inFront { return .value(window()) }
            if let error = chromium?["error"]?.string { return .error(error) }
            return .value(chromium?["value"] ?? .null)
        case "windows.get":
            return tabId == Self.fakeWindow ? .value(window()) : .error("No window with id: \(tabId ?? -1).")
        default: break
        }
        guard let tabId, pages[tabId] != nil else { return .error(missing) }
        switch api {
        case "tabs.get": return tab(tabId).map(Answer.value) ?? .error(missing)
        case "webNavigation.getAllFrames":
            return .value(.array((pages[tabId]?.frames ?? []).compactMap { frame(tabId, frameId: $0.frameId) }))
        case "webNavigation.getFrame":
            let frameId = args.first?["frameId"]?.int ?? 0
            return .value(frame(tabId, frameId: frameId) ?? .null)
        default: return .page
        }
    }

    /// tabs.query. With `active: true` and `currentWindow` or `lastFocusedWindow` while a bridged page is in front, the
    /// answer is that page's tab alone. Otherwise Chromium's answer, and the fake tabs that match.
    public func query(_ q: WebKitBridgeValue, chromium: [WebKitBridgeValue]) -> [WebKitBridgeValue] {
        let wantsWindow = q["currentWindow"]?.bool == true || q["lastFocusedWindow"]?.bool == true
        if q["active"]?.bool == true, wantsWindow, inFront, let a = active, let t = tab(a) { return [t] }
        return chromium + order.filter { matches(q, $0) }.compactMap(tab)
    }

    private func matches(_ q: WebKitBridgeValue, _ id: Int) -> Bool {
        guard let t = tab(id), case .object(let query) = q else { return false }
        for (key, want) in query {
            switch key {
            case "active", "highlighted", "pinned", "audible", "discarded", "autoDiscardable", "frozen", "status", "index",
                 "groupId", "splitViewId", "openerTabId":
                if t[key] != want { return false }
            case "muted": if want != .bool(false) { return false }
            case "currentWindow", "lastFocusedWindow": if want.bool != inFront { return false }
            case "windowId":
                let w = want.int
                if !(w == Self.fakeWindow || (w == Self.currentWindowId && inFront)) { return false }
            case "windowType": if want != .string("normal") { return false }
            case "title":
                guard let pattern = want.string, let title = t["title"]?.string,
                      WebKitBridgeScripts.test(WebKitBridgeScripts.globRegex(pattern), title) else { return false }
            case "url":
                let patterns = want.array?.compactMap(\.string) ?? want.string.map { [$0] } ?? []
                let m = WebKitBridgeScripts.Matcher(include: patterns.compactMap(WebKitBridgeScripts.patternRegex), exclude: [],
                                                    globs: [], notGlobs: [], aboutBlank: false)
                guard let url = t["url"]?.string, m.matches(url) else { return false }
            default: continue
            }
        }
        return true
    }
}
