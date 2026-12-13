import AppKit
import LukouKit
import SwiftUI

struct ConfigurationView: View {
  @Bindable var model: AppModel
  @State private var portText = ""
  @State private var portError: String?
  @State private var showingPortEditor = false
  @State private var copiedTag: String?

  var body: some View {
    Form {
      Section("本地代理") {
        LabeledContent("运行状态") {
          HStack(spacing: 10) {
            Text(statusText).foregroundStyle(model.isConnected ? LukouPalette.green : LukouPalette.amber)
            if model.isConnected {
              Button("重启") { Task { await model.restartCore() } }.controlSize(.small)
              Button("停止") { Task { await model.stopCore() } }.controlSize(.small)
              Button("清 DNS 缓存") { Task { await model.flushDNSCache() } }.controlSize(.small)
            } else {
              Button("启动") { Task { await model.startCore() } }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(model.isBusy)
            }
          }
        }
        endpointRow("HTTP 代理", value: model.httpEndpoint, tag: "http")
        endpointRow("SOCKS5 代理", value: model.socksEndpoint, tag: "socks")
        LabeledContent("监听端口") {
          HStack(spacing: 8) {
            Text(String(model.activeLocalPort)).monospacedDigit()
            Button("修改…") {
              portText = String(model.configuredPort)
              portError = nil
              showingPortEditor = true
            }
            .controlSize(.small)
            .popover(isPresented: $showingPortEditor) { portPopover }
          }
        }
        Toggle("启动时自动恢复监听", isOn: $model.autoStartCore)
      }

      Section("浏览器扩展与诊断") {
        LabeledContent("扩展桥接") {
          HStack(spacing: 8) {
            Text(model.browserStatus).foregroundStyle(.secondary)
            if let extURL = model.browserExtensionURL {
              Button("在 Finder 显示") { NSWorkspace.shared.activateFileViewerSelecting([extURL]) }
                .controlSize(.small)
            }
            Button("重新安装桥接") { model.installBrowserIntegrationIfBundled(reportStatus: true) }
              .controlSize(.small)
          }
        }
        Toggle("记录详细调试日志（~/.lukou/logs/debug）", isOn: Binding(
          get: { model.debugLoggingEnabled },
          set: { model.toggleDebugLogging($0) }
        ))
      }

      Section("协议与配置文件") {
        Toggle("AnyTLS 发送客户端指纹元数据", isOn: $model.sendAnyTLSClientMetadata)
        LabeledContent("配置目录") {
          HStack(spacing: 8) {
            Text("~/.lukou").font(.caption.monospaced()).foregroundStyle(.secondary)
            Button("在 Finder 打开") { NSWorkspace.shared.open(model.configurationDirectoryURL) }
              .controlSize(.small)
            Button("从磁盘重载") {
              Task {
                await model.loadAllFromDisk()
                await model.reloadOrRestartCore()
                model.showStatus("已从磁盘重载配置（\(model.nodes.count) 节点 · \(model.rules.count) 规则）")
              }
            }
            .controlSize(.small)
          }
        }
        LabeledContent("Agent 配置指令") {
          Button(copiedTag == "agent" ? "已复制" : "复制提示词") {
            copy(model.agentPrompt, tag: "agent")
          }
          .controlSize(.small)
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle("配置")
  }

  private var statusText: String {
    switch model.coreState {
    case .running: "运行中（Mihomo \(model.runtimeInfo?.version ?? "")）"
    case .starting: "启动中…"
    case .stopping: "停止中…"
    case .stopped: "已停止"
    case .failed(let msg): "异常：\(msg)"
    }
  }

  private func endpointRow(_ label: String, value: String, tag: String) -> some View {
    LabeledContent(label) {
      HStack(spacing: 8) {
        Text(value).font(.body.monospaced()).lineLimit(1).textSelection(.enabled)
        Button(copiedTag == tag ? "已复制" : "复制") { copy(value, tag: tag) }
          .controlSize(.small)
      }
    }
  }

  private var portPopover: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("本地回环端口（1024–65535）").font(.headline)
      TextField("17890", text: $portText)
        .textFieldStyle(.roundedBorder)
        .frame(width: 160)
        .onSubmit { applyPort() }
      if let err = portError {
        Text(err).font(.caption).foregroundStyle(LukouPalette.red)
      }
      HStack {
        Spacer()
        Button("取消") { showingPortEditor = false }
          .keyboardShortcut(.cancelAction)
        Button("应用") { applyPort() }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(14)
  }

  private func applyPort() {
    guard let port = Int(portText.trimmingCharacters(in: .whitespaces)),
      (1_024...65_535).contains(port)
    else {
      portError = "请输入 1024–65535 之间的整数端口。"
      return
    }
    portError = nil
    showingPortEditor = false
    Task { await model.changeLocalPort(to: port) }
  }

  private func copy(_ text: String, tag: String) {
    Pasteboard.copy(text)
    copiedTag = tag
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
      if copiedTag == tag { copiedTag = nil }
    }
  }
}
