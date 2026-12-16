import AppKit
import CraCEF

/// The extension workers of the WebKit bridge (a spike, off unless CRA_WEBKIT_BRIDGE is set, WebKitBridge): for each
/// bridged extension, one session on the browser's DevTools pipe to the service worker of its Chromium copy, with the
/// binding `__craBridge` and the shim (WebKitBridgeScript.worker) in it. The session stays attached, which keeps the
/// worker running. An extension's popup page that a button opens over a bridged page gets a session, the binding and
/// the shim of its own too (attachPopup), for as long as it is open.
///
/// A worker that stops while a session is attached keeps its target, and Chromium sends no Target event for it: no
/// targetDestroyed, no detachedFromTarget, and no targetCreated when it starts again. A call on the old session then
/// hangs or fails with "Cannot find context". So every call has a deadline for its round trip on the pipe
/// (ExtensionProtocolReply, WebKitBridgeWorker.callDeadline), never for the extension's late reply. A lost context marks
/// the worker lost at once. A missed deadline starts a lookup: Target.getTargets, and the shim's version asked on the old
/// session (WebKitBridgeWorker.verdict). Only a worker that is gone or replaced is lost; a slow one keeps its waiting
/// replies. For a lost worker the bridge detaches the old session, looks the worker up again, starts it from a Chromium
/// page of the Default profile when none is listed, and attaches a new session with the binding and the shim (measured
/// on headless Chrome 159, both when the worker started again by itself and when it was started), at most
/// WebKitBridgeWorker.AttachLimit.limit times a minute. The Target events still count when they come.
@MainActor
final class WebKitBridgeWorkers {
    static let shared = WebKitBridgeWorkers()

    /// The binding the shim posts through.
    static let binding = "__craBridge"

    enum State: Equatable {
        case waiting(String)
        case attaching
        case attached
        case failed(String)
    }

    private struct Worker {
        var state = State.waiting("not asked")
        var targetId: String?
        var session: String?
        /// The objectId of `globalThis.__craShim` in the worker.
        var shim: String?
        var waiters: [CheckedContinuation<Void, Error>] = []
        /// A lookup after a missed deadline is under way.
        var checking = false
        var attaches = WebKitBridgeWorker.AttachLimit()
        /// An attach waits for the limit.
        var retrying = false
    }

    struct PipeError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
        /// The worker's context is gone: it stopped or started again under this session.
        var lostContext: Bool { description.contains("Cannot find context") || description.contains("No session") || description.contains("not found") }
    }

    /// An extension's popup page that opened over a bridged page, with a session, the binding and the shim of its own.
    struct Popup: Equatable {
        let id: String
        let session: String
        let targetId: String
        let url: String
    }

    private var workers: [String: Worker] = [:]
    private var idBySession: [String: String] = [:]
    /// Popups by session.
    private var popups: [String: Popup] = [:]
    /// The objectId of `globalThis.__craShim` in each popup's document now, by session: looked up once per document.
    private var popupShims: [String: String] = [:]
    /// Popup targets with a session, or one on the way.
    private var popupTargets: Set<String> = []

    /// Each binding call from a worker, or from a popup (`popup`): the extension id, the payload, one JSON text, and the
    /// session it came on.
    var onBinding: ((_ id: String, _ payload: String, _ session: String, _ popup: Popup?) -> Void)?
    /// A page of a bridged extension (a page or other target) that showed or changed its address: the bridge decides
    /// whether it is the popup it waits for.
    var onExtensionPage: ((_ id: String, _ targetId: String, _ url: String) -> Void)?
    /// A popup's session is gone: the popup closed, or its shim did not go in.
    var onPopupGone: ((Popup) -> Void)?
    /// A worker has the shim, after its first attach or after it was lost.
    var onAttached: ((_ id: String) -> Void)?
    /// A worker that was attached is gone or replaced: its shim, its ports and its pending replies with it.
    var onLost: ((_ id: String) -> Void)?
    /// An attach ended with no worker attached.
    var onNotAttached: ((_ id: String) -> Void)?

    private init() {}

    func state(of id: String) -> State { workers[id]?.state ?? .waiting("not asked") }

    /// Finds the extension's worker and puts the shim into it; does nothing while it attaches or is attached, or while an
    /// attach waits for the limit. A worker that keeps dying is attached again at most WebKitBridgeWorker.AttachLimit.limit
    /// times a minute; the attach after that waits, and the log says how long.
    func attach(id: String) {
        // Its init sets the pipe's one event handler, which hands the bridge its events (ExtensionActions.handleEvent).
        _ = ExtensionActions.shared
        let now = state(of: id)
        guard now != .attaching, now != .attached, workers[id]?.retrying != true else { return }
        guard CraCEFRuntime.hasBrowserDevTools() else { return settle(id, .failed("no DevTools pipe")) }
        let wait = workers[id, default: Worker()].attaches.delay(now: Date().timeIntervalSince1970)
        guard wait <= 0 else {
            let seconds = Int(wait.rounded(.up))
            workers[id]?.retrying = true
            CraLog.note("webkit bridge: Default \(id) attached \(WebKitBridgeWorker.AttachLimit.limit) times in a minute; the next attach waits \(seconds) s")
            settle(id, .waiting("the next attach in \(seconds) s"))
            Task {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                self.workers[id]?.retrying = false
                self.attach(id: id)
            }
            return
        }
        workers[id]?.state = .attaching
        Task { await self.run(id) }
    }

    private func run(_ id: String) async {
        var session: String?
        do {
            var targets = try await lookup(id)
            if targets.isEmpty {
                CraLog.note("webkit bridge: Default \(id) waiting: no worker")
                await startWorker(id)
                for _ in 0..<40 where targets.isEmpty {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    targets = try await lookup(id)
                }
            }
            guard targets.count == 1, let targetId = targets.first else {
                return settle(id, targets.isEmpty ? .waiting("no worker") : .failed("\(targets.count) workers"))
            }
            let attached = try await send("Target.attachToTarget", .object(["targetId": .string(targetId), "flatten": .bool(true)]))
            guard let s = attached["sessionId"]?.string else { throw PipeError("no session") }
            session = s
            idBySession[s] = id
            workers[id]?.targetId = targetId
            workers[id]?.session = s
            _ = try await send("Runtime.enable", session: s)
            _ = try? await send("Runtime.runIfWaitingForDebugger", session: s)
            // A session that attaches as soon as the worker shows can come before its `chrome` global.
            await waitForListeners(session: s)
            _ = try await send("Runtime.addBinding", .object(["name": .string(Self.binding)]), session: s)
            let install = try await send("Runtime.evaluate", .object(["expression": .string(WebKitBridgeScript.worker),
                                                                      "returnByValue": .bool(true)]), session: s)
            let value = install["result"]?["value"]
            guard value?["installed"]?.bool == true || value?["already"]?.bool == true else {
                throw PipeError("the shim did not go in: \(value?["failed"]?.string ?? "no answer")")
            }
            let shim = try await send("Runtime.evaluate", .object(["expression": .string("globalThis.__craShim")]), session: s)
            guard let objectId = shim["result"]?["objectId"]?.string else { throw PipeError("no shim object") }
            workers[id]?.shim = objectId
            CraLog.note("webkit bridge: Default \(id) attached")
            settle(id, .attached)
            onAttached?(id)
        } catch {
            if let session { forget(session) }
            settle(id, .failed(String(describing: error)))
        }
    }

    private func settle(_ id: String, _ state: State) {
        workers[id, default: Worker()].state = state
        let waiters = workers[id]?.waiters ?? []
        workers[id]?.waiters = []
        for w in waiters {
            if state == .attached { w.resume() } else { w.resume(throwing: PipeError(Self.describe(state))) }
        }
        if case .failed(let why) = state { CraLog.note("webkit bridge: Default \(id) failed: \(why)") }
        if state != .attached { onNotAttached?(id) }
    }

    static func describe(_ state: State) -> String {
        switch state {
        case .attached: return "attached"
        case .attaching: return "waiting: attaching"
        case .waiting(let why): return "waiting: \(why)"
        case .failed(let why): return "failed: \(why)"
        }
    }

    /// The extension's service workers that Chromium lists now. More than one: the extension runs in more profiles.
    private func lookup(_ id: String) async throws -> [String] {
        let all = try await send("Target.getTargets", .object(["filter": .array([.object(["type": .string("service_worker")])])]))
        return (all["targetInfos"]?.array ?? []).filter {
            $0["type"]?.string == "service_worker" && ($0["url"]?.string ?? "").hasPrefix("chrome-extension://\(id)/")
        }.compactMap { $0["targetId"]?.string }
    }

    /// ServiceWorker.startWorker answers in a page's session only, and the browser's session has no ServiceWorker
    /// domain: a Chromium page of the Default profile starts the worker.
    private func startWorker(_ id: String) async {
        let pages = (NSApp.delegate as? AppDelegate)?.mainWindows.flatMap { $0.browsers.runtimes.values.map(\.browser) } ?? []
        guard let page = pages.first(where: {
            PageEngines.engine(of: $0) == .chromium && !($0 is NativePage) && $0.profilePath == nil && !$0.isIncognito
        }) else {
            CraLog.note("webkit bridge: Default \(id) waiting: no Chromium page to start its worker from")
            return
        }
        let scope = WebKitBridgeValue.object(["scopeURL": .string("chrome-extension://\(id)/")]).text
        for (method, params) in [("ServiceWorker.enable", "{}"), ("ServiceWorker.startWorker", scope), ("ServiceWorker.disable", "{}")] {
            let error: String? = await withCheckedContinuation { cont in
                let reply = ExtensionProtocolReply<String?>(method: method, timeout: 5) { cont.resume(returning: (try? $0.get()) ?? "no answer") }
                page.sendDevToolsMethod(method, params: params) { result, error in
                    MainActor.assumeIsolated { reply.resolve(.success(result == nil ? error ?? "failed" : nil)) }
                }
            }
            if let error { CraLog.note("webkit bridge: Default \(id) \(method): \(error)") }
        }
    }

    private static let readyCheck = "typeof chrome === 'undefined' ? 'no chrome' : (chrome.runtime && chrome.runtime.onMessage "
        + "&& chrome.runtime.onMessage.hasListeners() ? 'ready' : 'no listener')"

    /// Until `chrome.runtime.onMessage.hasListeners()`, for at most 5 s in all: the worker's own listeners go in first.
    private func waitForListeners(session: String) async {
        let until = Date().addingTimeInterval(WebKitBridgeWorker.callDeadline)
        while Date() < until {
            let left = until.timeIntervalSinceNow
            let r = try? await send("Runtime.evaluate", .object(["expression": .string(Self.readyCheck), "returnByValue": .bool(true)]),
                                    session: session, timeout: min(max(left, 0.1), 1))
            if r?["result"]?["value"]?.string == "ready" { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Calls a function on the worker's `__craShim`, with each argument as a value, never as script text. Waits for an
    /// attach that is under way. `sent` gets the session just before the call goes out. A lost context marks the worker
    /// lost; a missed deadline starts the lookup (suspect). Either way the call fails.
    func call(_ id: String, _ function: String, _ args: [WebKitBridgeValue] = [], sent: ((String) -> Void)? = nil) async throws -> WebKitBridgeValue? {
        try await whenAttached(id)
        guard let w = workers[id], let session = w.session, let shim = w.shim else { throw PipeError("not attached") }
        let params = WebKitBridgeValue.object([
            "objectId": .string(shim), "functionDeclaration": .string(function),
            "arguments": .array(args.map { .object(["value": $0]) }), "awaitPromise": .bool(true), "returnByValue": .bool(true),
        ])
        sent?(session)
        do {
            let r = try await send("Runtime.callFunctionOn", params, session: session)
            if r["exceptionDetails"] != nil { throw PipeError("the shim threw") }
            return r["result"]?["value"]
        } catch let e as ExtensionProtocolTimeout {
            suspect(id, session: session)
            throw e
        } catch let e as PipeError where e.lostContext {
            lost(id, session: session, why: "its context is gone")
            throw e
        }
    }

    /// A call missed its deadline: the worker may only be slow. The lookup asks Chromium whether the worker's target is
    /// still listed, and the old session whether the shim still answers, each with the call's deadline. Only a worker
    /// that is gone or replaced is lost (WebKitBridgeWorker.verdict).
    private func suspect(_ id: String, session: String) {
        guard workers[id]?.session == session, workers[id]?.state == .attached, workers[id]?.checking != true else { return }
        workers[id]?.checking = true
        let targetId = workers[id]?.targetId
        Task {
            let targets = try? await lookup(id)
            let check = try? await send("Runtime.evaluate", .object(["expression": .string("globalThis.__craShim && globalThis.__craShim.version"),
                                                                     "returnByValue": .bool(true)]),
                                        session: session, timeout: WebKitBridgeWorker.callDeadline)
            guard workers[id]?.session == session else { return }
            workers[id]?.checking = false
            let listed = targets.map { list in targetId.map(list.contains) ?? false } ?? true
            switch WebKitBridgeWorker.verdict(listed: listed, shimAnswers: check?["result"]?["value"]?.int != nil) {
            case .alive: CraLog.note("webkit bridge: Default \(id) a call got no answer in 5 s, but the worker answers; its replies still wait")
            case .gone: lost(id, session: session, why: "a call got no answer in 5 s, and Chromium lists no such worker")
            case .replaced: lost(id, session: session, why: "a call got no answer in 5 s, and its shim does not answer")
            }
        }
    }

    private func whenAttached(_ id: String) async throws {
        if state(of: id) == .attached { return }
        attach(id: id)
        switch state(of: id) {
        case .attached: return
        case .attaching: try await withCheckedThrowingContinuation { workers[id]?.waiters.append($0) }
        case let other: throw PipeError(Self.describe(other))
        }
    }

    private func lost(_ id: String, session: String, why: String) {
        guard workers[id]?.session == session, workers[id]?.state == .attached else { return }
        CraLog.note("webkit bridge: Default \(id) worker lost (\(why)), attaching again")
        forget(session)
        workers[id]?.state = .waiting("worker lost")
        workers[id]?.checking = false
        onLost?(id)
        attach(id: id)
    }

    private func forget(_ session: String) {
        guard let id = idBySession.removeValue(forKey: session) else { return }
        if workers[id]?.session == session {
            workers[id]?.session = nil
            workers[id]?.shim = nil
        }
        CraCEFRuntime.sendBrowserDevToolsMethod("Target.detachFromTarget", params: WebKitBridgeValue.object(["sessionId": .string(session)]).text,
                                                sessionID: nil) { _, _ in }
    }

    // MARK: Popups

    /// Puts the shim into a popup page of extension `id`: a session, the binding, `source` (WebKitBridgeScript.popup) for
    /// each new document, and one reload, so that the popup's own code runs after the shim. Each step has the 5 s
    /// deadline, and a popup that closes on the way ends it. Nil when the shim did not go in.
    func attachPopup(id: String, targetId: String, url: String, source: String) async -> Popup? {
        guard popupTargets.insert(targetId).inserted else { return nil }
        var session: String?
        do {
            let attached = try await send("Target.attachToTarget", .object(["targetId": .string(targetId), "flatten": .bool(true)]))
            guard let s = attached["sessionId"]?.string else { throw PipeError("no session") }
            session = s
            let popup = Popup(id: id, session: s, targetId: targetId, url: url)
            popups[s] = popup
            _ = try await send("Runtime.enable", session: s)
            _ = try await send("Page.enable", session: s)
            _ = try await send("Runtime.addBinding", .object(["name": .string(Self.binding)]), session: s)
            _ = try await send("Page.addScriptToEvaluateOnNewDocument", .object(["source": .string(source)]), session: s)
            _ = try await send("Page.reload", session: s)
            // The new document has the shim from its start (measured on headless Chrome 159, a popup page as a tab).
            for _ in 0..<50 {
                if try await popupShim(s) != nil { return popup }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw PipeError("the shim did not go in")
        } catch {
            CraLog.note("webkit bridge: Default \(id) popup failed: \(error)")
            if let session { forgetPopup(session) } else { popupTargets.remove(targetId) }
            return nil
        }
    }

    /// The objectId of a popup's `__craShim` in its document now; nil before the shim is there.
    private func popupShim(_ session: String) async throws -> String? {
        guard popups[session] != nil else { throw PipeError("the popup is gone") }
        if let shim = popupShims[session] { return shim }
        let r = try await send("Runtime.evaluate", .object(["expression": .string("globalThis.__craShim")]), session: session)
        guard let shim = r["result"]?["objectId"]?.string, popups[session] != nil else { return nil }
        popupShims[session] = shim
        return shim
    }

    /// Calls a function on a popup's `__craShim`, as `call` does on the worker's. A popup that has gone fails at once. A
    /// call under way when the popup closes ends at the 5 s deadline: Chrome does not answer it (measured).
    func callPopup(_ session: String, _ function: String, _ args: [WebKitBridgeValue] = []) async throws -> WebKitBridgeValue? {
        for attempt in 0..<2 {
            guard let shim = try await popupShim(session) else { throw PipeError("no shim in the popup") }
            let params = WebKitBridgeValue.object([
                "objectId": .string(shim), "functionDeclaration": .string(function),
                "arguments": .array(args.map { .object(["value": $0]) }), "awaitPromise": .bool(true), "returnByValue": .bool(true),
            ])
            do {
                let r = try await send("Runtime.callFunctionOn", params, session: session)
                if r["exceptionDetails"] != nil { throw PipeError("the shim threw") }
                return r["result"]?["value"]
            } catch let e as PipeError where attempt == 0
                        && (e.description.contains("Cannot find context") || e.description.contains("Could not find object")) {
                // The popup has a new document since the lookup: look its shim up again.
                popupShims[session] = nil
            }
        }
        throw PipeError("no shim in the popup")
    }

    private func forgetPopup(_ session: String) {
        popupShims[session] = nil
        guard let popup = popups.removeValue(forKey: session) else { return }
        popupTargets.remove(popup.targetId)
        CraCEFRuntime.sendBrowserDevToolsMethod("Target.detachFromTarget", params: WebKitBridgeValue.object(["sessionId": .string(session)]).text,
                                                sessionID: nil) { _, _ in }
        onPopupGone?(popup)
    }

    /// A pipe event, before ExtensionActions sees it. True when it belongs to a bridge session and goes no further.
    func handle(_ method: String, params: String, sessionID: String?) -> Bool {
        if let sessionID {
            let popup = popups[sessionID]
            guard let id = popup?.id ?? idBySession[sessionID] else { return false }
            if method == "Runtime.bindingCalled", let p = WebKitBridgeValue.parse(params), p["name"]?.string == Self.binding,
               let payload = p["payload"]?.string {
                onBinding?(id, payload, sessionID, popup)
            }
            return true
        }
        guard !workers.isEmpty, method.hasPrefix("Target.") else { return false }
        switch method {
        case "Target.detachedFromTarget":
            if let s = WebKitBridgeValue.parse(params)?["sessionId"]?.string {
                if popups[s] != nil {
                    forgetPopup(s)
                    return true
                }
                if let id = idBySession[s] {
                    lost(id, session: s, why: "detached")
                    return true
                }
            }
        case "Target.targetDestroyed":
            if let t = WebKitBridgeValue.parse(params)?["targetId"]?.string {
                if let popup = popups.values.first(where: { $0.targetId == t }) { forgetPopup(popup.session) }
                if let match = workers.first(where: { $0.value.targetId == t && $0.value.state == .attached }), let s = match.value.session {
                    lost(match.key, session: s, why: "its target went away")
                }
            }
        case "Target.targetCreated", "Target.targetInfoChanged":
            guard let info = WebKitBridgeValue.parse(params)?["targetInfo"], let url = info["url"]?.string,
                  let id = workers.keys.first(where: { url.hasPrefix("chrome-extension://\($0)/") }) else { break }
            switch info["type"]?.string {
            case "service_worker":
                // A first start that the bridge waited for: a worker that stopped with no session has a new target.
                if method == "Target.targetCreated", case .waiting = state(of: id) { attach(id: id) }
            case "page", "other":
                // A page of the extension, maybe the popup that a button opened over a bridged page.
                if let t = info["targetId"]?.string, !popupTargets.contains(t) { onExtensionPage?(id, t, url) }
            default: break
            }
        default: break
        }
        return false
    }

    // MARK: Protocol calls

    private func send(_ method: String, _ params: WebKitBridgeValue = .object([:]), session: String? = nil,
                      timeout: TimeInterval = WebKitBridgeWorker.callDeadline) async throws -> WebKitBridgeValue {
        try await withCheckedThrowingContinuation { cont in
            let reply = ExtensionProtocolReply<WebKitBridgeValue>(method: method, timeout: timeout, onLateReply: { result in
                // An attach that answers after its caller gave up still leaves a session open.
                if method == "Target.attachToTarget", case .success(let v) = result, let s = v["sessionId"]?.string {
                    CraCEFRuntime.sendBrowserDevToolsMethod("Target.detachFromTarget",
                                                            params: WebKitBridgeValue.object(["sessionId": .string(s)]).text,
                                                            sessionID: nil) { _, _ in }
                }
            }) { cont.resume(with: $0) }
            CraCEFRuntime.sendBrowserDevToolsMethod(method, params: params.text, sessionID: session) { result, error in
                MainActor.assumeIsolated {
                    if let result, let v = WebKitBridgeValue.parse(result) { reply.resolve(.success(v)) }
                    else { reply.resolve(.failure(PipeError(error ?? "bad reply to \(method)"))) }
                }
            }
        }
    }
}
