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
          Text("疑似直连更快（\(model.directSuggestions.count)）").tag(1)
        }
        .pickerStyle(.segmented)
        .frame(width: 340)

        Spacer()

        if tab == 0 {
          Toggle("自动兜底", isOn: $model.smartProxyEnabled)
          Picker("兜底分组", selection: $model.smartFallbackGroupID) {
            Text("默认（\(model.defaultGroup?.name ?? "通用代理")）").tag("")
            ForEach(model.proxyGroups) { Text($0.name).tag($0.id) }
          }
          .frame(width: 170)
          .disabled(!model.smartProxyEnabled)
        } else {
          Toggle("零字节直连探测", isOn: $model.directProbeEnabled)
          if !model.directSuggestions.isEmpty {
            Button("全部根域直连") {
              let items = model.directSuggestions
              Task { await model.applyDirectSuggestions(items, forceExact: false) }
            }
            .controlSize(.small)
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

  @ViewBuilder
  private var smartTab: some View {
    if model.smartRules.isEmpty {
      ContentUnavailableView("暂无临时智能规则", systemImage: "wand.and.stars")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      List(model.smartRules) { rule in
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(rule.host).font(.body.weight(.medium))
            Text("\(rule.reason) · 临时走「\(rule.targetGroup)」").font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Menu("转为永久") {
            ProxyTargetMenuContent(groups: model.proxyGroups, currentTarget: rule.targetGroup) { target in
              Task { await model.makeSmartRulesPermanent([rule.id], target: target) }
            }
          }
          .controlSize(.small)
          Button("移除") { Task { await model.removeSmartRules([rule.id]) } }
            .controlSize(.small)
        }
        .padding(.vertical, 3)
      }
    }
  }

  @ViewBuilder
  private var directTab: some View {
    if model.directSuggestions.isEmpty {
      ContentUnavailableView("暂无直连更快建议", systemImage: "bolt.horizontal")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      List(model.directSuggestions) { item in
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(item.host).font(.body.weight(.medium))
            Text(item.reason).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Button("仅此域名直连") { Task { await model.applyDirectSuggestions([item], forceExact: true) } }
            .controlSize(.small)
          Button("根域直连") { Task { await model.applyDirectSuggestions([item], forceExact: false) } }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          Button("忽略") { model.dismissDirectSuggestion(item.host) }
            .controlSize(.small)
        }
        .padding(.vertical, 3)
      }
    }
  }
}
