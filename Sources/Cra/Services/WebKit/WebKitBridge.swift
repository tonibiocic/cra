import AppKit
import CraCEF
import WebKit

/// The WebKit bridge, a spike, off unless CRA_WEBKIT_BRIDGE is set (WebKitBridgeSwitch). An extension's content scripts
/// run on a WebKit page, in the world "cra-bridge-<id>", and talk to the Chromium copy of that extension, which Cra
/// already runs: its worker, its storage and its native host stay Chromium's. The page posts to the handler `craBridge`,
/// which only that world sees; the app hands each message to the worker's shim (WebKitBridgeWorkers) as an argument of
/// Runtime.callFunctionOn, and hands the worker's messages back to the page with callAsyncJavaScript, also as an
/// argument. A body is JSON text all the way and never becomes script text. Each bridged page is a fake tab to the
/// worker (WebKitBridgeTabs), with the events of a tab (WebKitBridgeEvents).
///
/// Spike limits: the Default profile only (incognito and other profiles are refused with a log line), exactly one
/// worker per extension, no extension frames (no `chrome-extension:` handler), and the switch is read once.
@MainActor
final class WebKitBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = WebKitBridge()

    /// The handler each bridge world posts to.
    static let handlerName = "craBridge"

    enum Phase { case started, committed, finished }

    /// One bridged extension: its folder, its world, its user scripts, its permissions, and its worker's address for a
    /// sender.
    private struct Served {
        let folder: URL
        let world: WKContentWorld
        let scripts: [WKUserScript]
        let permissions: WebKitBridgePermissions
        let workerURL: String
    }

    private struct Page {
        weak var page: WebKitBrowser?
        var tabId: Int?
        /// The load so far, also before the page has a fake tab: a page that loaded before the first attach gets its
        /// tab in that state (openTab).
        var committed = false
        var finished = false
        /// The main-frame loads started (didStartProvisionalNavigation).
        var loads = 0
    }

    /// A document that has posted, by extension and document id (`key`): each world makes its own ids. The frame
    /// that held it, for deliveries. Kept after it left (its pagehide, or the main frame's commit), so that a late
    /// delivery for it is dropped and logged.
    private struct Document {
        var frame: WKFrameInfo
        let tabId: Int
        let extensionId: String
        let documentId: String
        /// The page's `loads` when it first posted: a commit makes only the documents of an earlier load leave.
        let load: Int
        var gone = false
        /// The CSP violations it reported (WebKitBridgeMessage.cspLine).
        var csp = 0
    }

    /// A port between a page and a worker, by extension and port name (`key`): each worker's shim names its own
    /// ports.
    private struct Port {
        let extensionId: String
        let name: String
        let tabId: Int
        let documentId: String
    }

    /// A page's message that waits for the worker's reply, by extension and id (`key`). `session`: the worker
    /// session the message went to, the only one whose reply counts.
    private struct Pending {
        let reply: ExtensionProtocolReply<String>
        let extensionId: String
        let tabId: Int
        var session: String?
    }

    private var resolved = false
    private var switchValue = ""
    private var served: [String: Served] = [:]
    /// World name to extension id.
    private var worlds: [String: String] = [:]
    private var tabs = WebKitBridgeTabs()
    private var started = false
    /// The first worker reads Chromium's ids for the start (begin).
    private var starting = false
    private var failure: String?
    /// Chromium's tab and window ids when last read, which a new fake id skips.
    private var realIds: Set<Int> = []
    private var pages: [ObjectIdentifier: Page] = [:]
    private var documents: [String: Document] = [:]
    private var documentOrder: [String] = []
    private var ports: [String: Port] = [:]
    private var pending: [String: Pending] = [:]
    private var nextId = 0
    /// Page messages that came before the first worker was attached.
    private var waitingForStart: [(Bool) -> Void] = []
    private var refusals: Set<String> = []
    /// The popup that a button opens over a bridged page, by extension, until its page shows on the pipe.
    private var expectedPopups: [String: (url: String, tab: Int, until: Date)] = [:]
    /// The fake tab under each popup with the shim, by the popup's target.
    private var popupTabs: [String: Int] = [:]
    private let trace = ProcessInfo.processInfo.environment["CRA_WEBKIT_BRIDGE_TRACE"] == "1"
    private var workers: WebKitBridgeWorkers { .shared }

    private override init() {}

    // MARK: The switch

    /// Reads the switch and the extensions once, at the first WebKit page or readout. True when the bridge serves any.
    @discardableResult
    private func resolve() -> Bool {
        if resolved { return !served.isEmpty }
        resolved = true
        let env = ProcessInfo.processInfo.environment
        switchValue = env["CRA_WEBKIT_BRIDGE"] ?? ""
        guard WebKitBridgeSwitch.parse(switchValue) != .off else { return false }
        var folders: [String: URL] = [:]
        var manifests: [String: Data] = [:]
        var groups: [String: [WebKitBridgeScripts.Group]] = [:]
        for entry in ExtensionStore.shared.entries where !entry.extensionID.isEmpty && entry.isEnabled(inProfile: "Default") {
            guard folders[entry.extensionID] == nil,
                  let data = try? Data(contentsOf: entry.url.appendingPathComponent("manifest.json")) else { continue }
            let g = WebKitBridgeScripts.groups(manifest: data)
            guard !g.isEmpty else { continue }
            folders[entry.extensionID] = entry.url
            manifests[entry.extensionID] = data
            groups[entry.extensionID] = g
        }
        let decision = WebKitBridgeSwitch.resolve(bridge: switchValue, webKitExtensions: env["CRA_WEBKIT_EXTENSIONS"],
                                                  candidates: Array(groups.keys))
        decision.lines.forEach(CraLog.note)
        for id in decision.ids {
            guard let folder = folders[id], let manifest = manifests[id], let g = groups[id] else { continue }
            let s = make(id, folder: folder, manifest: manifest, groups: g)
            served[id] = s
            tabs.permissions[id] = s.permissions
            worlds[WebKitBridgeScripts.worldName(id)] = id
        }
        guard !served.isEmpty else {
            CraLog.note("webkit bridge: on (\(switchValue)), no turned-on extension with content scripts to serve")
            return false
        }
        workers.onBinding = { [weak self] id, payload, session, popup in self?.fromWorker(id, payload, session: session, popup: popup) }
        workers.onExtensionPage = { [weak self] id, targetId, url in self?.extensionPage(id, targetId: targetId, url: url) }
        workers.onPopupGone = { [weak self] popup in self?.popupTabs[popup.targetId] = nil }
        workers.onAttached = { [weak self] id in self?.attached(id) }
        workers.onLost = { [weak self] id in self?.lost(id) }
        workers.onNotAttached = { [weak self] _ in self?.notAttached() }
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { WebKitBridge.shared.refreshFront() }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { WebKitBridge.shared.appInactive() }
        }
        for id in served.keys.sorted() { workers.attach(id: id) }
        return true
    }

    private func make(_ id: String, folder: URL, manifest: Data, groups: [WebKitBridgeScripts.Group]) -> Served {
        let world = WKContentWorld.world(name: WebKitBridgeScripts.worldName(id))
        let manifestValue = WebKitBridgeValue.parse(String(decoding: manifest, as: UTF8.self)) ?? .object([:])
        let uiLocale = Locale.preferredLanguages.first ?? "en-US"
        let config = WebKitBridgeScript.Config(id: id, manifest: manifestValue, messages: messages(folder, manifest: manifestValue),
                                               uiLocale: uiLocale)
        // The bootstrap goes only where a script of the extension may run.
        let anywhere = groups.map { WebKitBridgeScripts.matcher($0).guardExpression }.joined(separator: " || ")
        var scripts = [WKUserScript(source: "if (\(anywhere)) {\n\(WebKitBridgeScript.bootstrap(config))\n}",
                                    injectionTime: .atDocumentStart, forMainFrameOnly: !groups.contains(where: \.allFrames), in: world)]
        for plan in WebKitBridgeScripts.plans(id: id, groups: groups) {
            guard let text = try? String(contentsOf: folder.appendingPathComponent(plan.file), encoding: .utf8) else {
                CraLog.note("webkit bridge: \(id) has no readable \(plan.file)")
                continue
            }
            scripts.append(WKUserScript(source: WebKitBridgeScripts.source(plan, fileText: text, extensionId: id),
                                        injectionTime: plan.time == .documentStart ? .atDocumentStart : .atDocumentEnd,
                                        forMainFrameOnly: plan.mainFrameOnly, in: plan.world == .bridge ? world : .page))
        }
        let worker = manifestValue["background"]?["service_worker"]?.string ?? ""
        return Served(folder: folder, world: world, scripts: scripts, permissions: WebKitBridgePermissions(manifest: manifestValue),
                      workerURL: "chrome-extension://\(id)/\(worker)")
    }

    /// The `_locales` chain's messages, for i18n.getMessage in the page.
    private func messages(_ folder: URL, manifest: WebKitBridgeValue) -> [String: WebKitBridgeLocale.Message] {
        let locales = folder.appendingPathComponent("_locales")
        let available = (try? FileManager.default.contentsOfDirectory(atPath: locales.path)) ?? []
        let chain = WebKitBridgeLocale.chain(uiLocale: Locale.preferredLanguages.first ?? "en-US",
                                             defaultLocale: manifest["default_locale"]?.string, available: available)
        return WebKitBridgeLocale.merge(chain.compactMap {
            (try? Data(contentsOf: locales.appendingPathComponent($0).appendingPathComponent("messages.json"))).flatMap(WebKitBridgeLocale.decode)
        })
    }

    /// Whether the bridge serves this page: on, the Default profile, not incognito.
    private func serves(_ page: WebKitBrowser) -> Bool {
        guard resolve(), failure == nil else { return false }
        guard page.isIncognito || page.profilePath != nil else { return true }
        let kind = page.isIncognito ? "an incognito page" : "a page of another profile"
        if refusals.insert(kind).inserted { CraLog.note("webkit bridge: refuses \(kind) (the spike serves the Default profile)") }
        return false
    }

    // MARK: Hooks in WebKitBrowser

    /// A page's new user content controller: the handler in each bridge world, and the page's fake tab. A popup that
    /// window.open makes gets its own controller here, so its own handler and tab.
    func prepare(_ page: WebKitBrowser, content: WKUserContentController) {
        guard serves(page) else { return }
        for s in served.values { content.addScriptMessageHandler(self, contentWorld: s.world, name: Self.handlerName) }
        pages[ObjectIdentifier(page)] = Page(page: page)
        openTab(page)
    }

    /// The bootstrap and the content scripts of each bridged extension, after the page's own scripts.
    func addUserScripts(to content: WKUserContentController, page: WebKitBrowser) {
        guard serves(page) else { return }
        for id in served.keys.sorted() { served[id]?.scripts.forEach(content.addUserScript) }
    }

    func navigation(_ page: WebKitBrowser, phase: Phase) {
        let key = ObjectIdentifier(page)
        guard pages[key] != nil else { return }
        switch phase {
        case .started: pages[key]?.finished = false; pages[key]?.loads += 1
        case .committed: pages[key]?.committed = true; pages[key]?.finished = false
        case .finished: pages[key]?.finished = true
        }
        guard let tab = pages[key]?.tabId else { return }
        let url = page.webView?.url?.absoluteString ?? page.currentURL
        switch phase {
        case .started:
            tabs.loadStarted(tab)
            fire(.loadStarted(url: url), tab: tab)
        case .committed:
            // Every document of an earlier load left: a script or a message for one of them is dropped from now on. One
            // that first posted after this load started is the new document, if its message came before the commit.
            let load = pages[key]?.loads ?? 0
            for f in tabs.committed(tab, url: url) where (documents[Self.key(f.extensionId, f.documentId)]?.load ?? load) < load {
                documents[Self.key(f.extensionId, f.documentId)]?.gone = true
            }
            if let size = page.webView?.bounds.size { tabs.resized(tab, width: Int(size.width), height: Int(size.height)) }
            fire(.committed, tab: tab)
        case .finished:
            tabs.finished(tab, title: page.currentTitle)
            fire(.finished, tab: tab)
        }
    }

    /// A page took the keyboard.
    func focused(_ page: WebKitBrowser) {
        guard pages[ObjectIdentifier(page)] != nil else { return }
        refreshFront()
    }

    func closed(_ page: WebKitBrowser) {
        guard let state = pages.removeValue(forKey: ObjectIdentifier(page)), let tab = state.tabId else { return }
        fire(.closed, tab: tab)
        tabs.close(tab)
        for (key, port) in ports where port.tabId == tab {
            ports[key] = nil
            shim(port.extensionId, "function (e) { return this.portClose(e) }", [.object(["port": .string(port.name)])])
        }
        for (_, p) in pending where p.tabId == tab { p.reply.resolve(.success(Self.reply(error: WebKitBridgeMessage.portClosedError))) }
        documents = documents.filter { $0.value.tabId != tab }
        documentOrder.removeAll { documents[$0] == nil }
    }

    /// An extension's popup page opens in a window of its own over `browser` (MainWindowController.perform). Over a
    /// bridged page, the popup gets the shim when its page shows on the pipe, and its tabs and windows calls answer for
    /// that page: tabs.query({active: true, currentWindow: true}) gives its fake tab (WebKitBridgeTabs.answer, `under`).
    func popupOpening(url: String, over browser: CraBrowser?) {
        guard let page = browser as? WebKitBrowser, let tab = pages[ObjectIdentifier(page)]?.tabId,
              let ext = URL(string: url)?.host, served[ext] != nil else { return }
        expectedPopups[ext] = (url, tab, Date().addingTimeInterval(10))
        // The button was used on this page: activeTab, for an extension that asks for it (WebKitBridgePermissions).
        tabs.grantActiveTab(tab, extensionId: ext)
    }

    /// An event of the browser's DevTools pipe, before ExtensionActions sees it: true when it is the bridge's own.
    func pipeEvent(_ method: String, params: String, sessionID: String?) -> Bool {
        guard resolved, !served.isEmpty else { return false }
        return workers.handle(method, params: params, sessionID: sessionID)
    }

    /// cra://debug?webKitBridge=1.
    func debugLine() -> String {
        guard WebKitBridgeSwitch.parse(ProcessInfo.processInfo.environment["CRA_WEBKIT_BRIDGE"]) != .off else { return "webkit bridge: off" }
        resolve()
        guard !served.isEmpty else { return "webkit bridge: on (\(switchValue)), nothing to serve" }
        let states = served.keys.sorted().map { id in
            "\(id) \(failure.map { "failed: \($0)" } ?? WebKitBridgeWorkers.describe(workers.state(of: id)))"
        }
        return "webkit bridge: on (\(switchValue)) Default: \(states.joined(separator: ", "))"
    }

    // MARK: Fake tabs and their events

    private func openTab(_ page: WebKitBrowser) {
        let key = ObjectIdentifier(page)
        guard started, let state = pages[key], state.tabId == nil else { return }
        let size = page.webView?.bounds.size ?? .zero
        guard let id = try? tabs.open(url: page.currentURL, title: page.currentTitle, width: Int(size.width),
                                      height: Int(size.height), realIds: realIds, now: Self.now()) else { return }
        pages[key]?.tabId = id
        // A page that loaded before the first attach: its tab starts in the state of the load so far, and `prepared`
        // fires the commit's and the finish's events after onCreated (WebKitBridgeEvents).
        if state.committed { tabs.committed(id, url: page.webView?.url?.absoluteString ?? page.currentURL) }
        if state.finished { tabs.finished(id, title: page.currentTitle) }
        for ext in attachedExtensions { shim(ext, "function (ids) { return this.addFakes(ids) }", [.array([.init(id)])]) }
        fire(.prepared, tab: id)
        readRealIds()
    }

    private var attachedExtensions: [String] { served.keys.sorted().filter { workers.state(of: $0) == .attached } }

    /// Fires a change's events on a fake tab into each attached worker, or only into `only`'s, for a change in that
    /// extension's world. Each extension gets its own: its document ids, and the address only when it may see it.
    private func fire(_ change: WebKitBridgeEvents.Change, tab: Int, only: String? = nil) {
        for ext in attachedExtensions where only == nil || only == ext {
            for f in WebKitBridgeEvents.fires(change, tab: tab, extensionId: ext, in: &tabs, now: Self.now()) {
                shim(ext, "function (n, b) { return this.fire(n, b) }", [.string(f.event), .string(f.body)])
                if trace { CraLog.note("webkit bridge: event \(f.event) \(f.body.utf8.count) B \(ext) tab \(tab)") }
            }
        }
    }

    /// Reads the page in front: the selected page of the front browser window.
    private func refreshFront() {
        guard started else { return }
        let current = (NSApp.delegate as? AppDelegate)?.main?.currentBrowser as? WebKitBrowser
        let id = current.flatMap { pages[ObjectIdentifier($0)]?.tabId }
        if let id, let size = current?.webView?.bounds.size { tabs.resized(id, width: Int(size.width), height: Int(size.height)) }
        let before = tabs.front(id, now: Self.now())
        if let id { fire(.inFront(before: .init(active: before.active, inFront: before.inFront)), tab: id) }
    }

    private func appInactive() {
        guard started else { return }
        let before = WebKitBridgeEvents.Front(active: tabs.active, inFront: tabs.inFront)
        tabs.appInactive()
        if let active = before.active { fire(.appInactive(before: before), tab: active) }
    }

    private func readRealIds() {
        guard let ext = attachedExtensions.first else { return }
        Task {
            guard let ids = try? await workers.call(ext, "function () { return this.realIds() }") else { return }
            realIds = Set(((ids["tabs"]?.array ?? []) + (ids["windows"]?.array ?? [])).compactMap(\.int))
        }
    }

    // MARK: Workers

    /// A worker has the shim: the first one starts the fake tabs (begin); a later one, or one attached again, gets every
    /// fake id given out.
    private func attached(_ ext: String) {
        guard started else { return begin(ext) }
        shim(ext, "function (ids) { return this.addFakes(ids) }", [.array(tabs.given.sorted().map { WebKitBridgeValue($0) })])
        refreshFront()
    }

    /// The first attached worker reads Chromium's ids and starts the fake tabs. A failed read fails the page messages
    /// that wait, with Chrome's error, and the next page message tries again.
    private func begin(_ ext: String) {
        guard !started, failure == nil, !starting else { return }
        starting = true
        Task {
            let ids = try? await workers.call(ext, "function () { return this.realIds() }")
            starting = false
            guard !started, failure == nil else { return }
            guard let ids else {
                CraLog.note("webkit bridge: Default \(ext) could not read Chromium's tab ids; the waiting page messages fail")
                return flushWaiting(false)
            }
            realIds = Set(((ids["tabs"]?.array ?? []) + (ids["windows"]?.array ?? [])).compactMap(\.int))
            do {
                try tabs.start(realIds: realIds)
            } catch {
                failure = "real ids near the fake range"
                CraLog.note("webkit bridge: failed: real ids near the fake range")
                return flushWaiting(false)
            }
            started = true
            for p in pages.values { if let page = p.page { openTab(page) } }
            let given = WebKitBridgeValue.array(tabs.given.sorted().map { WebKitBridgeValue($0) })
            for e in attachedExtensions { shim(e, "function (ids) { return this.addFakes(ids) }", [given]) }
            flushWaiting(true)
            refreshFront()
        }
    }

    /// A worker that was attached is gone or was replaced, as its lookup found (WebKitBridgeWorker.verdict): its pending
    /// replies fail, and its ports close in the pages.
    private func lost(_ ext: String) {
        for (_, p) in pending where p.extensionId == ext { p.reply.resolve(.success(Self.reply(error: WebKitBridgeMessage.portClosedError))) }
        for (key, port) in ports where port.extensionId == ext {
            ports[key] = nil
            Task { _ = await deliver(ext, tab: port.tabId, to: port.documentId, .init(kind: .portClose, port: port.name)) }
        }
    }

    /// No worker attached and none attaching: the page messages that waited fail, and the next one tries again.
    private func notAttached() {
        guard !started, failure == nil, !served.keys.contains(where: { workers.state(of: $0) == .attaching }) else { return }
        flushWaiting(false)
    }

    private func whenStarted(_ go: @escaping (Bool) -> Void) {
        if started || failure != nil { return go(failure == nil) }
        if waitingForStart.count >= 1000 { waitingForStart.removeFirst()(false) }
        waitingForStart.append(go)
        if let ext = attachedExtensions.first { begin(ext) } else { for id in served.keys.sorted() { workers.attach(id: id) } }
    }

    private func flushWaiting(_ ok: Bool) {
        let waiting = waitingForStart
        waitingForStart = []
        waiting.forEach { $0(ok) }
    }

    /// A call on the worker's shim, or a popup's (`popup`), whose answer nobody waits for.
    private func shim(_ ext: String, _ function: String, _ args: [WebKitBridgeValue], popup: WebKitBridgeWorkers.Popup? = nil) {
        Task {
            if let popup { _ = try? await workers.callPopup(popup.session, function, args) } else { _ = try? await workers.call(ext, function, args) }
        }
    }

    // MARK: From the page

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let answer: (String) -> Void = { replyHandler($0, nil) }
        guard let ext = message.world.name.flatMap({ worlds[$0] }) else { return replyHandler(nil, "not a bridge world") }
        guard let text = message.body as? String else { return answer(Self.reply(error: "not a bridge message")) }
        let env: WebKitBridgeMessage.Envelope
        switch WebKitBridgeMessage.decode(text, from: .page) {
        case .success(let e): env = e
        case .failure(let refusal):
            CraLog.note("webkit bridge: refused a message from a page of \(ext): \(Self.describe(refusal))")
            return answer(Self.reply(error: "Cra refused the message"))
        }
        guard let page = (message.webView as? CraWebView)?.owner else { return answer(Self.reply(error: WebKitBridgeMessage.noReceiverError)) }
        let frame = message.frameInfo
        whenStarted { [weak self] ok in
            guard let self, ok, let tab = self.pages[ObjectIdentifier(page)]?.tabId else {
                return answer(Self.reply(error: WebKitBridgeMessage.noReceiverError))
            }
            self.fromPage(ext, env, frame: frame, page: page, tab: tab, bytes: text.utf8.count, answer: answer)
        }
    }

    private func fromPage(_ ext: String, _ env: WebKitBridgeMessage.Envelope, frame: WKFrameInfo, page: WebKitBrowser, tab: Int,
                          bytes: Int, answer: @escaping (String) -> Void) {
        refreshFront()
        guard let documentId = env.documentId, !documentId.isEmpty else { return answer(Self.reply(error: "no document")) }
        let key = Self.key(ext, documentId)
        if documents[key]?.gone == true {
            // A document that left: its last messages on the way, or a page back from the back-forward cache, which says
            // so with pageshow.
            guard env.kind == .event, env.event == "pageshow" else {
                return answer(env.kind == .event ? Self.reply() : Self.reply(error: WebKitBridgeMessage.noReceiverError))
            }
            documents[key]?.gone = false
        }
        // The sender comes from WebKit's frame info, never from the page's message.
        let url = frame.request.url?.absoluteString ?? ""
        let o = frame.securityOrigin
        let origin = o.port == 0 ? "\(o.protocol)://\(o.host)" : "\(o.protocol)://\(o.host):\(o.port)"
        guard let known = tabs.document(tab, extensionId: ext, documentId: documentId, url: url, isMain: frame.isMainFrame) else {
            return answer(Self.reply(error: WebKitBridgeMessage.noReceiverError))
        }
        let frameId = known.frameId
        remember(key, frame: frame, tab: tab, extensionId: ext, documentId: documentId)
        if known.new { fire(frame.isMainFrame ? .mainDocument : .subframeCommitted(frameId: frameId), tab: tab, only: ext) }
        let sender = tabs.sender(tab: tab, frameId: frameId, documentId: documentId, url: url, origin: origin, extensionId: ext) ?? .null
        let host = CraLog.host(page.currentURL)
        switch env.kind {
        case .send:
            ask(ext, tab: tab, kind: .send, bytes: bytes, host: host, answer: answer) { id in
                ("function (e) { return this.deliver(e) }", [.object(["id": .init(id), "body": env.body.map { .string($0) } ?? .null,
                                                                       "sender": sender])])
            }
        case .storage:
            ask(ext, tab: tab, kind: .storage, bytes: bytes, host: host, answer: answer) { id in
                ("function (e) { return this.storage(e) }", [.object(["id": .init(id), "area": .string(env.area ?? ""), "op": .string(env.op ?? ""),
                                                                       "body": .string(env.body ?? "[]")])])
            }
        case .connect:
            guard let port = env.port else { return answer(Self.reply(error: "no port")) }
            let portKey = Self.key(ext, port)
            ports[portKey] = Port(extensionId: ext, name: port, tabId: tab, documentId: documentId)
            Task {
                let r = try? await workers.call(ext, "function (e) { return this.connect(e) }",
                                                [.object(["port": .string(port), "name": .string(env.name ?? ""), "sender": sender])])
                if r?.string == "connected" { return answer(Self.reply()) }
                ports[portKey] = nil
                answer(r == nil ? Self.reply(error: WebKitBridgeMessage.noReceiverError) : Self.reply(none: "no listener"))
            }
        case .portPost:
            Task {
                _ = try? await workers.call(ext, "function (e) { return this.portPost(e) }",
                                            [.object(["port": .string(env.port ?? ""), "body": env.body.map { .string($0) } ?? .null])])
                answer(Self.reply())
            }
        case .portClose:
            if let port = env.port { ports[Self.key(ext, port)] = nil }
            Task {
                _ = try? await workers.call(ext, "function (e) { return this.portClose(e) }", [.object(["port": .string(env.port ?? "")])])
                answer(Self.reply())
            }
        case .event:
            pageEvent(ext, env.event ?? "", directive: env.name, documentId: documentId, frameId: frameId, tab: tab, host: host)
            answer(Self.reply())
        default:
            answer(Self.reply(error: "Cra refused the message"))
        }
    }

    private func pageEvent(_ ext: String, _ event: String, directive: String?, documentId: String, frameId: Int, tab: Int, host: String) {
        let key = Self.key(ext, documentId)
        switch event {
        case "dom-loaded":
            fire(.domLoaded(frameId: frameId), tab: tab, only: ext)
        case "csp":
            // At most WebKitBridgeMessage.cspLines lines for one document, then one that says the rest go unlogged.
            let count = (documents[key]?.csp ?? 0) + 1
            documents[key]?.csp = count
            if let line = WebKitBridgeMessage.cspLine(directive: directive, count: count, host: host, extensionId: ext) { CraLog.note(line) }
        case "pagehide":
            for (portKey, port) in ports where port.extensionId == ext && port.documentId == documentId {
                ports[portKey] = nil
                shim(ext, "function (e) { return this.portClose(e) }", [.object(["port": .string(port.name)])])
            }
            tabs.documentGone(tab, extensionId: ext, documentId: documentId)
            documents[key]?.gone = true
        default:
            break
        }
    }

    /// A page's message that waits for the worker's reply (send, storage), for at most WebKitBridgeMessage.replyDeadline.
    /// The worker's reply goes to the page unchanged. A call that misses the pipe's 5 s deadline leaves the message
    /// waiting: the worker's lookup decides (WebKitBridgeWorker.verdict), and only a lost worker fails it (lost).
    private func ask(_ ext: String, tab: Int, kind: WebKitBridgeMessage.Kind, bytes: Int, host: String,
                     answer: @escaping (String) -> Void, call: (Int) -> (String, [WebKitBridgeValue])) {
        nextId += 1
        let id = nextId
        let key = Self.key(ext, String(id))
        let started = Date()
        let reply = ExtensionProtocolReply<String>(method: kind.rawValue, timeout: WebKitBridgeMessage.replyDeadline) { [weak self] result in
            self?.pending[key] = nil
            switch result {
            case .success(let text):
                answer(text)
                if self?.trace == true {
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    CraLog.note(WebKitBridgeMessage.logLine(kind, bytes: bytes, extensionId: ext, tabId: tab, host: host, ms: ms))
                }
            case .failure:
                CraLog.note(WebKitBridgeMessage.deadlineLine(kind, extensionId: ext, tabId: tab))
                answer(WebKitBridgeMessage.encode(WebKitBridgeMessage.deadlineReply))
            }
        }
        pending[key] = Pending(reply: reply, extensionId: ext, tabId: tab)
        let (function, args) = call(id)
        Task {
            do {
                _ = try await workers.call(ext, function, args, sent: { [weak self] session in self?.pending[key]?.session = session })
            } catch is ExtensionProtocolTimeout {
                return
            } catch {
                pending[key]?.reply.resolve(.success(Self.reply(error: WebKitBridgeMessage.noReceiverError)))
            }
        }
    }

    private func remember(_ key: String, frame: WKFrameInfo, tab: Int, extensionId: String, documentId: String) {
        if documents[key] == nil {
            documentOrder.append(key)
            let load = pages.values.first { $0.tabId == tab }?.loads ?? 0
            documents[key] = Document(frame: frame, tabId: tab, extensionId: extensionId, documentId: documentId, load: load)
        } else {
            documents[key]?.frame = frame
        }
        // Bounded: the oldest documents that left go first.
        guard documentOrder.count > 512 else { return }
        let drop = Set(documentOrder.filter { documents[$0]?.gone == true }.prefix(128) + documentOrder.prefix(16))
        documentOrder.removeAll { drop.contains($0) }
        drop.forEach { documents[$0] = nil }
    }

    // MARK: Popups

    /// A page of a bridged extension shows on the pipe. When it is the popup that a button opened over a bridged page,
    /// it gets the shim with the fake ids given out so far, and one reload (WebKitBridgeWorkers.attachPopup).
    private func extensionPage(_ ext: String, targetId: String, url: String) {
        guard let expected = expectedPopups[ext] else { return }
        guard expected.until > Date() else { expectedPopups[ext] = nil; return }
        guard ExtensionPopupPage.isPopup(address: url, extensionID: ext, popupPath: URL(string: expected.url)?.path ?? "") else { return }
        expectedPopups[ext] = nil
        // Known before the attach: the popup's first calls come during the reload.
        popupTabs[targetId] = expected.tab
        let source = WebKitBridgeScript.popup(fakes: tabs.given.sorted())
        Task {
            guard await workers.attachPopup(id: ext, targetId: targetId, url: url, source: source) != nil else {
                popupTabs[targetId] = nil
                return
            }
            CraLog.note("webkit bridge: Default \(ext) popup attached over tab \(expected.tab)")
        }
    }

    // MARK: From the worker

    /// A crossing from the worker's shim, or from a popup's (`popup`), on pipe session `session`. A popup only asks: its
    /// calls on fake ids, and the queries that Chromium answered first.
    private func fromWorker(_ ext: String, _ payload: String, session: String, popup: WebKitBridgeWorkers.Popup? = nil) {
        let env: WebKitBridgeMessage.Envelope
        switch WebKitBridgeMessage.decode(payload, from: .worker) {
        case .success(let e): env = e
        case .failure(let refusal):
            CraLog.note("webkit bridge: refused a message from the \(popup == nil ? "worker" : "popup") of \(ext): \(Self.describe(refusal))")
            return
        }
        if let popup {
            switch env.kind {
            case .call: workerCall(ext, env, popup: popup)
            case .connect:
                CraLog.note("webkit bridge: unsupported tabs.connect \(ext) popup")
                shim(ext, "function (e) { return this.portClose(e) }", [.object(["port": .string(env.port ?? "")])], popup: popup)
            default: break
            }
            return
        }
        switch env.kind {
        case .reply:
            // Only the worker the message went to answers it, through the session it went on.
            guard let id = env.id, let p = pending[Self.key(ext, String(id))], p.session == session else { return }
            p.reply.resolve(.success(payload))
        case .call:
            workerCall(ext, env)
        case .connect:
            workerConnect(ext, env)
        case .portPost:
            guard let name = env.port, let port = ports[Self.key(ext, name)] else { return }
            Task {
                let r = await deliver(ext, tab: port.tabId, to: port.documentId, .init(kind: .portPost, port: name, body: env.body))
                if r == nil || r?.none != nil {
                    ports[Self.key(ext, name)] = nil
                    shim(ext, "function (e) { return this.portClose(e) }", [.object(["port": .string(name)])])
                }
            }
        case .portClose:
            guard let name = env.port, let port = ports.removeValue(forKey: Self.key(ext, name)) else { return }
            Task { _ = await deliver(ext, tab: port.tabId, to: port.documentId, .init(kind: .portClose, port: name)) }
        case .event:
            let targets = documents.filter { $0.value.extensionId == ext && !$0.value.gone }
            for doc in targets.values {
                Task { _ = await deliver(ext, tab: doc.tabId, to: doc.documentId, .init(kind: .event, event: env.event, body: env.body)) }
            }
        default:
            break
        }
    }

    /// A call of the worker on a fake id, or one that Chromium answered first and the bridge completes.
    /// From a popup, the answer is for the page it opened over.
    private func workerCall(_ ext: String, _ env: WebKitBridgeMessage.Envelope, popup: WebKitBridgeWorkers.Popup? = nil) {
        guard let id = env.id, let api = env.api else { return }
        if WebKitBridgeTabs.readsFront.contains(api) { refreshFront() }
        let args = WebKitBridgeValue.parse(env.body)?.array ?? []
        let under = popup.flatMap { popupTabs[$0.targetId] }
        switch tabs.answer(extensionId: ext, api: api, tabId: env.tabId, args: args, chromium: WebKitBridgeValue.parse(env.chromium), under: under) {
        case .value(let v): settle(ext, id, value: v, popup: popup)
        case .error(let e): settle(ext, id, error: e, popup: popup)
        case .unsupported(let e):
            CraLog.note("webkit bridge: unsupported \(api) \(ext)\(popup == nil ? "" : " popup")")
            settle(ext, id, error: e, popup: popup)
        case .page:
            guard let tab = env.tabId else { return settle(ext, id, error: "No tab with id: -1.", popup: popup) }
            Task { await pageCall(ext, id: id, api: api, tab: tab, args: args, popup: popup) }
        }
    }

    /// The shim's pending call answers, in the worker or in the popup that called: a value (nil is undefined) or an error.
    private func settle(_ ext: String, _ id: Int, value: WebKitBridgeValue? = nil, error: String? = nil, popup: WebKitBridgeWorkers.Popup? = nil) {
        if let error {
            shim(ext, "function (id, e) { return this.reject(id, e) }", [.init(id), .string(error)], popup: popup)
        } else {
            shim(ext, "function (id, b) { return this.resolve(id, b) }", [.init(id), value.map { .string($0.text) } ?? .null], popup: popup)
        }
    }

    /// The sender of a message from the worker, or from a popup, to a page.
    private func workerSender(_ ext: String, popup: WebKitBridgeWorkers.Popup? = nil) -> WebKitBridgeValue {
        .object(["id": .string(ext), "origin": .string("chrome-extension://\(ext)"), "url": .string(popup?.url ?? served[ext]?.workerURL ?? "")])
    }

    /// tabs.sendMessage, scripting.executeScript, insertCSS and removeCSS on a fake tab: the page answers.
    /// `popup`: the popup that called, which gets the answer. With CRA_WEBKIT_BRIDGE_TRACE=1, the log times a message and
    /// a script, as it times a page's messages.
    private func pageCall(_ ext: String, id: Int, api: String, tab: Int, args: [WebKitBridgeValue], popup: WebKitBridgeWorkers.Popup? = nil) async {
        let started = Date()
        let timed = { [self] (bytes: Int) in
            guard trace else { return }
            let host = pages.values.first { $0.tabId == tab }?.page.map { CraLog.host($0.currentURL) }
            CraLog.note(WebKitBridgeMessage.logLine("deliver \(api)", bytes: bytes, extensionId: ext, tabId: tab, host: host,
                                                    ms: Int(Date().timeIntervalSince(started) * 1000)))
        }
        switch api {
        case "tabs.sendMessage":
            let options = args.count > 2 ? args[2] : .null
            let message = args.count > 1 ? args[1].text : nil
            let sender = workerSender(ext, popup: popup).text
            defer { timed(message?.utf8.count ?? 0) }
            var noReply = false
            for doc in targetDocuments(ext, tab: tab, frameId: options["frameId"]?.int, documentId: options["documentId"]?.string) {
                guard let r = await deliver(ext, tab: tab, to: doc, .init(kind: .deliver, id: id, body: message, sender: sender)) else { continue }
                if let error = r.error { return settle(ext, id, error: error, popup: popup) }
                if let body = r.body { return settle(ext, id, value: WebKitBridgeValue.parse(body), popup: popup) }
                if r.none == "no reply" { noReply = true }
            }
            // Chrome: listeners that answered nothing give undefined; no listener is an error.
            if noReply { settle(ext, id, popup: popup) } else { settle(ext, id, error: WebKitBridgeMessage.noReceiverError, popup: popup) }
        case "scripting.executeScript":
            let injection = args.first ?? .null
            await executeScript(ext, id: id, tab: tab, injection: injection, popup: popup)
            timed(injection.text.utf8.count)
        case "scripting.insertCSS", "scripting.removeCSS":
            let injection = args.first ?? .null
            let css: String
            if let text = injection["css"]?.string {
                css = text
            } else {
                switch files(ext, injection["files"]) {
                case .success(let texts): css = texts.joined(separator: "\n")
                case .failure(let error): return settle(ext, id, error: error.description, popup: popup)
                }
            }
            let body = api == "scripting.insertCSS"
                ? "const s = document.createElement('style'); s.dataset.craBridgeCss = ''; s.textContent = c; (document.head || document.documentElement).appendChild(s);"
                : "for (const s of document.querySelectorAll('style[data-cra-bridge-css]')) if (s.textContent === c) s.remove();"
            for doc in scriptTargets(ext, tab: tab, target: injection["target"] ?? .null) {
                _ = await run(ext, tab: tab, in: doc, body: body, arguments: ["c": css])
            }
            settle(ext, id, popup: popup)
        default:
            settle(ext, id, error: "No tab with id: \(tab).", popup: popup)
        }
    }

    private func executeScript(_ ext: String, id: Int, tab: Int, injection: WebKitBridgeValue, popup: WebKitBridgeWorkers.Popup? = nil) async {
        // The page's own world has no bridge bootstrap to check the document against, so a worker's script does not go there yet.
        if injection["world"]?.string?.uppercased() == "MAIN" {
            CraLog.note("webkit bridge: unsupported scripting.executeScript world MAIN \(ext)\(popup == nil ? "" : " popup")")
            return settle(ext, id, error: "Cra: the WebKit bridge runs a worker's script in the extension's world only", popup: popup)
        }
        let body: String
        var arguments: [String: Any] = [:]
        if let function = injection["func"]?.string ?? injection["function"]?.string {
            // The function is the extension's own code; its arguments go in as an argument.
            body = "const f = (\(function));\nreturn JSON.stringify((await f(...JSON.parse(a))) ?? null);"
            arguments["a"] = (injection["args"] ?? .array([])).text
        } else {
            let sources: [String]
            switch files(ext, injection["files"]) {
            case .success(let texts): sources = texts
            case .failure(let error): return settle(ext, id, error: error.description, popup: popup)
            }
            guard !sources.isEmpty else { return settle(ext, id, error: "Cra: executeScript needs func or files", popup: popup) }
            body = "return JSON.stringify((0, eval)(s) ?? null);"
            arguments["s"] = sources.joined(separator: "\n;\n")
        }
        var results: [WebKitBridgeValue] = []
        for doc in scriptTargets(ext, tab: tab, target: injection["target"] ?? .null) {
            guard case .value(let out) = await run(ext, tab: tab, in: doc, body: body, arguments: arguments) else { continue }
            let frameId = tabs.frameId(tab: tab, extensionId: ext, documentId: doc) ?? 0
            results.append(.object(["documentId": .string(doc), "frameId": .init(frameId), "result": WebKitBridgeValue.parse(out) ?? .null]))
        }
        settle(ext, id, value: .array(results), popup: popup)
    }

    private struct FileError: Error, CustomStringConvertible { let description: String }

    /// The text of the extension's files that an injection names, each in the extension's folder
    /// (WebKitBridgeScripts.file); Chrome's error for the first one that is missing, outside the folder or not UTF-8.
    private func files(_ ext: String, _ list: WebKitBridgeValue?) -> Result<[String], FileError> {
        guard let folder = served[ext]?.folder else { return .success([]) }
        var texts: [String] = []
        for path in (list?.array ?? []).compactMap(\.string) {
            guard let url = WebKitBridgeScripts.file(path, in: folder), let text = try? String(contentsOf: url, encoding: .utf8) else {
                return .failure(FileError(description: WebKitBridgeScripts.couldNotLoad(path)))
            }
            texts.append(text)
        }
        return .success(texts)
    }

    /// The documents a message or a port goes to, in the extension's world: the one named, the frame's, or every frame
    /// of the tab, frame 0 first.
    private func targetDocuments(_ ext: String, tab: Int, frameId: Int?, documentId: String?) -> [String] {
        if let documentId { return [documentId] }
        if let frameId { return tabs.documentId(tab: tab, extensionId: ext, frameId: frameId).map { [$0] } ?? [] }
        return tabs.frames(tab, extensionId: ext).map(\.documentId).filter { !$0.isEmpty }
    }

    /// The documents a script or a style goes to, by its target, in the frames whose address the extension may script
    /// (WebKitBridgeTabs.mayScript; `answer` has checked the tab's own).
    private func scriptTargets(_ ext: String, tab: Int, target: WebKitBridgeValue) -> [String] {
        let frames = tabs.frames(tab, extensionId: ext).filter { !$0.documentId.isEmpty }
        let chosen: [WebKitBridgeTabs.Frame]
        if let docs = target["documentIds"]?.array?.compactMap(\.string) {
            chosen = frames.filter { docs.contains($0.documentId) }
        } else if target["allFrames"]?.bool == true {
            chosen = frames
        } else {
            let ids = target["frameIds"]?.array?.compactMap(\.int) ?? [0]
            chosen = frames.filter { ids.contains($0.frameId) }
        }
        return chosen.filter { tabs.mayScript(tab, extensionId: ext, url: $0.url) }.map(\.documentId)
    }

    /// Worker → page: tabs.connect on a fake tab opens a port into the page's onConnect.
    private func workerConnect(_ ext: String, _ env: WebKitBridgeMessage.Envelope) {
        guard let name = env.port, let tab = env.tabId else { return }
        let info = WebKitBridgeValue.parse(env.body) ?? .null
        guard let doc = targetDocuments(ext, tab: tab, frameId: info["frameId"]?.int ?? (info["documentId"] == nil ? 0 : nil),
                                        documentId: info["documentId"]?.string).first else {
            return shim(ext, "function (e) { return this.portClose(e) }", [.object(["port": .string(name)])])
        }
        // Known before the delivery, as the worker may post on the port at once.
        let key = Self.key(ext, name)
        ports[key] = Port(extensionId: ext, name: name, tabId: tab, documentId: doc)
        Task {
            let r = await deliver(ext, tab: tab, to: doc, .init(kind: .connect, port: name, name: env.name, sender: workerSender(ext).text))
            guard r == nil || r?.none != nil else { return }
            ports[key] = nil
            shim(ext, "function (e) { return this.portClose(e) }", [.object(["port": .string(name)])])
        }
    }

    /// Hands a crossing to the bootstrap of one document, in its frame and world: `__craBridgeDeliver(<JSON text>)`. Its
    /// answer is a reply envelope: `none: "dropped"` for a document that left; nil when the frame is gone.
    private func deliver(_ ext: String, tab: Int, to documentId: String, _ envelope: WebKitBridgeMessage.Envelope) async -> WebKitBridgeMessage.Envelope? {
        var e = envelope
        e.documentId = documentId
        switch await run(ext, tab: tab, in: documentId, body: "return await globalThis.__craBridgeDeliver(t);",
                         arguments: ["t": WebKitBridgeMessage.encode(e)]) {
        case .dropped: return .init(kind: .reply, none: WebKitBridgeMessage.dropped)
        case .value(let text): return text.flatMap { try? JSONDecoder().decode(WebKitBridgeMessage.Envelope.self, from: Data($0.utf8)) }
        case nil: return nil
        }
    }

    private enum Ran {
        /// The script's answer: text, or nil for a script that answers no text.
        case value(String?)
        /// The document left, or its frame holds another document now: the script did not run.
        case dropped
    }

    /// callAsyncJavaScript in a document's frame, in the extension's world, for at most
    /// WebKitBridgeMessage.replyDeadline, and only in that document of that tab. A document that left gets nothing, and
    /// in the frame the script first compares the document's id with the bootstrap's (`__craBridgePage`): a frame that
    /// holds another document now runs nothing either. Both are logged as a dropped delivery. Nil when the document is
    /// not one of this tab's in the extension's world, or the page is gone.
    private func run(_ ext: String, tab: Int, in documentId: String, body: String, arguments: [String: Any]) async -> Ran? {
        guard let d = documents[Self.key(ext, documentId)], d.tabId == tab,
              let web = pages.values.first(where: { $0.tabId == tab })?.page?.webView, let world = served[ext]?.world else { return nil }
        guard !d.gone else { return dropped() }
        var args = arguments
        args["__craDocument"] = documentId
        let guarded = """
        const __craPage = globalThis.__craBridgePage;
        if (!__craPage || __craPage.documentId !== __craDocument) return '{"dropped":true}';
        const __craValue = await (async () => {
        \(body)
        })();
        return JSON.stringify({ value: typeof __craValue === 'string' ? __craValue : null });
        """
        let text: String? = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let reply = ExtensionProtocolReply<String?>(method: "callAsyncJavaScript", timeout: WebKitBridgeMessage.replyDeadline) {
                cont.resume(returning: (try? $0.get()) ?? nil)
            }
            web.callAsyncJavaScript(guarded, arguments: args, in: d.frame, in: world) { result in
                MainActor.assumeIsolated { reply.resolve(.success((try? result.get()) as? String)) }
            }
        }
        guard let text, let answer = WebKitBridgeValue.parse(text) else { return nil }
        if answer["dropped"] == .bool(true) { return dropped() }
        return .value(answer["value"]?.string)
    }

    private func dropped() -> Ran {
        CraLog.note("webkit bridge: dropped a delivery for an old document")
        return .dropped
    }

    // MARK: Helpers

    private static func now() -> Double { Date().timeIntervalSince1970 * 1000 }

    /// The key of a document, a port or a pending reply: the extension, then the name it has there.
    private static func key(_ ext: String, _ name: String) -> String { "\(ext) \(name)" }

    private static func reply(error: String? = nil, none: String? = nil) -> String {
        WebKitBridgeMessage.encode(.init(kind: .reply, error: error, none: none))
    }

    /// A refusal for the log: never the page's own text.
    private static func describe(_ refusal: WebKitBridgeMessage.Refusal) -> String {
        switch refusal {
        case .tooLarge(let bytes): return "\(bytes) B, over the cap"
        case .notJSON: return "not JSON"
        case .notAllowed: return "a kind or an event it may not send"
        case .call: return "a call off the list"
        case .missing(let field): return "no \(field)"
        }
    }
}
