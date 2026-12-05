import Foundation
import LukouKit

extension AppModel {
  // MARK: - Outbound Group & Node Actions

  /// Instant node switching via Mihomo REST `PUT /proxies/<group>` (no full YAML reload!).
  func selectNode(_ nodeID: UUID, inGroup groupID: String) async {
    var groups = authoredGroups ?? proxyGroups
    guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
    groups[idx].preferredNodeID = nodeID
    groups[idx].preferredNodeName = nodeByID[nodeID]?.name
    do {
      try ProxySelectorConfiguration.write(groups, to: selectorsURL, nodes: nodes)
      authoredGroups = groups
      rebuildCaches()
      if isConnected {
        do {
          try await driver.selectNode(nodeID, inGroup: groupID)
          routeRevision += 1
          await driver.closeRelayConnections(inGroup: groupID)
        } catch {
          await reloadOrRestartCore()
        }
      }
    } catch {
      lastError = error.localizedDescription
    }
  }

  func setDefaultGroup(_ groupID: String) async {
    var groups = authoredGroups ?? proxyGroups
    guard groups.contains(where: { $0.id == groupID }) else { return }
    for i in groups.indices { groups[i].isDefault = (groups[i].id == groupID) }
    await persistGroups(groups)
  }

  /// Creates or updates a purpose group in one atomic validation step (returns error text on failure
  /// so modal sheets remain open instead of discarding user edits).
  func saveGroup(
    existingID: String?, name rawName: String,
    nodeIDs: [UUID], include: String, exclude: String
  ) async -> String? {
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard RoutingPolicySet.isValidGroupName(name) else { return "分组名称无效或与保留字冲突。" }

    let inc = include.trimmingCharacters(in: .whitespacesAndNewlines)
    let exc = exclude.trimmingCharacters(in: .whitespacesAndNewlines)
    let filter: NodeNameFilter? = inc.isEmpty ? nil : NodeNameFilter(include: inc, exclude: exc.isEmpty ? nil : exc)
    if let filter, !filter.isValid { return "正则筛选表达式无效。" }
    guard !nodeIDs.isEmpty || filter != nil else { return "至少选择 1 个手动节点或填写正则筛选。" }

    var groups = authoredGroups ?? proxyGroups
    if groups.contains(where: { $0.id != existingID && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
      return "已存在同名分组「\(name)」。"
    }

    var renamedFrom: String?
    if let existingID, let idx = groups.firstIndex(where: { $0.id == existingID }) {
      if groups[idx].name != name { renamedFrom = groups[idx].name }
      groups[idx].name = name
      groups[idx].nodeIDs = nodeIDs
      groups[idx].filter = filter
    } else {
      let id = RoutingPolicySet.makeIdentifier(from: name, existing: Set(groups.map(\.id)))
      groups.append(ProxyGroupDefinition(
        id: id, name: name, nodeIDs: nodeIDs, isDefault: groups.isEmpty, filter: filter))
    }

    await persistGroups(groups)
    if let oldName = renamedFrom {
      await renameRuleTargets(from: oldName, to: name)
    }
    return nil
  }

  func deleteGroup(_ groupID: String) async {
    var groups = authoredGroups ?? proxyGroups
    guard groups.count > 1 else {
      lastError = "至少需要保留一个分组。"
      return
    }
    groups.removeAll { $0.id == groupID }
    await persistGroups(groups)
  }

  private func persistGroups(_ groups: [ProxyGroupDefinition]) async {
    do {
      let normalized = ProxySelectorConfiguration.normalizing(groups)
      try ProxySelectorConfiguration.write(normalized, to: selectorsURL, nodes: nodes)
      authoredGroups = normalized
      rebuildCaches()
      await reloadOrRestartCore()
    } catch {
      lastError = error.localizedDescription
    }
  }

  func importProxies(input: String) async -> String? {
    isImportingProxies = true
    defer { isImportingProxies = false }
    do {
      let result = try await ProxyImportService.resolve(input: input)
      let existingIDs = Set(nodes.map(\.id))
      let freshLinks = zip(result.links, result.nodes).compactMap { link, node in
        existingIDs.contains(node.id) ? nil : link
      }
      if freshLinks.isEmpty {
        statusBanner = "没有新增节点（全部已存在，跳过 \(result.skippedCount) 条无效/信息行）"
        return nil
      }
      let base = proxyConfigText.trimmingCharacters(in: .whitespacesAndNewlines)
      let updatedText = (base.isEmpty ? "" : base + "\n") + freshLinks.joined(separator: "\n") + "\n"
      let saved = try await configStore.saveProxies(text: updatedText)
      proxyConfigText = updatedText
      nodes = saved
      rebuildCaches()
      await reloadOrRestartCore()
      statusBanner = "已导入 \(freshLinks.count) 个节点" + (result.skippedCount > 0 ? "（跳过 \(result.skippedCount) 条）" : "")
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  func deleteNodes(_ ids: Set<UUID>) async {
    guard !ids.isEmpty else { return }
    let removeSources = Set(nodes.filter { ids.contains($0.id) }.compactMap(\.rawSource))
    let keptLines = proxyConfigText.components(separatedBy: .newlines).filter { line in
      !removeSources.contains(line.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let updatedText = keptLines.joined(separator: "\n") + "\n"
    do {
      let saved = try await configStore.saveProxies(text: updatedText)
      proxyConfigText = updatedText
      nodes = saved
      if var groups = authoredGroups {
        for i in groups.indices { groups[i].nodeIDs.removeAll { ids.contains($0) } }
        try? ProxySelectorConfiguration.write(groups, to: selectorsURL, nodes: nodes)
        authoredGroups = groups
      }
      rebuildCaches()
      await reloadOrRestartCore()
    } catch {
      lastError = error.localizedDescription
    }
  }

  // MARK: - Rules Actions

  func targetName(for target: ProxyRouteTarget) -> String {
    switch target {
    case .direct: "DIRECT"
    case .reject: "REJECT"
    case .group(let id): proxyGroups.first(where: { $0.id == id })?.name ?? defaultGroup?.name ?? "通用代理"
    }
  }

  var fallbackTargetName: String {
    parsedRules.last(where: \.isFallback)?.target ?? "DIRECT"
  }

  func addRule(type: String, payload rawPayload: String, target: ProxyRouteTarget, options: [String] = []) async -> String? {
    let payload = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !payload.isEmpty else { return "请输入匹配域名或 CIDR。" }
    guard !payload.contains(where: \.isWhitespace) else { return "匹配内容不能包含空格。" }
    let tName = targetName(for: target)
    let line = RoutingRule.serialize(type: type, payload: payload, target: tName, options: options)
    guard let parsed = RoutingRule.parse(line) else { return "规则格式无效。" }
    if parsedRules.contains(where: {
      $0.type == parsed.type && DomainNameGrouping.normalize($0.payload) == DomainNameGrouping.normalize(parsed.payload)
    }) {
      return "已存在相同匹配规则：\(parsed.type),\(parsed.payload)"
    }

    var lines = ruleConfigText.components(separatedBy: .newlines)
    let insertAt = lines.firstIndex(where: RuleHostMatcher.isFallbackRule) ?? lines.endIndex
    lines.insert(parsed.line, at: insertAt)
    return await commitRuleText(EditableConfigurationStore.canonicalRuleText(from: lines.joined(separator: "\n")), affectedHosts: [payload])
  }

  func updateRule(id: Int, type: String, payload rawPayload: String, target: ProxyRouteTarget) async -> String? {
    let payload = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !payload.isEmpty, !payload.contains(where: \.isWhitespace) else { return "匹配内容不能为空或含空格。" }
    guard let existing = parsedRules.first(where: { $0.id == id }) else { return "规则不存在。" }
    let newLine = RoutingRule.serialize(type: type, payload: payload, target: targetName(for: target), options: existing.options)
    guard RoutingRule.parse(newLine) != nil else { return "规则格式无效。" }

    var updatedLines = rules
    guard id >= 0, id < updatedLines.count else { return "规则索引已变化。" }
    updatedLines[id] = newLine
    return await commitRuleText(
      EditableConfigurationStore.canonicalRuleText(from: updatedLines.joined(separator: "\n")),
      affectedHosts: [existing.payload, payload])
  }

  func deleteRules(ids: Set<Int>) async {
    guard !ids.isEmpty else { return }
    let removedHosts = parsedRules.filter { ids.contains($0.id) }.map(\.payload)
    let kept = parsedRules.filter { !ids.contains($0.id) }.map(\.line)
    _ = await commitRuleText(EditableConfigurationStore.canonicalRuleText(from: kept.joined(separator: "\n")), affectedHosts: removedHosts)
  }

  func moveRules(ids: Set<Int>, to target: ProxyRouteTarget) async {
    guard !ids.isEmpty else { return }
    let tName = targetName(for: target)
    let movedHosts = parsedRules.filter { ids.contains($0.id) }.map(\.payload)
    let lines = parsedRules.map { r -> String in
      guard ids.contains(r.id) else { return r.line }
      return RoutingRule.serialize(type: r.type, payload: r.payload, target: tName, options: r.options)
    }
    _ = await commitRuleText(EditableConfigurationStore.canonicalRuleText(from: lines.joined(separator: "\n")), affectedHosts: movedHosts)
  }

  func setFallback(to target: ProxyRouteTarget) async {
    let tName = targetName(for: target)
    var lines = parsedRules.filter { !$0.isFallback }.map(\.line)
    lines.append("FINAL,\(tName)")
    _ = await commitRuleText(EditableConfigurationStore.canonicalRuleText(from: lines.joined(separator: "\n")), affectedHosts: [])
  }

  func removeRedundantRules() async {
    let redundantIDs = Set(ruleFindings.filter { $0.kind == .duplicate || $0.kind == .shadowedBySuffix }.map(\.ruleID))
    await deleteRules(ids: redundantIDs)
    statusBanner = "已清理 \(redundantIDs.count) 条冗余规则"
  }

  /// Applies routing for 1 or many hosts in a SINGLE disk write + SINGLE Mihomo reload.
  func applyProxyRouting(hosts: [String], target: ProxyRouteTarget, forceExact: Bool = false) async {
    guard !hosts.isEmpty else { return }
    let tName = targetName(for: target)
    let observed = relayConnections.map(\.displayHost)
    let plans = hosts.map {
      ManagedRoutingRulePolicy.plan(
        destination: $0, target: tName, forceExact: forceExact,
        observedHosts: observed, existingRules: rules)
    }
    let updatedText = EditableConfigurationStore.upsertingManagedRules(plans, into: ruleConfigText)
    let err = await commitRuleText(updatedText, affectedHosts: hosts)
    if err == nil {
      let normSet = Set(hosts.map(DomainNameGrouping.normalize))
      smartRules.removeAll { normSet.contains($0.host) }
      directSuggestions.removeAll { normSet.contains($0.host) }
    }
  }

  private func renameRuleTargets(from oldName: String, to newName: String) async {
    let lines = parsedRules.map { r -> String in
      guard r.target.caseInsensitiveCompare(oldName) == .orderedSame else { return r.line }
      return RoutingRule.serialize(type: r.type, payload: r.payload, target: newName, options: r.options)
    }
    _ = await commitRuleText(EditableConfigurationStore.canonicalRuleText(from: lines.joined(separator: "\n")), affectedHosts: [])
  }

  private func commitRuleText(_ text: String, affectedHosts: [String]) async -> String? {
    let prevRules = rules
    do {
      let saved = try await configStore.saveRules(text: text)
      ruleConfigText = text
      rules = saved
      rebuildRuleCaches()
      await reloadOrRestartCore()

      // Close active sockets whose routing changed (including subdomains covered by suffix rules!)
      let liveHosts = Array(Set(relayConnections.filter(\.isActive).map(\.displayHost) + affectedHosts))
      let changed = Set(RuleHostMatcher.changedHosts(previous: prevRules, updated: saved, candidates: liveHosts))
      if !changed.isEmpty { await driver.closeRelayConnections(matchingHosts: changed) }
      return nil
    } catch {
      lastError = error.localizedDescription
      return error.localizedDescription
    }
  }

  // MARK: - Smart Proxy & Direct-Faster Probe

  func evaluateSmartAndDirectProbes() async {
    let now = Date()

    if smartProxyEnabled {
      // 1. Expire or confirm existing smart rules
      let fallbackGroup = proxyGroups.first(where: { $0.id == smartFallbackGroupID }) ?? defaultGroup
      var changed = false
      var kept: [SmartRule] = []
      for var rule in smartRules {
        if rule.isExpired(at: now) { changed = true; continue }
        if let fg = fallbackGroup {
          let rName = MihomoConfigExporter.runtimeGroupName(groupID: fg.id)
          if let out = SmartProxyDetector.outcome(for: rule.host, runtimeGroup: rName, connections: relayConnections, since: rule.createdAt) {
            if out == .succeeded { rule.successCount += 1 }
            else {
              rule.failureCount += 1
              if rule.failureCount >= 2 {
                smartAbandoned.insert(rule.host)
                changed = true
                continue
              }
            }
          }
        }
        kept.append(rule)
      }

      // 2. Detect newly failing fallback-direct hosts
      let candidates = SmartProxyDetector.detect(
        connections: relayConnections,
        existingSmartHosts: Set(kept.map(\.host)),
        abandonedHosts: smartAbandoned, now: now)
      if let fg = fallbackGroup {
        for c in candidates {
          kept.append(SmartRule(
            host: c.host, targetGroup: fg.name, reason: c.reason,
            createdAt: now, expiresAt: now.addingTimeInterval(3_600)))
          smartDebug.appendAsync([SmartDebugRecord(event: "smart.add", host: c.host, target: fg.name, detail: c.reason)])
          changed = true
        }
      }
      if changed {
        smartRules = kept
        await reloadSmartRules()
      }
    }

    if directProbeEnabled {
      // Safely probe non-sensitive proxied domains that had slow first-byte latency
      let recentSlow = relayConnections.filter {
        !$0.isDirectRoute && !$0.isRejectRoute && !$0.isFailure
          && ($0.firstByteDuration ?? 0) >= 0.08
          && now.timeIntervalSince($0.startedAt) <= 20
      }
      for conn in recentSlow.prefix(2) {
        let host = DomainNameGrouping.normalize(conn.displayHost)
        guard !host.isEmpty, !directDismissed.contains(host),
          !directSuggestions.contains(where: { $0.host == host })
        else { continue }
        let proxyMs = Int(((conn.firstByteDuration ?? 0) * 1_000).rounded())
        Task { [weak self] in
          guard let self else { return }
          if let suggestion = await self.directProbe.probeIfEligible(host: host, port: conn.port > 0 ? conn.port : 443, proxyMs: proxyMs) {
            if !self.directDismissed.contains(suggestion.host),
              !self.directSuggestions.contains(where: { $0.host == suggestion.host })
            {
              self.directSuggestions.insert(suggestion, at: 0)
            }
          }
        }
      }
    }
  }

  func reloadSmartRules() async {
    if !smartProxyEnabled { smartRules.removeAll() }
    await reloadOrRestartCore()
  }

  func makeSmartRulesPermanent(_ ids: Set<UUID>, target: ProxyRouteTarget? = nil) async {
    let picked = smartRules.filter { ids.contains($0.id) }
    guard !picked.isEmpty else { return }
    let dest = target ?? defaultGroup.map { .group($0.id) } ?? .direct
    await applyProxyRouting(hosts: picked.map(\.host), target: dest, forceExact: false)
  }

  func removeSmartRules(_ ids: Set<UUID>) async {
    let removed = smartRules.filter { ids.contains($0.id) }
    guard !removed.isEmpty else { return }
    for r in removed { smartAbandoned.insert(r.host) }
    smartRules.removeAll { ids.contains($0.id) }
    await reloadSmartRules()
  }

  func applyDirectSuggestions(_ items: [DirectRouteSuggestion], forceExact: Bool) async {
    guard !items.isEmpty else { return }
    await applyProxyRouting(hosts: items.map(\.host), target: .direct, forceExact: forceExact)
  }

  func dismissDirectSuggestion(_ host: String) {
    let norm = DomainNameGrouping.normalize(host)
    directDismissed.insert(norm)
    directSuggestions.removeAll { $0.host == norm }
  }

  func clearConnectionHistory() async {
    await driver.clearConnectionHistory()
    relayConnections.removeAll { !$0.isActive }
    updateAttentionAndDockBadge()
  }

  func disconnectRelay(_ id: UUID) async {
    await driver.closeRelayConnection(id: id)
  }

  func toggleDebugLogging(_ enabled: Bool) {
    do {
      try DebugMode.setEnabled(enabled)
      debugLoggingEnabled = enabled
    } catch {
      lastError = error.localizedDescription
    }
  }

  // MARK: - Browser Bridge

  func startBrowserServer() {
    do {
      try browserServer.start { [weak self] request in
        guard let self else {
          return BrowserObservationReply(requestId: request.requestId, accepted: false, online: false, error: "offline")
        }
        return await self.handleBrowserRequest(request)
      }
    } catch {
      browserStatus = "浏览器桥接启动失败：\(error.localizedDescription)"
    }
  }

  func installBrowserIntegrationIfBundled() {
    guard let appURL = Bundle.main.bundleURL as URL?, appURL.pathExtension == "app" else { return }
    if let res = try? BrowserIntegrationInstaller.install(appBundleURL: appURL) {
      browserExtensionURL = res.extensionDirectory
    }
  }

  private func browserTargets() -> [BrowserRoutingTargetOption] {
    var out = proxyGroups.map {
      BrowserRoutingTargetOption(id: "group:\($0.id)", label: $0.name, kind: "group", isDefault: $0.isDefault)
    }
    out.append(BrowserRoutingTargetOption(id: "direct", label: "DIRECT", kind: "direct"))
    out.append(BrowserRoutingTargetOption(id: "reject", label: "REJECT", kind: "reject"))
    return out
  }

  private func makeBrowserReply(
    requestId: String?, accepted: Bool, hosts: [String] = [], error: String? = nil
  ) -> BrowserObservationReply {
    let resolver = BrowserRoutePolicy.resolver(
      mode: routingMode, rules: effectiveRuntimeRules(), groups: proxyGroups, nodes: nodes)
    let resolved = hosts.isEmpty ? nil : hosts.map(resolver)
    return BrowserObservationReply(
      requestId: requestId, accepted: accepted, online: isConnected,
      routingMode: routingMode, routeRevision: routeRevision,
      routes: resolved, routingTargets: browserTargets(), error: error)
  }

  private func handleBrowserRequest(_ request: BrowserBridgeRequest) async -> BrowserObservationReply {
    browserStatus = "已连接浏览器扩展"
    switch request.type {
    case "observation":
      guard let batch = try? request.batch?.validated() else {
        return makeBrowserReply(requestId: request.requestId, accepted: false, error: "invalid_batch")
      }
      browserStore.consume(batch)
      let hosts = Array(Set((batch.hosts ?? []) + batch.events.map(\.host) + batch.pages.map(\.host))).sorted()
      return makeBrowserReply(requestId: request.requestId, accepted: true, hosts: hosts)

    case "resolve-routes":
      let hosts = (request.hosts ?? []).map(DomainNameGrouping.normalize).filter(BrowserObservationContract.validHost)
      return makeBrowserReply(requestId: request.requestId, accepted: true, hosts: hosts)

    case "set-routing-mode":
      guard let mode = request.routingMode else {
        return makeBrowserReply(requestId: request.requestId, accepted: false, error: "invalid_mode")
      }
      routingMode = mode
      await reloadOrRestartCore()
      return makeBrowserReply(requestId: request.requestId, accepted: true)

    case "set-resource-route":
      guard let cmd = try? request.resourceRoute?.validated() else {
        return makeBrowserReply(requestId: request.requestId, accepted: false, error: "invalid_command")
      }
      guard browserStore.containsResource(sessionId: cmd.browserSessionId, pageId: cmd.pageId, host: cmd.host) else {
        return makeBrowserReply(requestId: request.requestId, accepted: false, error: "stale_resource")
      }
      let target: ProxyRouteTarget
      if cmd.targetId == "direct" { target = .direct }
      else if cmd.targetId == "reject" { target = .reject }
      else if cmd.targetId.hasPrefix("group:") {
        let gid = String(cmd.targetId.dropFirst(6))
        guard proxyGroups.contains(where: { $0.id == gid }) else {
          return makeBrowserReply(requestId: request.requestId, accepted: false, error: "unknown_group")
        }
        target = .group(gid)
      } else {
        return makeBrowserReply(requestId: request.requestId, accepted: false, error: "invalid_target")
      }

      await applyProxyRouting(hosts: [cmd.host], target: target, forceExact: cmd.scope == .host)
      // Return fresh routes for ALL hosts on the page in one atomic reply!
      let pageHosts = Array(Set(browserStore.observedHosts(sessionId: cmd.browserSessionId, pageId: cmd.pageId) + [cmd.host])).sorted()
      return makeBrowserReply(requestId: request.requestId, accepted: true, hosts: pageHosts)

    default:
      return makeBrowserReply(requestId: request.requestId, accepted: false, error: "unknown_type")
    }
  }
}
