import LukouKit
import SwiftUI

struct RulesView: View {
  let model: AppModel

  private enum RuleLane: Hashable { case all, group(String), direct, reject, unknown }

  @State private var lane: RuleLane = .all
  @State private var searchText = ""
  @State private var selectedRuleIDs: Set<Int> = []
  @State private var sortOrder: [KeyPathComparator<RoutingRule>] = [.init(\.id, order: .forward)]
  @State private var newType = "DOMAIN-SUFFIX"
  @State private var newPayload = ""
  @State private var allLaneTarget: ProxyRouteTarget?
  @State private var composerError: String?
  @State private var editingRule: RoutingRule?
  @State private var showingFindings = false

  private var knownGroupLower: Set<String> {
    Set(model.proxyGroups.map { $0.name.lowercased() })
  }

  private var currentTarget: ProxyRouteTarget {
    switch lane {
    case .group(let id): return .group(id)
    case .direct: return .direct
    case .reject: return .reject
    default:
      if let chosen = allLaneTarget {
        if case .group(let gid) = chosen, !model.proxyGroups.contains(where: { $0.id == gid }) {
          return model.defaultGroup.map { .group($0.id) } ?? .direct
        }
        return chosen
      }
      return model.defaultGroup.map { .group($0.id) } ?? .direct
    }
  }

  private var displayedRules: [RoutingRule] {
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let nonFallback = model.parsedRules.filter { !$0.isFallback }
    let base: [RoutingRule]
    if !q.isEmpty {
      // Searching searches across ALL rules so users always find what they want immediately
      base = nonFallback.filter {
        $0.payload.lowercased().contains(q) || $0.target.lowercased().contains(q) || $0.type.lowercased().contains(q)
      }
    } else {
      switch lane {
      case .all: base = nonFallback
      case .group(let id):
        let gName = model.proxyGroups.first { $0.id == id }?.name ?? ""
        base = nonFallback.filter { $0.target.caseInsensitiveCompare(gName) == .orderedSame }
      case .direct: base = nonFallback.filter { $0.target.uppercased() == "DIRECT" }
      case .reject: base = nonFallback.filter { $0.target.uppercased().hasPrefix("REJECT") }
      case .unknown:
        base = nonFallback.filter { !$0.isBuiltinTarget && !knownGroupLower.contains($0.target.lowercased()) }
      }
    }
    return base.sorted(using: sortOrder)
  }

  private var findingMap: [Int: [RuleFinding]] {
    Dictionary(grouping: model.ruleFindings, by: \.ruleID)
  }

  var body: some View {
    HSplitView {
      sidebar.frame(minWidth: 195, idealWidth: 225, maxWidth: 260)
      detailPane.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .navigationTitle("规则")
    .onChange(of: model.proxyGroups) { _, groups in
      if case .group(let id) = lane, !groups.contains(where: { $0.id == id }) {
        lane = .all
      }
    }
    .sheet(item: $editingRule) { rule in
      RuleEditorSheet(model: model, rule: rule)
    }
  }

  private var sidebar: some View {
    let nonFallback = model.parsedRules.filter { !$0.isFallback }
    let unknownCount = nonFallback.filter { !$0.isBuiltinTarget && !knownGroupLower.contains($0.target.lowercased()) }.count

    return List(selection: $lane) {
      Section {
        laneRow("全部规则", symbol: "tray.full", tint: LukouPalette.accent, count: nonFallback.count)
          .tag(RuleLane.all)
      }

      Section("用途分组") {
        ForEach(model.proxyGroups) { g in
          let style = GroupBadge.style(for: g.name)
          let count = nonFallback.filter { $0.target.caseInsensitiveCompare(g.name) == .orderedSame }.count
          laneRow(style.label, symbol: style.symbol, tint: style.tint, count: count)
            .tag(RuleLane.group(g.id))
        }
      }

      Section("内置动作") {
        laneRow("DIRECT", symbol: "arrow.right", tint: LukouPalette.muted,
          count: nonFallback.filter { $0.target.uppercased() == "DIRECT" }.count)
          .tag(RuleLane.direct)
        laneRow("REJECT", symbol: "xmark.octagon", tint: LukouPalette.red,
          count: nonFallback.filter { $0.target.uppercased().hasPrefix("REJECT") }.count)
          .tag(RuleLane.reject)
        if unknownCount > 0 {
          laneRow("未知目标", symbol: "exclamationmark.triangle", tint: LukouPalette.amber, count: unknownCount)
            .tag(RuleLane.unknown)
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("兜底 FINAL").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Menu(model.fallbackTargetName) {
            ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: model.fallbackTargetName) { target in
              Task { await model.setFallback(to: target) }
            }
          }
          .controlSize(.small)
          .fixedSize()
        }
        if !model.ruleFindings.isEmpty {
          Button { showingFindings.toggle() } label: {
            Label("规则体检（\(model.ruleFindings.count)）", systemImage: "checkmark.shield")
              .frame(maxWidth: .infinity)
          }
          .controlSize(.small)
          .popover(isPresented: $showingFindings) {
            RuleFindingsPopover(model: model)
          }
        }
      }
      .padding(10)
      .background(.bar)
    }
  }

  private func laneRow(_ title: String, symbol: String, tint: Color, count: Int) -> some View {
    HStack {
      Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
      Spacer()
      Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
  }

  private var detailPane: some View {
    let rows = displayedRules
    let findings = findingMap

    return VStack(spacing: 0) {
      // Top bar: group node switcher + search + quick add
      HStack(spacing: 10) {
        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          case .group(let id) = lane, let g = model.proxyGroups.first(where: { $0.id == id })
        {
          let style = GroupBadge.style(for: g.name)
          Label(style.label, systemImage: style.symbol).font(.headline).foregroundStyle(style.tint)
          GroupNodeMenu(model: model, group: g)
        } else {
          Text(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? laneTitle : "搜索结果（\(rows.count)）").font(.headline)
        }

        Spacer()

        TextField("搜索域名 / 分组", text: $searchText)
          .textFieldStyle(.roundedBorder)
          .frame(width: 210)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      // Inline quick-add rule composer
      HStack(spacing: 8) {
        Picker("", selection: $newType) {
          Text("DOMAIN-SUFFIX").tag("DOMAIN-SUFFIX")
          Text("DOMAIN").tag("DOMAIN")
          Text("DOMAIN-KEYWORD").tag("DOMAIN-KEYWORD")
          Text("IP-CIDR").tag("IP-CIDR")
          Text("IP-CIDR6").tag("IP-CIDR6")
        }
        .labelsHidden()
        .frame(width: 145)

        TextField(
          newType.hasPrefix("IP-CIDR") ? "如 198.51.100.0/24" : "输入域名或粘贴链接（如 example.com）",
          text: $newPayload
        )
        .textFieldStyle(.roundedBorder)
        .onSubmit { submitNewRule() }

        if case .all = lane {
          Picker("", selection: Binding(
            get: { currentTarget },
            set: { allLaneTarget = $0 }
          )) {
            ForEach(model.proxyGroups) { Text($0.name).tag(ProxyRouteTarget.group($0.id)) }
            Text("DIRECT").tag(ProxyRouteTarget.direct)
            Text("REJECT").tag(ProxyRouteTarget.reject)
          }
          .labelsHidden()
          .fixedSize()

          Button("添加") { submitNewRule() }
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .disabled(newPayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else {
          Button("添加到「\(model.targetName(for: currentTarget))」") { submitNewRule() }
            .buttonStyle(.bordered)
            .fixedSize()
            .disabled(newPayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(.horizontal, 14)
      .padding(.bottom, 8)

      if let err = composerError {
        Text(err).font(.caption).foregroundStyle(LukouPalette.red)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 14)
          .padding(.bottom, 6)
      }

      if !selectedRuleIDs.isEmpty {
        HStack(spacing: 10) {
          Text("已选 \(selectedRuleIDs.count) 条").font(.caption).foregroundStyle(.secondary)
          Menu("移动到…") {
            ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: nil) { target in
              let ids = selectedRuleIDs
              selectedRuleIDs.removeAll()
              Task { await model.moveRules(ids: ids, to: target) }
            }
          }
          .controlSize(.small)
          .fixedSize()
          Button("删除所选", role: .destructive) {
            let ids = selectedRuleIDs
            selectedRuleIDs.removeAll()
            Task { await model.deleteRules(ids: ids) }
          }
          .controlSize(.small)
          .fixedSize()
          Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.3))
      }

      Divider()

      Table(rows, selection: $selectedRuleIDs, sortOrder: $sortOrder) {
        TableColumn("#", value: \.id) { r in
          Text("\(r.id + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .width(44)

        TableColumn("类型", value: \.type) { r in
          Text(r.type).font(.caption.monospaced()).foregroundStyle(.secondary)
        }
        .width(116)

        TableColumn("匹配内容", value: \.payload) { r in
          HStack(spacing: 6) {
            Text(r.payload).lineLimit(1)
            if let list = findings[r.id], let top = list.max(by: { $0.severity < $1.severity }) {
              Image(systemName: top.severity == .error ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(top.severity == .error ? LukouPalette.red : LukouPalette.amber)
                .help(list.map(\.message).joined(separator: "\n"))
            }
          }
        }
        .width(min: 200, ideal: 280)

        TableColumn("去向", value: \.target) { r in
          let style = GroupBadge.style(for: r.target)
          Menu {
            ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: r.target) { target in
              Task { await model.moveRules(ids: [r.id], to: target) }
            }
          } label: {
            Text(style.label).foregroundStyle(style.tint)
          }
          .menuStyle(.borderlessButton)
        }
        .width(min: 110, ideal: 135)
      }
      .alternatingRowBackgrounds(.disabled)
      .contextMenu(forSelectionType: Int.self) { ids in
        if ids.count == 1, let id = ids.first, let rule = model.parsedRules.first(where: { $0.id == id }) {
          Button("编辑规则…") { editingRule = rule }
        }
        Menu("移动到") {
          ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: nil) { target in
            Task { await model.moveRules(ids: ids, to: target) }
          }
        }
        Divider()
        Button("删除", role: .destructive) {
          selectedRuleIDs.removeAll()
          Task { await model.deleteRules(ids: ids) }
        }
      } primaryAction: { ids in
        if let id = ids.first, let rule = model.parsedRules.first(where: { $0.id == id }) {
          editingRule = rule
        }
      }
      .onDeleteCommand {
        guard !selectedRuleIDs.isEmpty else { return }
        let ids = selectedRuleIDs
        selectedRuleIDs.removeAll()
        Task { await model.deleteRules(ids: ids) }
      }
    }
  }

  private var laneTitle: String {
    switch lane {
    case .all: "全部规则"
    case .group(let id): model.proxyGroups.first { $0.id == id }?.name ?? "规则"
    case .direct: "DIRECT 直连"
    case .reject: "REJECT 拒绝"
    case .unknown: "未知目标"
    }
  }

  private func submitNewRule() {
    composerError = nil
    let payload = newPayload
    let opts = newType.hasPrefix("IP-CIDR") ? ["no-resolve"] : []
    Task {
      let err = await model.addRule(type: newType, payload: payload, target: currentTarget, options: opts)
      if let err { composerError = err } else { newPayload = "" }
    }
  }
}

private struct RuleEditorSheet: View {
  let model: AppModel
  let rule: RoutingRule
  @Environment(\.dismiss) private var dismiss

  @State private var type: String
  @State private var payload: String
  @State private var target: ProxyRouteTarget
  @State private var errorMessage: String?

  init(model: AppModel, rule: RoutingRule) {
    self.model = model; self.rule = rule
    _type = State(initialValue: rule.type)
    _payload = State(initialValue: rule.payload)
    if rule.target.uppercased() == "DIRECT" {
      _target = State(initialValue: .direct)
    } else if rule.target.uppercased().hasPrefix("REJECT") {
      _target = State(initialValue: .reject)
    } else if let g = model.proxyGroups.first(where: { $0.name.caseInsensitiveCompare(rule.target) == .orderedSame }) {
      _target = State(initialValue: .group(g.id))
    } else {
      _target = State(initialValue: model.defaultGroup.map { .group($0.id) } ?? .direct)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("编辑规则 #\(rule.id + 1)").font(.headline)
      Form {
        Picker("类型", selection: $type) {
          Text("DOMAIN-SUFFIX").tag("DOMAIN-SUFFIX")
          Text("DOMAIN").tag("DOMAIN")
          Text("DOMAIN-KEYWORD").tag("DOMAIN-KEYWORD")
          Text("IP-CIDR").tag("IP-CIDR")
          Text("IP-CIDR6").tag("IP-CIDR6")
        }
        TextField("匹配内容", text: $payload)
        Picker("去向", selection: $target) {
          ForEach(model.proxyGroups) { Text($0.name).tag(ProxyRouteTarget.group($0.id)) }
          Text("DIRECT").tag(ProxyRouteTarget.direct)
          Text("REJECT").tag(ProxyRouteTarget.reject)
        }
      }
      .formStyle(.grouped)
      .fixedSize(horizontal: false, vertical: true)
      if let err = errorMessage { Text(err).foregroundStyle(LukouPalette.red).font(.callout) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存") {
          Task {
            let err = await model.updateRule(id: rule.id, type: type, payload: payload, target: target)
            if let err { errorMessage = err } else { dismiss() }
          }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(18)
    .frame(width: 440)
  }
}

private struct RuleFindingsPopover: View {
  let model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("规则体检（\(model.ruleFindings.count)）").font(.headline)
        Spacer()
        if model.ruleFindings.contains(where: { $0.kind == .duplicate || $0.kind == .shadowedBySuffix }) {
          Button("一键清理冗余") { Task { await model.removeRedundantRules() } }
            .controlSize(.small)
        }
      }
      List(model.ruleFindings) { f in
        VStack(alignment: .leading, spacing: 2) {
          Text("第 \(f.ruleID + 1) 行").font(.caption.weight(.semibold))
            .foregroundStyle(f.severity == .error ? LukouPalette.red : LukouPalette.amber)
          Text(f.message).font(.caption)
        }
      }
      .frame(width: 360, height: 240)
    }
    .padding(12)
  }
}
