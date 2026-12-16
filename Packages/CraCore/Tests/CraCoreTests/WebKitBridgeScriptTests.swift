import CraCore
import Foundation
import JavaScriptCore
import Testing

/// The WebKit bridge's two scripts, run in a JSContext: the page's bootstrap and the worker's shim.
struct WebKitBridgeScriptTests {
    private let id = "kbfnbcaeplbcioakkpcpgfkobkghlhen"

    // MARK: - The bootstrap

    /// A page world with the bridge's handler: each post is kept, and a `send` is answered with its body echoed back.
    private func pageWorld() -> JSContext {
        let context = JSContext()!
        context.evaluateScript("""
        var posted = [], listeners = {};
        var addEventListener = function (name, f) { listeners[name] = f; };
        var removeEventListener = function (name, f) { if (listeners[name] === f) delete listeners[name]; };
        var webkit = { messageHandlers: { craBridge: { postMessage: function (t) {
          posted.push(JSON.parse(t));
          var e = JSON.parse(t);
          if (e.kind === 'send' && JSON.parse(e.body).silent) return Promise.resolve(JSON.stringify({ kind: 'reply', none: 'no reply' }));
          if (e.kind === 'send') return Promise.resolve(JSON.stringify({ kind: 'reply', body: JSON.stringify({ echo: JSON.parse(e.body) }) }));
          return Promise.resolve('{}');
        } } } };
        """)
        let config = WebKitBridgeScript.Config(
            id: id, manifest: .object(["name": .string("Fixture"), "version": .string("1.0")]),
            messages: ["hello": .init(message: "Hello $who$, $$5", placeholders: ["WHO": .init(content: "$1")])], uiLocale: "en-US")
        context.evaluateScript(WebKitBridgeScript.bootstrap(config))
        return context
    }

    private func documentId(_ c: JSContext) -> String { c.evaluateScript("__craBridgePage.documentId").toString() }

    /// The bootstrap says hello at document start, and its sendMessage posts `send` and resolves with the reply.
    @Test func theBootstrapSendsAndResolvesWithTheReply() {
        let c = pageWorld()
        #expect(c.evaluateScript("posted[0].kind + ' ' + posted[0].event").toString() == "event hello")
        #expect(documentId(c).range(of: "^[0-9A-F]{32}$", options: .regularExpression) != nil)
        c.evaluateScript("var got; chrome.runtime.sendMessage({ kind: 'ping' }).then(function (r) { got = r; });")
        #expect(c.evaluateScript("JSON.stringify(got)").toString() == #"{"echo":{"kind":"ping"}}"#)
        let last = c.evaluateScript("JSON.stringify(posted[posted.length - 1])").toString()!
        #expect(last == #"{"kind":"send","body":"{\"kind\":\"ping\"}","documentId":"\#(documentId(c))"}"#)
    }

    /// With listeners and no answer, the promise gets undefined and a callback gets Chrome's lastError (Chrome 159).
    @Test func noReplyIsUndefinedOrLastError() {
        let c = pageWorld()
        c.evaluateScript("""
        var p = 'pending', cb = 'pending';
        chrome.runtime.sendMessage({ silent: true }).then(function (r) { p = String(r); });
        chrome.runtime.sendMessage({ silent: true }, function (r) { cb = String(r) + ' / ' + chrome.runtime.lastError.message; });
        """)
        #expect(c.evaluateScript("p").toString() == "undefined")
        #expect(c.evaluateScript("cb").toString() == "undefined / The message port closed before a response was received.")
        #expect(c.evaluateScript("String(chrome.runtime.lastError)").toString() == "undefined", "lastError lasts only for the callback")
    }

    /// A delivery for another document is dropped and answered "dropped"; one for this document reaches its listener.
    @Test func theBootstrapDropsADeliveryForAnotherDocument() {
        let c = pageWorld()
        c.evaluateScript("var heard = []; chrome.runtime.onMessage.addListener(function (m, s, reply) { heard.push(m.n); reply({ ok: m.n }); });")
        let other = #"{"kind":"deliver","documentId":"0000","body":"{\"n\":1}","sender":"{}"}"#
        #expect(c.objectForKeyedSubscript("__craBridgeDeliver").call(withArguments: [other]).toString() == #"{"kind":"reply","none":"dropped"}"#)
        let mine = #"{"kind":"deliver","documentId":"\#(documentId(c))","body":"{\"n\":2}","sender":"{\"id\":\"\#(id)\"}"}"#
        c.setObject(mine, forKeyedSubscript: "delivery" as NSString)
        c.evaluateScript("var answer; __craBridgeDeliver(delivery).then(function (a) { answer = a; });")
        #expect(c.evaluateScript("JSON.stringify(heard)").toString() == "[2]")
        #expect(c.evaluateScript("answer").toString() == #"{"kind":"reply","body":"{\"ok\":2}"}"#)
    }

    /// runtime.id, getURL, getManifest and i18n are answered in the page, with no crossing.
    @Test func theBootstrapAnswersWithNoCrossing() {
        let c = pageWorld()
        let posts = c.evaluateScript("posted.length").toInt32()
        #expect(c.evaluateScript("chrome.runtime.id").toString() == id)
        #expect(c.evaluateScript("chrome.runtime.getURL('/inline/x.css')").toString() == "chrome-extension://\(id)/inline/x.css")
        #expect(c.evaluateScript("chrome.runtime.getManifest().name").toString() == "Fixture")
        #expect(c.evaluateScript("chrome.i18n.getMessage('Hello', ['Toni'])").toString() == "Hello Toni, $5")
        #expect(c.evaluateScript("chrome.i18n.getMessage('@@ui_locale') + ' ' + chrome.i18n.getUILanguage()").toString() == "en_US en-US")
        #expect(c.evaluateScript("chrome.i18n.getMessage('missing')").toString() == "")
        #expect(c.evaluateScript("browser === chrome").toBool())
        #expect(c.evaluateScript("posted.length").toInt32() == posts)
    }

    /// Storage calls and ports post their kinds; pagehide closes the open ports.
    @Test func theBootstrapPostsStorageAndPorts() {
        let c = pageWorld()
        c.evaluateScript("chrome.storage.local.get(['a']); var port = chrome.runtime.connect({ name: 'p' }); port.postMessage({ x: 1 });")
        let kinds = c.evaluateScript("posted.slice(1).map(function (e) { return e.kind + (e.area ? ':' + e.area + '.' + e.op + ' ' + e.body : '') + (e.name ? ' ' + e.name : ''); }).join(' | ')").toString()
        #expect(kinds == #"storage:local.get [["a"]] | connect p | port-post"#)
        c.evaluateScript("listeners.pagehide({ isTrusted: true });")
        #expect(c.evaluateScript("posted.slice(-2).map(function (e) { return e.kind + ' ' + (e.event || ''); }).join(' | ')").toString() == "port-close  | event pagehide")
    }

    /// The bootstrap's listeners take the browser's own events only: an event that the page dispatches at the window,
    /// which this world's listeners also see, posts nothing, and a synthetic DOMContentLoaded does not use up the real one.
    @Test func theBootstrapIgnoresThePagesOwnEvents() {
        let c = pageWorld()
        c.evaluateScript("var port = chrome.runtime.connect({ name: 'p' });")
        let before = c.evaluateScript("posted.length").toInt32()
        c.evaluateScript("""
        listeners.securitypolicyviolation({ isTrusted: false, effectiveDirective: 'style-src' });
        listeners.pagehide({ isTrusted: false });
        listeners.DOMContentLoaded({ isTrusted: false });
        """)
        #expect(c.evaluateScript("posted.length").toInt32() == before, "a synthetic event posts nothing")
        c.evaluateScript("port.postMessage(1);")
        #expect(c.evaluateScript("posted[posted.length - 1].kind").toString() == "port-post", "the port stays open")
        c.evaluateScript("""
        listeners.securitypolicyviolation({ isTrusted: true, effectiveDirective: 'style-src' });
        listeners.DOMContentLoaded({ isTrusted: true });
        """)
        #expect(c.evaluateScript("posted.slice(-2).map(function (e) { return e.event + ' ' + (e.name || ''); }).join(' | ')").toString()
            == "csp style-src | dom-loaded ")
        #expect(c.evaluateScript("typeof listeners.DOMContentLoaded").toString() == "undefined", "the real one is taken once")
        let count = c.evaluateScript("posted.length").toInt32()
        c.evaluateScript("listeners.pageshow({ isTrusted: false, persisted: true }); listeners.pageshow({ isTrusted: true, persisted: false });")
        #expect(c.evaluateScript("posted.length").toInt32() == count, "a first load's pageshow, or the page's own, posts nothing")
        c.evaluateScript("listeners.pageshow({ isTrusted: true, persisted: true });")
        #expect(c.evaluateScript("posted[posted.length - 1].event").toString() == "pageshow", "back from the back-forward cache")
    }

    // MARK: - The shim

    /// A worker with Chrome's events: `dispatch` returns `{ results }`, the listeners' return values, as Chrome 159 does.
    private func worker() -> JSContext {
        let context = JSContext()!
        context.evaluateScript("""
        var posts = [], toOriginal = [];
        var __craBridge = function (t) { posts.push(JSON.parse(t)); };
        function ev() { var ls = []; return { addListener: function (f) { ls.push(f); }, hasListeners: function () { return ls.length > 0; },
          dispatch: function () { var a = arguments; return { results: ls.map(function (f) { return f.apply(null, a); }) }; } }; }
        var heard = {};
        var chrome = {
          runtime: { id: 'x', onMessage: ev(), onConnect: ev() },
          tabs: { sendMessage: function (id) { toOriginal.push(id); return Promise.resolve('original'); },
                  query: function () { return Promise.resolve([{ id: 1391656222 }]); },
                  onCreated: ev(), onUpdated: ev(), onActivated: ev(), onRemoved: ev() },
          windows: { getAll: function () { return Promise.resolve([{ id: 1391656221 }]); }, onFocusChanged: ev() },
          webNavigation: { onBeforeNavigate: ev(), onCommitted: ev(), onDOMContentLoaded: ev() },
          scripting: {}, storage: { local: {}, onChanged: ev() },
        };
        """)
        let installed = context.evaluateScript(WebKitBridgeScript.worker)
        #expect(installed?.objectForKeyedSubscript("installed").toBool() == true)
        context.evaluateScript("__craShim.addFakes([2147483647, 2147483646]);")
        return context
    }

    private func deliver(_ c: JSContext, id: Int, _ message: String) -> String {
        c.evaluateScript("__craShim.deliver({ id: \(id), body: JSON.stringify(\(message)), sender: { tab: { id: 2147483646 } } })").toString()
    }

    private func reply(_ c: JSContext, _ id: Int) -> String? {
        c.evaluateScript("JSON.stringify(posts.filter(function (p) { return p.kind === 'reply' && p.id === \(id); }))").toString()
    }

    /// tabs.sendMessage on a fake tab goes to the app through the binding; on a real tab, to Chrome's own.
    @Test func theShimSendsFakeTabCallsToTheApp() {
        let c = worker()
        c.evaluateScript("chrome.tabs.sendMessage(2147483646, { kind: 'fill' }, { frameId: 0 }); chrome.tabs.sendMessage(1391656222, { kind: 'x' });")
        #expect(c.evaluateScript("JSON.stringify(posts)").toString()
            == #"[{"kind":"call","id":1,"api":"tabs.sendMessage","tabId":2147483646,"body":"[2147483646,{\"kind\":\"fill\"},{\"frameId\":0}]"}]"#)
        #expect(c.evaluateScript("JSON.stringify(toOriginal)").toString() == "[1391656222]")
        c.evaluateScript("var got; chrome.tabs.sendMessage(2147483646, {}).then(function (r) { got = r; }); __craShim.resolve(2, JSON.stringify({ fromPage: 1 }));")
        #expect(c.evaluateScript("JSON.stringify(got)").toString() == #"{"fromPage":1}"#)
    }

    /// A listener's direct reply, a late sendResponse after `return true`, a Promise, two listeners, and none.
    @Test func theShimDeliversEveryKindOfReply() {
        let c = worker()
        c.evaluateScript("""
        var late;
        chrome.runtime.onMessage.addListener(function (m, s, reply) {
          if (m.k === 'direct') reply('direct ' + s.tab.id);
          if (m.k === 'late') { late = reply; return true; }
          if (m.k === 'promise') return Promise.resolve('promised');
          if (m.k === 'two') reply('first');
        });
        chrome.runtime.onMessage.addListener(function (m, s, reply) { if (m.k === 'two') { late = reply; return true; } });
        """)
        #expect(deliver(c, id: 1, "{ k: 'direct' }") == "replied")
        #expect(reply(c, 1) == #"[{"kind":"reply","id":1,"body":"\"direct 2147483646\""}]"#)
        #expect(deliver(c, id: 2, "{ k: 'late' }") == "waiting")
        #expect(reply(c, 2) == "[]")
        c.evaluateScript("late('later');")
        #expect(reply(c, 2) == #"[{"kind":"reply","id":2,"body":"\"later\""}]"#)
        #expect(deliver(c, id: 3, "{ k: 'promise' }") == "waiting")
        #expect(reply(c, 3) == #"[{"kind":"reply","id":3,"body":"\"promised\""}]"#)
        #expect(deliver(c, id: 4, "{ k: 'two' }") == "replied")
        c.evaluateScript("late('second');")
        #expect(reply(c, 4) == #"[{"kind":"reply","id":4,"body":"\"first\""}]"#, "the first answer wins, as in Chrome")
        #expect(deliver(c, id: 5, "{ k: 'nothing' }") == "no reply")
        #expect(reply(c, 5) == #"[{"kind":"reply","id":5,"none":"no reply"}]"#)
    }

    /// A body is an argument value: text that would end a script literal arrives as the same text.
    @Test func theShimTakesTheBodyAsAValue() {
        let c = worker()
        c.evaluateScript("chrome.runtime.onMessage.addListener(function (m, s, reply) { reply(m.text); });")
        let shim = c.objectForKeyedSubscript("__craShim")!
        let hostile = #""); throw 1; (""#
        let body = String(decoding: try! JSONEncoder().encode(["text": hostile]), as: UTF8.self)
        let status = shim.invokeMethod("deliver", withArguments: [["id": 9, "body": body, "sender": [String: Any]()]])
        #expect(status?.toString() == "replied")
        #expect(reply(c, 9) == #"[{"kind":"reply","id":9,"body":"\"\\\"); throw 1; (\\\"\""}]"#)
    }

    /// fire calls each event's dispatch with the arguments of its body.
    @Test func theShimFiresEachEventThroughDispatch() {
        let c = worker()
        for name in WebKitBridgeEvents.names {
            let (ns, ev) = (name.split(separator: ".")[0], name.split(separator: ".")[1])
            c.evaluateScript("chrome.\(ns).\(ev).addListener(function () { heard['\(name)'] = JSON.stringify([].slice.call(arguments)); });")
        }
        for name in WebKitBridgeEvents.names {
            #expect(c.evaluateScript("__craShim.fire('\(name)', '[2147483646, {\"a\": 1}]')").toString() == "fired")
            #expect(c.evaluateScript("heard['\(name)']").toString() == #"[2147483646,{"a":1}]"#)
        }
        #expect(c.evaluateScript("__craShim.fire('runtime.onMessage', '[]')").toString() == "unknown event")
    }

    /// tabs.query goes to Chromium first; while fake tabs exist, its answer goes to the app with the call.
    @Test func theShimAsksChromiumFirstForQueries() {
        let c = worker()
        c.evaluateScript("chrome.tabs.query({ active: true, currentWindow: true });")
        #expect(c.evaluateScript("JSON.stringify(posts)").toString()
            == #"[{"kind":"call","id":1,"api":"tabs.query","body":"[{\"active\":true,\"currentWindow\":true}]","chromium":"{\"value\":[{\"id\":1391656222}]}"}]"#)
    }

    // MARK: - The popup

    /// An extension popup page that opened over bridged page A, while B is in front: the shim and the fake ids go in
    /// before the popup's own code, so its first tabs.query goes to the app, which answers A (WebKitBridgeTabs.answer,
    /// `under`), and its tabs.sendMessage to A goes to the app too. Its iframes get no shim.
    @Test func aPopupsFirstQueryAnswersThePageItOpenedOver() throws {
        var tabs = WebKitBridgeTabs()
        let real: Set<Int> = [1391656222, 1391656221]
        let a = try tabs.open(url: "http://localhost/page.html?label=A", width: 1280, height: 800, realIds: real, now: 1)
        let b = try tabs.open(url: "http://localhost/page.html?label=B", width: 1280, height: 800, realIds: real, now: 1)
        tabs.front(b, now: 2)
        let c = JSContext()!
        c.evaluateScript("""
        var top = this, posts = [], toOriginal = [];
        var __craBridge = function (t) { posts.push(t); };
        function ev() { var ls = []; return { addListener: function (f) { ls.push(f); }, hasListeners: function () { return ls.length > 0; },
          dispatch: function () { return { results: [] }; } }; }
        var chrome = {
          runtime: { id: 'x', onMessage: ev(), onConnect: ev() },
          tabs: { query: function () { return Promise.resolve([{ id: 1391656222, active: true }]); },
                  sendMessage: function (id) { toOriginal.push(id); return Promise.resolve('original'); } },
          windows: { getAll: function () { return Promise.resolve([{ id: 1391656221 }]); } },
          storage: { local: {}, onChanged: ev() },
        };
        """)
        c.evaluateScript(WebKitBridgeScript.popup(fakes: tabs.given.sorted()))
        // The popup's own code, as the fixture's popup.js.
        c.evaluateScript("""
        var got;
        chrome.tabs.query({ active: true, currentWindow: true }).then(function (r) { got = r; chrome.tabs.sendMessage(r[0].id, { kind: 'popup-active' }); });
        """)
        let posted = { (i: Int) in c.evaluateScript("posts[\(i)]").toString().flatMap { try? WebKitBridgeMessage.decode($0, from: .worker).get() } }
        let query = try #require(posted(0))
        #expect(query.kind == .call && query.api == "tabs.query" && query.tabId == nil)
        let args = WebKitBridgeValue.parse(query.body)?.array ?? []
        let answer = tabs.answer(extensionId: id, api: "tabs.query", tabId: nil, args: args, chromium: WebKitBridgeValue.parse(query.chromium), under: a)
        guard case .value(let list) = answer else { Issue.record("no answer: \(answer)"); return }
        #expect(tabs.answer(extensionId: id, api: "tabs.query", tabId: nil, args: args, chromium: WebKitBridgeValue.parse(query.chromium))
            == .value(.array([tabs.tab(b)!])), "the worker's answer: the page in front")
        _ = c.objectForKeyedSubscript("__craShim").invokeMethod("resolve", withArguments: [try #require(query.id), list.text])
        #expect(c.evaluateScript("got.map(function (t) { return t.id; }).join()").toString() == "\(a)")
        let send = try #require(posted(1))
        #expect(send.kind == .call && send.api == "tabs.sendMessage" && send.tabId == a)
        #expect(c.evaluateScript("toOriginal.length").toInt32() == 0)
        // An iframe of the popup: no shim, so no second set of wrappers that the app could not answer.
        let frame = JSContext()!
        frame.evaluateScript("var top = {}; var __craBridge = function () {}; var chrome = { runtime: { onMessage: {} }, tabs: {} };")
        frame.evaluateScript(WebKitBridgeScript.popup(fakes: [a]))
        #expect(frame.evaluateScript("typeof __craShim").toString() == "undefined")
    }

    /// With CRA_BRIDGE_EXPORT=<folder>, writes the shim to <folder>/worker.js and the popup's to <folder>/popup.js (with
    /// the fake window and the first fake tab), for the probe that runs them in Chrome.
    @Test func exportsTheShimWhenAsked() throws {
        guard let folder = ProcessInfo.processInfo.environment["CRA_BRIDGE_EXPORT"], !folder.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try (WebKitBridgeScript.worker + "\n").write(toFile: (folder as NSString).appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        try WebKitBridgeScript.popup(fakes: [2147483646, 2147483647])
            .write(toFile: (folder as NSString).appendingPathComponent("popup.js"), atomically: true, encoding: .utf8)
    }
}
