export const PROTOCOL_VERSION = 3;
export const STALL_MS = 1700;
export const MEDIA_TRANSFER_STALL_MS = 15000;
export const SLOW_ABORT_MS = 1700;
const MAX_EVENTS = 2500, MAX_PAGES = 160, MAX_FRAMES = 400;

export function parseEndpoint(rawUrl) {
  try {
    const u = new URL(rawUrl);
    if (!["http:", "https:", "ws:", "wss:"].includes(u.protocol)) return null;
    const host = u.hostname.replace(/^\[|\]$/g, "").toLowerCase().replace(/\.+$/, "");
    if (!host) return null;
    const port = u.port ? Number(u.port) : (u.protocol === "https:" || u.protocol === "wss:" ? 443 : 80);
    return { host, port, scheme: u.protocol.slice(0, -1), path: u.pathname.slice(0, 256), queryKeys: [...new Set([...u.searchParams.keys()].slice(0, 24))] };
  } catch { return null; }
}

export function iconState({ online, enabled, failures = 0, waiting = 0, video = false }) {
  if (!enabled || !online) return "off";
  if (video || failures > 0) return "bad";
  if (waiting > 0) return "wait";
  return "ok";
}

export class ObservationTracker {
  constructor(sessionId = crypto.randomUUID()) {
    this.sessionId = sessionId; this.sequence = 0; this.summaryEpoch = 1;
    this.pages = new Map(); this.current = new Map(); this.navigating = new Map();
    this.frames = new Map(); this.events = new Map(); this.pageEvents = new Map();
    this.byReq = new Map(); this.pendingIds = new Set(); this.dirtyEvents = new Set();
    this.rolledUp = new Map(); this.droppedCount = 0;
  }

  seedDocument({ tabId, url, title = "", now = Date.now() }) {
    const ep = parseEndpoint(url);
    if (!ep || tabId < 0) return null;
    const curId = this.current.get(tabId);
    if (curId && this.pages.get(curId)?.host === ep.host) {
      const p = this.pages.get(curId);
      if (title) p.title = title.slice(0, 240);
      p.lastSeenAt = now;
      return p;
    }
    this.#closeOpenPages(tabId, null, now);
    const p = this.#createPage(tabId, ep.host, title, now);
    this.current.set(tabId, p.pageId);
    this.frames.set(`${tabId}:0`, p.pageId);
    return p;
  }

  beforeNavigate({ tabId, frameId = 0, url, now = Date.now() }) {
    if (frameId !== 0 || tabId < 0) return null;
    const ep = parseEndpoint(url);
    if (!ep) return null;
    const p = this.#createPage(tabId, ep.host, "", now);
    this.navigating.set(tabId, p.pageId);
    return p;
  }

  committed({ tabId, frameId = 0, url, title = "", now = Date.now() }) {
    if (frameId !== 0 || tabId < 0) return null;
    const ep = parseEndpoint(url);
    const navId = this.navigating.get(tabId);
    this.navigating.delete(tabId);
    if (!ep) return null;
    let p = navId ? this.pages.get(navId) : null;
    if (!p || p.host !== ep.host) p = this.#createPage(tabId, ep.host, title, now);
    else if (title) p.title = title.slice(0, 240);
    this.#closeOpenPages(tabId, p.pageId, now);
    this.current.set(tabId, p.pageId);
    this.frames.set(`${tabId}:0`, p.pageId);
    p.lastSeenAt = now;
    this.summaryEpoch += 1;
    return p;
  }

  updateTitle(tabId, title, now = Date.now()) {
    const p = this.pages.get(this.current.get(tabId));
    if (p && title) { p.title = title.slice(0, 240); p.lastSeenAt = now; }
  }

  closeTab(tabId, now = Date.now()) {
    this.#closeOpenPages(tabId, null, now);
    this.current.delete(tabId); this.navigating.delete(tabId);
    for (const k of this.frames.keys()) if (k.startsWith(`${tabId}:`)) this.frames.delete(k);
  }

  pruneTabs(validTabIds, now = Date.now()) {
    let pruned = false;
    for (const tabId of [...this.current.keys()]) {
      if (!validTabIds.has(tabId)) { this.closeTab(tabId, now); pruned = true; }
    }
    for (const tabId of [...this.navigating.keys()]) {
      if (!validTabIds.has(tabId)) { this.closeTab(tabId, now); pruned = true; }
    }
    return pruned;
  }

  beforeRequest(d, now = Date.now()) {
    const ep = parseEndpoint(d.url);
    if (!ep) return null;
    const tabId = d.tabId ?? -1;
    let pageId = null;
    if (d.type === "main_frame" && tabId >= 0) {
      const navId = this.navigating.get(tabId);
      if (navId && this.pages.get(navId)?.host === ep.host) pageId = navId;
      else { const p = this.#createPage(tabId, ep.host, "", now); this.navigating.set(tabId, p.pageId); pageId = p.pageId; }
    } else if (tabId >= 0) {
      pageId = this.frames.get(`${tabId}:${d.frameId ?? 0}`) ?? this.current.get(tabId) ?? this.navigating.get(tabId) ?? null;
      if (pageId && (d.frameId ?? 0) > 0) this.frames.set(`${tabId}:${d.frameId}`, pageId);
    }
    // Retire any previous still-pending event mapped to the same Chrome requestId (e.g. extension redirect/block)
    const prevId = this.byReq.get(d.requestId);
    if (prevId) {
      const prev = this.events.get(prevId);
      if (prev && prev.phase === "pending") {
        prev.phase = "cancelled";
        prev.endedAt = now;
        prev.stalled = false;
        prev.transferStalled = false;
        prev.waitingSec = 0;
        prev.revision += 1;
        this.pendingIds.delete(prevId);
        this.dirtyEvents.add(prevId);
      }
    }
    const id = crypto.randomUUID();
    const ev = {
      id, revision: 1, pageId, tabId, host: ep.host, port: ep.port, scheme: ep.scheme,
      method: (d.method || "GET").toUpperCase().slice(0, 16), path: ep.path, queryKeys: ep.queryKeys,
      resourceType: d.type || "other", mimeType: null, initiatorHost: d.initiator ? parseEndpoint(d.initiator)?.host || null : null,
      phase: "pending", startedAt: now, endedAt: null, statusCode: null, errorCode: null, fromCache: false, via: null,
      responded: false, stalled: false, transferStalled: false, slowAbort: false, waitingSec: 0,
    };
    this.events.set(id, ev); this.byReq.set(d.requestId, id); this.pendingIds.add(id);
    if (pageId) {
      let s = this.pageEvents.get(pageId); if (!s) { s = new Set(); this.pageEvents.set(pageId, s); }
      s.add(id); const p = this.pages.get(pageId); if (p) p.lastSeenAt = now;
    }
    this.dirtyEvents.add(id); this.summaryEpoch += 1;
    if (this.events.size > MAX_EVENTS + 200) this.#evict(now);
    return ev;
  }

  headersReceived(d) {
    const ev = this.events.get(this.byReq.get(d.requestId));
    if (!ev || ev.phase !== "pending") return null;
    ev.responded = true; ev.stalled = false; ev.waitingSec = 0;
    if (d.statusCode > 0) ev.statusCode = d.statusCode;
    if (d.ip) ev.via = d.ip;
    const ct = d.responseHeaders?.find(h => h.name?.toLowerCase() === "content-type")?.value;
    if (ct) ev.mimeType = ct.split(";")[0].trim().toLowerCase().slice(0, 64);
    ev.revision += 1; this.dirtyEvents.add(ev.id); this.summaryEpoch += 1;
    return ev;
  }

  redirected(d, now = Date.now()) {
    const ev = this.events.get(this.byReq.get(d.requestId));
    if (ev && ev.phase === "pending") {
      ev.phase = "completed"; ev.endedAt = now; ev.statusCode = d.statusCode > 0 ? d.statusCode : 302;
      ev.stalled = false; ev.transferStalled = false; this.pendingIds.delete(ev.id);
      ev.revision += 1; this.dirtyEvents.add(ev.id); this.byReq.delete(d.requestId);
    }
    return d.redirectUrl ? this.beforeRequest({ ...d, url: d.redirectUrl }, now) : null;
  }

  finished(d, { phase, errorCode = null } = {}, now = Date.now()) {
    const ev = this.events.get(this.byReq.get(d.requestId));
    if (!ev) return null;
    this.byReq.delete(d.requestId); this.pendingIds.delete(ev.id);
    const err = errorCode || d.error || null;
    let finalPhase = phase;
    let isNonNetworkCancel = false;
    if (finalPhase === "failed" && err) {
      if (err === "net::ERR_ABORTED") {
        finalPhase = "cancelled";
      } else if (err.startsWith("net::ERR_BLOCKED_BY_")) {
        finalPhase = "blocked";
      } else if (
        err.startsWith("net::ERR_CACHE_")
        || err === "net::ERR_NETWORK_CHANGED"
        || err === "net::ERR_FILE_NOT_FOUND"
        || err === "net::ERR_DISALLOWED_URL_SCHEME"
        || err === "net::ERR_UNKNOWN_URL_SCHEME"
      ) {
        finalPhase = "cancelled";
        isNonNetworkCancel = true;
      }
    }
    const page = ev.pageId ? this.pages.get(ev.pageId) : null;
    const isActive = ev.tabId < 0 || !ev.pageId || this.current.get(ev.tabId) === ev.pageId || this.navigating.get(ev.tabId) === ev.pageId;
    if (d.type === "main_frame" && ev.tabId >= 0) {
      if (finalPhase === "cancelled") {
        if (this.navigating.get(ev.tabId) === ev.pageId) this.navigating.delete(ev.tabId);
      } else if (finalPhase === "failed" && ev.pageId) {
        if (this.navigating.get(ev.tabId) === ev.pageId) this.navigating.delete(ev.tabId);
        this.#closeOpenPages(ev.tabId, ev.pageId, now);
        this.current.set(ev.tabId, ev.pageId);
        this.frames.set(`${ev.tabId}:0`, ev.pageId);
      }
    }
    Object.assign(ev, {
      phase: finalPhase, endedAt: now, statusCode: d.statusCode > 0 ? d.statusCode : ev.statusCode,
      errorCode: err ? String(err).slice(0, 96) : null, fromCache: Boolean(d.fromCache), via: d.ip || ev.via,
      stalled: false, transferStalled: false, waitingSec: 0,
      slowAbort: finalPhase === "cancelled" && !isNonNetworkCancel && page?.closed !== true && isActive && (now - ev.startedAt) >= SLOW_ABORT_MS,
    });
    ev.revision += 1; this.dirtyEvents.add(ev.id); this.summaryEpoch += 1;
    return ev;
  }

  markStalled(now = Date.now()) {
    let changed = false;
    for (const id of this.pendingIds) {
      const ev = this.events.get(id);
      if (!ev || ev.phase !== "pending") { this.pendingIds.delete(id); continue; }
      if (ev.pageId && this.pages.get(ev.pageId)?.closed) continue;
      const waited = now - ev.startedAt;
      const streaming = ev.resourceType === "media" || ev.resourceType === "websocket"
        || ev.resourceType === "webtransport" || ev.resourceType === "eventsource"
        || ev.mimeType?.startsWith("video/") || ev.mimeType?.startsWith("audio/");
      if (!ev.responded && !streaming && waited >= STALL_MS) {
        const sec = Math.floor(waited / 1000);
        if (!ev.stalled || ev.waitingSec !== sec) { ev.stalled = true; ev.waitingSec = sec; changed = true; }
      }
    }
    if (changed) this.summaryEpoch += 1;
    return changed;
  }

  tabAlerts() {
    const out = new Map();
    const tabIds = new Set([...this.current.keys(), ...this.navigating.keys()]);
    for (const tabId of tabIds) {
      let failed = 0, stalled = 0;
      const pids = new Set([this.current.get(tabId), this.navigating.get(tabId)].filter(Boolean));
      for (const pid of pids) {
        for (const id of this.pageEvents.get(pid) || []) {
          const ev = this.events.get(id);
          if (!ev) continue;
          if (ev.phase === "failed" || ev.slowAbort || ev.transferStalled) failed += 1;
          else if (ev.phase === "pending" && ev.stalled) stalled += 1;
        }
      }
      out.set(tabId, { failed, stalled });
    }
    return out;
  }

  pageForTab(tabId) { return this.pages.get(this.current.get(tabId) ?? this.navigating.get(tabId)) ?? null; }
  eventsForPage(pageId) { return [...(this.pageEvents.get(pageId) || [])].map(id => this.events.get(id)).filter(Boolean); }
  hostsForPage(pageId) {
    const s = new Set();
    const p = this.pages.get(pageId); if (p?.host) s.add(p.host);
    for (const e of this.eventsForPage(pageId)) s.add(e.host);
    for (const b of this.rolledUp.get(pageId)?.values() || []) s.add(b.host);
    return [...s];
  }

  batch(now = Date.now()) {
    const pages = [...new Set([...this.current.values(), ...this.navigating.values()])]
      .map(id => this.pages.get(id)).filter(Boolean).slice(0, 64)
      .map(p => ({ pageId: p.pageId, tabId: p.tabId, host: p.host, title: p.title, startedAt: p.startedAt, lastSeenAt: p.lastSeenAt, closed: p.closed }));
    const events = [], hostSet = new Set(pages.map(p => p.host));
    for (const eid of [...this.dirtyEvents]) {
      const e = this.events.get(eid);
      if (!e) { this.dirtyEvents.delete(eid); continue; }
      hostSet.add(e.host); events.push(this.#pub(e));
      if (events.length >= 200) break;
    }
    if (!events.length && !pages.length) return null;
    return { protocolVersion: PROTOCOL_VERSION, browserSessionId: this.sessionId, sequence: ++this.sequence, sentAt: now, pages, events, hosts: [...hostSet].slice(0, 512) };
  }

  resourceBatch(pageId, host, now = Date.now()) {
    const p = this.pages.get(pageId);
    if (!p) return null;
    const sample = this.eventsForPage(pageId).filter(e => e.host === host).slice(-1).map(e => this.#pub(e));
    return { protocolVersion: PROTOCOL_VERSION, browserSessionId: this.sessionId, sequence: ++this.sequence, sentAt: now, pages: [{ pageId: p.pageId, tabId: p.tabId, host: p.host, title: p.title, startedAt: p.startedAt, lastSeenAt: now, closed: false }], events: sample, hosts: [p.host, host] };
  }

  acknowledge(sent) {
    for (const e of sent?.events || []) {
      const cur = this.events.get(e.id);
      if (cur && cur.revision <= e.revision) this.dirtyEvents.delete(e.id);
    }
  }

  save() {
    const activeIds = new Set([...this.current.values(), ...this.navigating.values()]);
    const pages = [...activeIds].map(id => this.pages.get(id)).filter(Boolean).slice(-64);
    const pageSet = new Set(pages.map(p => p.pageId));
    // Compact events without bulky path/queryKeys/headers to stay well below session storage quota
    let events = [...pageSet].flatMap(id => this.eventsForPage(id)).slice(-400).map(e => ({
      id: e.id, revision: e.revision, pageId: e.pageId, tabId: e.tabId, host: e.host,
      resourceType: e.resourceType, phase: e.phase, startedAt: e.startedAt, endedAt: e.endedAt,
      statusCode: e.statusCode, errorCode: e.errorCode, fromCache: e.fromCache,
      responded: e.responded, stalled: e.stalled, transferStalled: e.transferStalled,
      slowAbort: e.slowAbort, waitingSec: e.waitingSec,
    }));
    const eventIds = new Set(events.map(e => e.id));
    const pendingReqs = [...this.byReq.entries()].filter(([, id]) => eventIds.has(id) && this.pendingIds.has(id));
    const payload = { sessionId: this.sessionId, sequence: this.sequence, pages, current: [...this.current.entries()].filter(([, pid]) => pageSet.has(pid)), events, pendingReqs };
    while (events.length > 50 && JSON.stringify(payload).length > 300_000) {
      events = events.slice(Math.floor(events.length / 2));
      payload.events = events;
    }
    return payload;
  }

  restore(saved, now = Date.now()) {
    if (!saved || typeof saved !== "object") return;
    if (saved.sessionId) this.sessionId = saved.sessionId;
    if (saved.sequence) this.sequence = saved.sequence;
    for (const p of saved.pages || []) this.pages.set(p.pageId, p);
    for (const [t, pid] of saved.current || []) if (this.pages.has(pid)) this.current.set(t, pid);
    const liveReqIds = new Set();
    for (const [reqId, id] of saved.pendingReqs || []) {
      this.byReq.set(reqId, id);
      liveReqIds.add(id);
    }
    for (const e of saved.events || []) {
      if (e.phase === "pending" && (!liveReqIds.has(e.id) || (now - (e.startedAt || 0)) > 15_000)) {
        e.phase = "cancelled";
        e.endedAt = now;
        e.stalled = false;
        e.waitingSec = 0;
      }
      this.events.set(e.id, e);
      if (e.phase === "pending") this.pendingIds.add(e.id);
      if (e.pageId) { let s = this.pageEvents.get(e.pageId); if (!s) { s = new Set(); this.pageEvents.set(e.pageId, s); } s.add(e.id); }
    }
    this.summaryEpoch += 1;
  }

  #createPage(tabId, host, title, now) {
    const p = { pageId: crypto.randomUUID(), tabId, host, title: title.slice(0, 240), startedAt: now, lastSeenAt: now, closed: false };
    this.pages.set(p.pageId, p);
    if (this.pages.size > MAX_PAGES) this.#evict(now);
    return p;
  }

  #closeOpenPages(tabId, exceptId, now) {
    for (const p of this.pages.values()) if (p.tabId === tabId && !p.closed && p.pageId !== exceptId) { p.closed = true; p.lastSeenAt = now; }
  }

  #pub(e) {
    return { id: e.id, revision: e.revision, pageId: e.pageId, tabId: e.tabId, host: e.host, port: e.port, scheme: e.scheme, method: e.method, path: e.path, queryKeys: e.queryKeys, resourceType: e.resourceType, mimeType: e.mimeType, initiatorHost: e.initiatorHost, phase: e.phase, startedAt: e.startedAt, endedAt: e.endedAt, statusCode: e.statusCode > 0 ? e.statusCode : null, errorCode: e.errorCode, fromCache: e.fromCache, via: e.via };
  }

  #evict(now) {
    const active = new Set([...this.current.values(), ...this.navigating.values()]);
    if (this.pages.size > MAX_PAGES) {
      for (const p of [...this.pages.values()].filter(x => x.closed && !active.has(x.pageId)).sort((a, b) => a.lastSeenAt - b.lastSeenAt).slice(0, this.pages.size - MAX_PAGES)) {
        this.pages.delete(p.pageId); this.rolledUp.delete(p.pageId);
        for (const id of this.pageEvents.get(p.pageId) || []) { this.events.delete(id); this.pendingIds.delete(id); this.dirtyEvents.delete(id); }
        this.pageEvents.delete(p.pageId);
      }
    }
    if (this.events.size > MAX_EVENTS) {
      const anchors = new Set();
      for (const pid of active) {
        const seen = new Set();
        for (const id of [...(this.pageEvents.get(pid) || [])].reverse()) {
          const ev = this.events.get(id); if (ev && !seen.has(ev.host)) { seen.add(ev.host); anchors.add(ev.id); }
        }
      }
      for (const ev of [...this.events.values()].filter(e => !anchors.has(e.id) && (e.phase !== "pending" || now - e.startedAt > 60000)).sort((a, b) => a.startedAt - b.startedAt).slice(0, this.events.size - MAX_EVENTS)) {
        this.events.delete(ev.id); this.pendingIds.delete(ev.id); this.dirtyEvents.delete(ev.id);
        if (ev.pageId) {
          this.pageEvents.get(ev.pageId)?.delete(ev.id);
          if (active.has(ev.pageId)) {
            let m = this.rolledUp.get(ev.pageId); if (!m) { m = new Map(); this.rolledUp.set(ev.pageId, m); }
            const k = `${ev.host}|${ev.phase}|${ev.statusCode ?? ""}|${ev.responded ? 1 : 0}`;
            const c = m.get(k) || { host: ev.host, phase: ev.phase, statusCode: ev.statusCode, responded: ev.responded, count: 0 };
            c.count += 1; m.set(k, c);
          }
        }
      }
    }
    if (this.frames.size > MAX_FRAMES) for (const [k, pid] of this.frames) if (!this.pages.has(pid)) this.frames.delete(k);
  }
}
