import { BUILD_ID } from "./build-id.mjs";
import { ObservationTracker, PROTOCOL_VERSION, iconState } from "./core.mjs";
import { renderIconImageData } from "./icon.mjs";
import { summarizePage } from "./request-summary.mjs";

const HOST_NAME = "com.lukou.browser";
const tracker = new ObservationTracker();
let enabled = true, online = false, routingMode = "rule", routeRevision = 0, routingTargets = [], reloadScheduled = false;
let nativePort = null, inFlight = null, lastSendAt = 0;
const routes = new Map(), videoProblems = new Map(), iconCache = new Map();
const timers = { flush: null, save: null, badge: null, notify: null };

chrome.webNavigation.onBeforeNavigate.addListener(d => { if (enabled) { tracker.beforeNavigate(d); scheduleAll(); } });
chrome.webNavigation.onCommitted.addListener(d => { if (enabled) { tracker.committed(d); clearVideos(d.tabId, d.frameId); scheduleAll(); } });
chrome.tabs.onUpdated.addListener((t, c) => { if (enabled && c.title) tracker.updateTitle(t, c.title); });
chrome.tabs.onRemoved.addListener(t => { tracker.closeTab(t); clearVideos(t); });

const filter = { urls: ["<all_urls>"] };
chrome.webRequest.onBeforeRequest.addListener(d => { if (enabled) { tracker.beforeRequest(d); scheduleAll(); } }, filter);
chrome.webRequest.onHeadersReceived.addListener(d => { if (enabled) { tracker.headersReceived(d); scheduleAll(); } }, filter, ["responseHeaders"]);
chrome.webRequest.onBeforeRedirect.addListener(d => { if (enabled) { tracker.redirected(d); scheduleAll(); } }, filter);
chrome.webRequest.onCompleted.addListener(d => { if (enabled) { tracker.finished(d, { phase: "completed" }); scheduleAll(); } }, filter);
chrome.webRequest.onErrorOccurred.addListener(d => {
  if (enabled) {
    const ev = tracker.finished(d, { phase: "failed", errorCode: d.error });
    scheduleAll();
    // Expedite delivery only for genuine transport failures (not ad-blocks or ERR_CACHE_MISS)
    if (ev?.phase === "failed") {
      if (timers.flush) { clearTimeout(timers.flush); timers.flush = null; }
      schedule("flush", flush, 20);
    }
  }
}, filter);
chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  handleMessage(msg, sender).then(reply).catch(e => reply({ error: String(e?.message || e) }));
  return true;
});

(async () => {
  try {
    enabled = (await chrome.storage.local.get({ enabled: true })).enabled !== false;
    const sess = await chrome.storage.session.get("observation");
    if (sess?.observation) tracker.restore(sess.observation);
    const openTabs = await chrome.tabs.query({});
    const liveIds = new Set(openTabs.map(t => t.id).filter(id => id >= 0));
    tracker.pruneTabs(liveIds);
    for (const t of openTabs) if (t.id >= 0 && t.url) tracker.seedDocument({ tabId: t.id, url: t.url, title: t.title || "" });
  } catch {}
  setInterval(() => { if (enabled && tracker.markStalled()) { schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180); } }, 500);
  schedule("flush", flush, 100); schedule("badge", updateIcons, 180);
})();

function resetBridge() {
  const old = nativePort; nativePort = null; inFlight = null; online = false; routeRevision = 0;
  for (const v of routes.values()) v.stale = true;
  if (old) { try { old.disconnect(); } catch {} }
  schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180);
}

function ensurePort() {
  if (nativePort) return nativePort;
  const port = chrome.runtime.connectNative(HOST_NAME);
  nativePort = port;
  port.onMessage.addListener(reply => {
    if (nativePort !== port) return;
    const sent = inFlight; inFlight = null;
    applyReply(reply);
    const dropBad = reply?.error === "invalid_message" || reply?.error === "invalid_batch" || reply?.error === "message_too_large";
    if (sent?.batch && (reply?.accepted || dropBad)) {
      tracker.acknowledge(sent.batch);
    }
    if (tracker.dirtyEvents.size > 0) {
      schedule("flush", flush, reply?.accepted ? 40 : 1500);
    }
    schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180);
  });
  port.onDisconnect.addListener(() => { if (nativePort === port) resetBridge(); });
  return port;
}

function applyReply(r) {
  if (!r || typeof r !== "object") return;
  if (r.extensionBuildId && r.extensionBuildId !== BUILD_ID && !reloadScheduled) {
    reloadScheduled = true;
    setTimeout(() => { try { chrome.runtime.reload(); } catch {} }, 150);
  }
  online = Boolean(r.online);
  if (r.routingMode) routingMode = r.routingMode;
  if (Array.isArray(r.routingTargets) && r.routingTargets.length) routingTargets = r.routingTargets;
  if (typeof r.routeRevision === "number" && r.routeRevision !== routeRevision) {
    routeRevision = r.routeRevision;
    for (const v of routes.values()) v.stale = true;
  }
  for (const item of r.routes || []) routes.set(item.host, { ...item, rev: routeRevision, stale: false });
  if (routes.size > 1024) for (const k of [...routes.keys()].slice(0, routes.size - 1024)) routes.delete(k);
}

function nativeCall(payload, ms = 10000) {
  return new Promise(resolve => {
    let done = false;
    const fin = v => { if (!done) { done = true; clearTimeout(t); resolve(v); } };
    const t = setTimeout(() => fin({ accepted: false, online: false, error: "timeout" }), ms);
    try {
      chrome.runtime.sendNativeMessage(HOST_NAME, payload, resp => {
        if (chrome.runtime.lastError || !resp) fin({ accepted: false, online: false, error: chrome.runtime.lastError?.message || "offline" });
        else { applyReply(resp); fin(resp); }
      });
    } catch (e) { fin({ accepted: false, online: false, error: String(e?.message || e) }); }
  });
}

function flush() {
  timers.flush = null;
  if (!enabled) return;
  if (inFlight) { if (Date.now() - lastSendAt > 10000) resetBridge(); else return; }
  const batch = tracker.batch();
  if (!batch) return;
  try {
    const req = { type: "observation", protocolVersion: PROTOCOL_VERSION, requestId: crypto.randomUUID(), batch };
    inFlight = { requestId: req.requestId, batch }; lastSendAt = Date.now();
    ensurePort().postMessage(req);
  } catch { resetBridge(); }
}

async function handleMessage(msg, sender) {
  switch (msg?.type) {
    case "video.problem": {
      const tabId = sender?.tab?.id ?? -1; if (tabId < 0) return { ok: true };
      const key = `${tabId}:${sender?.frameId ?? 0}`;
      if (msg.active) videoProblems.set(key, { tabId, frameId: sender?.frameId ?? 0, srcHost: msg.srcHost || null, state: msg.state || "stalled", seconds: msg.seconds || 0 });
      else if (!videoProblems.delete(key)) return { ok: true };
      schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180);
      return { ok: true };
    }
    case "snapshot":
    case "resolveRoutes":
    case "popup.snapshot": {
      const [activeTab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
      const tabId = msg.tabId ?? activeTab?.id ?? -1;
      let page = tabId >= 0 ? tracker.pageForTab(tabId) : null;
      if (!page && activeTab?.id === tabId && activeTab.url) {
        page = tracker.seedDocument({ tabId, url: activeTab.url, title: activeTab.title || "" });
      }
      let pageHosts = page ? tracker.hostsForPage(page.pageId).slice(0, 256) : [];
      const missing = msg.refreshRoutes
        ? pageHosts
        : pageHosts.filter(h => { const c = routes.get(h); return !c || c.stale || c.rev !== routeRevision; });
      if (!online || !routingTargets.length || missing.length) {
        await nativeCall({ type: "resolve-routes", protocolVersion: PROTOCOL_VERSION, requestId: crypto.randomUUID(), hosts: missing }, 5000);
      }
      const video = [...videoProblems.values()].find(v => v.tabId === tabId) || null;
      const summary = summarizePage({ page, events: page ? tracker.eventsForPage(page.pageId) : [], rolledUp: page ? tracker.rolledUp.get(page.pageId) : null, routes, video, memorySeen: msg.memorySeen });
      return { buildId: BUILD_ID, enabled, online, routingMode, routeRevision, routingTargets, tabId, page: page ? { pageId: page.pageId, host: page.host, title: page.title } : null, counts: summary.counts, rows: summary.rows };
    }
    case "setMode":
    case "popup.setMode": {
      const res = await nativeCall({ type: "set-routing-mode", protocolVersion: PROTOCOL_VERSION, requestId: crypto.randomUUID(), routingMode: msg.mode });
      schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180);
      return { ok: Boolean(res.accepted), error: res.accepted ? null : (res.error || "offline"), routingMode };
    }
    case "setResourceRoute":
    case "popup.setRoute": {
      const targetId = msg.targetId || msg.targetID;
      const prep = tracker.resourceBatch(msg.pageId, msg.host);
      if (prep) await nativeCall({ type: "observation", protocolVersion: PROTOCOL_VERSION, requestId: crypto.randomUUID(), batch: prep }, 5000);
      const res = await nativeCall({ type: "set-resource-route", protocolVersion: PROTOCOL_VERSION, requestId: crypto.randomUUID(), resourceRoute: { browserSessionId: tracker.sessionId, pageId: msg.pageId, host: msg.host, targetId, scope: msg.scope || "suffix" } });
      schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180);
      return { ok: Boolean(res.accepted), error: res.accepted ? null : (res.error || "offline") };
    }
    case "setEnabled":
    case "popup.setEnabled": {
      enabled = Boolean(msg.enabled); await chrome.storage.local.set({ enabled });
      if (!enabled) { for (const k of Object.keys(timers)) { clearTimeout(timers[k]); timers[k] = null; } videoProblems.clear(); resetBridge(); }
      else scheduleAll();
      return { ok: true, enabled };
    }
    default: return { error: "unknown_message" };
  }
}

async function updateIcons() {
  timers.badge = null;
  let liveIds = null;
  try { liveIds = new Set((await chrome.tabs.query({})).map(t => t.id).filter(id => id >= 0)); } catch {}
  if (liveIds) {
    tracker.pruneTabs(liveIds);
    for (const [k, v] of videoProblems) if (!liveIds.has(v.tabId)) videoProblems.delete(k);
  }
  const videoTabs = new Set([...videoProblems.values()].map(v => v.tabId));
  await Promise.all([...tracker.tabAlerts()].map(async ([tabId, { failed, stalled }]) => {
    if (liveIds && !liveIds.has(tabId)) return;
    const hasVideo = videoTabs.has(tabId);
    const st = iconState({ online, enabled, failures: failed, waiting: stalled, video: hasVideo });
    const text = !enabled || !online ? "" : failed > 0 ? String(failed) : stalled > 0 ? "…" : hasVideo ? "▶" : "";
    let img = iconCache.get(st);
    if (!img) { img = { 16: renderIconImageData(16, st), 32: renderIconImageData(32, st) }; iconCache.set(st, img); }
    try {
      await chrome.action.setIcon({ tabId, imageData: img });
      await chrome.action.setBadgeText({ tabId, text });
      if (text) await chrome.action.setBadgeBackgroundColor({ tabId, color: (failed > 0 || hasVideo) ? "#e5534b" : "#d29922" });
    } catch {
      tracker.closeTab(tabId);
      clearVideos(tabId);
    }
  }));
}

function clearVideos(tabId, frameId = null) { for (const [k, v] of videoProblems) if (v.tabId === tabId && (frameId === null || v.frameId === frameId)) videoProblems.delete(k); }
function notifyViews() { timers.notify = null; chrome.runtime.sendMessage({ type: "lukou.changed" }).catch(() => {}); }
function schedule(key, fn, ms) { if (!timers[key]) timers[key] = setTimeout(fn, ms); }
function scheduleAll() {
  schedule("flush", flush, 120); schedule("badge", updateIcons, 180); schedule("notify", notifyViews, 180);
  schedule("save", () => {
    timers.save = null;
    try { chrome.storage.session.set({ observation: tracker.save() }).catch(() => {}); } catch {}
  }, 2000);
}
