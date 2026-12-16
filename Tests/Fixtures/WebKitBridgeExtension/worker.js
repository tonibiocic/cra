// The worker of the WebKit bridge fixture. It runs in Chromium; the bridge hands it the messages of the content script
// on a WebKit page, with a fake tab as the sender's tab. Its answers name that tab, so the scenario can tell it apart
// from a Chromium tab.
const heard = {};
const count = (tabId, name) => {
  if (typeof tabId !== 'number') return;
  heard[tabId] = heard[tabId] || {};
  heard[tabId][name] = (heard[tabId][name] || 0) + 1;
};
chrome.tabs.onCreated.addListener((tab) => count(tab.id, 'created'));
chrome.tabs.onUpdated.addListener((tabId, info) => { if (info.status === 'complete') count(tabId, 'complete'); });
chrome.tabs.onActivated.addListener((info) => count(info.tabId, 'activated'));
chrome.webNavigation.onCommitted.addListener((d) => { if (d.frameId === 0) count(d.tabId, 'committed'); });
chrome.webNavigation.onDOMContentLoaded.addListener((d) => { if (d.frameId === 0) count(d.tabId, 'domLoaded'); });

// Listener 1 of 2.
chrome.runtime.onMessage.addListener((m, sender, sendResponse) => {
  const tab = sender.tab ? sender.tab.id : undefined;
  switch (m && m.kind) {
    case 'tab':
      sendResponse({ tab });
      return;
    case 'secret':
      sendResponse({ ok: m.text.length });
      return;
    case 'storage':
      chrome.storage.local.set({ fromWorker: 'w1' })
        .then(() => chrome.storage.local.get(['fromPage', 'fromWorker']))
        .then((v) => sendResponse(v), (e) => sendResponse({ error: String(e) }));
      return true;
    case 'back':
      chrome.tabs.sendMessage(tab, { kind: 'from-worker' }, { frameId: sender.frameId })
        .then((r) => sendResponse({ back: r }), (e) => sendResponse({ error: String(e) }));
      return true;
    case 'frames':
      chrome.webNavigation.getAllFrames({ tabId: tab })
        .then((frames) => sendResponse({ frames: frames.length }), (e) => sendResponse({ error: String(e) }));
      return true;
    case 'promise':
      return new Promise((resolve) => setTimeout(() => resolve({ promise: 'ok' }), 20));
    case 'two':
      sendResponse({ two: 'first' });
      return;
    case 'events':
      sendResponse({ events: heard[tab] || {} });
      return;
    case 'late':
      // The answer comes 3 s later, to the document that asked (documentId), as a message of its own.
      setTimeout(() => {
        chrome.tabs.sendMessage(tab, { kind: 'late-reply' }, { documentId: sender.documentId }).catch(() => {});
        sendResponse({ late: true });
      }, 3000);
      return true;
    default:
      return;
  }
});

// Listener 2 of 2: answers 'two' late, after listener 1 has answered. Chrome keeps the first answer.
chrome.runtime.onMessage.addListener((m, sender, sendResponse) => {
  if (!m || m.kind !== 'two') return;
  setTimeout(() => sendResponse({ two: 'second' }), 50);
  return true;
});

// A port from a content script echoes each message.
chrome.runtime.onConnect.addListener((port) => {
  port.onMessage.addListener((m) => port.postMessage({ echo: m }));
});
