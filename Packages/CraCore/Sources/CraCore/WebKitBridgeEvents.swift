import Foundation

/// The events the WebKit bridge fires into an extension's worker for a fake tab (a spike). A worker that never hears of a
/// tab can ignore its messages, and the only sign is a form that does not fill. 1Password 8.12 listens to all eight
/// (measured on Chrome 159: seven had listeners after its worker started; it adds onCreated only on some paths). The
/// shim's `fire` calls each event's `dispatch`, which reaches every listener without a filter, not one with a url filter.
public enum WebKitBridgeEvents {
    public static let names = [
        "tabs.onCreated", "tabs.onUpdated", "tabs.onActivated", "tabs.onRemoved", "windows.onFocusChanged",
        "webNavigation.onBeforeNavigate", "webNavigation.onCommitted", "webNavigation.onDOMContentLoaded",
    ]

    /// What happened to a bridged page. Each case is one row of the event table.
    public enum Change: Equatable, Sendable {
        /// The page got its fake tab (`prepare`, or the first worker's attach). A page that had already committed, as a
        /// page that loaded before the first attach has, also gets the commit's events, and the finish's when it had
        /// finished, in Chrome's order.
        case prepared
        /// A main-frame load of `url` starts (`didStartProvisionalNavigation`).
        case loadStarted(url: String)
        /// The main frame commits (`didCommit`).
        case committed
        /// The main frame's new document posts its first message in the extension's world (the bootstrap, at document
        /// start): webNavigation.onCommitted for frame 0, with the document's id.
        case mainDocument
        /// A subframe's document posts its first message (the bootstrap, at document start).
        case subframeCommitted(frameId: Int)
        /// `DOMContentLoaded` in a frame (the bootstrap).
        case domLoaded(frameId: Int)
        /// The main frame finishes (`didFinish`).
        case finished
        /// The page is in front now; `before` is WebKitBridgeTabs.front's answer.
        case inFront(before: Front)
        /// Cra stopped being the active app; `before` as for inFront.
        case appInactive(before: Front)
        /// The page closes.
        case closed
    }

    public struct Front: Equatable, Sendable {
        public let active: Int?
        public let inFront: Bool
        public init(active: Int?, inFront: Bool) {
            self.active = active
            self.inFront = inFront
        }
    }

    /// One event to fire: its name and its arguments.
    public struct Fire: Equatable, Sendable {
        public let event: String
        public let args: [WebKitBridgeValue]

        public init(event: String, args: [WebKitBridgeValue]) {
            self.event = event
            self.args = args
        }

        /// The arguments as JSON text, the body the shim's `fire` takes.
        public var body: String { WebKitBridgeValue.array(args).text }
    }

    /// The events for `change` on fake tab `id`, for one extension: each extension has its own document ids and may see
    /// the tab's address or not (WebKitBridgeTabs.frames, `sees`). Call it after the change is in `tabs`, except for
    /// `closed`, which needs only the id. Frame 0's webNavigation.onCommitted goes once per commit: at the new document's
    /// first message, with its id, or else in front of the finish (WebKitBridgeTabs.owesCommit). `now`: milliseconds
    /// since 1970, for webNavigation's timeStamp.
    public static func fires(_ change: Change, tab id: Int, extensionId: String, in tabs: inout WebKitBridgeTabs, now: Double) -> [Fire] {
        let window = WebKitBridgeValue(WebKitBridgeTabs.fakeWindow)
        let tab = tabs.tab(id, for: extensionId) ?? .null
        let url = tabs.pages[id].map { WebKitBridgeValue.string($0.url) } ?? .string("")
        let frames = tabs.frames(id, extensionId: extensionId)
        func navigation(_ frameId: Int, _ extra: [String: WebKitBridgeValue] = [:]) -> WebKitBridgeValue {
            var o: [String: WebKitBridgeValue] = [
                "documentLifecycle": .string("active"), "frameId": .init(frameId),
                "frameType": .string(frameId == 0 ? "outermost_frame" : "sub_frame"), "parentFrameId": .init(frameId == 0 ? -1 : 0),
                "processId": .init(-1), "tabId": .init(id), "timeStamp": .number(now),
                "url": frames.first { $0.frameId == frameId }.map { .string($0.url) } ?? url,
            ]
            if let doc = frames.first(where: { $0.frameId == frameId })?.documentId, !doc.isEmpty { o["documentId"] = .string(doc) }
            if frameId != 0, let parent = frames.first?.documentId, !parent.isEmpty { o["parentDocumentId"] = .string(parent) }
            return .object(o.merging(extra) { $1 })
        }
        let committedDetails: [String: WebKitBridgeValue] = ["transitionQualifiers": .array([]), "transitionType": .string("link")]
        // Chrome leaves the address out of changeInfo for an extension that may not see it, as out of the tab.
        let loading = Fire(event: "tabs.onUpdated", args: [.init(id), .object(tabs.sees(id, extensionId: extensionId)
            ? ["status": .string("loading"), "url": url] : ["status": .string("loading")]), tab])
        let complete = Fire(event: "tabs.onUpdated", args: [.init(id), .object(["status": .string("complete")]), tab])
        func mainCommitted() -> [Fire] {
            tabs.owesCommit(id, extensionId: extensionId) ? [Fire(event: "webNavigation.onCommitted", args: [navigation(0, committedDetails)])] : []
        }
        switch change {
        case .prepared:
            let created = Fire(event: "tabs.onCreated", args: [tab])
            guard tabs.pages[id]?.committed == true else { return [created] }
            guard tabs.pages[id]?.status == "complete" else { return [created, loading] }
            return [created, loading] + mainCommitted() + [complete]
        case .loadStarted(let next):
            var before = navigation(0, ["url": .string(next)])
            if case .object(var o) = before { o["documentId"] = nil; before = .object(o) }
            return [Fire(event: "webNavigation.onBeforeNavigate", args: [before])]
        case .committed:
            return [loading]
        case .mainDocument:
            return mainCommitted()
        case .subframeCommitted(let frameId):
            return [Fire(event: "webNavigation.onCommitted", args: [navigation(frameId, committedDetails)])]
        case .domLoaded(let frameId):
            return [Fire(event: "webNavigation.onDOMContentLoaded", args: [navigation(frameId)])]
        case .finished:
            return mainCommitted() + [complete]
        case .inFront(let before):
            var out: [Fire] = []
            if before.active != id { out.append(Fire(event: "tabs.onActivated", args: [.object(["tabId": .init(id), "windowId": window])])) }
            if !before.inFront { out.append(Fire(event: "windows.onFocusChanged", args: [window])) }
            return out
        case .appInactive(let before):
            return before.inFront ? [Fire(event: "windows.onFocusChanged", args: [.init(WebKitBridgeTabs.noWindow)])] : []
        case .closed:
            return [Fire(event: "tabs.onRemoved", args: [.init(id), .object(["isWindowClosing": .bool(false), "windowId": window])])]
        }
    }
}
