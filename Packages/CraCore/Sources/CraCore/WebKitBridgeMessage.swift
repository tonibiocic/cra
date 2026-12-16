import Foundation

/// The messages of the WebKit bridge (a spike, off unless CRA_WEBKIT_BRIDGE is set): a content script on a WebKit page
/// talks to the Chromium copy of its extension, which Cra already runs. Each crossing is one JSON text. A page posts it
/// to the handler `craBridge` of its own world, the worker shim sends it through the binding `__craBridge`, and the app
/// hands it on as an argument value (`callAsyncJavaScript` in the page, `Runtime.callFunctionOn` in the worker), never as
/// script text. A body (a message, a port post, a storage call's arguments) stays JSON text all the way: the app counts
/// its bytes and passes it on, and never reads it.
public enum WebKitBridgeMessage {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case send, connect, portPost = "port-post", portClose = "port-close", storage, reply, deliver, event, call
    }

    /// Who sent a crossing the app reads.
    public enum Source: Sendable { case page, worker }

    /// The largest crossing, 8 MiB of JSON text. A larger one is refused before it reaches the worker or the page.
    public static let cap = 8 * 1024 * 1024

    /// How long a page waits for the reply to a message. A listener can wait for Touch ID, so no shorter deadline.
    public static let replyDeadline: TimeInterval = 300

    /// Chrome's text when a reply does not come: what the page gets after the deadline, and what a callback sees when
    /// the listeners answered nothing (Chrome 159 gives the promise form undefined).
    public static let portClosedError = "The message port closed before a response was received."
    /// Chrome's text when no listener exists.
    public static let noReceiverError = "Could not establish connection. Receiving end does not exist."
    /// A reply's `none` when the target document is not the one the delivery names.
    public static let dropped = "dropped"

    /// The page's own events, which its bootstrap posts as `event`. `pageshow`: a document came back from the back-forward
    /// cache, after its `pagehide` or a commit made it a document that left.
    public static let pageEvents: Set<String> = ["hello", "dom-loaded", "csp", "pagehide", "pageshow"]
    /// The worker's one event, which the shim posts as `event`.
    public static let workerEvents: Set<String> = ["storage.onChanged"]

    public static let storageAreas: Set<String> = ["local", "sync", "session"]
    public static let storageOps: Set<String> = ["get", "set", "remove", "clear"]

    /// The calls a content script may make across the bridge. Everything else it would need stays out of reach.
    public static let contentCalls: Set<String> = Set(["runtime.sendMessage", "runtime.connect"]
        + storageAreas.flatMap { area in storageOps.map { "storage.\(area).\($0)" } })

    /// One crossing. Which fields a kind carries: `send` a body; `connect` a port and a name; `port-post` a port and a
    /// body; `port-close` a port; `storage` an area, an op and a body (the arguments); `reply` an id and a body,
    /// an error or a none; `call` an id, an api, a tab id and a body (the arguments), and Chromium's own answer for a
    /// call that Chromium answers first; `deliver` a document id, an id, a body and a sender; `event` its name.
    public struct Envelope: Codable, Equatable, Sendable {
        public var kind: Kind
        public var id: Int?
        public var documentId: String?
        public var port: String?
        public var name: String?
        public var area: String?
        public var op: String?
        public var event: String?
        public var api: String?
        public var tabId: Int?
        public var frameId: Int?
        public var body: String?
        public var sender: String?
        public var chromium: String?
        public var error: String?
        public var none: String?

        public init(kind: Kind, id: Int? = nil, documentId: String? = nil, port: String? = nil, name: String? = nil,
                    area: String? = nil, op: String? = nil, event: String? = nil, api: String? = nil, tabId: Int? = nil,
                    frameId: Int? = nil, body: String? = nil, sender: String? = nil, chromium: String? = nil,
                    error: String? = nil, none: String? = nil) {
            self.kind = kind
            self.id = id
            self.documentId = documentId
            self.port = port
            self.name = name
            self.area = area
            self.op = op
            self.event = event
            self.api = api
            self.tabId = tabId
            self.frameId = frameId
            self.body = body
            self.sender = sender
            self.chromium = chromium
            self.error = error
            self.none = none
        }

        /// The bytes of its body, for the log.
        public var bytes: Int { body?.utf8.count ?? 0 }
    }

    public enum Refusal: Error, Equatable, Sendable {
        case tooLarge(bytes: Int)
        case notJSON
        /// A kind this side may not send, or an event it may not post.
        case notAllowed(String)
        /// A content-script call outside `contentCalls`.
        case call(String)
        /// A field the kind needs.
        case missing(String)
    }

    /// The kinds each side may send.
    public static func kinds(from source: Source) -> Set<Kind> {
        switch source {
        case .page: return [.send, .connect, .portPost, .portClose, .storage, .event]
        case .worker: return [.reply, .call, .connect, .portPost, .portClose, .event]
        }
    }

    /// The content-script call an envelope from a page makes: nil for a kind that is not a call.
    public static func call(of e: Envelope) -> String? {
        switch e.kind {
        case .send: return "runtime.sendMessage"
        case .connect: return "runtime.connect"
        case .storage: return "storage.\(e.area ?? "").\(e.op ?? "")"
        default: return nil
        }
    }

    /// Reads one crossing, at the boundary: the cap, the kind for its side, the fields the kind needs, and for a page the
    /// calls a content script may make. Past this, the app trusts the envelope.
    public static func decode(_ text: String, from source: Source) -> Result<Envelope, Refusal> {
        let bytes = text.utf8.count
        guard bytes <= cap else { return .failure(.tooLarge(bytes: bytes)) }
        guard let e = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)) else { return .failure(.notJSON) }
        guard kinds(from: source).contains(e.kind) else { return .failure(.notAllowed(e.kind.rawValue)) }
        if let missing = missingField(e, from: source) { return .failure(.missing(missing)) }
        if source == .page, let call = call(of: e), !contentCalls.contains(call) { return .failure(.call(call)) }
        if e.kind == .event {
            let allowed = source == .page ? pageEvents : workerEvents
            guard let name = e.event, allowed.contains(name) else { return .failure(.notAllowed("event \(e.event ?? "")")) }
        }
        return .success(e)
    }

    private static func missingField(_ e: Envelope, from source: Source) -> String? {
        switch e.kind {
        case .connect, .portPost, .portClose: if e.port == nil { return "port" }
        case .storage:
            if e.area == nil { return "area" }
            if e.op == nil { return "op" }
        case .reply: if e.id == nil { return "id" }
        case .call:
            if e.id == nil { return "id" }
            if e.api == nil { return "api" }
        case .event: if e.event == nil { return "event" }
        case .send, .deliver: break
        }
        if source == .worker, e.kind == .connect, e.tabId == nil { return "tabId" }
        return nil
    }

    /// One crossing as JSON text, its keys sorted.
    public static func encode(_ e: Envelope) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(e) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// What a page gets when its message had no reply after `replyDeadline`.
    public static let deadlineReply = Envelope(kind: .reply, error: portClosedError)

    /// A log line for one crossing: the kind, the bytes, the extension, the fake tab, the host and the milliseconds.
    /// Never a body, a storage value, a URL query or page text.
    public static func logLine(_ kind: Kind, bytes: Int, extensionId: String, tabId: Int?, host: String?, ms: Int) -> String {
        logLine(kind.rawValue, bytes: bytes, extensionId: extensionId, tabId: tabId, host: host, ms: ms)
    }

    /// The same for a worker's delivery to a page, named by its call: "deliver tabs.sendMessage", "deliver
    /// scripting.executeScript".
    public static func logLine(_ what: String, bytes: Int, extensionId: String, tabId: Int?, host: String?, ms: Int) -> String {
        var line = "webkit bridge: \(what) \(bytes) B \(extensionId)"
        if let tabId { line += " tab \(tabId)" }
        if let host, !host.isEmpty { line += " \(host)" }
        return line + " \(ms) ms"
    }

    /// How many CSP violations of one document the log names one by one.
    public static let cspLines = 20

    /// The log line for the `count`th CSP violation of one document: the directive's name, letters and hyphens only. The
    /// first `cspLines` get a line each, the next one a line that says the rest go unlogged, and the others none.
    public static func cspLine(directive: String?, count: Int, host: String, extensionId: String) -> String? {
        if count == cspLines + 1 { return "webkit bridge: csp violations on \(host) for \(extensionId): more than \(cspLines) in one document, the rest not logged" }
        guard count <= cspLines else { return nil }
        let name = String((directive ?? "").filter { $0.isLetter || $0 == "-" }.prefix(40))
        return "webkit bridge: csp violation \(name.isEmpty ? "?" : name) on \(host) for \(extensionId)"
    }

    /// The log line when a page's message got no reply in time.
    public static func deadlineLine(_ kind: Kind, extensionId: String, tabId: Int?) -> String {
        "webkit bridge: \(kind.rawValue) to \(extensionId)\(tabId.map { " from tab \($0)" } ?? "") got no reply in \(Int(replyDeadline)) s"
    }
}

/// A JSON value, for the bridge's answers that the app makes itself: fake tabs, frames, the fake window and events.
public indirect enum WebKitBridgeValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([WebKitBridgeValue]), object([String: WebKitBridgeValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([WebKitBridgeValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: WebKitBridgeValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 9_007_199_254_740_992 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public init(_ i: Int) { self = .number(Double(i)) }

    /// JSON text to a value; nil for text that is not JSON.
    public static func parse(_ text: String?) -> WebKitBridgeValue? {
        guard let text else { return nil }
        return try? JSONDecoder().decode(WebKitBridgeValue.self, from: Data(text.utf8))
    }

    /// The value as JSON text, its keys sorted.
    public var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    public subscript(key: String) -> WebKitBridgeValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var int: Int? {
        if case .number(let n) = self, n.rounded() == n, abs(n) < 9_007_199_254_740_992 { return Int(n) }
        return nil
    }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var array: [WebKitBridgeValue]? { if case .array(let a) = self { return a }; return nil }
}
