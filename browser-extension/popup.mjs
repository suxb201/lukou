import { BUILD_ID } from "./build-id.mjs";
import { policyLabel, policyTone, suspectReason, suspectRouteLabel } from "./request-summary.mjs";

const els = {
  status: document.getElementById("status"),
  mode: document.getElementById("mode"),
  host: document.getElementById("page-host"),
  counts: document.getElementById("counts"),
  list: document.getElementById("rows"),
  error: document.getElementById("error"),
  refresh: document.getElementById("refresh"),
};

let state = null;
let lastPageId = null;
let expanded = new Set();
let memorySeen = {};
let editingSelect = null;
let refreshQueued = false;

async function refresh(forceRoutes = false) {
  if (editingSelect) { refreshQueued = true; return; }
  try {
    const snap = await chrome.runtime.sendMessage({ type: "snapshot", memorySeen, refreshRoutes: forceRoutes });
    if (!snap || snap.error === "unknown_message" || (snap.buildId && snap.buildId !== BUILD_ID) || !("buildId" in snap)) {
      showReloadBanner();
      return;
    }
    if (snap.error) { showError(snap.error); return; }
    clearError();
    state = snap;
    const nextPageId = snap.page?.pageId || null;
    if (nextPageId !== lastPageId) {
      lastPageId = nextPageId;
      memorySeen = {};
    }
    if (nextPageId) {
      for (const r of snap.rows || []) {
        if (r.severity === "fail") memorySeen[r.suffix] = { severity: "fail", targetId: r.route?.targetId };
      }
    }
    render();
  } catch (err) {
    showError(String(err?.message || err));
  }
}

function render() {
  if (!state) return;
  els.status.textContent = !state.enabled ? "已暂停" : state.online ? "已连接" : "路口离线";
  els.status.dataset.online = String(Boolean(state.online && state.enabled));
  els.mode.value = state.routingMode || "rule";
  els.mode.disabled = !state.online;
  els.host.textContent = state.page?.host || "无观察页面";

  const c = state.counts || {};
  els.counts.innerHTML = [
    ["总计", c.total || 0, ""],
    ["成功", c.success || 0, "ok"],
    ["失败", c.failed || 0, c.failed ? "fail" : ""],
    ["等待", c.stalled || 0, c.stalled ? "wait" : ""],
    ["HTTP", c.http || 0, c.http ? "http" : ""],
    ["拦截", c.blocked || 0, ""],
  ].map(([k, v, cls]) => `<span class="stat ${cls}"><b>${v}</b>${k}</span>`).join("");

  const targets = state.routingTargets || [];
  const optionsHtml = targets.map(t => `<option value="${esc(t.id)}">${esc(policyLabel(t))}</option>`).join("");
  const defaultGroup = targets.find(t => t.isDefault) || targets.find(t => t.kind === "group");

  els.list.innerHTML = "";
  const frag = document.createDocumentFragment();
  for (const row of state.rows || []) {
    frag.appendChild(renderRow(row, { scope: "suffix", targets, optionsHtml, defaultGroup }));
    if (expanded.has(row.suffix) && row.hosts.length > 1) {
      for (const sub of row.hosts) {
        frag.appendChild(renderRow({
          suffix: sub.host,
          total: sub.total,
          severity: sub.failed ? "fail" : sub.stalled ? "wait" : sub.http ? "http" : "ok",
          reason: suspectReason(sub) || "正常",
          mixed: false,
          route: sub.route,
          isFallback: Boolean(sub.route?.isFallback),
          hosts: [sub],
        }, { scope: "host", targets, optionsHtml, defaultGroup, isSub: true }));
      }
    }
  }
  els.list.appendChild(frag);
}

function renderRow(row, { scope, targets, optionsHtml, defaultGroup, isSub = false }) {
  const div = document.createElement("div");
  div.className = `row sev-${row.severity}${isSub ? " sub" : ""}`;

  const left = document.createElement("div");
  left.className = "host-cell";
  const canExpand = !isSub && row.hosts.length > 1;
  const isTemp = Boolean(row.route?.isTemporary);
  const exitPath = row.route?.path?.length > 1 ? ` · ${row.route.path[row.route.path.length - 1]}` : "";
  const tempBadge = isTemp ? `<span class="temp-tag">临时</span>` : "";
  left.innerHTML = `<span class="domain">${canExpand ? (expanded.has(row.suffix) ? "▾ " : "▸ ") : ""}${esc(row.suffix)}${tempBadge}</span><span class="meta">${row.total} · ${esc(row.reason)}${esc(exitPath)}</span>`;
  if (canExpand) {
    left.classList.add("clickable");
    left.addEventListener("click", () => {
      if (expanded.has(row.suffix)) expanded.delete(row.suffix); else expanded.add(row.suffix);
      render();
    });
  }

  const right = document.createElement("div");
  right.className = "controls";

  const sel = document.createElement("select");
  sel.className = "policy";
  const currentId = row.mixed ? "" : (row.route?.targetId || "");
  sel.innerHTML = (row.mixed ? `<option value="">混合</option>` : !currentId ? `<option value="">未确认</option>` : "") + optionsHtml;
  sel.value = currentId;
  sel.title = suspectRouteLabel(row.route);
  sel.dataset.tone = row.mixed ? "mixed" : policyTone(row.route || { label: "未确认" });
  if (row.isFallback || isTemp) sel.dataset.fallback = "true";
  sel.disabled = !state.online || !targets.length;

  sel.addEventListener("focus", () => { editingSelect = sel; });
  sel.addEventListener("blur", () => {
    if (editingSelect === sel) editingSelect = null;
    if (refreshQueued) { refreshQueued = false; refresh(); }
  });
  sel.addEventListener("change", () => applyRoute(sel, row.suffix, sel.value, scope));
  right.appendChild(sel);

  if (!isSub && isTemp && row.route?.targetId) {
    const pin = document.createElement("button");
    pin.className = "quick-btn pin";
    pin.textContent = "固定";
    pin.title = "将此临时智能代理规则永久写入 rules.conf";
    pin.disabled = !state.online;
    pin.addEventListener("click", e => {
      e.stopPropagation();
      applyRoute(sel, row.suffix, row.route.targetId, "suffix");
    });
    right.appendChild(pin);
  } else if (!isSub && defaultGroup && row.route?.kind !== "proxy") {
    const quick = document.createElement("button");
    quick.className = "quick-btn";
    quick.textContent = "代理";
    quick.disabled = !state.online;
    quick.addEventListener("click", e => {
      e.stopPropagation();
      applyRoute(sel, row.suffix, defaultGroup.id, "suffix");
    });
    right.appendChild(quick);
  }

  div.append(left, right);
  return div;
}

async function applyRoute(selectEl, host, targetId, scope) {
  if (!targetId || !state?.page?.pageId) return;
  selectEl.disabled = true;
  clearError();
  try {
    const res = await chrome.runtime.sendMessage({
      type: "setResourceRoute",
      pageId: state.page.pageId,
      host,
      targetId,
      scope,
    });
    if (!res?.ok) {
      showError(res?.error === "offline" ? "路口未连接" : `保存失败：${res?.error || "未知错误"}`);
    } else {
      delete memorySeen[host];
    }
  } catch (err) {
    showError(String(err?.message || err));
  } finally {
    editingSelect = null;
    selectEl.disabled = false;
    await refresh();
  }
}

function showReloadBanner() {
  els.error.innerHTML = `扩展后台已更新 <button id="reload-ext" type="button" class="quick-btn" style="margin-left:8px">重新加载</button>`;
  els.error.hidden = false;
  document.getElementById("reload-ext")?.addEventListener("click", e => {
    e.stopPropagation();
    chrome.runtime.reload();
  });
}

function showError(msg) {
  els.error.textContent = msg;
  els.error.hidden = false;
}

function clearError() {
  els.error.hidden = true;
  els.error.textContent = "";
}

els.error.addEventListener("click", clearError);
els.refresh.addEventListener("click", () => refresh(true));
els.mode.addEventListener("change", async () => {
  clearError();
  const res = await chrome.runtime.sendMessage({ type: "setMode", mode: els.mode.value });
  if (!res?.ok) showError(res?.error === "offline" ? "路口未连接" : `切换模式失败：${res?.error}`);
  await refresh();
});

chrome.runtime.onMessage.addListener(msg => {
  if (msg?.type === "lukou.changed") refresh();
});

function esc(s) {
  return String(s).replace(/[&<>"']/g, ch => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#39;" }[ch]));
}

refresh(true);
setInterval(() => refresh(false), 3000);
