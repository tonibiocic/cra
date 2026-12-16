import Foundation

/// The WebKit bridge's two scripts (a spike), as text: `page`, the bootstrap that a bridged WebKit page runs first in
/// each frame of an extension's world, and `worker`, the shim the app puts into the extension's Chromium worker once,
/// through the DevTools pipe. Neither holds page data. Data crosses as argument values, each body as JSON text.
public enum WebKitBridgeScript {
    /// The extension's own data that the bootstrap answers from, with no crossing: `runtime.id`, `getURL`,
    /// `getManifest`, `i18n.getMessage` and `getUILanguage`.
    public struct Config: Codable, Equatable, Sendable {
        public var id: String
        public var manifest: WebKitBridgeValue
        /// WebKitBridgeLocale.merge of the chain's files.
        public var messages: [String: WebKitBridgeLocale.Message]
        /// "en_US", for `@@ui_locale`.
        public var uiLocale: String
        /// "en-US", for `getUILanguage()`.
        public var uiLanguage: String

        public init(id: String, manifest: WebKitBridgeValue, messages: [String: WebKitBridgeLocale.Message], uiLocale: String) {
            self.id = id
            self.manifest = manifest
            self.messages = messages
            self.uiLocale = WebKitBridgeLocale.uiLocaleMessage(uiLocale)
            self.uiLanguage = WebKitBridgeLocale.uiLanguage(uiLocale)
        }
    }

    /// The bootstrap of one extension's world: `page` called with its config. The user script that runs first, at
    /// document start, in every frame where a script of the extension may run.
    public static func bootstrap(_ config: Config) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(config)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return "(" + page + ")(" + json + ");"
    }

    /// The bootstrap, a function of its config. Its way in for the app is `__craBridgeDeliver(<JSON text>)` through
    /// `callAsyncJavaScript` in the same world; it answers a reply envelope, and `none: "dropped"` for a delivery that
    /// names another document.
    public static let page = #"""
    // The bridge's bootstrap: the first user script of an extension's world "cra-bridge-<id>" in each frame of a WebKit
    // page. It gives the extension's content scripts the part of `chrome` they may use, and talks to the app through the
    // handler `craBridge`, which only this world sees. `config` is the extension's own data (its id, manifest and messages),
    // never the page's. Every crossing is one JSON text; a message stays JSON text until the other side parses it.
    (config) => {
      const g = globalThis;
      if (g.__craBridgePage) return;
      const handler = g.webkit && g.webkit.messageHandlers && g.webkit.messageHandlers.craBridge;
      if (!handler) return;
      const NO_RECEIVER = 'Could not establish connection. Receiving end does not exist.';
      const CLOSED = 'The message port closed before a response was received.';
      const hex = () => {
        const b = new Uint8Array(16);
        if (g.crypto && g.crypto.getRandomValues) g.crypto.getRandomValues(b);
        else for (let i = 0; i < 16; i++) b[i] = Math.floor(Math.random() * 256);
        return Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('').toUpperCase();
      };
      const documentId = hex();
      const text = (v) => (v === undefined ? undefined : JSON.stringify(v));
      const parse = (t) => (t === undefined || t === null ? undefined : JSON.parse(t));
      const message = (e) => String((e && e.message) || e);
      const report = (e) => { Promise.reject(e); };
      const isThenable = (v) => v !== null && (typeof v === 'object' || typeof v === 'function') && typeof v.then === 'function';
      // One crossing to the app; its answer is a reply envelope: {body}, {error} or {none}.
      const post = (env) => Promise.resolve(handler.postMessage(JSON.stringify({ ...env, documentId })))
        .then((r) => (typeof r === 'string' ? JSON.parse(r) : (r || {})), (e) => ({ error: message(e) }));

      const event = () => {
        const ls = new Set();
        return {
          addListener: (f) => { ls.add(f); }, removeListener: (f) => { ls.delete(f); },
          hasListener: (f) => ls.has(f), hasListeners: () => ls.size > 0,
          dispatch: (...a) => [...ls].map((f) => { try { return f(...a); } catch (e) { report(e); return undefined; } }),
        };
      };

      // A callback sees runtime.lastError for its own length, as in Chrome.
      let lastError;
      const withLastError = (error, f) => {
        lastError = { message: error };
        try { f(); } finally { lastError = undefined; }
      };
      // Chrome 159: with listeners and no answer, the promise gets undefined and a callback gets CLOSED.
      const settle = (p, cb) => {
        const value = (r) => (r.body !== undefined ? parse(r.body) : undefined);
        const failure = (r) => r.error || (r.none === 'no listener' ? NO_RECEIVER : undefined);
        if (!cb) return p.then((r) => { const f = failure(r); if (f) throw new Error(f); return value(r); });
        p.then((r) => {
          const f = failure(r) || (r.none === 'no reply' ? CLOSED : undefined);
          if (f) withLastError(f, () => cb(undefined)); else cb(value(r));
        });
        return undefined;
      };

      const ports = new Map();
      let seq = 0;
      const makePort = (id, name, sender) => {
        const port = {
          name, sender, onMessage: event(), onDisconnect: event(),
          postMessage(m) {
            if (!ports.has(id)) throw new Error('Attempting to use a disconnected port object');
            post({ kind: 'port-post', port: id, body: text(m) });
          },
          disconnect() { if (ports.delete(id)) post({ kind: 'port-close', port: id }); },
        };
        ports.set(id, port);
        return port;
      };
      const closePort = (id, error) => {
        const p = ports.get(id);
        if (!p) return;
        ports.delete(id);
        if (error) withLastError(error, () => p.onDisconnect.dispatch(p)); else p.onDisconnect.dispatch(p);
      };

      const runtime = {
        id: config.id,
        getURL: (path) => `chrome-extension://${config.id}/${String(path).replace(/^\/+/, '')}`,
        getManifest: () => JSON.parse(JSON.stringify(config.manifest)),
        get lastError() { return lastError; },
        onMessage: event(),
        onConnect: event(),
        sendMessage(...all) {
          const cb = typeof all[all.length - 1] === 'function' ? all.pop() : null;
          let target = config.id;
          let msg;
          if (all.length === 1) [msg] = all;
          else if (all.length === 2) { if (typeof all[0] === 'string' || all[0] == null) [target, msg] = all; else [msg] = all; }
          else [target, msg] = all;
          if (target == null) target = config.id;
          const p = target === config.id ? post({ kind: 'send', body: text(msg) }) : Promise.resolve({ error: NO_RECEIVER });
          return settle(p, cb);
        },
        connect(...a) {
          if (typeof a[0] === 'string' || a[0] == null) a.shift();
          const info = a[0] && typeof a[0] === 'object' ? a[0] : {};
          const id = `${documentId}-${++seq}`;
          const port = makePort(id, typeof info.name === 'string' ? info.name : '', undefined);
          post({ kind: 'connect', port: id, name: port.name }).then((r) => {
            const f = r.error || (r.none === 'no listener' ? NO_RECEIVER : undefined);
            if (f) closePort(id, f);
          });
          return port;
        },
      };

      const areas = {};
      const storageCall = (area, op, all) => {
        const cb = typeof all[all.length - 1] === 'function' ? all.pop() : null;
        return settle(post({ kind: 'storage', area, op, body: text(all) }), cb);
      };
      for (const area of ['local', 'sync', 'session']) {
        areas[area] = { onChanged: event() };
        for (const op of ['get', 'set', 'remove', 'clear']) areas[area][op] = (...all) => storageCall(area, op, all);
      }
      const storage = { ...areas, onChanged: event() };

      const rtl = ['ar', 'fa', 'he', 'ur', 'ps', 'sd', 'ug', 'yi', 'dv', 'ckb'];
      const bidi = rtl.includes(String(config.uiLocale).split(/[_-]/)[0]) ? 'rtl' : 'ltr';
      const predefined = {
        '@@extension_id': config.id,
        '@@ui_locale': config.uiLocale,
        '@@bidi_dir': bidi,
        '@@bidi_reversed_dir': bidi === 'rtl' ? 'ltr' : 'rtl',
        '@@bidi_start_edge': bidi === 'rtl' ? 'right' : 'left',
        '@@bidi_end_edge': bidi === 'rtl' ? 'left' : 'right',
      };
      const i18n = {
        getUILanguage: () => config.uiLanguage,
        getMessage(name, substitutions) {
          const key = String(name).toLowerCase();
          if (key in predefined) return predefined[key];
          const m = (config.messages || {})[key];
          if (!m || typeof m.message !== 'string') return '';
          const subs = substitutions === undefined ? [] : (Array.isArray(substitutions) ? substitutions : [substitutions]).map(String);
          const holders = m.placeholders || {};
          const holder = (n) => { const k = Object.keys(holders).find((x) => x.toLowerCase() === n.toLowerCase()); return k ? holders[k] : null; };
          return m.message
            .replace(/\$([A-Za-z0-9_@]+)\$/g, (all, n) => { const h = holder(n); return h && typeof h.content === 'string' ? h.content : all; })
            .replace(/\$(\$|[1-9])/g, (all, d) => (d === '$' ? '$' : (subs[Number(d) - 1] ?? '')));
        },
      };

      // A one-time message from the worker. The answer goes back as the value of the app's callAsyncJavaScript.
      const deliver = (d) => new Promise((resolve) => {
        let done = false;
        const fin = (o) => { if (!done) { done = true; resolve(JSON.stringify({ kind: 'reply', ...o })); } };
        const results = runtime.onMessage.dispatch(parse(d.body), parse(d.sender), (v) => fin({ body: text(v) }));
        if (done) return;
        const promises = results.filter(isThenable);
        for (const p of promises) p.then((v) => fin({ body: text(v) }), (e) => fin({ error: message(e) }));
        if (promises.length || results.includes(true)) return;
        fin({ none: runtime.onMessage.hasListeners() ? 'no reply' : 'no listener' });
      });
      const answer = (o) => JSON.stringify({ kind: 'reply', ...o });

      // The app's way in, through callAsyncJavaScript in this world. A delivery for another document is dropped: a late
      // reply never reaches a frame that has moved on.
      Object.defineProperty(g, '__craBridgeDeliver', {
        value: (t) => {
          const d = JSON.parse(t);
          if (d.documentId !== documentId) return answer({ none: 'dropped' });
          switch (d.kind) {
            case 'deliver': return deliver(d);
            case 'connect': {
              const p = makePort(d.port, typeof d.name === 'string' ? d.name : '', parse(d.sender));
              runtime.onConnect.dispatch(p);
              return answer(runtime.onConnect.hasListeners() ? {} : { none: 'no listener' });
            }
            case 'port-post': {
              const p = ports.get(d.port);
              if (!p) return answer({ none: 'no port' });
              p.onMessage.dispatch(parse(d.body), p);
              return answer({});
            }
            case 'port-close': closePort(d.port, d.error); return answer({});
            case 'event': {
              if (d.event === 'storage.onChanged') {
                const [changes, area] = parse(d.body) || [];
                storage.onChanged.dispatch(changes, area);
                if (areas[area]) areas[area].onChanged.dispatch(changes);
              }
              return answer({});
            }
            default: return answer({ error: `unknown delivery ${d.kind}` });
          }
        },
      });

      const api = { runtime, storage, i18n };
      g.chrome = api;
      if (typeof g.browser === 'undefined') g.browser = api;
      g.__craBridgePage = { documentId };

      post({ kind: 'event', event: 'hello' });
      // Only the browser's own events count. This world's listeners also see an event that the page dispatches at the
      // window, so without the check a page could fill the log or close the extension's ports.
      const loaded = (e) => {
        if (!e.isTrusted) return;
        g.removeEventListener('DOMContentLoaded', loaded);
        post({ kind: 'event', event: 'dom-loaded' });
      };
      g.addEventListener('DOMContentLoaded', loaded);
      g.addEventListener('securitypolicyviolation', (e) => {
        if (!e.isTrusted) return;
        post({ kind: 'event', event: 'csp', name: String(e.effectiveDirective || e.violatedDirective || '') });
      });
      g.addEventListener('pagehide', (e) => {
        if (!e.isTrusted) return;
        for (const id of [...ports.keys()]) { ports.delete(id); post({ kind: 'port-close', port: id }); }
        post({ kind: 'event', event: 'pagehide' });
      });
      g.addEventListener('pageshow', (e) => {
        if (e.isTrusted && e.persisted) post({ kind: 'event', event: 'pageshow' });
      });
    }
    """#

    /// The shim for an extension's popup page that opened over a bridged page, for Page.addScriptToEvaluateOnNewDocument
    /// after Runtime.addBinding("__craBridge"): `worker` in the popup's top frame, then the fake ids given out so far.
    /// So the popup's own code, which asks for its active tab as it loads, already finds the wrappers and the fake ids.
    /// `fakes` are the bridge's own numbers, never page data. The app then calls the popup's `__craShim` as the worker's.
    public static func popup(fakes: [Int]) -> String {
        let ids = "[" + fakes.map(String.init).joined(separator: ",") + "]"
        return "if (globalThis.top === globalThis) {\n" + worker + ";\nif (globalThis.__craShim) globalThis.__craShim.addFakes(\(ids));\n}\n"
    }

    /// The worker shim. Run once with Runtime.evaluate after Runtime.addBinding("__craBridge"); it answers
    /// `{installed, version, wrapped}`. The app then calls `globalThis.__craShim` with Runtime.callFunctionOn: `realIds()`,
    /// `addFakes(ids)`, `deliver({id, body, sender})`, `connect({port, name, sender})`, `portPost({port, body})`,
    /// `portClose({port})`, `storage({id, area, op, body})`, `fire(name, body)`, `resolve(id, body)` and
    /// `reject(id, error)`. What it sends back through the binding is a WebKitBridgeMessage.Envelope as JSON text.
    public static let worker = #"""
    // The bridge's worker shim. The app puts it into an extension's service worker once, through the DevTools pipe
    // (Runtime.evaluate), after Runtime.addBinding("__craBridge"). It holds no page data: messages, events and answers come
    // in as arguments of Runtime.callFunctionOn on globalThis.__craShim, each body as JSON text, and go out through the
    // binding as one JSON text each.
    (() => {
      const g = globalThis;
      if (g.__craShim) return { already: true, version: g.__craShim.version };
      if (typeof g.chrome === 'undefined' || !g.chrome.runtime || !g.chrome.runtime.onMessage) return { failed: 'no chrome yet' };
      const native = g.chrome;
      const post = (o) => g.__craBridge(JSON.stringify(o));
      const fakes = new Set();
      const pending = new Map();
      const ports = new Map();
      const originals = {};
      let seq = 0;
      const parse = (body) => (body === undefined || body === null ? undefined : JSON.parse(body));
      const text = (v) => { try { return JSON.stringify(v); } catch (e) { return undefined; } };
      const message = (e) => String((e && e.message) || e);
      const isFake = (v) => typeof v === 'number' && fakes.has(v);
      const isThenable = (v) => v !== null && (typeof v === 'object' || typeof v === 'function') && typeof v.then === 'function';
      const report = (e) => { Promise.reject(e); };

      // The fake tab or window id in the first two arguments: a number, an array, or tabId, windowId, tabIds, target.tabId.
      const findFake = (args) => {
        for (const a of args.slice(0, 2)) {
          if (isFake(a)) return a;
          if (Array.isArray(a) && a.some(isFake)) return a.find(isFake);
          if (a && typeof a === 'object') {
            for (const k of ['tabId', 'windowId', 'tabIds']) {
              const v = a[k];
              if (isFake(v)) return v;
              if (Array.isArray(v) && v.some(isFake)) return v.find(isFake);
            }
            if (a.target && isFake(a.target.tabId)) return a.target.tabId;
          }
        }
        return null;
      };
      // A function in an argument (scripting's func) goes to the app as its source text.
      const argsText = (args) => text(args.map((a) => (a && typeof a === 'object' && typeof a.func === 'function' ? { ...a, func: String(a.func) } : a)));

      const event = () => {
        const ls = new Set();
        return {
          addListener: (f) => { ls.add(f); }, removeListener: (f) => { ls.delete(f); },
          hasListener: (f) => ls.has(f), hasListeners: () => ls.size > 0,
          dispatch: (...a) => { for (const f of [...ls]) { try { f(...a); } catch (e) { report(e); } } },
        };
      };
      const makePort = (id, name, sender) => {
        const port = {
          name, sender, onMessage: event(), onDisconnect: event(),
          postMessage(m) {
            if (!ports.has(id)) throw new Error('Attempting to use a disconnected port object');
            post({ kind: 'port-post', port: id, body: text(m) });
          },
          disconnect() { if (ports.delete(id)) post({ kind: 'port-close', port: id }); },
        };
        ports.set(id, port);
        return port;
      };

      const call = (fields) => new Promise((resolve, reject) => {
        const id = ++seq;
        pending.set(id, { resolve, reject });
        post({ kind: 'call', id, ...fields });
      });
      // A callback gets runtime.lastError the way Chrome sets it, for the length of the callback.
      const settle = (promise, cb) => {
        if (typeof cb !== 'function') return promise;
        promise.then((v) => cb(v), (e) => {
          const before = Object.getOwnPropertyDescriptor(native.runtime, 'lastError');
          try {
            Object.defineProperty(native.runtime, 'lastError', { configurable: true, enumerable: true, get: () => ({ message: message(e) }) });
            cb();
          } finally {
            if (before) Object.defineProperty(native.runtime, 'lastError', before); else delete native.runtime.lastError;
          }
        });
        return undefined;
      };

      // Chromium answers these first; while fake tabs exist the app adds them, or puts the fake window in front.
      const chromiumFirst = new Set(['tabs.query', 'windows.getCurrent', 'windows.getLastFocused']);
      let wrapped = 0;
      for (const ns of ['tabs', 'scripting', 'webNavigation', 'windows']) {
        const obj = native[ns];
        if (!obj) continue;
        const names = new Set(Object.getOwnPropertyNames(obj));
        for (const k in obj) names.add(k);
        for (const name of names) {
          let orig;
          try { orig = obj[name]; } catch (e) { continue; }
          if (typeof orig !== 'function' || name === 'constructor') continue;
          const api = `${ns}.${name}`;
          originals[api] = orig;
          const w = function (...all) {
            const cb = typeof all[all.length - 1] === 'function' ? all[all.length - 1] : null;
            const args = cb ? all.slice(0, -1) : all;
            const fake = findFake(args);
            if (fake === null && chromiumFirst.has(api) && fakes.size) {
              const chromium = Promise.resolve().then(() => orig.apply(obj, args)).then((v) => ({ value: v }), (e) => ({ error: message(e) }));
              return settle(chromium.then((c) => call({ api, body: text(args), chromium: text(c) })), cb);
            }
            if (fake === null) return orig.apply(this, all);
            if (api === 'tabs.connect') {
              const info = (args[1] && typeof args[1] === 'object') ? args[1] : {};
              const id = 'w' + (++seq);
              const port = makePort(id, typeof info.name === 'string' ? info.name : '', undefined);
              post({ kind: 'connect', port: id, tabId: fake, name: port.name, body: text(info) });
              return port;
            }
            return settle(call({ api, tabId: fake, body: argsText(args) }), cb);
          };
          try { obj[name] = w; } catch (e) { continue; }
          if (obj[name] === w) wrapped++;
        }
      }

      const EVENTS = ['tabs.onCreated', 'tabs.onUpdated', 'tabs.onActivated', 'tabs.onRemoved', 'windows.onFocusChanged',
        'webNavigation.onBeforeNavigate', 'webNavigation.onCommitted', 'webNavigation.onDOMContentLoaded'];
      if (native.storage && native.storage.onChanged) {
        native.storage.onChanged.addListener((changes, area) => {
          if (fakes.size) post({ kind: 'event', event: 'storage.onChanged', body: text([changes, area]) });
        });
      }

      g.__craShim = {
        version: 1,
        // Chromium's own tab and window ids now, so that the app picks fake ids that none of them uses.
        realIds: async () => {
          const tabs = await originals['tabs.query'].call(native.tabs, {});
          const windows = await originals['windows.getAll'].call(native.windows, {});
          return { tabs: tabs.map((t) => t.id), windows: windows.map((w) => w.id) };
        },
        addFakes: (ids) => { for (const id of ids) fakes.add(id); return fakes.size; },
        removeFakes: (ids) => { for (const id of ids) fakes.delete(id); return fakes.size; },
        // A one-time message from a page. The reply goes out through the binding as {kind: "reply", id, ...}.
        deliver: ({ id, body, sender }) => {
          let done = false;
          const reply = (o) => { if (!done) { done = true; post({ kind: 'reply', id, ...o }); } };
          let ret;
          try {
            ret = native.runtime.onMessage.dispatch(parse(body), sender, (v) => reply({ body: text(v) }));
          } catch (e) { reply({ error: message(e) }); return 'threw'; }
          if (done) return 'replied';
          const results = ret && Array.isArray(ret.results) ? ret.results : [];
          const promises = results.filter(isThenable);
          for (const p of promises) p.then((v) => reply({ body: text(v) }), (e) => reply({ error: message(e) }));
          if (promises.length || results.includes(true)) return 'waiting';
          const none = native.runtime.onMessage.hasListeners() ? 'no reply' : 'no listener';
          reply({ none });
          return none;
        },
        // A port from a page into runtime.onConnect.
        connect: ({ port, name, sender }) => {
          native.runtime.onConnect.dispatch(makePort(port, name || '', sender));
          return native.runtime.onConnect.hasListeners() ? 'connected' : 'no listener';
        },
        portPost: ({ port, body }) => { const p = ports.get(port); if (!p) return 'no port'; p.onMessage.dispatch(parse(body), p); return 'posted'; },
        portClose: ({ port }) => { const p = ports.get(port); if (!p) return 'no port'; ports.delete(port); p.onDisconnect.dispatch(p); return 'closed'; },
        // A content script's storage call; the app has checked the area and the operation.
        storage: ({ id, area, op, body }) => {
          const a = native.storage[area];
          Promise.resolve().then(() => a[op](...(parse(body) || [])))
            .then((v) => post({ kind: 'reply', id, body: text(v) }), (e) => post({ kind: 'reply', id, error: message(e) }));
          return 'started';
        },
        // One of the eight events, for a fake tab or the fake window.
        fire: (name, body) => {
          if (!EVENTS.includes(name)) return 'unknown event';
          const [ns, ev] = name.split('.');
          const target = native[ns] && native[ns][ev];
          if (!target || typeof target.dispatch !== 'function') return 'no dispatch';
          try { target.dispatch(...(parse(body) || [])); } catch (e) { return 'threw: ' + message(e); }
          return 'fired';
        },
        // The app's answer to a call on a fake id.
        resolve: (id, body) => { const p = pending.get(id); if (!p) return false; pending.delete(id); p.resolve(parse(body)); return true; },
        reject: (id, error) => { const p = pending.get(id); if (!p) return false; pending.delete(id); p.reject(new Error(error)); return true; },
      };
      return { installed: true, version: 1, wrapped };
    })()
    """#
}
