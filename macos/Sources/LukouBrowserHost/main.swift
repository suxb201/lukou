import Darwin
import Foundation
import LukouKit

@main
struct LukouBrowserHostMain {
  static func main() async {
    // Prevent abrupt SIGPIPE death if Chrome drops a timed-out sendNativeMessage pipe
    signal(SIGPIPE, SIG_IGN)

    let args = CommandLine.arguments
    if args.count >= 4, args[1] == "--install" {
      let targetArg = args[2].lowercased()
      let appURL = URL(fileURLWithPath: args[3])
      let targets: [BrowserIntegrationTarget] = targetArg == "all"
        ? BrowserIntegrationTarget.allCases
        : BrowserIntegrationTarget(rawValue: targetArg).map { [$0] } ?? BrowserIntegrationTarget.allCases
      do {
        let res = try BrowserIntegrationInstaller.install(appBundleURL: appURL, targets: targets)
        print("Installed extension (\(res.buildID)) to \(res.extensionDirectory.path)")
        exit(0)
      } catch {
        fputs("Install failed: \(error.localizedDescription)\n", stderr)
        exit(1)
      }
    }

    let inspector = BrowserRouteInspector()
    let debugWriter = DebugLogWriter(stem: "extension")

    while let frame = readStdioMessage() {
      // Handle optional debug batch directly without requiring main app
      if let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
        obj["type"] as? String == "debug-log"
      {
        if let batch = try? JSONDecoder().decode(BrowserDebugBatch.self, from: frame) {
          debugWriter.append(batch.validated())
        }
        writeStdioReply(BrowserObservationReply(accepted: true, online: true))
        continue
      }

      guard let request = try? JSONDecoder().decode(BrowserBridgeRequest.self, from: frame) else {
        writeStdioReply(BrowserObservationReply(accepted: false, online: false, error: "invalid_message"))
        continue
      }

      var reply: BrowserObservationReply
      do {
        // Forward validated raw JSON bytes directly to avoid redundant JSONEncoder re-serialization
        reply = try BrowserLocalChannel.exchangeRaw(frame, timeoutSeconds: 10)
        // Only query Mihomo `/proxies` when a proxy route lacks an expanded node hop
        if let routes = reply.routes,
          routes.contains(where: { $0.kind == "proxy" && ($0.path?.count ?? 0) < 2 }),
          let selections = await inspector.liveSelections()
        {
          reply.routes = BrowserRoutePathPolicy.enrich(routes, selections: selections, displayNames: [:])
        }
      } catch BrowserObservationError.messageTooLarge {
        reply = BrowserObservationReply(
          requestId: request.requestId, accepted: false, online: true, error: "message_too_large")
      } catch {
        // Always preserve requestId and return clear offline error (never "invalid_reply"!)
        reply = BrowserObservationReply(
          requestId: request.requestId, accepted: false, online: false, error: "offline")
      }
      reply.extensionBuildId = BrowserExtensionBuild.installedID()

      writeStdioReply(reply)
    }
  }

  private static func readStdioMessage() -> Data? {
    guard let header = readExact(fd: STDIN_FILENO, count: 4) else { return nil }
    let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.load(as: UInt32.self))) }
    guard length > 0, length <= BrowserObservationContract.maxBatchBytes else { return nil }
    return readExact(fd: STDIN_FILENO, count: length)
  }

  private static func readExact(fd: Int32, count: Int) -> Data? {
    var buf = Data(count: count)
    let ok = buf.withUnsafeMutableBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return false }
      var offset = 0
      while offset < count {
        let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
        if n < 0 { if errno == EINTR { continue }; return false }
        if n == 0 { return false }
        offset += n
      }
      return true
    }
    return ok ? buf : nil
  }

  private static func writeStdioReply(_ reply: BrowserObservationReply) {
    var out = reply
    var data = (try? JSONEncoder().encode(out)) ?? Data()
    // If reply exceeds 512 KiB, trim ONLY `routes` — NEVER wipe `routingTargets`!
    if data.count > BrowserObservationContract.maxBatchBytes {
      out.routes = Array((out.routes ?? []).prefix(128))
      data = (try? JSONEncoder().encode(out)) ?? Data()
      if data.count > BrowserObservationContract.maxBatchBytes {
        out.routes = []
        data = (try? JSONEncoder().encode(out)) ?? Data()
      }
    }
    var lenLE = UInt32(data.count).littleEndian
    var frame = Data(bytes: &lenLE, count: 4)
    frame.append(data)
    frame.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        let n = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), raw.count - offset)
        if n < 0 { if errno == EINTR { continue }; return }
        offset += n
      }
    }
  }
}
