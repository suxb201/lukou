import AppKit
import Foundation

@main
struct RenderMacOSIcon {
  @MainActor static func main() throws {
    guard CommandLine.arguments.count == 2 else {
      fputs("usage: render-macos-icon OUTPUT.png\n", stderr)
      exit(2)
    }
    guard let png = TrafficLightIcon.png(side: 1_024, variant: .dock) else {
      fputs("failed to render traffic light icon\n", stderr)
      exit(1)
    }
    try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
  }
}
