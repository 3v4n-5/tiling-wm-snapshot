// tiling-wm's hand inside Chrome. The WM works out where a new window will tile and
// sends that frame here through the native host (Sources/twm-chrome-host). Creating
// the window at an explicit frame and state skips Chrome's own placement, which
// copies the last-used window — its display and its fullscreen state — and so put
// every new window in a fullscreen space on another display (2026-09-26).
//
// An open native port keeps this service worker alive, so a request is answered at
// once. If the port drops, the next Chrome event reconnects it.

const HOST = "local.tiling_wm";
let port = null;

function connect() {
  if (port) return;
  port = chrome.runtime.connectNative(HOST);
  port.onMessage.addListener(async (m) => {
    if (m.op !== "newWindow") return;
    try {
      const w = await chrome.windows.create({
        left: m.left, top: m.top, width: m.width, height: m.height,
        state: "normal", focused: true,
      });
      port.postMessage({ ok: true, id: w.id });
    } catch (e) {
      port.postMessage({ ok: false, error: String(e) });
    }
  });
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    port = null;
  });
}

chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.windows.onFocusChanged.addListener(connect);
connect();
