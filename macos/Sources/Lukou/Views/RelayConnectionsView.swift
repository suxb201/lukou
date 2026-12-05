import LukouKit
import SwiftUI

struct RelayConnectionsView: View {
  let model: AppModel

  private enum FilterTab: Hashable { case all, failed, direct, group(String) }

  @State private var filterTab: FilterTab = .all
  @State private var searchText = ""
  @State private var selectedID: UUID?
  @State private var sortOrder: [KeyPathComparator<Row>] = [.init(\.startedAt, order: .reverse)]

  struct Row: Identifiable {
    let id: UUID
    let connection: RelayConnection
    let startedAt: Date
    let host: String
    let port: Int
    let routeGroup: String
    let exitNode: String
    let status: RelayRowStatus
    let statusRank: Int
    let firstByteMs: Int
    let proto: String
    let processName: String
  }

  private var filteredRows: [Row] {
    let now = Date()
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    let rows = model.relayConnections.compactMap { conn -> Row? in
      let chain = model.friendlyChain(for: conn)
      let routeGroup = chain.first ?? (conn.isDirectRoute ? "DIRECT" : "—")
      let exitNode = chain.last ?? routeGroup
      let status = RelayRowStatus.classify(conn, now: now)

      switch filterTab {
      case .all: break
      case .failed: guard status.isFailure || status == .waiting else { return nil }
      case .direct: guard conn.isDirectRoute else { return nil }
      case .group(let name):
        guard chain.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
      }

      let host = conn.displayHost.isEmpty ? conn.destination : conn.displayHost
      let proc = conn.process?.name ?? "—"
      if !q.isEmpty,
        !host.lowercased().contains(q),
        !routeGroup.lowercased().contains(q),
        !exitNode.lowercased().contains(q),
        !proc.lowercased().contains(q)
      { return nil }

      let fbMs = conn.firstByteDuration.map { Int(($0 * 1_000).rounded()) } ?? Int.max
      return Row(
        id: conn.id, connection: conn, startedAt: conn.startedAt, host: host, port: conn.port,
        routeGroup: routeGroup, exitNode: exitNode, status: status, statusRank: status.sortRank,
        firstByteMs: fbMs, proto: conn.applicationProtocol.rawValue, processName: proc)
    }

    return rows.sorted(using: sortOrder)
  }

  private func latencySummary(for rows: [Row]) -> (p50: Int, p90: Int)? {
    let samples = rows.compactMap { $0.firstByteMs == Int.max ? nil : $0.firstByteMs }.sorted()
    guard !samples.isEmpty else { return nil }
    let p50 = samples[samples.count / 2]
    let p90 = samples[min(samples.count - 1, Int(Double(samples.count) * 0.9))]
    return (p50, p90)
  }

  var body: some View {
    let rows = filteredRows
    let selectedRow = rows.first { $0.id == selectedID }

    VStack(spacing: 0) {
      filterBar(rows: rows)
      Divider()
      VSplitView {
        tableView(rows: rows)
          .frame(minHeight: 280)
        if let row = selectedRow {
          detailInspector(row)
            .frame(minHeight: 150, idealHeight: 185, maxHeight: 260)
        }
      }
    }
    .navigationTitle("连接")
    .onChange(of: model.focusConnectionHost) { _, host in
      if let host, !host.isEmpty {
        searchText = host
        filterTab = .all
        model.focusConnectionHost = nil
      }
    }
  }

  private func filterBar(rows: [Row]) -> some View {
    HStack(spacing: 8) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          chip("全部", active: filterTab == .all, tint: LukouPalette.accent) { filterTab = .all }
          chip("异常", active: filterTab == .failed, tint: LukouPalette.red) { filterTab = .failed }
          ForEach(model.proxyGroups) { g in
            let style = GroupBadge.style(for: g.name)
            chip(style.label, active: filterTab == .group(g.name), tint: style.tint) { filterTab = .group(g.name) }
          }
          chip("直连", active: filterTab == .direct, tint: LukouPalette.muted) { filterTab = .direct }
        }
      }

      if let stat = latencySummary(for: rows) {
        Text("首字节 P50 \(stat.p50)ms · P90 \(stat.p90)ms")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8).padding(.vertical, 3)
          .background(.quaternary.opacity(0.4), in: Capsule())
      }

      TextField("搜索域名 / 进程 / 分组", text: $searchText)
        .textFieldStyle(.roundedBorder)
        .frame(width: 190)

      Button("清理历史") { Task { await model.clearConnectionHistory() } }
        .controlSize(.small)
        .disabled(model.relayConnections.allSatisfy(\.isActive))
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
  }

  private func chip(_ title: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.caption.weight(active ? .semibold : .regular))
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(active ? tint.opacity(0.24) : Color.white.opacity(0.06), in: Capsule())
        .foregroundStyle(active ? tint : .secondary)
    }
    .buttonStyle(.plain)
  }

  private func tableView(rows: [Row]) -> some View {
    Table(rows, selection: $selectedID, sortOrder: $sortOrder) {
      TableColumn("时间", value: \.startedAt) { r in
        Text(r.startedAt, format: .dateTime.hour().minute().second())
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .width(68)

      TableColumn("状态", value: \.statusRank) { r in
        Text(r.status.label)
          .font(.caption.weight(r.status.isFailure ? .semibold : .regular))
          .foregroundStyle(statusColor(r.status))
          .lineLimit(1)
      }
      .width(min: 70, ideal: 95)

      TableColumn("目标主机", value: \.host) { r in
        Text(r.port > 0 && r.port != 443 && r.port != 80 ? "\(r.host):\(r.port)" : r.host)
          .lineLimit(1)
      }
      .width(min: 200, ideal: 280)

      TableColumn("策略", value: \.routeGroup) { r in
        let style = GroupBadge.style(for: r.routeGroup)
        Menu {
          let suffix = DomainNameGrouping.groupingSuffix(for: r.host)
          Section("根域 \(suffix)") {
            ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: r.routeGroup) { target in
              Task { await model.applyProxyRouting(hosts: [r.host], target: target, forceExact: false) }
            }
          }
          if suffix != DomainNameGrouping.normalize(r.host) {
            Section("仅此域名 \(r.host)") {
              ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: r.routeGroup) { target in
                Task { await model.applyProxyRouting(hosts: [r.host], target: target, forceExact: true) }
              }
            }
          }
        } label: {
          Text(r.exitNode == r.routeGroup ? style.label : "\(style.label) → \(r.exitNode)")
            .foregroundStyle(style.tint)
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
      }
      .width(min: 140, ideal: 210)

      TableColumn("首字节", value: \.firstByteMs) { r in
        Text(r.firstByteMs == Int.max ? "—" : "\(r.firstByteMs)ms")
          .font(.caption.monospacedDigit())
          .foregroundStyle(r.firstByteMs < 200 ? LukouPalette.green : r.firstByteMs < 600 ? LukouPalette.amber : .secondary)
      }
      .width(66)

      TableColumn("协议", value: \.proto) { r in
        Text(r.proto).font(.caption.monospaced()).foregroundStyle(.secondary)
      }
      .width(56)

      TableColumn("应用", value: \.processName) { r in
        Text(r.processName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      .width(min: 80, ideal: 110)
    }
    .alternatingRowBackgrounds(.disabled)
    .contextMenu(forSelectionType: UUID.self) { ids in
      if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
        let suffix = DomainNameGrouping.groupingSuffix(for: row.host)
        Menu("根域 \(suffix) 路由到") {
          ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: row.routeGroup) { target in
            Task { await model.applyProxyRouting(hosts: [row.host], target: target, forceExact: false) }
          }
        }
        Menu("仅此域名路由到") {
          ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: row.routeGroup) { target in
            Task { await model.applyProxyRouting(hosts: [row.host], target: target, forceExact: true) }
          }
        }
        Divider()
        if row.connection.isActive {
          Button("断开此连接", role: .destructive) { Task { await model.disconnectRelay(row.id) } }
        }
        Button("复制域名") { Pasteboard.copy(row.host) }
      }
    }
  }

  private func detailInspector(_ row: Row) -> some View {
    let c = row.connection
    let chain = model.friendlyChain(for: c)
    return ScrollView {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text(c.destination).font(.headline)
          Spacer()
          if c.isActive {
            Button("断开连接", role: .destructive) { Task { await model.disconnectRelay(c.id) } }
              .controlSize(.small)
          }
          Button("复制域名") { Pasteboard.copy(row.host) }.controlSize(.small)
        }
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
          detailRow("路由链路", chain.isEmpty ? "—" : chain.joined(separator: " → "))
          detailRow("命中规则", c.rule.map(RelayRuleText.short) ?? "—")
          detailRow("入站 / 协议", "\(c.inbound.rawValue) · \(c.applicationProtocol.rawValue)")
          detailRow("首字节 / 时长", "\(c.firstByteDuration.map(DurationFormat.precise) ?? "—") / \(DurationFormat.compact(c.duration))")
          detailRow("流量（上/下）", "\(ByteCountFormatter.string(fromByteCount: c.bytesUp, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: c.bytesDown, countStyle: .file))")
          if let tls = c.tls {
            detailRow("TLS", "\(tls.serverVersion ?? (tls.offeredTLS13 ? "TLS 1.3?" : "TLS")) · SNI \(tls.sni ?? "—") · ALPN \(tls.negotiatedALPN ?? tls.clientALPN.joined(separator: ","))")
          }
          if let err = c.upstreamError, !err.isEmpty {
            detailRow("上游错误", err)
          }
        }
        .font(.caption)
      }
      .padding(14)
    }
    .background(.bar)
  }

  private func detailRow(_ k: String, _ v: String) -> some View {
    GridRow {
      Text(k).foregroundStyle(.secondary)
      Text(v).textSelection(.enabled)
    }
  }

  private func statusColor(_ status: RelayRowStatus) -> Color {
    switch status {
    case .failed: LukouPalette.red
    case .waiting: LukouPalette.amber
    case .active: LukouPalette.green
    case .rejected: LukouPalette.purple
    case .closed: .secondary
    }
  }
}
