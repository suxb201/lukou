import AppKit
import LukouKit
import SwiftUI

struct MenuBarStatusLabel: View {
  let attentionCount: Int
  let isConnected: Bool

  var body: some View {
    HStack(spacing: 3) {
      Image(nsImage: TrafficLightIcon.image(side: 18, variant: .menuBar))
      if attentionCount > 0 {
        Text("\(attentionCount)").monospacedDigit()
      } else if !isConnected {
        Text("×")
      }
    }
  }
}

struct MenuBarView: View {
  let model: AppModel
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Text(model.isConnected ? "运行中 · 127.0.0.1:\(model.activeLocalPort)" : "核心已停止")

    Button(model.isConnected ? "重启核心" : "启动核心") {
      Task { model.isConnected ? await model.restartCore() : await model.startCore() }
    }

    Picker("路由模式", selection: Binding(
      get: { model.routingMode },
      set: { model.routingMode = $0 }
    )) {
      ForEach(RoutingMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
    }

    Divider()

    ForEach(model.proxyGroups) { group in
      let style = GroupBadge.style(for: group.name)
      let members = group.resolvedNodeIDs(in: model.nodes)
      let activeID = group.activeNodeID(in: model.nodes)
      let activeName = activeID.flatMap { model.nodeByID[$0]?.name } ?? "无可用节点"

      Menu("\(style.label)：\(activeName)") {
        Button("测本组延迟") { model.testDelays(for: members) }
          .disabled(!model.isConnected || members.isEmpty)
        Button("一键选最快") { Task { await model.selectFastestNode(inGroup: group.id) } }
          .disabled(!model.isConnected || members.isEmpty)
        Divider()
        ForEach(members, id: \.self) { nid in
          if let node = model.nodeByID[nid] {
            let msSuffix: String = {
              if case .latency(let ms) = model.nodeDelays[nid] { return " · \(ms)ms" }
              return ""
            }()
            Button((nid == activeID ? "✓ " : "") + node.name + msSuffix) {
              Task { await model.selectNode(nid, inGroup: group.id) }
            }
          }
        }
      }
    }

    if !model.attentionDestinations.isEmpty {
      Divider()
      Menu("异常域名（\(model.attentionDestinations.count)）") {
        ForEach(model.attentionDestinations.prefix(12), id: \.self) { host in
          Button(host) {
            model.focusConnectionHost = host
            model.selectedSection = .connections
            openMain()
          }
        }
      }
    }

    Divider()
    Button("打开路口") { openMain() }
    Button("配置…") { model.selectedSection = .configuration; openMain() }
    Button("退出路口") { NSApp.terminate(nil) }
  }

  private func openMain() {
    NSApp.activate(ignoringOtherApps: true)
    openWindow(id: "main")
  }
}
