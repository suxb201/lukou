import LukouKit
import SwiftUI

struct ContentView: View {
  @Bindable var model: AppModel

  var body: some View {
    NavigationSplitView {
      List(AppSection.allCases, selection: $model.selectedSection) { section in
        HStack {
          Label(section.rawValue, systemImage: section.systemImage)
          Spacer()
          if let badge = sidebarBadge(for: section), badge > 0 {
            Text("\(badge)")
              .font(.caption2.monospacedDigit().weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 1)
              .background(badgeColor(for: section).opacity(0.22), in: Capsule())
              .foregroundStyle(badgeColor(for: section))
          }
        }
        .tag(section)
      }
      .navigationSplitViewColumnWidth(min: 150, ideal: 175, max: 210)
    } detail: {
      VStack(spacing: 0) {
        statusBanners
        detailView
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
    }
    .toolbar {
      ToolbarItem(placement: .automatic) {
        Picker("模式", selection: $model.routingMode) {
          ForEach(RoutingMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        .pickerStyle(.segmented)
        .frame(width: 170)
      }
    }
    .alert("操作失败", isPresented: Binding(
      get: { model.lastError != nil },
      set: { if !$0 { model.lastError = nil } }
    )) {
      Button("确定", role: .cancel) { model.lastError = nil }
    } message: {
      Text(model.lastError ?? "")
    }
  }

  @ViewBuilder
  private var statusBanners: some View {
    if case .failed(let msg) = model.coreState {
      banner(text: "核心异常：\(msg)", tint: LukouPalette.red, actionTitle: "重启核心") {
        Task { await model.restartCore() }
      }
    } else if case .stopped = model.coreState {
      banner(text: "代理核心未运行", tint: LukouPalette.amber, actionTitle: "启动核心") {
        Task { await model.startCore() }
      }
    } else if model.routingMode != .rule {
      banner(
        text: "当前为「\(model.routingMode.displayName)」模式",
        tint: LukouPalette.amber, actionTitle: "切回规则模式"
      ) { model.routingMode = .rule }
    } else if let status = model.statusBanner {
      banner(text: status, tint: LukouPalette.accent, actionTitle: "关闭") {
        model.statusBanner = nil
      }
    }
  }

  private func banner(text: String, tint: Color, actionTitle: String, action: @escaping () -> Void) -> some View {
    HStack {
      Text(text).font(.callout).foregroundStyle(tint).lineLimit(1)
      Spacer()
      Button(actionTitle, action: action).buttonStyle(.bordered).controlSize(.small)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 7)
    .background(tint.opacity(0.12))
  }

  @ViewBuilder
  private var detailView: some View {
    switch model.selectedSection ?? .connections {
    case .connections: RelayConnectionsView(model: model)
    case .rules: RulesView(model: model)
    case .smart: SmartProxyView(model: model)
    case .outbounds: OutboundsView(model: model)
    case .configuration: ConfigurationView(model: model)
    }
  }

  private func sidebarBadge(for section: AppSection) -> Int? {
    switch section {
    case .connections: model.attentionDestinations.count
    case .rules: model.ruleFindings.filter { $0.severity >= .warning }.count
    case .smart: (model.smartProxyEnabled ? model.smartRules.count : 0) + (model.directProbeEnabled ? model.directSuggestions.count : 0)
    default: nil
    }
  }

  private func badgeColor(for section: AppSection) -> Color {
    switch section {
    case .connections: LukouPalette.red
    case .rules, .smart: LukouPalette.amber
    default: LukouPalette.accent
    }
  }
}
