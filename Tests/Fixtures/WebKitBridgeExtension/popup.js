// The popup asks for the active tab of its window, as 1Password's does, and tells that tab's content script, which
// reports page.html?n=bridge-popup-active-<the page's label>.
chrome.tabs.query({ active: true, currentWindow: true }).then(([tab]) => {
  if (tab) chrome.tabs.sendMessage(tab.id, { kind: 'popup-active' }).catch(() => {});
});
