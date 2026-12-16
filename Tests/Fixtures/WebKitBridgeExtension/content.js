// The content script of the WebKit bridge fixture, in its isolated world, in every frame of a localhost or 127.0.0.1
// page. Each result is a fetch of page.html?n=bridge-<what> from the server that serves the page. The page's own n
// names its part: wb-main runs the checks, wb-old and wb-late-sub the old-document check, wb-popup the popup check.
const role = (new URLSearchParams(location.search).get('n') || '').replace(/^wb-/, '');
const report = (what) => fetch(`${location.origin}/page.html?n=bridge-${what}`);
const send = (m) => chrome.runtime.sendMessage(m);
const isFake = (id) => typeof id === 'number' && id > 2146483647;

chrome.runtime.onMessage.addListener((m, sender, sendResponse) => {
  if (!m) return;
  if (m.kind === 'from-worker') { sendResponse({ fromPage: 'ok' }); return; }
  if (m.kind === 'late-reply') { report(role === 'main' || role === 'old' ? 'late-main-ok' : 'late-reply'); return; }
  if (m.kind === 'popup-active') { report(`popup-active-${new URLSearchParams(location.search).get('label') || 'none'}`); return; }
});

const sub = (n, host) => new Promise((resolve) => {
  const f = document.createElement('iframe');
  f.src = `${location.protocol}//${host}:${location.port}/page.html?n=${n}`;
  f.onload = () => setTimeout(() => resolve(f), 500);
  document.body.appendChild(f);
});

async function main() {
  const { tab } = await send({ kind: 'tab' });
  document.documentElement.dataset.bridgeTab = String(tab);
  report(`reply-tab-${tab}`);
  const port = chrome.runtime.connect({ name: 'echo' });
  port.onMessage.addListener((m) => { if (m && m.echo && m.echo.n === 1) report('port-echo'); });
  port.postMessage({ n: 1 });
  await chrome.storage.local.set({ fromPage: 'p1' });
  const stored = await send({ kind: 'storage' });
  const back = await chrome.storage.local.get('fromWorker');
  if (stored.fromPage === 'p1' && stored.fromWorker === 'w1' && back.fromWorker === 'w1') report('storage-ok');
  const r = await send({ kind: 'back' });
  if (r.back && r.back.fromPage === 'ok') report('tabs-send-ok');
  await sub('wb-sub', '127.0.0.1');
  const { frames } = await send({ kind: 'frames' });
  report(`frames-${frames}`);
  if ((await send({ kind: 'promise' })).promise === 'ok') report('promise-ok');
  if ((await send({ kind: 'two' })).two === 'first') report('two-listeners-ok');
  await send({ kind: 'secret', text: 'bridge-secret-7f3a' });
  // tabs.onUpdated "complete" comes when the main frame has finished loading.
  if (document.readyState !== 'complete') await new Promise((resolve) => addEventListener('load', resolve, { once: true }));
  await new Promise((resolve) => setTimeout(resolve, 500));
  const { events } = await send({ kind: 'events' });
  const want = ['created', 'complete', 'activated', 'committed', 'domLoaded'];
  report(want.every((k) => events[k] >= 1) ? 'events-ok' : `events-missing-${want.filter((k) => !(events[k] >= 1)).join('-')}`);
}

async function oldDocument() {
  // The main frame asks too, and keeps its document: its late answer arrives (late-main-ok).
  send({ kind: 'late' });
  const f = await sub('wb-late-sub', '127.0.0.1');
  // The subframe asked; before its answer (3 s), it moves to another document.
  f.src = `${location.protocol}//localhost:${location.port}/page.html?n=wb-moved`;
}

async function popup() {
  const { tab } = await send({ kind: 'tab' });
  let opener;
  try { opener = Number(window.opener.document.documentElement.dataset.bridgeTab); } catch (e) { opener = undefined; }
  report(isFake(tab) && isFake(opener) && tab !== opener ? 'popup-other-tab' : 'popup-same-or-no-tab');
}

if (window === window.top) {
  if (role === 'main') main().catch((e) => report(`failed-${encodeURIComponent(String(e && e.message || e)).slice(0, 80)}`));
  if (role === 'old') oldDocument();
  if (role === 'popup') popup().catch(() => report('popup-failed'));
} else if (role === 'late-sub') {
  send({ kind: 'late' }).then(() => report('late-reply'));
}
