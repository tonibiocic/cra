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
        /// The page got its fake tab (`prepare`).
        case prepared
        /// A main-frame load of `url` starts (`didStartProvisionalNavigation`).
        case loadStarted(url: String)
        /// The main frame commits (`didCommit`).
        case committed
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

    /// The events for `change` on fake tab `id`. Call it after the change is in `tabs`, except for `closed`, which needs
    /// only the id. `now`: milliseconds since 1970, for webNavigation's timeStamp.
    public static func fires(_ change: Change, tab id: Int, in tabs: WebKitBridgeTabs, now: Double) -> [Fire] {
        let window = WebKitBridgeValue(WebKitBridgeTabs.fakeWindow)
        let tab = tabs.tab(id) ?? .null
        let url = tab["url"] ?? .string("")
        func navigation(_ frameId: Int, _ extra: [String: WebKitBridgeValue] = [:]) -> WebKitBridgeValue {
            var o: [String: WebKitBridgeValue] = [
                "documentLifecycle": .string("active"), "frameId": .init(frameId),
                "frameType": .string(frameId == 0 ? "outermost_frame" : "sub_frame"), "parentFrameId": .init(frameId == 0 ? -1 : 0),
                "processId": .init(-1), "tabId": .init(id), "timeStamp": .number(now),
                "url": tabs.frame(id, frameId: frameId)?["url"] ?? url,
            ]
            if let doc = tabs.documentId(tab: id, frameId: frameId), !doc.isEmpty { o["documentId"] = .string(doc) }
            if frameId != 0, let parent = tabs.documentId(tab: id, frameId: 0), !parent.isEmpty { o["parentDocumentId"] = .string(parent) }
            return .object(o.merging(extra) { $1 })
        }
        let committedDetails: [String: WebKitBridgeValue] = ["transitionQualifiers": .array([]), "transitionType": .string("link")]
        switch change {
        case .prepared:
            return [Fire(event: "tabs.onCreated", args: [tab])]
        case .loadStarted(let next):
            var before = navigation(0, ["url": .string(next)])
            if case .object(var o) = before { o["documentId"] = nil; before = .object(o) }
            return [Fire(event: "webNavigation.onBeforeNavigate", args: [before])]
        case .committed:
            return [
                Fire(event: "tabs.onUpdated", args: [.init(id), .object(["status": .string("loading"), "url": url]), tab]),
                Fire(event: "webNavigation.onCommitted", args: [navigation(0, committedDetails)]),
            ]
        case .subframeCommitted(let frameId):
            return [Fire(event: "webNavigation.onCommitted", args: [navigation(frameId, committedDetails)])]
        case .domLoaded(let frameId):
            return [Fire(event: "webNavigation.onDOMContentLoaded", args: [navigation(frameId)])]
        case .finished:
            return [Fire(event: "tabs.onUpdated", args: [.init(id), .object(["status": .string("complete")]), tab])]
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
