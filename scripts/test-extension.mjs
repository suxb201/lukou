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
