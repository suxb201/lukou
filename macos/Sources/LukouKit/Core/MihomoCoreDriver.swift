import Darwin
import Foundation

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest req: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

public enum MihomoLogParser {
  public struct ParsedLine: Equatable, Sendable {
    public var rule: String?
    public var chains: [String]?
    public var upstreamError: String?
  }

  /// Parses Mihomo `info` and `warning/error/fatal` TCP/UDP log lines into normalized
  /// group-first `chains` (e.g. `["LUKOU_GROUP_GENERAL", "LUKOU_NODE_..."]`), `rule`, and `upstreamError`.
  public static func parse(_ line: String) -> ParsedLine? {
    let isErr = line.contains("level=error") || line.contains("level=fatal")
      || line.contains("level=warning") || line.contains("level=warn")

    if isErr {
      let msg = extractMsg(from: line) ?? line
      var parsed = ParsedLine(rule: nil, chains: nil, upstreamError: msg)
      // Format: `[TCP] dial DIRECT (match Match/) 127.0.0.1:52453 --> host:443 error: ...`
      // or:     `[TCP] dial LUKOU_GROUP_GENERAL (match DomainSuffix/example.com) ... error: ...`
      if let dr = msg.range(of: "dial ") {
        let afterDial = msg[dr.upperBound...]
        if let sp = afterDial.firstIndex(of: " ") {
          let rawChain = String(afterDial[..<sp])
          let chains = splitChainToken(rawChain)
          if !chains.isEmpty { parsed.chains = chains }
          let rest = afterDial[sp...]
          if let mr = rest.range(of: "(match "), let end = rest[mr.upperBound...].firstIndex(of: ")") {
            let rawRule = String(rest[mr.upperBound..<end]).trimmingCharacters(in: .whitespaces)
            parsed.rule = normalizeMatchRule(rawRule)
          }
        }
      }
      return parsed
    }

    if let mr = line.range(of: "match "),
      let ur = line.range(of: " using ", range: mr.upperBound..<line.endIndex)
    {
      let rule = String(line[mr.upperBound..<ur.lowerBound]).trimmingCharacters(in: .whitespaces)
      let afterUsing = String(line[ur.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
      let firstToken = afterUsing.split(separator: " ").first.map(String.init) ?? ""
      let chains = splitChainToken(firstToken)
      return ParsedLine(
        rule: rule.isEmpty ? nil : rule,
        chains: chains.isEmpty ? nil : chains,
        upstreamError: nil)
    }

    return nil
  }

  /// Splits `LUKOU_GROUP_GENERAL[LUKOU_NODE_ABC]` -> `["LUKOU_GROUP_GENERAL", "LUKOU_NODE_ABC"]`
  /// and `DIRECT"` -> `["DIRECT"]`.
  public static func splitChainToken(_ raw: String) -> [String] {
    let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
    guard !cleaned.isEmpty else { return [] }
    return cleaned
      .split(whereSeparator: { $0 == "[" || $0 == "]" })
      .map { String($0).trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  /// Normalizes Mihomo dial-warning match text: `Match/` -> `Match`, `DomainSuffix/example.com` -> `DomainSuffix(example.com)`.
  private static func normalizeMatchRule(_ raw: String) -> String? {
    guard !raw.isEmpty else { return nil }
    guard let slash = raw.firstIndex(of: "/") else { return raw }
    let kind = String(raw[..<slash]).trimmingCharacters(in: .whitespaces)
    let payload = String(raw[raw.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
    guard !kind.isEmpty else { return nil }
    return payload.isEmpty ? kind : "\(kind)(\(payload))"
  }

  private static func extractMsg(from line: String) -> String? {
    guard let r = line.range(of: "msg=\"") else { return nil }
    let rest = line[r.upperBound...]
    return String(rest.hasSuffix("\"") ? rest.dropLast() : rest)
  }
}

public actor MihomoCoreDriver: ProxyCoreDriving {
  private let executableURL: URL, runtimeDirectory: URL, configURL: URL, logURL: URL, pidURL: URL
  private let relay: RelayServer
  private let relayDebugWriter: DebugLogWriter?
  private let controllerSession: URLSession, delaySession: URLSession
  private let noRedirect: NoRedirectDelegate

  private var process: Process?
  private var generation: UInt64 = 0
  private var activeRuntime: CoreRuntimeInfo?
  private var activeSecret: String?
  private var redactionSecrets: Set<String> = []
  private var logOffset: UInt64 = 0
  private var logFileHandle: FileHandle?
  private var mihomoConnRelayIDs: [String: UUID] = [:]

  private static let maxLogBytes: UInt64 = 8 * 1024 * 1024
  private nonisolated(unsafe) static let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
  }()
  private nonisolated(unsafe) static let isoWhole: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
  }()
  private static let isoLock = NSLock()

  public init(
    executableURL: URL,
    runtimeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lukou/runtime", isDirectory: true),
    relayDebugWriter: DebugLogWriter? = nil
  ) {
    self.executableURL = executableURL; self.runtimeDirectory = runtimeDirectory
    self.relayDebugWriter = relayDebugWriter
    self.relay = RelayServer(relayDebugWriter: nil)
    self.configURL = runtimeDirectory.appendingPathComponent("config.yaml")
    self.logURL = runtimeDirectory.appendingPathComponent("mihomo.log")
    self.pidURL = runtimeDirectory.appendingPathComponent("mihomo.pid")

    let delegate = NoRedirectDelegate()
    self.noRedirect = delegate
    func makeSession(maxConns: Int, timeout: TimeInterval) -> URLSession {
      let c = URLSessionConfiguration.ephemeral
      c.connectionProxyDictionary = [:]; c.httpCookieStorage = nil; c.urlCache = nil
      c.httpMaximumConnectionsPerHost = maxConns; c.waitsForConnectivity = false
      c.timeoutIntervalForRequest = timeout; c.timeoutIntervalForResource = timeout + 2
      return URLSession(configuration: c, delegate: delegate, delegateQueue: nil)
    }
    self.controllerSession = makeSession(maxConns: 12, timeout: 4)
    self.delaySession = makeSession(maxConns: 32, timeout: 5)
  }

  deinit {
    process?.terminate()
    controllerSession.invalidateAndCancel()
    delaySession.invalidateAndCancel()
  }

  // MARK: - Lifecycle

  public func start(
    nodes: [ProxyNode], groups: [ProxyGroupDefinition], selectedNodeID: UUID?,
    mixedPort: Int, mode: RoutingMode, rules: [String], sendAnyTLSClientMetadata: Bool
  ) async throws -> CoreRuntimeInfo {
    guard !nodes.isEmpty else { throw CoreDriverError.invalidConfiguration("至少需要一个有效节点。") }
    guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
      throw CoreDriverError.executableNotFound(executableURL.path)
    }

    await stop()
    generation &+= 1
    let myGen = generation

    try SecureFile.ensureDirectory(runtimeDirectory)
    recoverStaleProcess()

    let internalPort = pickFreeLoopbackPort(avoiding: [mixedPort])
    let controllerPort = pickFreeLoopbackPort(avoiding: [mixedPort, internalPort])
    let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    updateRedactionSecrets(nodes: nodes, apiSecret: secret)

    let opts = MihomoRuntimeOptions(mixedPort: internalPort, controllerPort: controllerPort, apiSecret: secret, mode: mode, rules: rules, sendAnyTLSClientMetadata: sendAnyTLSClientMetadata)
    try SecureFile.write(try MihomoConfigExporter.export(nodes: nodes, groups: groups, selectedNodeID: selectedNodeID, options: opts), to: configURL)

    let proc = Process()
    proc.executableURL = executableURL
    proc.arguments = ["-d", runtimeDirectory.path, "-f", configURL.path]
    let logFH = try openStrictLogFile()
    proc.standardOutput = logFH; proc.standardError = logFH
    try proc.run()
    self.process = proc; self.logFileHandle = logFH; self.logOffset = 0; self.activeSecret = secret
    try? SecureFile.write(Data("\(proc.processIdentifier)\n".utf8), to: pidURL)

    let version: String
    do {
      version = try await waitUntilReady(controllerPort: controllerPort, secret: secret, proc: proc, expectedGen: myGen)
      guard generation == myGen, proc.isRunning else { throw CoreDriverError.controllerUnavailable("启动过程中已被停止") }
      try await relay.start(listeningOn: UInt16(mixedPort), upstreamPort: UInt16(internalPort))
    } catch {
      if generation == myGen { await stop() }
      throw error
    }

    let info = CoreRuntimeInfo(version: version, mixedPort: mixedPort, internalMixedPort: internalPort, controllerPort: controllerPort, startedAt: Date())
    self.activeRuntime = info
    return info
  }

  public func stop() async {
    generation &+= 1
    relay.stop()
    ingestNewLogLines()
    flushClosedDebugRecords(olderThan: nil)
    activeRuntime = nil; activeSecret = nil; redactionSecrets.removeAll()
    try? logFileHandle?.close(); logFileHandle = nil; logOffset = 0
    mihomoConnRelayIDs.removeAll()

    if let proc = process {
      process = nil
      if proc.isRunning {
        proc.terminate()
        let deadline = ContinuousClock.now + .milliseconds(800)
        while proc.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(40)) }
        if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGKILL); proc.waitUntilExit() }
      }
    }
    try? FileManager.default.removeItem(at: pidURL)
  }

  public func reload(
    nodes: [ProxyNode], groups: [ProxyGroupDefinition], selectedNodeID: UUID?,
    mixedPort: Int, mode: RoutingMode, rules: [String], sendAnyTLSClientMetadata: Bool
  ) async throws {
    guard let runtime = activeRuntime, let internalPort = runtime.internalMixedPort,
      let secret = activeSecret, process?.isRunning == true
    else {
      _ = try await start(nodes: nodes, groups: groups, selectedNodeID: selectedNodeID, mixedPort: mixedPort, mode: mode, rules: rules, sendAnyTLSClientMetadata: sendAnyTLSClientMetadata)
      return
    }
    updateRedactionSecrets(nodes: nodes, apiSecret: secret)
    let opts = MihomoRuntimeOptions(mixedPort: internalPort, controllerPort: runtime.controllerPort, apiSecret: secret, mode: mode, rules: rules, sendAnyTLSClientMetadata: sendAnyTLSClientMetadata)
    try SecureFile.write(try MihomoConfigExporter.export(nodes: nodes, groups: groups, selectedNodeID: selectedNodeID, options: opts), to: configURL)
    let body = try JSONSerialization.data(withJSONObject: ["path": configURL.path])
    _ = try await controllerRequest(path: "/configs?force=true", method: "PUT", body: body)
    if runtime.mixedPort != mixedPort {
      try await relay.changePort(to: UInt16(mixedPort))
      activeRuntime?.mixedPort = mixedPort
    }
  }

  public func changePort(to mixedPort: Int) async throws -> CoreRuntimeInfo {
    guard let runtime = activeRuntime else { throw CoreDriverError.controllerUnavailable("核心未运行") }
    guard (1_024...65_535).contains(mixedPort) else { throw CoreDriverError.invalidConfiguration("端口无效") }
    if runtime.mixedPort != mixedPort {
      try await relay.changePort(to: UInt16(mixedPort))
      activeRuntime?.mixedPort = mixedPort
    }
    return activeRuntime!
  }

  // MARK: - Instant Selectors & Concurrent Delay Testing

  public func selectProxyGroup(groupID: String) async throws {
    try await putSelector(group: MihomoConfigExporter.proxyGroupName, member: MihomoConfigExporter.runtimeGroupName(groupID: groupID))
  }

  public func selectNode(_ nodeID: UUID, inGroup groupID: String) async throws {
    try await putSelector(group: MihomoConfigExporter.runtimeGroupName(groupID: groupID), member: MihomoConfigExporter.runtimeNodeName(for: nodeID))
  }

  private func putSelector(group: String, member: String) async throws {
    let body = try JSONSerialization.data(withJSONObject: ["name": member])
    _ = try await controllerRequest(path: "/proxies/\(urlEncode(group, path: true))", method: "PUT", body: body)
  }

  public func testNodeDelay(_ nodeID: UUID, timeoutMs: Int = 3_000, url: String = "https://www.gstatic.com/generate_204") async -> DelayTestResult {
    guard let runtime = activeRuntime, let secret = activeSecret else { return .failed }
    let name = urlEncode(MihomoConfigExporter.runtimeNodeName(for: nodeID), path: true)
    let path = "/proxies/\(name)/delay?timeout=\(timeoutMs)&url=\(urlEncode(url, path: false))&expected=204"
    guard let reqURL = URL(string: "http://127.0.0.1:\(runtime.controllerPort)\(path)") else { return .failed }
    var req = URLRequest(url: reqURL, timeoutInterval: TimeInterval(timeoutMs) / 1_000.0 + 1.5)
    req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")

    do {
      try Task.checkCancellation()
      let (data, resp) = try await delaySession.data(for: req)
      guard let http = resp as? HTTPURLResponse else { return .failed }
      if http.statusCode == 200, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let ms = obj["delay"] as? Int, ms > 0 {
        return .latency(ms)
      }
      return http.statusCode == 504 ? .timeout : .failed
    } catch is CancellationError { return .cancelled }
    catch let err as URLError where err.code == .cancelled { return .cancelled }
    catch let err as URLError where err.code == .timedOut { return .timeout }
    catch { return .failed }
  }

  public nonisolated func testNodeDelays(
    _ nodeIDs: [UUID], timeoutMs: Int = 3_000, url: String = "https://www.gstatic.com/generate_204", maxConcurrency: Int = 16
  ) -> AsyncStream<(UUID, DelayTestResult)> {
    AsyncStream { cont in
      let worker = Task {
        let cap = max(1, min(maxConcurrency, 24))
        await withTaskGroup(of: (UUID, DelayTestResult).self) { group in
          var iter = nodeIDs.makeIterator()
          for _ in 0..<cap {
            guard let id = iter.next() else { break }
            group.addTask { (id, await self.testNodeDelay(id, timeoutMs: timeoutMs, url: url)) }
          }
          for await item in group {
            if Task.isCancelled { break }
            cont.yield(item)
            if let id = iter.next() {
              group.addTask { (id, await self.testNodeDelay(id, timeoutMs: timeoutMs, url: url)) }
            }
          }
          group.cancelAll()
        }
        cont.finish()
      }
      cont.onTermination = { _ in worker.cancel() }
    }
  }

  public func testGroupDelay(groupID: String, timeoutMs: Int = 3_000, url: String = "https://www.gstatic.com/generate_204") async -> [UUID: Int] {
    guard let runtime = activeRuntime, let secret = activeSecret else { return [:] }
    let gName = urlEncode(MihomoConfigExporter.runtimeGroupName(groupID: groupID), path: true)
    let path = "/group/\(gName)/delay?timeout=\(timeoutMs)&url=\(urlEncode(url, path: false))&expected=204"
    guard let reqURL = URL(string: "http://127.0.0.1:\(runtime.controllerPort)\(path)") else { return [:] }
    var req = URLRequest(url: reqURL, timeoutInterval: TimeInterval(timeoutMs) / 1_000.0 + 2.0)
    req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")

    guard let (data, resp) = try? await delaySession.data(for: req),
      let http = resp as? HTTPURLResponse, http.statusCode == 200,
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Int]
    else { return [:] }

    var out: [UUID: Int] = [:]
    for (raw, ms) in dict where ms > 0 {
      if raw.hasPrefix("LUKOU_NODE_") {
        let h = String(raw.dropFirst(11))
        if h.count == 32, let id = UUID(uuidString: "\(h.prefix(8))-\(h.dropFirst(8).prefix(4))-\(h.dropFirst(12).prefix(4))-\(h.dropFirst(16).prefix(4))-\(h.dropFirst(20))") {
          out[id] = ms
        }
      }
    }
    return out
  }

  // MARK: - Connections & Log Attribution

  private struct ConnectionsPayload: Decodable {
    struct Item: Decodable {
      struct Meta: Decodable {
        let host: String?, destinationIP: String?, sourcePort: String?
        enum CodingKeys: String, CodingKey { case host, destinationIP, sourcePort }
        init(from d: Decoder) throws {
          let c = try d.container(keyedBy: CodingKeys.self)
          host = try? c.decode(String.self, forKey: .host)
          destinationIP = try? c.decode(String.self, forKey: .destinationIP)
          sourcePort = (try? c.decode(String.self, forKey: .sourcePort)) ?? (try? c.decode(Int.self, forKey: .sourcePort)).map(String.init)
        }
      }
      let id: String, metadata: Meta, rule: String?, rulePayload: String?, chains: [String]?, start: String?
    }
    let connections: [Item]?
  }

  public func pollRuntimeConnections() async throws -> [RelayConnection] {
    ingestNewLogLines()
    if activeRuntime != nil, let items = await fetchConnections() {
      var liveIDs = Set<String>()
      liveIDs.reserveCapacity(items.count)
      for item in items {
        liveIDs.insert(item.id)
        let relayID: UUID
        if let cached = mihomoConnRelayIDs[item.id] {
          relayID = cached
        } else {
          guard let sp = item.metadata.sourcePort.flatMap(UInt16.init),
            let resolved = relay.origins.lookup(sourcePort: sp, at: item.start.flatMap(Self.parseRFC3339) ?? Date())
          else { continue }
          mihomoConnRelayIDs[item.id] = resolved
          relayID = resolved
        }
        let ruleText = item.rule.map { r in (item.rulePayload?.isEmpty == false) ? "\(r)(\(item.rulePayload!))" : r }
        // Mihomo `/connections` returns chains leaf-to-root (`[node, group]`); normalize to group-first (`[group, node]`).
        let normalizedChains = item.chains.map { Array($0.reversed()) }
        relay.table.annotate(id: relayID, rule: ruleText, chains: normalizedChains)
      }
      if mihomoConnRelayIDs.count > liveIDs.count {
        mihomoConnRelayIDs = mihomoConnRelayIDs.filter { liveIDs.contains($0.key) }
      }
    }
    flushClosedDebugRecords(olderThan: Date().addingTimeInterval(-1.2))
    return relay.table.snapshot()
  }

  private func flushClosedDebugRecords(olderThan cutoff: Date?) {
    guard let relayDebugWriter else { return }
    let drained = relay.table.drainPendingClosed(olderThan: cutoff)
      .filter { !$0.displayHost.isEmpty || $0.isFailure }
    if !drained.isEmpty {
      relayDebugWriter.appendAsync(drained.map(RelayCloseDebugRecord.init))
    }
  }

  public func closeRelayConnections(matchingHosts hosts: Set<String>) async {
    guard !hosts.isEmpty else { return }
    let norm = Set(hosts.map(DomainNameGrouping.normalize))
    for conn in relay.table.snapshot() where conn.isActive {
      let h = DomainNameGrouping.normalize(conn.displayHost)
      if !h.isEmpty && norm.contains(h) {
        relay.closeSession(id: conn.id)
      }
    }
    await closeConnections { item in
      let h = DomainNameGrouping.normalize(item.metadata.host ?? "")
      let ip = DomainNameGrouping.normalize(item.metadata.destinationIP ?? "")
      return (!h.isEmpty && norm.contains(h)) || (!ip.isEmpty && norm.contains(ip))
    }
  }

  public func closeRelayConnections(inGroup groupID: String) async {
    let rg = MihomoConfigExporter.runtimeGroupName(groupID: groupID)
    for conn in relay.table.snapshot() where conn.isActive && conn.chains.contains(rg) {
      relay.closeSession(id: conn.id)
    }
    await closeConnections { $0.chains?.contains(rg) == true }
  }

  public func closeAllRelayConnections() async {
    for conn in relay.table.snapshot() where conn.isActive {
      relay.closeSession(id: conn.id)
    }
    if activeRuntime != nil {
      _ = try? await controllerRequest(path: "/connections", method: "DELETE")
    }
  }

  public func closeRelayConnection(id: UUID) async { relay.closeSession(id: id) }
  public func clearConnectionHistory() async { relay.table.clearHistory() }
  public func flushDNSCache() async throws { _ = try await controllerRequest(path: "/cache/dns/flush", method: "POST") }

  private func fetchConnections() async -> [ConnectionsPayload.Item]? {
    guard let data = try? await controllerRequest(path: "/connections", method: "GET") else { return nil }
    return (try? JSONDecoder().decode(ConnectionsPayload.self, from: data))?.connections
  }

  private func closeConnections(where predicate: (ConnectionsPayload.Item) -> Bool) async {
    guard activeRuntime != nil, let items = await fetchConnections() else { return }
    let ids = items.filter(predicate).map(\.id)
    guard !ids.isEmpty else { return }
    await withTaskGroup(of: Void.self) { group in
      for id in ids { group.addTask { _ = try? await self.controllerRequest(path: "/connections/\(self.urlEncode(id, path: true))", method: "DELETE") } }
    }
  }

  // MARK: - Log Tailing & Helpers

  private func openStrictLogFile() throws -> FileHandle {
    let fd = Darwin.open(logURL.path, O_CREAT | O_WRONLY | O_TRUNC | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    _ = Darwin.fchmod(fd, 0o600)
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  private func ingestNewLogLines() {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
      let size = attrs[.size] as? UInt64 else { return }
    if size > Self.maxLogBytes {
      if let fh = FileHandle(forWritingAtPath: logURL.path) { try? fh.truncate(atOffset: 0); try? fh.close() }
      logOffset = 0; return
    }
    if size < logOffset { logOffset = 0 }
    guard size > logOffset else { return }
    if size - logOffset > 256 * 1024 { logOffset = size - 256 * 1024 }
    guard let fh = try? FileHandle(forReadingFrom: logURL) else { return }
    defer { try? fh.close() }
    try? fh.seek(toOffset: logOffset)
    guard let chunk = try? fh.readToEnd(), let lastNL = chunk.lastIndex(of: 0x0A) else { return }
    let complete = chunk[chunk.startIndex...lastNL]
    logOffset += UInt64(complete.count)

    for raw in String(decoding: complete, as: UTF8.self).split(separator: "\n") {
      let line = String(raw)
      guard let sp = ClientConnectionOrigins.extractLoopbackPort(from: line),
        let relayID = relay.origins.lookup(sourcePort: sp, at: extractLogTimestamp(line) ?? Date()),
        let parsed = MihomoLogParser.parse(line)
      else { continue }
      relay.table.annotate(
        id: relayID,
        rule: parsed.rule,
        chains: parsed.chains,
        upstreamError: parsed.upstreamError.map(redact))
    }
  }

  private func tailLogLines(maxBytes: UInt64) -> [String] {
    guard let fh = try? FileHandle(forReadingFrom: logURL),
      let size = (try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? UInt64, size > 0
    else { return [] }
    defer { try? fh.close() }
    let start = size > maxBytes ? size - maxBytes : 0
    try? fh.seek(toOffset: start)
    guard let data = try? fh.readToEnd(), !data.isEmpty else { return [] }
    let slice = (start > 0 ? data.firstIndex(of: 0x0A).map { data[data.index(after: $0)...] } : nil) ?? data[...]
    return String(decoding: slice, as: UTF8.self).split(separator: "\n").map { redact(String($0)) }
  }

  private func extractLogTimestamp(_ line: String) -> Date? {
    guard let r = line.range(of: "time=\"") else { return nil }
    let rest = line[r.upperBound...]
    guard let end = rest.firstIndex(of: "\"") else { return nil }
    return Self.parseRFC3339(String(rest[..<end]))
  }

  private static func parseRFC3339(_ raw: String) -> Date? {
    isoLock.withLock { isoFrac.date(from: raw) ?? isoWhole.date(from: raw) }
  }

  private func waitUntilReady(controllerPort: Int, secret: String, proc: Process, expectedGen: UInt64) async throws -> String {
    let deadline = ContinuousClock.now + .seconds(8)
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(controllerPort)/version")!, timeoutInterval: 1.0)
    req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    while ContinuousClock.now < deadline {
      guard generation == expectedGen else { throw CoreDriverError.controllerUnavailable("启动已取消") }
      if !proc.isRunning { throw CoreDriverError.processExited(proc.terminationStatus, tailLogLines(maxBytes: 16_384).suffix(6).joined(separator: " | ")) }
      if let (data, resp) = try? await controllerSession.data(for: req),
        (resp as? HTTPURLResponse)?.statusCode == 200,
        let ver = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? String { return ver }
      try? await Task.sleep(for: .milliseconds(100))
    }
    throw CoreDriverError.startupTimeout(tailLogLines(maxBytes: 16_384).suffix(4).joined(separator: " | "))
  }

  private func controllerRequest(path: String, method: String, body: Data? = nil) async throws -> Data {
    guard let runtime = activeRuntime, let secret = activeSecret else { throw CoreDriverError.controllerUnavailable("核心未运行") }
    guard let url = URL(string: "http://127.0.0.1:\(runtime.controllerPort)\(path)") else { throw CoreDriverError.invalidConfiguration("无效 API 路径") }
    var req = URLRequest(url: url, timeoutInterval: 4)
    req.httpMethod = method; req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let (data, resp) = try await controllerSession.data(for: req)
    guard let http = resp as? HTTPURLResponse else { throw CoreDriverError.controllerUnavailable("无响应") }
    guard (200...299).contains(http.statusCode) else {
      let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String ?? ""
      throw CoreDriverError.controllerUnavailable("HTTP \(http.statusCode)\(msg.isEmpty ? "" : "：\(msg)")")
    }
    return data
  }

  private func recoverStaleProcess() {
    guard let pid = (try? String(contentsOf: pidURL, encoding: .utf8)).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), pid > 1 else { return }
    var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
    let len = proc_pidpath(pid, &buf, UInt32(buf.count))
    if len > 0, String(decoding: buf.prefix(Int(len)), as: UTF8.self).lowercased().contains("mihomo") {
      _ = Darwin.kill(pid, SIGTERM)
      for _ in 0..<10 { if Darwin.kill(pid, 0) != 0 { break }; usleep(50_000) }
      if Darwin.kill(pid, 0) == 0 { _ = Darwin.kill(pid, SIGKILL) }
    }
    try? FileManager.default.removeItem(at: pidURL)
  }

  private func pickFreeLoopbackPort(avoiding excluded: Set<Int>) -> Int {
    for _ in 0..<20 {
      let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { continue }; defer { Darwin.close(fd) }
      var a = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0,0,0,0,0,0,0,0))
      var len = socklen_t(MemoryLayout<sockaddr_in>.size)
      let ok = withUnsafeMutablePointer(to: &a) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          Darwin.bind(fd, sa, len) == 0 && Darwin.getsockname(fd, sa, &len) == 0
        }
      }
      let p = Int(UInt16(bigEndian: a.sin_port))
      if ok && p >= 1_024 && !excluded.contains(p) { return p }
    }
    return 18_890
  }

  private func updateRedactionSecrets(nodes: [ProxyNode], apiSecret: String) {
    redactionSecrets.insert(apiSecret)
    for n in nodes {
      if n.secret.count >= 4 { redactionSecrets.insert(n.secret) }
      if let tok = n.token, tok.count >= 4 { redactionSecrets.insert(tok) }
    }
  }

  private func redact(_ text: String) -> String {
    redactionSecrets.reduce(text) { $0.contains($1) ? $0.replacingOccurrences(of: $1, with: "<REDACTED>") : $0 }
  }

  private nonisolated func urlEncode(_ s: String, path: Bool) -> String {
    var allowed = path ? CharacterSet.urlPathAllowed : CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: path ? "/?&=#%" : "&=+#/?%")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
  }
}
