import AppKit
import LukouKit
import SwiftUI

@main
struct LukouApp: App {
  @NSApplicationDelegateAdaptor(LukouAppDelegate.self) private var appDelegate
  @State private var model = AppModel()

  var body: some Scene {
    // macOS 14 single-instance Window permanently prevents duplicate main windows
    Window("路口", id: "main") {
      ContentView(model: model)
        .frame(minWidth: 920, minHeight: 600)
        .preferredColorScheme(.dark)
        .onAppear {
          appDelegate.model = model
          Task { await model.prepare() }
        }
    }
    .defaultSize(width: 1_120, height: 720)
    .windowStyle(.titleBar)
    .windowToolbarStyle(.unifiedCompact)
    .commands {
      CommandGroup(replacing: .appInfo) { AboutMenuCommand() }
      CommandGroup(replacing: .newItem) {}
    }

    Window("关于路口", id: "about") {
      AboutView()
        .preferredColorScheme(.dark)
    }
    .defaultSize(width: 560, height: 420)
    .windowResizability(.contentSize)

    MenuBarExtra {
      MenuBarView(model: model)
    } label: {
      MenuBarStatusLabel(
        attentionCount: model.attentionDestinations.count,
        isConnected: model.isConnected)
    }
    .menuBarExtraStyle(.menu)
  }
}

@MainActor
final class LukouAppDelegate: NSObject, NSApplicationDelegate {
  weak var model: AppModel?
  private var isTerminating = false

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.applicationIconImage = TrafficLightIcon.image(side: 256, variant: .dock)
    NSApp.appearance = NSAppearance(named: .darkAqua)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let model, model.isConnected || model.isBusy else { return .terminateNow }
    guard !isTerminating else { return .terminateLater }
    isTerminating = true
    Task {
      await model.shutdown()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}
