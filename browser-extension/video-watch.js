// Zero-MutationObserver capture-phase media stall monitor.
// Tracks problems per <video>/<audio> element so a healthy ad/preview never wipes out a stuck main video.
(() => {
  const STALL_SEC = 5;
  const waitingSince = new Map(); // HTMLMediaElement -> timestamp
  let activeReported = false;
  let ticker = null;

  function hostOf(el) {
    try { return new URL(el.currentSrc || el.src || location.href).hostname.toLowerCase(); }
    catch { return location.hostname.toLowerCase(); }
  }

  function evaluate() {
    const now = Date.now();
    let worst = null;
    for (const [el, since] of waitingSince) {
      if (!el.isConnected || el.paused || el.ended || el.readyState >= 3) {
        waitingSince.delete(el);
        continue;
      }
      const sec = Math.floor((now - since) / 1000);
      if (sec >= STALL_SEC && (!worst || sec > worst.seconds)) {
        worst = { srcHost: hostOf(el), state: el.error ? "error" : "stalled", seconds: sec };
      }
    }

    if (worst) {
      activeReported = true;
      chrome.runtime.sendMessage({ type: "video.problem", active: true, ...worst }).catch(() => {});
    } else if (activeReported) {
      activeReported = false;
      chrome.runtime.sendMessage({ type: "video.problem", active: false }).catch(() => {});
    }

    if (waitingSince.size === 0 && ticker) {
      clearInterval(ticker);
      ticker = null;
    }
  }

  function markWaiting(e) {
    const el = e.composedPath?.()[0] || e.target;
    if (!(el instanceof HTMLMediaElement) || el.paused || el.ended) return;
    if (!waitingSince.has(el)) waitingSince.set(el, Date.now());
    if (!ticker) ticker = setInterval(evaluate, 1500);
  }

  function markHealthy(e) {
    const el = e.composedPath?.()[0] || e.target;
    if (!(el instanceof HTMLMediaElement)) return;
    if (waitingSince.delete(el)) evaluate();
  }

  for (const ev of ["waiting", "stalled", "error"]) {
    window.addEventListener(ev, markWaiting, true);
  }
  for (const ev of ["playing", "canplay", "canplaythrough", "pause", "ended", "emptied"]) {
    window.addEventListener(ev, markHealthy, true);
  }
})();
