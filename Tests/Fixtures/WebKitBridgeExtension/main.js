// The fixture's MAIN-world script: it runs in the page's own world, which must not see the bridge's handler.
if (window === window.top && new URLSearchParams(location.search).get('n') === 'wb-world') {
  const seen = !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craBridge);
  fetch(`${location.origin}/page.html?n=bridge-page-world-${seen ? 'seen' : 'none'}-main-world`);
}
