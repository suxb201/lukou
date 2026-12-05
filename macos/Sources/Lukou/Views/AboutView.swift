import AppKit
import LukouKit
import SwiftUI

struct AboutMenuCommand: View {
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    Button("关于路口") { openWindow(id: "about") }
  }
}

struct AboutView: View {
  @State private var documentTitle: String?
  @State private var documentText = ""

  private var appVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.0"
  }

  private var mihomoVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "LukouMihomoVersion") as? String ?? "v1.19.30"
  }

  private var mihomoSourceURL: URL {
    URL(string: "https://github.com/MetaCubeX/mihomo/tree/\(mihomoVersion)")!
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 14) {
        Image(nsImage: TrafficLightIcon.image(side: 64, variant: .dock))
          .resizable().frame(width: 56, height: 56)
        VStack(alignment: .leading, spacing: 2) {
          Text("路口（Lukou）").font(.title2.weight(.semibold))
          Text("版本 \(appVersion) · 用途分组代理客户端").font(.callout).foregroundStyle(.secondary)
        }
      }

      Divider()

      VStack(alignment: .leading, spacing: 6) {
        Text("内置代理核心：Mihomo \(mihomoVersion)").font(.headline)
        Text("官方未修改二进制独立进程，通过本机回环 API 通信；版权归 MetaCubeX 项目及其贡献者所有，按 GPL-3.0 许可证分发，不提供任何担保。")
          .font(.callout).foregroundStyle(.secondary)
        HStack(spacing: 12) {
          Link("项目主页", destination: URL(string: "https://github.com/MetaCubeX/mihomo")!)
          Link("对应版本源码", destination: mihomoSourceURL)
          Button("查看 GPL-3.0 许可证") { openBundledDoc(name: "mihomo-GPL-3.0", ext: "txt", title: "GNU GPL v3") }
          Button("第三方声明") { openBundledDoc(name: "THIRD_PARTY_NOTICES", ext: "md", title: "第三方开源声明") }
        }
        .font(.callout)
      }
      Spacer()
    }
    .padding(22)
    .sheet(isPresented: Binding(get: { documentTitle != nil }, set: { if !$0 { documentTitle = nil } })) {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text(documentTitle ?? "").font(.headline)
          Spacer()
          Button("关闭") { documentTitle = nil }
        }
        ScrollView {
          Text(documentText).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(16)
      .frame(width: 600, height: 420)
    }
  }

  private func openBundledDoc(name: String, ext: String, title: String) {
    if let url = Bundle.main.url(forResource: name, withExtension: ext)
      ?? Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Licenses"),
      let text = try? String(contentsOf: url, encoding: .utf8)
    {
      documentText = text
    } else {
      documentText = "随发布包分发的许可证文档位于应用包 Resources/Licenses 目录。"
    }
    documentTitle = title
  }
}
