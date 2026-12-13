#!/usr/bin/env node
// 路口浏览问题诊断：把调试日志（扩展请求 + 中继）与 mihomo.log 按主机关联，
// 打印每个主机的请求结局、命中规则/出口、中继字节与启发式结论。只读本机文件，不联网。
//
//   node scripts/lukou-diagnose.mjs [--host H | --page 子串] [--since 10m] [--stall 10] [--home DIR] [--json]
//
// 数据源（缺哪个就少哪部分结论，报告开头会说明）：
//   ~/.lukou/logs/debug/{extension,relay}*.jsonl   调试日志（需开启调试模式：touch ~/.lukou/debug）；请求取自其中的 req.* 记录
//   ~/.lukou/runtime/mihomo.log             规则命中
//   ~/.lukou/rules.conf + policies.json     规则与规则分组（用于命名分组、模拟兜底）
import {createReadStream, existsSync, readdirSync, readFileSync, statSync} from "node:fs";
import {createInterface} from "node:readline";
import {homedir} from "node:os";
import {join} from "node:path";
import {pathToFileURL} from "node:url";
import {suspectReason, suspectRouteLabel} from "../browser-extension/request-summary.mjs";

const mediaTypes = new Set(["media", "video", "audio", "stream"]);
const mediaAbortThreshold = 3;
const stalledAfterMs = 1700;
const routeWindowMs = 120000;
const clock = t => new Date(t).toLocaleTimeString("zh-CN", {hour12: false, hour: "2-digit", minute: "2-digit"});
const twoPartSuffix = new Set(["com", "net", "org", "gov", "edu", "co", "ac"]);

function parseDuration(text = "10m") {
  const match = /^(\d+(?:\.\d+)?)(s|m|h|d)$/.exec(String(text).trim());
  if (!match) throw new Error(`无法解析时间 ${text}（例：90s、10m、2h、1d）`);
  return Number(match[1]) * {s: 1e3, m: 6e4, h: 36e5, d: 864e5}[match[2]];
}

// 够用的可注册域名推断（不带公共后缀表）：a.b.co.uk → b.co.uk，cdn.example.com → example.com。
function registrableDomain(host) {
  const labels = host.toLowerCase().split(".");
  if (labels.length <= 2 || /^[\d.]+$/.test(host) || host.includes(":")) return host;
  const tld = labels.at(-1), second = labels.at(-2);
  return tld.length === 2 && twoPartSuffix.has(second) ? labels.slice(-3).join(".") : labels.slice(-2).join(".");
}

const hostMatches = (host, wanted) => host === wanted || host.endsWith(`.${wanted}`);

// ---- 规则：rules.conf + policies.json，用来给命中的规则命名分组，并在没有 mihomo 日志时模拟 ----
function parseRules(rulesText = "", policies = null) {
  const groups = new Set((policies?.groups || []).map(g => g.name));
  const rules = [];
  for (const raw of rulesText.split("\n")) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const parts = line.split(",").map(p => p.trim());
    rules.push({type: parts[0].toUpperCase(), value: parts[1], target: parts[2] ?? parts[1], line});
  }
  return {rules, groups, fallback: policies?.fallback || "DIRECT"};
}

// 返回 {fallback, group, line}；host 只匹配域名类规则，IP 类规则对域名不适用。
function matchRule(host, ruleSet) {
  for (const rule of ruleSet.rules) {
    if (rule.type === "FINAL" || rule.type === "MATCH") return {fallback: true, group: null, line: rule.line, target: rule.value};
    const value = rule.value?.toLowerCase();
    const hit = (rule.type === "DOMAIN" && host === value)
      || (rule.type === "DOMAIN-SUFFIX" && value && hostMatches(host, value))
      || (rule.type === "DOMAIN-KEYWORD" && value && host.includes(value));
    if (hit) return {fallback: false, group: ruleSet.groups.has(rule.target) ? rule.target : null, line: rule.line, target: rule.target};
  }
  return {fallback: true, group: null, line: "(无匹配，使用策略兜底)", target: ruleSet.fallback};
}

// ---- mihomo.log ----
const mihomoLine = /^time="([^"]+)".*?msg="\[(TCP|UDP)\] \S+ --> (\S+?):(\d+) match (\S+?)(?:\(([^)]*)\))? using (.+?)"$/;
const mihomoWarnLine = /^time="([^"]+)".*?msg="\[(TCP|UDP)\] dial (\S+)(?: \(match ([^/)]+)\/([^)]*)\))? \S+ --> (\S+?):(\d+) error: (.+?)"$/;
function parseMihomoLog(text, sinceMs = 0) {
  const result = new Map();
  for (const line of text.split("\n")) {
    const first = /^time="([^"]+)"/.exec(line);
    if (first && result.start === undefined) result.start = Date.parse(first[1].replace(/(\.\d{3})\d*/, "$1"));
    const m = mihomoLine.exec(line);
    if (m) {
      const t = Date.parse(m[1].replace(/(\.\d{3})\d*/, "$1"));
      if (!(t >= sinceMs)) continue;
      const host = m[3].toLowerCase();
      const entry = {t, network: m[2], port: Number(m[4]), rule: m[5], detail: m[6] || "", outbound: m[7]};
      if (!result.has(host)) result.set(host, []);
      result.get(host).push(entry);
      continue;
    }
    const w = mihomoWarnLine.exec(line);
    if (w) {
      const t = Date.parse(w[1].replace(/(\.\d{3})\d*/, "$1"));
      if (!(t >= sinceMs)) continue;
      const host = w[6].toLowerCase();
      const entry = {t, network: w[2], port: Number(w[7]), rule: w[4] || "Match", detail: w[5] || "", outbound: w[3], error: w[8]};
      if (!result.has(host)) result.set(host, []);
      result.get(host).push(entry);
    }
  }
  return result;
}

const readLines = async (file, onLine) => {
  const rl = createInterface({input: createReadStream(file), crlfDelay: Infinity});
  for await (const line of rl) if (line) { try { onLine(JSON.parse(line)); } catch { /* 撕裂的尾行 */ } }
};
const segments = (dir, base) => !existsSync(dir) ? [] : readdirSync(dir)
  .filter(name => name === `${base}.jsonl` || new RegExp(`^${base}\\.\\d+\\.jsonl$`).test(name)).map(name => join(dir, name));

// 每个请求取各条 req.* 记录里最新的状态；被丢弃（req.drop）的请求没有经过路口，不算。
function requestsFromDebug(records) {
  const dropped = new Set(records.filter(r => r.kind === "req.drop").map(r => r.rid));
  const requests = new Map();
  for (const r of records) {
    if (!r.rid || dropped.has(r.rid) || !["req.start", "req.headers", "req.end", "req.stalled"].includes(r.kind)) continue;
    const item = requests.get(r.rid) || {id: r.rid, host: r.host, pageId: null, pageHost: null, resourceType: r.type, startedAt: r.t,
      phase: "pending", statusCode: null, error: null, durationMs: null, path: null};
    if (r.kind === "req.start") item.startedAt = r.t;
    item.pageId = r.page || item.pageId;
    item.pageHost = r.pageHost || item.pageHost;
    item.phase = r.phase;
    item.statusCode = r.status ?? item.statusCode;
    item.error = r.error || item.error;
    if (Number.isFinite(r.durationMs)) item.durationMs = r.durationMs;
    if (r.path) item.path = r.path;
    requests.set(r.rid, item);
  }
  return requests;
}

// 读取并按时间窗口过滤。
async function loadSources(home, sinceMs) {
  const sources = {requests: new Map(), debug: [], relay: [], mihomo: new Map(), ruleSet: parseRules(), available: {}};
  const logs = join(home, ".lukou/logs");
  for (const file of segments(join(logs, "debug"), "extension")) {
    if (statSync(file).mtimeMs >= sinceMs) await readLines(file, r => { if (r.t >= sinceMs) sources.debug.push(r); });
  }
  for (const file of segments(join(logs, "debug"), "relay")) {
    if (statSync(file).mtimeMs >= sinceMs) await readLines(file, r => { if (r.t >= sinceMs) sources.relay.push(r); });
  }
  sources.debug.sort((x, y) => x.t - y.t);
  sources.requests = requestsFromDebug(sources.debug);
  const mihomoPath = join(home, ".lukou/runtime/mihomo.log");
  if (existsSync(mihomoPath)) sources.mihomo = parseMihomoLog(readFileSync(mihomoPath, "utf8"), sinceMs);
  const rulesPath = join(home, ".lukou/rules.conf");
  const selectorPath = join(home, ".lukou/selectors.json"), policyPath = join(home, ".lukou/policies.json");
  if (existsSync(rulesPath)) {
    let policies = null;
    for (const p of [selectorPath, policyPath]) {
      if (!existsSync(p)) continue;
      try { policies = JSON.parse(readFileSync(p, "utf8")); break; } catch { /* 没有分组文件也能诊断 */ }
    }
    sources.ruleSet = parseRules(readFileSync(rulesPath, "utf8"), policies);
  }
  sources.available = {debug: sources.debug.length > 0, relay: sources.relay.length > 0,
    mihomo: sources.mihomo.size > 0, rules: sources.ruleSet.rules.length > 0};
  return sources;
}

// ---- 单个请求的结局 ----
function outcomeOf(request, now) {
  if (request.phase === "cancelled" || request.phase === "blocked") return request.phase;
  if (request.phase === "failed") return "failed";
  if (request.phase === "pending" || request.phase === "interrupted")
    return now - request.startedAt >= stalledAfterMs ? "stalled" : "pending";
  if (request.statusCode >= 400) return "http";
  return "success";
}

const blank = host => ({host, requests: 0, outcomes: {}, types: {}, mediaAborted: 0, errors: {}, ids: new Set(), pageless: 0,
  slowRequests: [], route: null, relay: null, findings: [], list: [], segments: []});

// ---- 核心：把各数据源按主机关联，生成报告 ----
function diagnose(sources, options = {}) {
  const now = options.now ?? Date.now();
  const stallSeconds = options.stallSeconds ?? 10;
  // 页面的主机取自它的 main_frame 请求或扩展上报的 pageHost；窗口内没出现主文档的页面也能按 pageHost 归属。
  const pageHosts = new Map();
  for (const request of sources.requests.values()) {
    if (request.pageId && request.resourceType === "main_frame") pageHosts.set(request.pageId, request.host);
    else if (request.pageId && request.pageHost && !pageHosts.has(request.pageId)) pageHosts.set(request.pageId, request.pageHost);
  }
  const entries = [...sources.requests.values()].map(request => ({request,
    page: pageHosts.has(request.pageId) ? {id: request.pageId, host: pageHosts.get(request.pageId)} : null}));
  // 选页面：--page 按页面主机/标题；--host 取包含该主机请求的页面，用其余主机做对照。
  let pageIds = null;
  const pages = new Map();
  for (const entry of entries) if (entry.page) pages.set(entry.page.id, entry.page);
  if (options.page) {
    const needle = options.page.toLowerCase();
    pageIds = new Set([...pages.values()].filter(p => p.host.includes(needle)).map(p => p.id));
  } else if (options.host) {
    pageIds = new Set(entries.filter(e => e.page && hostMatches(e.request.host, options.host)).map(e => e.page.id));
  }
  const selected = entries.filter(e => !pageIds || (e.request.pageId && pageIds.has(e.request.pageId)));
  const hosts = new Map();
  const get = host => hosts.get(host) || (hosts.set(host, blank(host)), hosts.get(host));
  for (const entry of selected) {
    const {request} = entry, row = get(request.host), outcome = outcomeOf(request, now);
    row.requests++; row.ids.add(request.id.slice(0, 8).toLowerCase());
    row.list.push({t: request.startedAt, outcome, media: outcome === "cancelled" && mediaTypes.has(request.resourceType)});
    row.outcomes[outcome] = (row.outcomes[outcome] || 0) + 1;
    row.types[request.resourceType] = (row.types[request.resourceType] || 0) + 1;
    if (outcome === "cancelled" && mediaTypes.has(request.resourceType)) row.mediaAborted++;
    if (request.error) row.errors[request.error.replace(/^net::/, "")] = (row.errors[request.error.replace(/^net::/, "")] || 0) + 1;
    if (Number.isFinite(request.durationMs) && request.durationMs >= stalledAfterMs && !mediaTypes.has(request.resourceType) && request.resourceType !== "websocket") {
      row.slowRequests.push({ms: request.durationMs, status: request.statusCode, path: request.path || "/"});
    }
  }
  // 页面外（tabId<0 / 没有页面归属）的请求：只有 --host 或无过滤时按主机归入。
  const wantedHost = host => !options.host || hostMatches(host, options.host) || hosts.has(host);
  for (const entry of entries) {
    if (entry.request.pageId || !wantedHost(entry.request.host) || (options.page && !hosts.has(entry.request.host))) continue;
    const row = get(entry.request.host);
    row.pageless++;
    row.requests++; row.ids.add(entry.request.id.slice(0, 8).toLowerCase());
    const outcome = outcomeOf(entry.request, now);
    row.list.push({t: entry.request.startedAt, outcome, media: false});
    row.outcomes[outcome] = (row.outcomes[outcome] || 0) + 1;
  }

  // 播放器报告的视频问题，以及当时的嫌疑主机排名（扩展在调试模式下写入）。
  const wantedFrame = host => (!options.page && !options.host) || hosts.has(host)
    || (options.page && host?.includes(options.page.toLowerCase())) || (options.host && host && hostMatches(host, options.host));
  const video = [];
  for (const r of sources.debug) {
    if (!r.kind?.startsWith("video.") || !wantedFrame(r.host)) continue;
    if (r.kind === "video.problem") video.push({t: r.t, tab: r.tab, host: r.host, state: r.reason, suspects: []});
    else if (r.kind === "video.suspects" && video.length) {
      try { video.at(-1).suspects = JSON.parse(r.detail || "[]"); } catch { /* 截断的详情 */ }
    }
  }

  // 调试日志：按请求 ID 串起生命周期。
  const lifecycle = new Map();
  for (const r of sources.debug) {
    if (r.kind?.startsWith("video.")) continue;
    if (!r.host || !hosts.has(r.host) && !(options.host && hostMatches(r.host, options.host))) continue;
    const row = get(r.host);
    row.debug ??= {tabLess: 0, drops: [], retired: 0, orphans: 0, stalledEvents: 0};
    if (r.kind === "req.start" && r.tab < 0) row.debug.tabLess++;
    if (r.kind === "req.drop") row.debug.drops.push(r.reason);
    if (r.kind === "req.retire") row.debug.retired++;
    if (r.kind === "req.orphan") row.debug.orphans++;
    if (r.kind === "req.stalled") row.debug.stalledEvents++;
    if (r.rid) {
      const life = lifecycle.get(r.rid) || {host: r.host, type: r.type};
      if (r.kind === "req.start") life.start = r.t;
      if (r.kind === "req.headers") life.headers = r.t;
      if (r.kind === "req.end") { life.end = r.t; life.phase = r.phase; }
      lifecycle.set(r.rid, life);
    }
  }
  // 响应头已到但迟迟没结束；用中继字节佐证。
  const relayByHost = new Map();
  for (const r of sources.relay) {
    if (!r.host) continue;
    const list = relayByHost.get(r.host) || []; list.push(r); relayByHost.set(r.host, list);
  }
  for (const [host, row] of hosts) {
    const closes = (relayByHost.get(host) || []).filter(r => r.kind === "relay.close");
    const opens = (relayByHost.get(host) || []).filter(r => r.kind === "relay.open");
    if (closes.length || opens.length) {
      const down = closes.reduce((n, r) => n + (r.bytesDown || 0), 0);
      const first = closes.map(r => r.firstByteMs).filter(Number.isFinite).sort((a, b) => a - b);
      row.relay = {connections: Math.max(opens.length, closes.length), closed: closes.length, bytesDown: down,
        bytesUp: closes.reduce((n, r) => n + (r.bytesUp || 0), 0), zeroByte: closes.filter(r => !r.bytesDown).length,
        noFirstByte: closes.filter(r => r.firstByteMs == null).length, firstByteMedianMs: first.length ? first[first.length >> 1] : null,
        reasons: closes.reduce((m, r) => (m[r.closeReason || "?"] = (m[r.closeReason || "?"] || 0) + 1, m), {})};
    }
    const stuck = [...lifecycle.entries()].filter(([rid, l]) => l.host === host && l.headers && !l.end && row.ids.has(rid)
      && now - l.headers >= stallSeconds * 1000 && !mediaTypes.has(l.type) && l.type !== "websocket");
    row.bodyStalls = stuck.length;
    row.bodyStallLongest = stuck.length ? Math.max(...stuck.map(([, l]) => Math.round((now - l.headers) / 1000))) : 0;
  }

  // 路由证据：规则会随时间改变（用户中途加了规则），所以不能取「最新一条」。
  // 每个请求关联时间上最近的 mihomo 命中（同主机、±routeWindowMs），按路由分段。
  for (const [host, row] of hosts) {
    const log = (sources.mihomo.get(host) || []).slice().sort((a, b) => a.t - b.t);
    const sim = matchRule(host, sources.ruleSet);
    const current = {fallback: sim.fallback, group: sim.group};
    const lost = sources.mihomo.start > (row.list[0]?.t ?? Infinity);
    const simulated = {source: lost ? `mihomo.log 始于 ${clock(sources.mihomo.start)}，更早的命中已丢失；以下为当前 rules.conf 模拟，不代表当时` : "rules.conf 模拟（当前规则，非历史）", fallback: sim.fallback, rule: sim.fallback ? "Match" : sim.line,
      outbound: sim.target, group: sim.group};
    const segments = new Map();
    const segment = (key, route, t, item) => {
      const seg = segments.get(key) || {route, from: t, to: t, requests: 0, outcomes: {}, mediaAborted: 0, current};
      seg.from = Math.min(seg.from, t); seg.to = Math.max(seg.to, t);
      if (item) {
        seg.requests++; seg.outcomes[item.outcome] = (seg.outcomes[item.outcome] || 0) + 1;
        if (item.media) seg.mediaAborted++;
      }
      segments.set(key, seg); return seg;
    };
    const fromLog = e => {
      const fallback = e.rule === "Match";
      return {source: "mihomo.log", fallback, rule: e.detail ? `${e.rule}(${e.detail})` : e.rule, outbound: e.outbound,
        group: fallback ? null : sim.group};
    };
    for (const item of row.list) {
      let near = null, best = Infinity;
      for (const e of log) { const d = Math.abs(e.t - item.t); if (d < best) { best = d; near = e; } }
      if (near && best <= routeWindowMs) {
        const route = fromLog(near);
        segment(`${near.rule}|${near.detail}|${near.outbound}`, route, item.t, item);
      } else {
        segment("fallback-source", simulated, item.t, item);
      }
    }
    if (!row.list.length && log.length) segment("log", fromLog(log.at(-1)), log.at(-1).t, null);
    row.segments = [...segments.values()].sort((a, b) => a.from - b.from);
    for (const seg of row.segments) seg.connections = log.filter(e => e.t >= seg.from - routeWindowMs && e.t <= seg.to + routeWindowMs).length;
    // 主路由 = 问题最多的一段（没有问题则最近一段）。
    const badOf = seg => (seg.outcomes.failed || 0) + (seg.outcomes.stalled || 0) + (seg.mediaAborted >= mediaAbortThreshold ? seg.mediaAborted : 0);
    row.route = row.segments.slice().sort((a, b) => badOf(b) - badOf(a) || b.to - a.to)[0]?.route || simulated;
    row.suffix = registrableDomain(host);
    const direct = route => /^(DIRECT|直连)$/i.test(route?.outbound || "");
    for (const seg of row.segments) seg.isDirect = direct(seg.route);
    row.isDirect = direct(row.route);
  }

  // 启发式结论。
  const siblingVotes = new Map();
  for (const row of hosts.values()) for (const seg of row.segments) if (!seg.route.fallback && seg.route.group)
    siblingVotes.set(seg.route.group, (siblingVotes.get(seg.route.group) || 0) + seg.requests);
  const bestGroup = [...siblingVotes.entries()].sort((a, b) => b[1] - a[1])[0]?.[0] || null;
  for (const row of hosts.values()) {
    const say = (kind, text) => row.findings.push({kind, text});
    // 逐个路由分段判断：只有出问题的那一段（例如加规则之前）才算「缺少规则」。
    for (const seg of row.segments) {
      const trouble = (seg.outcomes.failed || 0) + (seg.outcomes.stalled || 0) > 0 || seg.mediaAborted >= mediaAbortThreshold || row.bodyStalls > 0;
      if (!trouble || !seg.route.fallback || !seg.isDirect) continue;
      const covered = seg.current.group && !seg.current.fallback ? `（当前 rules.conf 已覆盖：「${seg.current.group}」）` : "";
      const when = row.segments.length > 1 ? `${clock(seg.from)}–${clock(seg.to)} ` : "";
      if (bestGroup) say("missing-rule", `${when}可能缺少规则：建议 DOMAIN-SUFFIX,${row.suffix},${bestGroup}（该时段命中兜底 Match → DIRECT，同页其他域名走了「${bestGroup}」）${covered}`);
      else say("fallback-direct", `${when}请求异常且走兜底直连；同页没有其他走分组的域名可参考，请确认它是否本该走代理${covered}`);
    }
    if (row.mediaAborted >= mediaAbortThreshold)
      say("media-aborted", `媒体请求被反复中止 ${row.mediaAborted} 次（偶尔是拖动进度条，反复出现说明播放没成功）`);
    if (row.bodyStalls > 0) {
      const zero = row.relay && row.relay.bytesDown === 0;
      say("body-stall", `响应头已收到，但 ${row.bodyStalls} 个请求 ≥${stallSeconds}s（最长 ${row.bodyStallLongest}s）未结束`
        + (zero ? "，中继下行 0 字节：正文卡在路口之后（出口或源站）"
          : row.relay ? `，中继下行共 ${row.relay.bytesDown} 字节` : "（无中继数据佐证，开启调试模式可确认）"));
    } else if (row.relay && row.relay.connections >= 2 && row.relay.bytesDown === 0 && (row.relay.noFirstByte > 0 || row.relay.zeroByte > 0)) {
      say("relay-empty", `中继 ${row.relay.connections} 个连接没有收到任何下行字节（无首字节 ${row.relay.noFirstByte}）`);
    }
    if (row.pageless > 0 || row.debug?.tabLess > 0)
      say("service-worker", `${Math.max(row.pageless, row.debug?.tabLess || 0)} 个请求来自 Service Worker/后台（tabId<0），没有页面归属，不会出现在弹窗里`);
    if ((row.outcomes.stalled || 0) > 0 && !row.bodyStalls)
      say("stalled", `${row.outcomes.stalled} 个请求没有响应头也没有错误（疑似超时）`);
    if (row.debug?.drops.length) say("dropped", `${row.debug.drops.length} 个请求被扩展丢弃：${[...new Set(row.debug.drops)].slice(0, 2).join("；")}`);
    if (row.debug?.retired) say("retired", `${row.debug.retired} 个未完成请求因缓冲已满被合并为计数`);
  }
  return {video, now, pages: [...pageIds ?? []].map(id => pages.get(id)).filter(Boolean), hosts: [...hosts.values()].sort(order),
    available: sources.available, options};
}

const order = (a, b) => b.findings.length - a.findings.length || ((b.outcomes.failed || 0) + (b.outcomes.stalled || 0)) - ((a.outcomes.failed || 0) + (a.outcomes.stalled || 0)) || b.requests - a.requests;

const labels = {success: "成功", failed: "失败", http: "HTTP异常", cancelled: "已取消", blocked: "已拦截", stalled: "等待中", pending: "进行中"};
const size = n => n >= 1048576 ? `${(n / 1048576).toFixed(1)}MB` : n >= 1024 ? `${(n / 1024).toFixed(1)}KB` : `${n}B`;

export function render(report) {
  const out = [];
  const o = report.options;
  const since = new Date(report.now - o.sinceMs);
  out.push(`路口诊断 · ${o.page ? `页面含「${o.page}」` : o.host ? `主机 ${o.host}` : "全部页面"} · 最近 ${o.since} (自 ${since.toLocaleTimeString("zh-CN", {hour12: false})})`);
  const a = report.available;
  out.push(`数据源：调试日志（扩展请求） ${a.debug ? "✓" : "✗（未开启调试模式？touch ~/.lukou/debug）"} · 中继日志 ${a.relay ? "✓" : "✗"} · mihomo.log ${a.mihomo ? "✓" : "✗（窗口内无规则命中）"} · 规则 ${a.rules ? "✓" : "✗"}`);
  const shown = new Set();
  for (const page of report.pages) {
    const line = `页面：${page.host}`;
    if (shown.size < 6 && !shown.has(line)) { shown.add(line); out.push(line); }
  }
  if (!report.hosts.length) out.push("窗口内没有匹配的请求。可加大 --since，或确认浏览器扩展已连接。");
  for (const row of report.hosts) {
    out.push("", `■ ${row.host}  (${row.requests} 个请求)`);
    const outcomes = Object.entries(row.outcomes).map(([k, v]) => `${labels[k] || k} ${v}`).join(" · ");
    out.push(`  结局：${outcomes || "—"}${Object.keys(row.errors).length ? `  错误：${Object.entries(row.errors).map(([k, v]) => `${k}×${v}`).join(" ")}` : ""}`);
    out.push(`  类型：${Object.entries(row.types).map(([k, v]) => `${k} ${v}`).join(" · ") || "—"}`);
    for (const seg of row.segments) {
      const r = seg.route;
      const parts = Object.entries(seg.outcomes).map(([k, v]) => `${labels[k] || k} ${v}`).join(" · ");
      const range = row.segments.length > 1 ? `${clock(seg.from)}–${clock(seg.to)} ` : "";
      out.push(`  规则/出口：${range}${r.fallback ? "兜底 Match" : r.rule}${r.group ? `（分组「${r.group}」）` : ""} → ${r.outbound}${row.segments.length > 1 ? `：${parts}` : ""}   [${r.source}${seg.connections ? ` ×${seg.connections}` : ""}]`);
    }
    if (row.relay) {
      const x = row.relay;
      out.push(`  中继：${x.connections} 个连接 · ↓${size(x.bytesDown)} ↑${size(x.bytesUp)} · 零字节关闭 ${x.zeroByte} · 无首字节 ${x.noFirstByte}${x.firstByteMedianMs != null ? ` · 首字节中位 ${x.firstByteMedianMs}ms` : ""} · 关闭原因 ${Object.entries(x.reasons).map(([k, v]) => `${k}×${v}`).join(" ")}`);
    }
    if (row.slowRequests?.length) {
      const top = row.slowRequests.slice().sort((a, b) => b.ms - a.ms).slice(0, 3)
        .map(s => `${s.path} (${s.ms}ms${s.status ? ` HTTP ${s.status}` : ""})`).join("；");
      out.push(`  慢请求（≥${stalledAfterMs}ms 共 ${row.slowRequests.length} 次）：${top}`);
    }
    for (const finding of row.findings) out.push(`  ⚠ ${finding.text}`);
  }
  if (report.video.length) {
    out.push("", "▶ 视频问题（播放器报告）");
    for (const problem of report.video.slice(-6)) {
      out.push(`  ${clock(problem.t)} ${problem.host || "?"} · ${problem.state}`);
      problem.suspects.slice(0, 3).forEach((suspect, index) =>
        out.push(`    ${index ? "其他嫌疑" : "首要嫌疑"}：${suspect.host} · ${suspectRouteLabel(suspect)} · ${suspectReason(suspect)}`));
      if (!problem.suspects.length) out.push("    没有找到可疑的请求");
    }
  } else if (!report.available.debug) out.push("", "（视频问题需要调试模式：touch ~/.lukou/debug）");
  const total = report.hosts.reduce((n, row) => n + row.findings.length, 0);
  out.push("", total ? `共 ${total} 条发现。` : "没有发现明显问题。");
  return out.join("\n");
}

function parseArgs(argv) {
  const options = {since: "10m", stall: 10, home: homedir()};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--host") options.host = argv[++i]?.toLowerCase();
    else if (arg === "--page") options.page = argv[++i];
    else if (arg === "--since") options.since = argv[++i];
    else if (arg === "--stall") options.stall = Number(argv[++i]);
    else if (arg === "--home") options.home = argv[++i];
    else if (arg === "--json") options.json = true;
    else if (arg === "--help" || arg === "-h") options.help = true;
    else throw new Error(`未知参数 ${arg}`);
  }
  return options;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.help) {
    console.log("用法：lukou-diagnose.mjs [--host H | --page 子串] [--since 10m] [--stall 10] [--home DIR] [--json]");
    return;
  }
  const sinceMs = parseDuration(args.since), now = Date.now();
  const sources = await loadSources(args.home, now - sinceMs);
  const report = diagnose(sources, {host: args.host, page: args.page, now, stallSeconds: args.stall, since: args.since, sinceMs});
  if (args.json) {
    console.log(JSON.stringify({...report, hosts: report.hosts.map(row => ({...row, ids: undefined}))}, null, 2));
  } else console.log(render(report));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => { console.error(`lukou-diagnose: ${error.message}`); process.exit(1); });
}
