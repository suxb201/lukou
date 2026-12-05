import AppKit
import Foundation

@main
struct RenderBrowserIcons {
  @MainActor static func main() throws {
    guard CommandLine.arguments.count == 2 else { exit(2) }
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for size in [16, 32, 48, 128] {
      guard let png = TrafficLightIcon.png(side: size, variant: .browser) else { exit(1) }
      try png.write(to: directory.appendingPathComponent("brand-\(size).png"), options: .atomic)
    }
  }
}
