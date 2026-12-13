import AppKit
import Foundation
import LukouKit
import Observation

enum AppSection: String, CaseIterable, Identifiable {
  case connections = "连接"
  case rules = "规则"
  case smart = "智能代理"
  case outbounds = "节点"
  case configuration = "配置"

  var id: Self { self }
  var systemImage: String {
    switch self {
    case .connections: "point.3.connected.trianglepath.dotted"
    case .rules: "list.bullet.rectangle"
    case .smart: "wand.and.stars"
    case .outbounds: "arrow.triangle.branch"
    case .configuration: "gearshape.2"
    }
  }
}

enum ProxyRouteTarget: Hashable, Identifiable {
  case group(String)
  case direct
  case reject

  var id: String {
    switch self {
    case .group(let id): "group:\(id)"
    case .direct: "direct"
    case .reject: "reject"
    }
  }
}

enum NodeDelayStatus: Equatable {
  case testing
  case latency(Int)
  case timeout
  case failed

  var sortValue: Int {
    switch self {
    case .latency(let ms): ms
    case .testing: Int.max - 2
    case .timeout: Int.max - 1
    case .failed: Int.max
    }
  }
}

@Observable
@MainActor
final class AppModel {
  // MARK: - Navigation & Preferences
  var selectedSection: AppSection? = AppSection(rawValue: UserDefaults.standard.string(forKey: "selectedSection") ?? "") ?? .connections {
    didSet { if let s = selectedSection { UserDefaults.standard.set(s.rawValue, forKey: "selectedSection") } }
  }
  var focusConnectionHost: String?

  var routingMode: RoutingMode = RoutingMode(rawValue: UserDefaults.standard.string(forKey: "routingMode") ?? "") ?? .rule {
    didSet {
      UserDefaults.standard.set(routingMode.rawValue, forKey: "routingMode")
      if oldValue != routingMode { scheduleRoutingModeReload() }
    }
  }

  var configuredPort: Int = {
    let saved = UserDefaults.standard.integer(forKey: "localPort")
    return (1_024...65_535).contains(saved) ? saved : 17_890
  }()

  var autoStartCore: Bool = UserDefaults.standard.object(forKey: "autoStartCore") as? Bool ?? true {
    didSet { UserDefaults.standard.set(autoStartCore, forKey: "autoStartCore") }
  }

  var sendAnyTLSClientMetadata: Bool = UserDefaults.standard.bool(forKey: "sendAnyTLSClientMetadata") {
    didSet {
      UserDefaults.standard.set(sendAnyTLSClientMetadata, forKey: "sendAnyTLSClientMetadata")
      if oldValue != sendAnyTLSClientMetadata, isConnected { Task { await reloadOrRestartCore() } }
    }
  }

  var smartProxyEnabled: Bool = UserDefaults.standard.object(forKey: "smartProxyEnabled") as? Bool ?? true {
    didSet {
      UserDefaults.standard.set(smartProxyEnabled, forKey: "smartProxyEnabled")
      if oldValue != smartProxyEnabled { Task { await reloadSmartRules() } }
    }
  }

  var smartFallbackGroupID: String = UserDefaults.standard.string(forKey: "smartFallbackGroupID") ?? "" {
    didSet {
      UserDefaults.standard.set(smartFallbackGroupID, forKey: "smartFallbackGroupID")
      if oldValue != smartFallbackGroupID { Task { await reloadSmartRules() } }
    }
  }

  var directProbeEnabled: Bool = UserDefaults.standard.object(forKey: "directProbeEnabled") as? Bool ?? true {
    didSet {
      UserDefaults.standard.set(directProbeEnabled, forKey: "directProbeEnabled")
      if !directProbeEnabled { directSuggestions = [] }
    }
  }

  var debugLoggingEnabled: Bool = DebugMode.isEnabled

  // MARK: - Core & Data State
  var coreState: CoreState = .stopped
  var runtimeInfo: CoreRuntimeInfo?
  var nodes: [ProxyNode] = []
  var proxyGroups: [ProxyGroupDefinition] = []
  var rules: [String] = []
  var proxyConfigText = ""
  var ruleConfigText = ""
  var relayConnections: [RelayConnection] = []
  var connectionClockTick = 0
  var smartRules: [SmartRule] = []
  var directSuggestions: [DirectRouteSuggestion] = []

  // MARK: - Cached Derived State (O(1) UI reads — zero reparsing on 1Hz connection ticks!)
  private(set) var parsedRules: [RoutingRule] = []
  private(set) var compiledRules = CompiledRuleSet(lines: [])
  private(set) var ruleFindings: [RuleFinding] = []
  private(set) var nodeByID: [UUID: ProxyNode] = [:]
  private(set) var groupsByNodeID: [UUID: [ProxyGroupDefinition]] = [:]
  private(set) var emptyGroupNames: Set<String> = []
  private(set) var attentionDestinations: [String] = []
  private(set) var runtimeRouteNames = RuntimeRouteNames(nodes: [], groups: [])

  // MARK: - Latency Testing State
  var nodeDelays: [UUID: NodeDelayStatus] = [:]
  var delayProgress: (done: Int, total: Int)?
  var isTestingDelays: Bool { delayProgress != nil }

  // MARK: - Status & Errors
  var statusBanner: String?
  var lastError: String?
  var isImportingProxies = false
  var browserStatus = "等待浏览器扩展连接"
  var browserExtensionURL: URL?

  // MARK: - Internal Services
  @ObservationIgnored let driver: any ProxyCoreDriving
  @ObservationIgnored let configStore: EditableConfigurationStore
  @ObservationIgnored let directProbe = DirectRouteProbe()
  @ObservationIgnored let hostGeoClassifier = HostGeoClassifier()
  @ObservationIgnored let browserServer = BrowserObservationServer()
  @ObservationIgnored let browserStore = BrowserObservationStore()
  @ObservationIgnored let relayDebug = DebugLogWriter(stem: "relay")
  @ObservationIgnored let extensionDebug = DebugLogWriter(stem: "extension")
  @ObservationIgnored let smartDebug = DebugLogWriter(stem: "smart")
  @ObservationIgnored var hostGeoCache: [String: HostGeoProfile] = [:]
  @ObservationIgnored var hostGeoNextCheck: [String: Date] = [:]
  @ObservationIgnored var authoredGroups: [ProxyGroupDefinition]?
  @ObservationIgnored var smartManualAbandoned = Set<String>()
  @ObservationIgnored var smartAutoAbandonedUntil: [String: Date] = [:]
  @ObservationIgnored var directDismissed = Set<String>()
  @ObservationIgnored var appliedRoutingMode: RoutingMode?
  @ObservationIgnored var lastWaitingCount = 0
  @ObservationIgnored var routeRevision = 1
  @ObservationIgnored var monitoringTask: Task<Void, Never>?
  @ObservationIgnored var delayTestTask: Task<Void, Never>?
  @ObservationIgnored var routingReloadTask: Task<Void, Never>?
  @ObservationIgnored var statusDismissTask: Task<Void, Never>?
  @ObservationIgnored var hasPrepared = false
  @ObservationIgnored var lastDockBadge: String?
  @ObservationIgnored var pollFailures = 0

  let configurationDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".lukou", isDirectory: true)
  var selectorsURL: URL { configurationDirectoryURL.appendingPathComponent("selectors.json") }
  var agentPrompt: String {
    "请读取 ~/.lukou/AGENTS.md，并根据我的需求直接配置路口（节点、分组与规则）；完成后检查格式并告诉我改了什么。"
  }

  init(
    driver: (any ProxyCoreDriving)? = nil,
    configStore: EditableConfigurationStore = EditableConfigurationStore()
  ) {
    self.configStore = configStore
    if let driver {
      self.driver = driver
    } else {
      let bundled = Bundle.main.resourceURL?.appendingPathComponent("mihomo")
        ?? URL(fileURLWithPath: "/usr/local/bin/mihomo")
      self.driver = MihomoCoreDriver(executableURL: bundled, relayDebugWriter: relayDebug)
    }
  }

  var isConnected: Bool {
    if case .running = coreState { return true }
    return false
  }

  var isBusy: Bool {
    if case .starting = coreState { return true }
    if case .stopping = coreState { return true }
    return false
  }

  var defaultGroup: ProxyGroupDefinition? {
    proxyGroups.first(where: \.isDefault) ?? proxyGroups.first
  }

  var activeLocalPort: Int { runtimeInfo?.mixedPort ?? configuredPort }
  var httpEndpoint: String { "http://127.0.0.1:\(activeLocalPort)" }
  var socksEndpoint: String { "socks5://127.0.0.1:\(activeLocalPort)" }

  // MARK: - Startup & Shutdown

  func prepare() async {
    guard !hasPrepared else { return }
    hasPrepared = true
    await loadAllFromDisk()
    startBrowserServer()
    installBrowserIntegrationIfBundled()
    if autoStartCore && !nodes.isEmpty {
      await startCore()
    }
  }

  func showStatus(_ message: String, autoDismissAfter seconds: TimeInterval = 4) {
    statusBanner = message
    statusDismissTask?.cancel()
    statusDismissTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled, let self, self.statusBanner == message else { return }
      self.statusBanner = nil
    }
  }

  func shutdown() async {
    monitoringTask?.cancel(); monitoringTask = nil
    delayTestTask?.cancel(); delayTestTask = nil
    routingReloadTask?.cancel(); routingReloadTask = nil
    statusDismissTask?.cancel(); statusDismissTask = nil
    browserServer.stop()
    await driver.stop()
    DebugLogWriter.flushAllSync()
    coreState = .stopped
    runtimeInfo = nil
  }

  func loadAllFromDisk() async {
    do {
      let loaded = try await configStore.loadOrCreate()
      proxyConfigText = loaded.proxyText
      ruleConfigText = loaded.ruleText
      nodes = loaded.nodes
      rules = loaded.rules
      authoredGroups = try? ProxySelectorConfiguration.load(at: selectorsURL, nodes: nodes)
      rebuildCaches()
    } catch {
      lastError = error.localizedDescription
    }
  }

  func rebuildCaches() {
    let baseGroups = authoredGroups ?? ProxyGrouping.inferredGroups(from: nodes)
    let normalized = ProxySelectorConfiguration.normalizing(baseGroups)
    var resolved: [ProxyGroupDefinition] = []
    var byNode: [UUID: [ProxyGroupDefinition]] = [:]
    var empties = Set<String>()

    for var g in normalized {
      let members = g.resolvedNodeIDs(in: nodes)
      g.preferredNodeID = g.activeNodeID(in: nodes)
      if let activeID = g.preferredNodeID, let n = nodes.first(where: { $0.id == activeID }) {
        g.preferredNodeName = n.name
      }
      if members.isEmpty { empties.insert(g.name) }
      resolved.append(g)
      for mid in members { byNode[mid, default: []].append(g) }
    }

    // Invalidate smartFallbackGroupID if its group was removed
    if !smartFallbackGroupID.isEmpty && !resolved.contains(where: { $0.id == smartFallbackGroupID }) {
      smartFallbackGroupID = ""
    }

    self.proxyGroups = resolved
    self.nodeByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
    self.groupsByNodeID = byNode
    self.emptyGroupNames = empties
    self.runtimeRouteNames = RuntimeRouteNames(
      nodes: nodes, groups: resolved, defaultGroupName: defaultGroup?.name)

    // Prune stale delay entries for deleted nodes
    let liveIDs = Set(nodes.map(\.id))
    if nodeDelays.keys.contains(where: { !liveIDs.contains($0) }) {
      nodeDelays = nodeDelays.filter { liveIDs.contains($0.key) }
    }

    rebuildRuleCaches()
  }

  func rebuildRuleCaches() {
    let parsed = RoutingRule.parseAll(rules)
    let knownNames = Set(proxyGroups.map(\.name))
    self.parsedRules = parsed
    self.compiledRules = CompiledRuleSet(lines: rules)
    self.ruleFindings = RuleAudit.findings(
      in: parsed, knownGroupNames: knownNames, emptyGroupNames: emptyGroupNames)
  }

  // MARK: - Core Lifecycle

  func startCore() async {
    guard !nodes.isEmpty else {
      lastError = "请先在「节点」页导入至少一个代理节点。"
      return
    }
    coreState = .starting
    lastError = nil
    do {
      let activeNodeID = defaultGroup?.activeNodeID(in: nodes) ?? nodes[0].id
      let info = try await driver.start(
        nodes: nodes, groups: proxyGroups, selectedNodeID: activeNodeID,
        mixedPort: configuredPort, mode: routingMode, rules: effectiveRuntimeRules(),
        sendAnyTLSClientMetadata: sendAnyTLSClientMetadata)
      runtimeInfo = info
      appliedRoutingMode = routingMode
      coreState = .running(nodeID: activeNodeID)
      pollFailures = 0
      routeRevision += 1
      startMonitoring()
    } catch {
      coreState = .failed(message: error.localizedDescription)
      lastError = error.localizedDescription
    }
  }

  func stopCore() async {
    monitoringTask?.cancel(); monitoringTask = nil
    cancelDelayTests()
    coreState = .stopping
    await driver.stop()
    runtimeInfo = nil
    appliedRoutingMode = nil
    coreState = .stopped
    routeRevision += 1
  }

  func restartCore() async {
    await stopCore()
    await startCore()
  }

  func reloadOrRestartCore() async {
    routingReloadTask?.cancel(); routingReloadTask = nil
    guard !nodes.isEmpty else { await stopCore(); return }
    guard isConnected else {
      if autoStartCore { await startCore() }
      return
    }
    let modeChanged = appliedRoutingMode != nil && appliedRoutingMode != routingMode
    do {
      try await driver.reload(
        nodes: nodes, groups: proxyGroups, selectedNodeID: defaultGroup?.activeNodeID(in: nodes),
        mixedPort: configuredPort, mode: routingMode, rules: effectiveRuntimeRules(),
        sendAnyTLSClientMetadata: sendAnyTLSClientMetadata)
      appliedRoutingMode = routingMode
      routeRevision += 1
      if modeChanged {
        await driver.closeAllRelayConnections()
      }
    } catch {
      await stopCore()
      await startCore()
    }
  }

  func scheduleRoutingModeReload() {
    routingReloadTask?.cancel()
    routingReloadTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(120))
      guard !Task.isCancelled, let self else { return }
      await self.reloadOrRestartCore()
    }
  }

  func changeLocalPort(to newPort: Int) async {
    guard (1_024...65_535).contains(newPort) else {
      lastError = "端口必须在 1024 到 65535 之间。"
      return
    }
    if isConnected {
      do {
        runtimeInfo = try await driver.changePort(to: newPort)
      } catch {
        lastError = error.localizedDescription
        return
      }
    }
    configuredPort = newPort
    UserDefaults.standard.set(newPort, forKey: "localPort")
    if isConnected {
      showStatus("本地代理端口已切换为 \(newPort)")
    }
  }

  func flushDNSCache() async {
    guard isConnected else { return }
    do {
      try await driver.flushDNSCache()
      showStatus("已清理 Mihomo DNS 缓存")
    } catch {
      lastError = error.localizedDescription
    }
  }

  // MARK: - Concurrent Streaming Latency Engine + One-Click Fastest

  func testDelays(for nodeIDs: [UUID], timeoutMs: Int = 3_000) {
    let unique = Array(NSOrderedSet(array: nodeIDs)) as? [UUID] ?? nodeIDs
    guard isConnected, !unique.isEmpty else { return }
    cancelDelayTests()

    for id in unique { nodeDelays[id] = .testing }
    delayProgress = (0, unique.count)

    delayTestTask = Task { [weak self] in
      guard let self else { return }
      var done = 0
      var pendingBatch: [(UUID, NodeDelayStatus)] = []
      var lastFlush = ContinuousClock.now

      let stream = self.driver.testNodeDelays(
        unique, timeoutMs: timeoutMs, url: "https://www.gstatic.com/generate_204", maxConcurrency: 16)

      for await (id, result) in stream {
        if Task.isCancelled { break }
        let status: NodeDelayStatus = switch result {
        case .latency(let ms): .latency(ms)
        case .timeout: .timeout
        case .failed: .failed
        case .cancelled: .failed
        }
        pendingBatch.append((id, status))
        done += 1

        // Coalesce UI writes every 80ms so 90 nodes don't trigger 90 full table rebuilds!
        let now = ContinuousClock.now
        if now - lastFlush >= .milliseconds(80) || done == unique.count {
          for (nid, st) in pendingBatch { self.nodeDelays[nid] = st }
          pendingBatch.removeAll(keepingCapacity: true)
          self.delayProgress = (done, unique.count)
          lastFlush = now
        }
      }

      if !pendingBatch.isEmpty {
        for (nid, st) in pendingBatch { self.nodeDelays[nid] = st }
      }
      // Clear any remaining `.testing` marks if cancelled early
      if Task.isCancelled {
        for id in unique where self.nodeDelays[id] == .testing {
          self.nodeDelays.removeValue(forKey: id)
        }
      }
      self.delayProgress = nil
      self.delayTestTask = nil
    }
  }

  func cancelDelayTests() {
    delayTestTask?.cancel()
    delayTestTask = nil
    delayProgress = nil
    for (id, st) in nodeDelays where st == .testing {
      nodeDelays.removeValue(forKey: id)
    }
  }

  /// One-click「选最快」: uses fresh tested latencies or runs Go-native `/group/{id}/delay` if untested.
  func selectFastestNode(inGroup groupID: String) async {
    guard isConnected, let group = proxyGroups.first(where: { $0.id == groupID }) else { return }
    let members = group.resolvedNodeIDs(in: nodes)
    guard !members.isEmpty else { return }

    var latencyByID: [UUID: Int] = [:]
    for id in members {
      if case .latency(let ms) = nodeDelays[id] { latencyByID[id] = ms }
    }

    if latencyByID.isEmpty {
      cancelDelayTests()
      for id in members { nodeDelays[id] = .testing }
      delayProgress = (0, members.count)
      let tested = await driver.testGroupDelay(
        groupID: groupID, timeoutMs: 3_000, url: "https://www.gstatic.com/generate_204")
      for id in members {
        if let ms = tested[id] {
          nodeDelays[id] = .latency(ms)
          latencyByID[id] = ms
        } else {
          nodeDelays[id] = .timeout
        }
      }
      delayProgress = nil
    }

    guard let fastest = latencyByID.min(by: { $0.value < $1.value }) else {
      lastError = "分组「\(group.name)」当前没有测通的可用节点。"
      return
    }
    await selectNode(fastest.key, inGroup: groupID)
    if let name = nodeByID[fastest.key]?.name {
      showStatus("「\(group.name)」已切换最快节点：\(name)（\(fastest.value)ms）")
    }
  }

  // MARK: - 1Hz Runtime Polling (Fine-Grained: Only Updates Changed Views via @Observable!)

  private func startMonitoring() {
    monitoringTask?.cancel()
    monitoringTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.pollTick()
        try? await Task.sleep(for: .milliseconds(500))
      }
    }
  }

  private func pollTick() async {
    guard isConnected else { return }
    do {
      let snapshot = try await driver.pollRuntimeConnections()
      pollFailures = 0
      let now = Date()
      if snapshot != relayConnections {
        relayConnections = snapshot
        updateAttentionAndDockBadge()
      } else if !attentionDestinations.isEmpty {
        // Expire old failure pins after 120s even when network is idle
        updateAttentionAndDockBadge()
      }
      let waitingCount = relayConnections.reduce(into: 0) { count, c in
        if c.isActive && c.bytesDown == 0 && !c.isFailure && now.timeIntervalSince(c.startedAt) >= 1.7 {
          count += 1
        }
      }
      if waitingCount != lastWaitingCount {
        lastWaitingCount = waitingCount
        connectionClockTick &+= 1
      }
      await evaluateSmartAndDirectProbes()
    } catch {
      pollFailures += 1
      if pollFailures == 10 {
        lastError = "核心连接轮询连续失败，请检查 Mihomo 运行状态。"
      }
    }
  }

  func updateAttentionAndDockBadge() {
    let now = Date()
    var latestSuccessAt: [String: Date] = [:]
    for c in relayConnections where c.bytesDown > 0 && !c.isFailure {
      let h = DomainNameGrouping.normalize(c.displayHost)
      guard !h.isEmpty else { continue }
      let t = c.startedAt
      if let prev = latestSuccessAt[h] {
        if t > prev { latestSuccessAt[h] = t }
      } else {
        latestSuccessAt[h] = t
      }
    }

    var failedHosts = Set<String>()
    for c in relayConnections where RelayActivityOrder.isRecentlyFailed(c, now: now) {
      let h = DomainNameGrouping.normalize(c.displayHost)
      guard !h.isEmpty else { continue }
      let failRef = c.closedAt ?? c.startedAt
      // Clear attention once a newer connection to the same host succeeded or Smart Proxy rescued it
      if let succAt = latestSuccessAt[h], succAt >= failRef { continue }
      if smartRules.contains(where: { $0.successCount > 0 && $0.matches(host: h) }) { continue }
      failedHosts.insert(c.displayHost)
    }
    let sorted = failedHosts.sorted()
    if sorted != attentionDestinations {
      attentionDestinations = sorted
    }
    let badge = sorted.isEmpty ? nil : "\(sorted.count)"
    if badge != lastDockBadge {
      lastDockBadge = badge
      NSApp.dockTile.badgeLabel = badge
    }
  }

  func friendlyChain(for connection: RelayConnection) -> [String] {
    connection.chains.map { runtimeRouteNames.friendly($0) }
  }

  func effectiveRuntimeRules() -> [String] {
    guard smartProxyEnabled, !smartRules.isEmpty else { return rules }
    let activeSmart = smartRules.map(\.ruleLine)
    var merged = rules
    // Insert smart domain rules after explicit user domain rules, but BEFORE IP-CIDR / GEOIP / FINAL rules
    // so non-`no-resolve` IP/GEOIP rules can never hijack smart-proxied domains via poisoned local DNS.
    let insertIdx = merged.firstIndex { line in
      guard let r = RoutingRule.parse(line) else { return false }
      return r.canonicalBucket >= 3
    } ?? merged.endIndex
    merged.insert(contentsOf: activeSmart, at: insertIdx)
    return merged
  }
}
