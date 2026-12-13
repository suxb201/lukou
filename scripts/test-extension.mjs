#!/usr/bin/env node
import test from "node:test";
import assert from "node:assert/strict";
import { ObservationTracker, iconState } from "../browser-extension/core.mjs";
import { policyStyle, summarizePage, suspectReason, suspectRouteLabel } from "../browser-extension/request-summary.mjs";

test("ObservationTracker: tracks request lifecycle and slowAbort", () => {
  const tracker = new ObservationTracker("test-session");
  const page = tracker.seedDocument({ tabId: 1, url: "https://example.com/", now: 1000 });
  assert.equal(page.host, "example.com");

  tracker.beforeRequest({ requestId: "req-1", tabId: 1, url: "https://cdn.example.com/app.js", type: "script" }, 1000);
  const done = tracker.finished({ requestId: "req-1", type: "script" }, { phase: "failed", errorCode: "net::ERR_ABORTED" }, 3500);
  assert.equal(done.phase, "cancelled");
  assert.equal(done.slowAbort, true);
});

test("ObservationTracker: marks stalled pending requests", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 2, url: "https://example.org/", now: 1000 });
  tracker.beforeRequest({ requestId: "req-stall", tabId: 2, url: "https://api.example.org/v1", type: "xmlhttprequest" }, 1000);

  assert.equal(tracker.markStalled(2000), false);
  assert.equal(tracker.markStalled(4500), true);
  const alerts = tracker.tabAlerts();
  assert.equal(alerts.get(2)?.stalled, 1);
});

test("ObservationTracker: save() stays compact below session storage quota", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 3, url: "https://example.net/", now: 1000 });
  for (let i = 0; i < 800; i++) {
    tracker.beforeRequest({
      requestId: `r-${i}`,
      tabId: 3,
      url: `https://static.example.net/${"x".repeat(220)}?token=${i}`,
      type: "image",
    }, 1000 + i);
  }
  const saved = tracker.save();
  assert.ok(saved.events.length <= 400);
  const bytes = JSON.stringify(saved).length;
  assert.ok(bytes <= 310_000, `expected <= 310KB, got ${bytes}`);
});

test("ObservationTracker: pruneTabs removes closed/stale tab IDs", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 10, url: "https://live.example.com/" });
  tracker.seedDocument({ tabId: 11, url: "https://stale.example.com/" });
  assert.equal(tracker.pruneTabs(new Set([10])), true);
  assert.equal(tracker.current.has(10), true);
  assert.equal(tracker.current.has(11), false);
});

test("iconState: reflects offline, failed, waiting, and healthy states", () => {
  assert.equal(iconState({ online: false, enabled: true }), "off");
  assert.equal(iconState({ online: true, enabled: false }), "off");
  assert.equal(iconState({ online: true, enabled: true, failures: 1 }), "bad");
  assert.equal(iconState({ online: true, enabled: true, video: true }), "bad");
  assert.equal(iconState({ online: true, enabled: true, waiting: 2 }), "wait");
  assert.equal(iconState({ online: true, enabled: true }), "ok");
});

test("request-summary: neutral group styling and route summaries", () => {
  assert.equal(policyStyle({ label: "通用代理", kind: "group" }).tone, "green");
  assert.equal(policyStyle({ label: "DIRECT", kind: "direct" }).tone, "direct");
  assert.equal(policyStyle({ label: "REJECT", kind: "reject" }).tone, "reject");
  assert.ok(["teal", "blue", "purple", "amber", "green"].includes(policyStyle({ label: "CustomGroup", kind: "group" }).tone));

  assert.equal(suspectRouteLabel({ kind: "proxy", path: ["GroupA", "Node-1"] }), "GroupA → Node-1");
  assert.equal(suspectReason({ failed: 1, lastError: "ERR_TIMED_OUT" }), "ERR_TIMED_OUT");

  const routes = new Map([
    ["api.example.com", { host: "api.example.com", suffix: "example.com", kind: "proxy", label: "GroupA", targetId: "group:a", path: ["GroupA", "Node-1"] }],
  ]);
  const summary = summarizePage({
    page: { pageId: "p1", host: "example.com" },
    events: [{ host: "api.example.com", phase: "failed", errorCode: "net::ERR_TIMED_OUT" }],
    rolledUp: null,
    routes,
    video: null,
    memorySeen: {},
  });
  assert.equal(summary.counts.failed, 1);
  assert.equal(summary.rows[0].suffix, "example.com");
  assert.equal(summary.rows[0].severity, "fail");
});

test("ObservationTracker: main_frame failure promotes page so popup & badge show the failed host, while download cancel preserves current page", () => {
  const tracker = new ObservationTracker("test-session");
  const first = tracker.seedDocument({ tabId: 5, url: "https://working.example.com/", now: 1000 });
  assert.equal(first.host, "working.example.com");

  // 1. Download click cancels main_frame -> must NOT replace current page
  tracker.beforeNavigate({ tabId: 5, frameId: 0, url: "https://dl.example.com/file.zip", now: 2000 });
  tracker.beforeRequest({ requestId: "dl-1", tabId: 5, url: "https://dl.example.com/file.zip", type: "main_frame" }, 2000);
  tracker.finished({ requestId: "dl-1", type: "main_frame" }, { phase: "failed", errorCode: "net::ERR_ABORTED" }, 2100);
  assert.equal(tracker.pageForTab(5)?.host, "working.example.com");
  assert.equal(tracker.navigating.has(5), false);

  // 2. Navigating to blocked site fails with timeout -> promotes failed page to current so popup shows it
  tracker.beforeNavigate({ tabId: 5, frameId: 0, url: "https://blocked.example.tv/", now: 3000 });
  tracker.beforeRequest({ requestId: "blk-1", tabId: 5, url: "https://blocked.example.tv/", type: "main_frame" }, 3000);
  // While still pending at +2s, tabAlerts must report stalled on navigating tab
  assert.equal(tracker.markStalled(5200), true);
  assert.equal(tracker.tabAlerts().get(5)?.stalled, 1);
  tracker.finished({ requestId: "blk-1", type: "main_frame" }, { phase: "failed", errorCode: "net::ERR_CONNECTION_TIMED_OUT" }, 8000);
  assert.equal(tracker.pageForTab(5)?.host, "blocked.example.tv");
  assert.equal(tracker.tabAlerts().get(5)?.failed, 1);
});

test("ObservationTracker: long-lived websocket and streaming media are exempt from stall/transferStalled", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 6, url: "https://video.example.com/", now: 1000 });
  tracker.beforeRequest({ requestId: "ws-1", tabId: 6, url: "wss://ws.example.com/live", type: "websocket" }, 1000);
  tracker.headersReceived({ requestId: "ws-1", statusCode: 101, responseHeaders: [] });
  tracker.beforeRequest({ requestId: "vid-1", tabId: 6, url: "https://cdn.example.com/stream.mp4", type: "media" }, 1000);
  tracker.headersReceived({ requestId: "vid-1", statusCode: 206, responseHeaders: [{ name: "Content-Type", value: "video/mp4" }] });

  assert.equal(tracker.markStalled(30_000), false);
  const alerts = tracker.tabAlerts().get(6);
  assert.equal(alerts?.failed, 0);
  assert.equal(alerts?.stalled, 0);
});

test("ObservationTracker: duplicate requestId retires previous pending event without leaking orphans", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 7, url: "https://shop.example.cn/", now: 1000 });
  const first = tracker.beforeRequest({ requestId: "dup-1", tabId: 7, url: "https://ads.example.cn/ad.gif", type: "image" }, 1000);
  const second = tracker.beforeRequest({ requestId: "dup-1", tabId: 7, url: "https://ads.example.cn/ad.gif", type: "image" }, 1005);
  assert.equal(first.phase, "cancelled");
  assert.equal(tracker.pendingIds.has(first.id), false);
  assert.equal(tracker.pendingIds.has(second.id), true);

  tracker.finished({ requestId: "dup-1", type: "image" }, { phase: "failed", errorCode: "net::ERR_BLOCKED_BY_CLIENT" }, 1010);
  assert.equal(tracker.pendingIds.size, 0);
  assert.equal(tracker.markStalled(10_000), false);
  assert.equal(tracker.tabAlerts().get(7)?.stalled, 0);
});

test("ObservationTracker: restore() expires stale orphaned pending events instead of leaking zombies", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 8, url: "https://site.example.com/", now: 1000 });
  tracker.beforeRequest({ requestId: "live-1", tabId: 8, url: "https://site.example.com/a.js", type: "script" }, 50_000);
  const saved = tracker.save();

  // Restore 2s later: live request still tracked in byReq + pendingIds
  const t1 = new ObservationTracker();
  t1.restore(structuredClone(saved), 52_000);
  assert.equal(t1.pendingIds.size, 1);
  assert.ok(t1.byReq.has("live-1"));

  // Restore 30s later: stale pending event is retired as cancelled
  const t2 = new ObservationTracker();
  t2.restore(structuredClone(saved), 80_000);
  assert.equal(t2.pendingIds.size, 0);
});

test("ObservationTracker: ERR_CACHE_MISS, ERR_BLOCKED_BY_ORB, and ERR_NETWORK_CHANGED never raise failure alerts", () => {
  const tracker = new ObservationTracker("test-session");
  tracker.seedDocument({ tabId: 9, url: "https://shop.example.cn/item", now: 1000 });

  tracker.beforeRequest({ requestId: "cache-1", tabId: 9, url: "https://img.example.cn/a.jpg", type: "image" }, 1000);
  const c1 = tracker.finished({ requestId: "cache-1", type: "image" }, { phase: "failed", errorCode: "net::ERR_CACHE_MISS" }, 4000);
  assert.equal(c1.phase, "cancelled");
  assert.equal(c1.slowAbort, false);

  tracker.beforeRequest({ requestId: "orb-1", tabId: 9, url: "https://static.example.cn/b.js", type: "script" }, 1000);
  const c2 = tracker.finished({ requestId: "orb-1", type: "script" }, { phase: "failed", errorCode: "net::ERR_BLOCKED_BY_ORB" }, 1050);
  assert.equal(c2.phase, "blocked");

  tracker.beforeRequest({ requestId: "net-1", tabId: 9, url: "https://api.example.cn/ping", type: "xmlhttprequest" }, 1000);
  const c3 = tracker.finished({ requestId: "net-1", type: "xmlhttprequest" }, { phase: "failed", errorCode: "net::ERR_NETWORK_CHANGED" }, 3500);
  assert.equal(c3.phase, "cancelled");
  assert.equal(c3.slowAbort, false);

  const alerts = tracker.tabAlerts().get(9);
  assert.equal(alerts?.failed, 0);
  assert.equal(alerts?.stalled, 0);
});
