// Purpose-first policy styling & single-pass request summarization.
// Preserves `suspectReason` and `suspectRouteLabel` exports for `scripts/lukou-diagnose.mjs`.

const DEFAULT_GROUP_RE = /通用|代理|proxy|general/i;
const HASH_TONES = ["teal", "blue", "purple", "amber", "green"];

export function policyStyle(target) {
  const label = String(target?.label || target || "").trim();
  const kind = target?.kind || "";
  const upper = label.toUpperCase();
  if (kind === "direct" || upper === "DIRECT") return { label: "DIRECT", tone: "direct" };
  if (kind === "reject" || upper === "REJECT" || upper === "REJECT-DROP") return { label: upper || "REJECT", tone: "reject" };
  if (!label || label === "未确认") return { label: "未确认", tone: "direct" };
  if (DEFAULT_GROUP_RE.test(label)) return { label, tone: "green" };

  let hash = 0;
  for (let i = 0; i < label.length; i++) hash = ((hash * 31) + label.charCodeAt(i)) | 0;
  return { label, tone: HASH_TONES[Math.abs(hash) % HASH_TONES.length] };
}

export function policyLabel(target) { return policyStyle(target).label; }
export function policyTone(target) { return policyStyle(target).tone; }

export function requestOutcome(ev) {
  if (ev.phase === "blocked") return "blocked";
  if (ev.phase === "cancelled") return ev.slowAbort ? "failed" : "cancelled";
  if (ev.phase === "failed") return "failed";
  if (ev.phase === "pending") {
    if (ev.transferStalled) return "failed";
    if (ev.stalled) return "stalled";
    return "pending";
  }
  if (ev.phase === "completed") {
    if (ev.statusCode >= 400) return "http";
    return "success";
  }
  return "unconfirmed";
}

export function suspectReason(row) {
  if (!row) return "";
  if (row.failed > 0) return row.lastError || "连接失败";
  if (row.stalled > 0) return row.waitingSec > 0 ? `等待 ${row.waitingSec}s` : "响应超时";
  if (row.http > 0) return `HTTP ${row.lastStatus || "异常"}`;
  if (row.blocked > 0) return "客户端拦截";
  return "";
}

export function suspectRouteLabel(route) {
  if (!route) return "未确认";
  if (route.kind === "direct") return "DIRECT";
  if (route.kind === "reject") return "REJECT";
  if (Array.isArray(route.path) && route.path.length) return route.path.join(" → ");
  return route.label || "未确认";
}

export function summarizePage({ page, events, rolledUp, routes, video, memorySeen }) {
  const counts = { total: 0, success: 0, failed: 0, http: 0, stalled: 0, pending: 0, blocked: 0, cancelled: 0, direct: 0, proxy: 0, reject: 0, unknown: 0 };
  const byHost = new Map();

  const touch = (host, outcome, statusCode, errorCode, waitingSec, count = 1) => {
    counts.total += count;
    if (counts[outcome] !== undefined) counts[outcome] += count;
    let h = byHost.get(host);
    if (!h) {
      h = { host, total: 0, success: 0, failed: 0, http: 0, stalled: 0, pending: 0, blocked: 0, cancelled: 0, lastStatus: null, lastError: null, waitingSec: 0 };
      byHost.set(host, h);
    }
    h.total += count;
    if (h[outcome] !== undefined) h[outcome] += count;
    if (statusCode) h.lastStatus = statusCode;
    if (errorCode) h.lastError = errorCode;
    if (waitingSec > h.waitingSec) h.waitingSec = waitingSec;
  };

  for (const ev of events) {
    touch(ev.host, requestOutcome(ev), ev.statusCode, ev.errorCode, ev.waitingSec || 0, 1);
  }
  if (rolledUp) {
    for (const b of rolledUp.values()) {
      touch(b.host, requestOutcome(b), b.statusCode, null, 0, b.count);
    }
  }
  if (page?.host && !byHost.has(page.host)) {
    byHost.set(page.host, { host: page.host, total: 0, success: 0, failed: 0, http: 0, stalled: 0, pending: 0, blocked: 0, cancelled: 0, lastStatus: null, lastError: null, waitingSec: 0 });
  }

  // Group subdomains under their route suffix (or host if unresolved)
  const groups = new Map();
  const videoHosts = new Set([video?.srcHost, ...(video?.suspects || []).map(s => s.host)].filter(Boolean));

  for (const h of byHost.values()) {
    const route = routes.get(h.host) || null;
    const rKind = route?.kind || "unknown";
    if (rKind === "direct") counts.direct += h.total;
    else if (rKind === "proxy") counts.proxy += h.total;
    else if (rKind === "reject") counts.reject += h.total;
    else counts.unknown += h.total;

    const suffix = route?.suffix || h.host;
    let g = groups.get(suffix);
    if (!g) {
      g = { suffix, total: 0, failed: 0, stalled: 0, http: 0, pending: 0, blocked: 0, lastError: null, lastStatus: null, waitingSec: 0, hosts: [], routeKinds: new Set(), targetIds: new Set(), route, videoProblem: false };
      groups.set(suffix, g);
    }
    g.total += h.total;
    g.failed += h.failed;
    g.stalled += h.stalled;
    g.http += h.http;
    g.pending += h.pending;
    g.blocked += h.blocked;
    if (h.lastError) g.lastError = h.lastError;
    if (h.lastStatus) g.lastStatus = h.lastStatus;
    if (h.waitingSec > g.waitingSec) g.waitingSec = h.waitingSec;
    if (route) {
      g.routeKinds.add(route.kind);
      if (route.targetId) g.targetIds.add(route.targetId);
      if (!g.route || h.host === suffix) g.route = route;
    }
    if (videoHosts.has(h.host)) g.videoProblem = true;
    g.hosts.push({ ...h, route, videoProblem: videoHosts.has(h.host) });
  }

  const rows = [];
  for (const g of groups.values()) {
    const mixed = g.targetIds.size > 1;
    let severity = g.failed > 0 || g.videoProblem ? "fail" : g.stalled > 0 ? "wait" : g.http > 0 ? "http" : "ok";
    const prior = memorySeen?.[g.suffix];
    // Keep genuine network failure sticky until user changes route
    if (severity === "ok" && prior?.severity === "fail" && prior.targetId === g.route?.targetId) {
      severity = "fail";
    }
    const reason = (g.videoProblem ? "▶ 视频卡顿 " : "") + (suspectReason(g) || (severity === "fail" ? "曾失败" : "正常"));
    rows.push({
      suffix: g.suffix,
      total: g.total,
      severity,
      reason: reason.trim(),
      mixed,
      route: g.route,
      isFallback: Boolean(g.route?.isFallback),
      hosts: g.hosts.sort((a, b) => (b.failed - a.failed) || (b.total - a.total) || a.host.localeCompare(b.host)),
    });
  }

  const rank = { fail: 0, wait: 1, http: 2, ok: 3 };
  rows.sort((a, b) => (rank[a.severity] - rank[b.severity]) || (b.total - a.total) || a.suffix.localeCompare(b.suffix));
  return { counts, rows };
}
