import AppKit
import LukouKit
import SwiftUI

// MARK: - Dark-Mode-Native Palette (No Light Washout, No Decorative Dots)

enum LukouPalette {
  static let accent = Color(red: 0.28, green: 0.78, blue: 0.68)
  static let green = Color(red: 0.35, green: 0.85, blue: 0.52)
  static let blue = Color(red: 0.42, green: 0.72, blue: 1.00)
  static let purple = Color(red: 0.74, green: 0.56, blue: 0.98)
  static let amber = Color(red: 0.98, green: 0.72, blue: 0.28)
  static let red = Color(red: 0.98, green: 0.42, blue: 0.40)
  static let muted = Color(white: 0.58)
}

enum Pasteboard {
  @MainActor static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

// MARK: - Purpose-First GroupBadge (Single-Pass Style Lookup)

enum GroupBadge {
  struct Style {
    let label: String
    let tint: Color
    let symbol: String
  }

  static func style(for name: String) -> Style {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if trimmed.isEmpty || trimmed == "—" || trimmed == "-" || lower == "未确认" {
      return Style(label: trimmed.isEmpty ? "—" : trimmed, tint: LukouPalette.muted, symbol: "minus")
    }
    if lower == "direct" { return Style(label: "DIRECT", tint: LukouPalette.muted, symbol: "arrow.right") }
    if lower == "reject" || lower == "reject-drop" {
      return Style(label: trimmed.uppercased(), tint: LukouPalette.red, symbol: "xmark.octagon")
    }

    // Default group + deterministic hash palette for all user-defined custom groups
    if lower.contains("通用") || lower.contains("代理") || lower == "proxy" || lower == "general" {
      return Style(label: trimmed, tint: LukouPalette.green, symbol: "globe")
    }

    // Stable hash over name (never UUID)
    let palette = [LukouPalette.accent, LukouPalette.blue, LukouPalette.purple, LukouPalette.amber, LukouPalette.green]
    let hash = trimmed.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
    return Style(label: trimmed, tint: palette[abs(hash) % palette.count], symbol: "folder")
  }
}

// MARK: - Delay Badge (High-Contrast Dark Mode)

struct DelayBadge: View {
  let status: NodeDelayStatus?

  var body: some View {
    switch status {
    case .none:
      Text("—").foregroundStyle(.tertiary).monospacedDigit()
    case .testing:
      ProgressView().controlSize(.mini)
    case .latency(let ms):
      Text("\(ms)ms")
        .font(.system(.caption, design: .monospaced).weight(.medium))
        .foregroundStyle(ms < 150 ? LukouPalette.green : ms < 400 ? LukouPalette.amber : LukouPalette.red)
    case .timeout:
      Text("超时").font(.caption).foregroundStyle(LukouPalette.red)
    case .failed:
      Text("不可达").font(.caption).foregroundStyle(LukouPalette.red)
    }
  }
}

// MARK: - Shared Purpose Target Menu

struct ProxyTargetMenuContent: View {
  let groups: [ProxyGroupDefinition]
  let currentTarget: String?
  let onSelect: (ProxyRouteTarget) -> Void

  var body: some View {
    ForEach(groups) { group in
      let style = GroupBadge.style(for: group.name)
      let selected = currentTarget?.caseInsensitiveCompare(group.name) == .orderedSame
      Button { onSelect(.group(group.id)) } label: {
        Label(selected ? "✓ \(style.label)" : style.label, systemImage: style.symbol)
      }
    }
    Divider()
    Button { onSelect(.direct) } label: {
      let selected = currentTarget?.uppercased() == "DIRECT"
      Label(selected ? "✓ DIRECT" : "DIRECT", systemImage: "arrow.right")
    }
    Button { onSelect(.reject) } label: {
      let selected = currentTarget?.uppercased() == "REJECT"
      Label(selected ? "✓ REJECT" : "REJECT", systemImage: "xmark.octagon")
    }
  }
}

// MARK: - Shared Group Node Switcher (With Latency + Quick Test + Fastest)

struct GroupNodeMenu: View {
  let model: AppModel
  let group: ProxyGroupDefinition

  var body: some View {
    let members = group.resolvedNodeIDs(in: model.nodes)
    let activeID = group.activeNodeID(in: model.nodes)
    let activeName = activeID.flatMap { model.nodeByID[$0]?.name } ?? "无可用节点"

    Menu {
      Button("测本组延迟") { model.testDelays(for: members) }
        .disabled(!model.isConnected || members.isEmpty)
      Button("一键选最快节点") { Task { await model.selectFastestNode(inGroup: group.id) } }
        .disabled(!model.isConnected || members.isEmpty)
      Divider()
      ForEach(members, id: \.self) { nid in
        if let node = model.nodeByID[nid] {
          let delaySuffix: String = {
            switch model.nodeDelays[nid] {
            case .latency(let ms): " · \(ms)ms"
            case .timeout: " · 超时"
            case .failed: " · 不可达"
            default: ""
            }
          }()
          Button {
            Task { await model.selectNode(nid, inGroup: group.id) }
          } label: {
            Text((nid == activeID ? "✓ " : "") + node.name + delaySuffix)
          }
        }
      }
    } label: {
      HStack(spacing: 6) {
        Text(activeName).lineLimit(1)
        if let activeID, case .latency(let ms) = model.nodeDelays[activeID] {
          Text("\(ms)ms")
            .font(.caption.monospacedDigit())
            .foregroundStyle(ms < 150 ? LukouPalette.green : ms < 400 ? LukouPalette.amber : LukouPalette.red)
        }
      }
    }
    .fixedSize()
    .frame(maxWidth: 260, alignment: .leading)
  }
}
