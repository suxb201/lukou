import LukouKit
import SwiftUI

struct SmartProxyView: View {
  @Bindable var model: AppModel
  @State private var tab = 0

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Picker("", selection: $tab) {
          Text("直连失败 → 代理（\(model.smartRules.count)）").tag(0)
          Text("直连更快（\(model.directSuggestions.count)）").tag(1)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()

        Spacer(minLength: 8)

        if tab == 0 {
          Toggle("自动兜底", isOn: $model.smartProxyEnabled)
            .fixedSize()
          Picker("", selection: $model.smartFallbackGroupID) {
            Text("默认 · \(model.defaultGroup?.name ?? "通用代理")").tag("")
            ForEach(model.proxyGroups) { Text($0.name).tag($0.id) }
          }
          .labelsHidden()
          .fixedSize()
          .disabled(!model.smartProxyEnabled)
          .help("直连失败时的默认兜底分组")
          if model.smartRules.count > 1 {
            Button("全部固定") {
              let ids = Set(model.smartRules.map(\.id))
              Task { await model.makeSmartRulesPermanent(ids) }
            }
            .controlSize(.small)
            .fixedSize()
            .help("将全部临时规则按当前分组永久写入 rules.conf")
          }
          if !model.smartRules.isEmpty {
            Button("清空") {
              let ids = Set(model.smartRules.map(\.id))
              Task { await model.removeSmartRules(ids) }
            }
            .controlSize(.small)
            .fixedSize()
          }
        } else {
          Toggle("零字节直连探测", isOn: $model.directProbeEnabled)
            .fixedSize()
          if !model.directSuggestions.isEmpty {
            Button("全部仅此域名直连") {
              let items = model.directSuggestions
              Task { await model.applyDirectSuggestions(items, forceExact: true) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
            Button("全部忽略") {
              for item in model.directSuggestions { model.dismissDirectSuggestion(item.host) }
            }
            .controlSize(.small)
            .fixedSize()
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      Divider()

      if tab == 0 { smartTab } else { directTab }
    }
    .navigationTitle("智能代理")
  }

  private func routeTarget(for groupName: String) -> ProxyRouteTarget? {
    if groupName.uppercased() == "DIRECT" { return .direct }
    if groupName.uppercased().hasPrefix("REJECT") { return .reject }
    if let g = model.proxyGroups.first(where: { $0.name.caseInsensitiveCompare(groupName) == .orderedSame }) {
      return .group(g.id)
    }
    return nil
  }

  @ViewBuilder
  private var smartTab: some View {
    if model.smartRules.isEmpty {
      ContentUnavailableView(
        model.smartProxyEnabled ? "暂无临时智能规则" : "自动兜底已关闭",
        systemImage: "wand.and.stars",
        description: Text(model.smartProxyEnabled
          ? "当直连超时或连接失败时，路口会自动将对应域名临时切到兜底分组。"
          : "开启右上角「自动兜底」后，直连失败的域名会自动切到代理。"))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      TimelineView(.periodic(from: .now, by: 30)) { context in
        let now = context.date
        List(model.smartRules) { rule in
          let style = GroupBadge.style(for: rule.targetGroup)
          let ttlText: String? = rule.expiresAt.map { exp in
            let sec = max(0, Int(exp.timeIntervalSince(now)))
            return sec >= 60 ? "剩余 \(sec / 60)m" : "即将过期"
          }
          let subtitleParts = [
            rule.reason,
            rule.successCount > 0 ? "代理已通 \(rule.successCount) 次" : nil,
            ttlText,
          ].compactMap { $0 }.joined(separator: " · ")

          HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
              HStack(spacing: 8) {
                Text(rule.host)
                  .font(.body.weight(.medium))
                  .lineLimit(1)
                if rule.matchSuffix {
                  Text("含子域")
                    .font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary.opacity(0.5), in: Capsule())
                    .foregroundStyle(.secondary)
                }
                Menu {
                  Section("永久保存到分组") {
                    ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: rule.targetGroup) { target in
                      Task { await model.makeSmartRulesPermanent([rule.id], target: target) }
                    }
                  }
                } label: {
                  Text(style.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(style.tint)
                }
                .menuStyle(.borderlessButton)
                .tint(style.tint)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(style.tint.opacity(0.18), in: Capsule())
                .fixedSize()
                .help("点击可永久保存到其他分组")
              }
              Text(subtitleParts)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(subtitleParts)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("固定永久") {
              Task { await model.makeSmartRulesPermanent([rule.id], target: routeTarget(for: rule.targetGroup)) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
            .help("永久写入 rules.conf（走「\(rule.targetGroup)」）")

            Button("移除") { Task { await model.removeSmartRules([rule.id]) } }
              .controlSize(.small)
              .fixedSize()
              .help("移除临时规则并暂不再自动切代理")
          }
          .padding(.vertical, 4)
        }
      }
    }
  }

  @ViewBuilder
  private var directTab: some View {
    if model.directSuggestions.isEmpty {
      ContentUnavailableView(
        "暂无直连更快建议",
        systemImage: "bolt.horizontal",
        description: Text("仅当代理流量命中国内 IP / 国内 CDN 且直连明显更快时才会在此提示。"))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      List(model.directSuggestions) { item in
        let suffix = DomainNameGrouping.groupingSuffix(for: item.host)
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 3) {
            Text(item.host)
              .font(.body.weight(.medium))
              .lineLimit(1)
            Text(item.reason)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)

          Button("仅此域名直连") { Task { await model.applyDirectSuggestions([item], forceExact: true) } }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
          if suffix != item.host {
            Button("根域 \(suffix) 直连") { Task { await model.applyDirectSuggestions([item], forceExact: false) } }
              .controlSize(.small)
              .fixedSize()
          }
          Button("忽略") { model.dismissDirectSuggestion(item.host) }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.vertical, 4)
      }
    }
  }
}
