import Foundation
import LukouKit

extension AppModel {
  // MARK: - Outbound Group & Node Actions

  /// Instant node switching via Mihomo REST `PUT /proxies/<group>` (no full YAML reload!).
  func selectNode(_ nodeID: UUID, inGroup groupID: String) async {
    var groups = authoredGroups ?? proxyGroups
    guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
    guard groups[idx].resolvedNodeIDs(in: nodes).contains(nodeID) else {
      lastError = "该节点不属于分组「\(groups[idx].name)」。"
      return
    }
    groups[idx].preferredNodeID = nodeID
    groups[idx].preferredNodeName = nodeByID[nodeID]?.name
    smartAutoAbandonedUntil.removeAll()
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
      for i in smartRules.indices where smartRules[i].targetGroup.caseInsensitiveCompare(oldName) == .orderedSame {
        smartRules[i].targetGroup = name
      }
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
    let deletedName = groups.first(where: { $0.id == groupID })?.name
    groups.removeAll { $0.id == groupID }
    await persistGroups(groups)
    if let deletedName, let fallbackName = defaultGroup?.name {
      var changed = false
      for i in smartRules.indices where smartRules[i].targetGroup.caseInsensitiveCompare(deletedName) == .orderedSame {
        smartRules[i].targetGroup = fallbackName
        changed = true
      }
      if changed { await reloadOrRestartCore() }
    }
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
        showStatus("没有新增节点（全部已存在，跳过 \(result.skippedCount) 条无效/信息行）")
        return nil
      }
      let base = proxyConfigText.trimmingCharacters(in: .whitespacesAndNewlines)
      let updatedText = (base.isEmpty ? "" : base + "\n") + freshLinks.joined(separator: "\n") + "\n"
      let saved = try await configStore.saveProxies(text: updatedText)
      proxyConfigText = updatedText
      nodes = saved
      rebuildCaches()
      await reloadOrRestartCore()
      showStatus("已导入 \(freshLinks.count) 个节点" + (result.skippedCount > 0 ? "（跳过 \(result.skippedCount) 条）" : ""))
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

  private func preserveLeadingComments(lines: [String]) -> String {
    var comments: [String] = []
    for raw in ruleConfigText.components(separatedBy: .newlines) {
      let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if t.isEmpty { continue }
      if t.hasPrefix("#") { comments.append(t) } else { break }
    }
    return EditableConfigurationStore.canonicalRuleText(from: (comments + lines).joined(separator: "\n"))
  }

  private enum RuleNormalization {
    case valid(payload: String, options: [String])
    case invalid(String)
  }

  private func normalizedRulePayloadAndOptions(type rawType: String, payload rawPayload: String, existingOptions: [String]) -> RuleNormalization {
    let upper = rawType.uppercased()
    var payload = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !payload.isEmpty else { return .invalid("请输入匹配域名或 CIDR。") }
    if upper == "DOMAIN" || upper == "DOMAIN-SUFFIX" {
      // Allow users to paste a full URL (`https://www.example.com/login`) or `host:port` directly.
      if payload.contains("://"), let urlHost = URL(string: payload)?.host {
        payload = urlHost
      } else if let slash = payload.firstIndex(of: "/") {
        payload = String(payload[..<slash])
      }
      if !payload.hasPrefix("["), let colon = payload.lastIndex(of: ":"),
        payload[payload.index(after: colon)...].allSatisfy(\.isNumber)
      {
        payload = String(payload[..<colon])
      }
      payload = DomainNameGrouping.normalize(payload)
      guard !payload.isEmpty, DomainNameGrouping.isValidHost(payload) else {
        return .invalid("域名格式无效，请输入如 example.com 或粘贴网页链接。")
      }
      let opts = existingOptions.filter { $0 != "no-resolve" }
      return .valid(payload: payload, options: opts)
    }
    guard !payload.contains(where: \.isWhitespace) else { return .invalid("匹配内容不能包含空格。") }
    if upper == "IP-CIDR" || upper == "IP-CIDR6" {
      if !payload.contains("/"), IPAddress.isLiteral(payload) {
        payload = "\(IPAddress.stripBrackets(payload))/\(payload.contains(":") ? 128 : 32)"
      }
      guard let cidr = IPAddress.parseCIDR(payload), (upper == "IP-CIDR6") == cidr.isV6 else {
        return .invalid("\(upper) 格式无效，应为合法 CIDR（如 \(upper == "IP-CIDR6" ? "2001:db8::/32" : "198.51.100.0/24")）。")
      }
      var opts = existingOptions.filter { $0 != "no-resolve" }
      opts.append("no-resolve")
      return .valid(payload: payload, options: opts)
    }
    let opts = existingOptions.filter { $0 != "no-resolve" }
    return .valid(payload: payload, options: opts)
  }

  func addRule(type: String, payload rawPayload: String, target: ProxyRouteTarget, options: [String] = []) async -> String? {
    let norm: (payload: String, options: [String])
    switch normalizedRulePayloadAndOptions(type: type, payload: rawPayload, existingOptions: options) {
    case .valid(let payload, let opts): norm = (payload, opts)
    case .invalid(let msg): return msg
    }
    let tName = targetName(for: target)
    let line = RoutingRule.serialize(type: type, payload: norm.payload, target: tName, options: norm.options)
    guard let parsed = RoutingRule.parse(line) else { return "规则格式无效。" }
    if parsedRules.contains(where: {
      $0.type == parsed.type && DomainNameGrouping.normalize($0.payload) == DomainNameGrouping.normalize(parsed.payload)
    }) {
      return "已存在相同匹配规则：\(parsed.type),\(parsed.payload)"
    }

    var lines = ruleConfigText.components(separatedBy: .newlines)
    let insertAt = lines.firstIndex(where: RuleHostMatcher.isFallbackRule) ?? lines.endIndex
    lines.insert(parsed.line, at: insertAt)
    return await commitRuleText(EditableConfigurationStore.canonicalRuleText(from: lines.joined(separator: "\n")), affectedHosts: [norm.payload])
  }

  func updateRule(id: Int, type: String, payload rawPayload: String, target: ProxyRouteTarget) async -> String? {
    guard let existing = parsedRules.first(where: { $0.id == id }) else { return "规则不存在。" }
    let norm: (payload: String, options: [String])
    switch normalizedRulePayloadAndOptions(type: type, payload: rawPayload, existingOptions: existing.options) {
    case .valid(let payload, let opts): norm = (payload, opts)
    case .invalid(let msg): return msg
    }
    let newLine = RoutingRule.serialize(type: type, payload: norm.payload, target: targetName(for: target), options: norm.options)
    guard RoutingRule.parse(newLine) != nil else { return "规则格式无效。" }

    var updatedLines = rules
    guard id >= 0, id < updatedLines.count else { return "规则索引已变化。" }
    updatedLines[id] = newLine
    return await commitRuleText(
      preserveLeadingComments(lines: updatedLines),
      affectedHosts: [existing.payload, norm.payload])
  }

  func deleteRules(ids: Set<Int>) async {
    guard !ids.isEmpty else { return }
    let removedHosts = parsedRules.filter { ids.contains($0.id) }.map(\.payload)
    let kept = parsedRules.filter { !ids.contains($0.id) }.map(\.line)
    _ = await commitRuleText(preserveLeadingComments(lines: kept), affectedHosts: removedHosts)
  }

  func moveRules(ids: Set<Int>, to target: ProxyRouteTarget) async {
    guard !ids.isEmpty else { return }
    let tName = targetName(for: target)
    let movedHosts = parsedRules.filter { ids.contains($0.id) }.map(\.payload)
    let lines = parsedRules.map { r -> String in
      guard ids.contains(r.id) else { return r.line }
      return RoutingRule.serialize(type: r.type, payload: r.payload, target: tName, options: r.options)
    }
    _ = await commitRuleText(preserveLeadingComments(lines: lines), affectedHosts: movedHosts)
  }

  func setFallback(to target: ProxyRouteTarget) async {
    let tName = targetName(for: target)
    var lines = parsedRules.filter { !$0.isFallback }.map(\.line)
    lines.append("FINAL,\(tName)")
    _ = await commitRuleText(preserveLeadingComments(lines: lines), affectedHosts: [])
  }

  func removeRedundantRules() async {
    let redundantIDs = Set(ruleFindings.filter { $0.kind == .duplicate || $0.kind == .shadowedBySuffix }.map(\.ruleID))
    await deleteRules(ids: redundantIDs)
    showStatus("已清理 \(redundantIDs.count) 条冗余规则")
  }

  /// Applies routing for 1 or many hosts in a SINGLE disk write + SINGLE Mihomo reload.
  func applyProxyRouting(hosts: [String], target: ProxyRouteTarget, forceExact: Bool = false) async {
    await applyProxyRouting(hosts: hosts, target: target, scope: forceExact ? .exact : .suffix)
  }

  func applyProxyRouting(hosts: [String], target: ProxyRouteTarget, scope: ManagedRuleScope) async {
    guard !hosts.isEmpty else { return }
    let tName = targetName(for: target)
    let observed = relayConnections.map(\.displayHost)
    let plans = hosts.map {
      ManagedRoutingRulePolicy.plan(
        destination: $0, target: tName, scope: scope,
        observedHosts: observed, existingRules: rules)
    }
    let updatedText = EditableConfigurationStore.upsertingManagedRules(plans, into: ruleConfigText)
    let err = await commitRuleText(updatedText, affectedHosts: hosts)
    if err == nil {
      let compiled = CompiledRuleSet(lines: rules)
      let normSet = Set(hosts.map(DomainNameGrouping.normalize))
      smartRules.removeAll { r in
        normSet.contains(r.host) || (compiled.match(host: r.host).map { !$0.isFallback } ?? false)
      }
      directSuggestions.removeAll { item in
        normSet.contains(item.host)
          || (compiled.match(host: item.host).map { !$0.isFallback && $0.target.uppercased() == "DIRECT" } ?? false)
      }
    }
  }

  private func renameRuleTargets(from oldName: String, to newName: String) async {
    let lines = parsedRules.map { r -> String in
      guard r.target.caseInsensitiveCompare(oldName) == .orderedSame else { return r.line }
      return RoutingRule.serialize(type: r.type, payload: r.payload, target: newName, options: r.options)
    }
    _ = await commitRuleText(preserveLeadingComments(lines: lines), affectedHosts: [])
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

    if smartProxyEnabled && routingMode == .rule {
      // Prune expired auto-abandon cooldowns
      smartAutoAbandonedUntil = smartAutoAbandonedUntil.filter { $0.value > now }
      let abandonedHosts = smartManualAbandoned.union(smartAutoAbandonedUntil.keys)

      // 1. Expire or confirm existing smart rules using distinct connection outcomes
      let fallbackGroup = proxyGroups.first(where: { $0.id == smartFallbackGroupID }) ?? defaultGroup
      var rulesChanged = false
      var countsChanged = false
      var kept: [SmartRule] = []
      for var rule in smartRules {
        if rule.isExpired(at: now) {
          smartDebug.appendAsync([SmartDebugRecord(event: "smart.expire", host: rule.host, target: rule.targetGroup, detail: rule.reason)])
          rulesChanged = true
          continue
        }
        let targetGroup = proxyGroups.first(where: { $0.name.caseInsensitiveCompare(rule.targetGroup) == .orderedSame }) ?? fallbackGroup
        if let tg = targetGroup {
          let rName = MihomoConfigExporter.runtimeGroupName(groupID: tg.id)
          let summary = SmartProxyDetector.outcomeSummary(for: rule, runtimeGroup: rName, connections: relayConnections)
          if summary.succeeded != rule.successCount || summary.failed != rule.failureCount {
            rule.successCount = summary.succeeded
            rule.failureCount = summary.failed
            countsChanged = true
          }
          if summary.succeeded == 0 && summary.failed >= 2 {
            smartAutoAbandonedUntil[rule.host] = now.addingTimeInterval(600)
            smartDebug.appendAsync([SmartDebugRecord(event: "smart.abandon", host: rule.host, target: rule.targetGroup, detail: "代理也连续失败 \(summary.failed) 次，暂缓 10 分钟")])
            rulesChanged = true
            continue
          }
        }
        kept.append(rule)
      }

      // 2. Prefetch non-blocking DNS + APNIC CN IPv4 geo profiles for active fallback-direct hosts
      let compiled = compiledRules
      let fallbackMatcher: (String) -> Bool = { host in
        guard let hit = compiled.match(host: host) else { return false }
        return hit.isFallback && hit.target.uppercased() == "DIRECT"
      }
      let cutoff = now.addingTimeInterval(-SmartProxyDetector.window)
      let recentBrowserEvents = browserStore.recentEvents(since: cutoff)
      var geoCandidates = Set<String>()
      for c in relayConnections where c.lastActivityAt >= cutoff {
        let h = DomainNameGrouping.normalize(c.displayHost)
        if !h.isEmpty, !IPAddress.isLiteral(h), fallbackMatcher(h), !kept.contains(where: { $0.matches(host: h) }) {
          geoCandidates.insert(h)
        }
      }
      prefetchGeoIfNeeded(for: geoCandidates)

      // 3. Detect newly failing fallback-direct hosts (TCP relay + Browser webRequest signals + IP geo)
      var candidates = SmartProxyDetector.detect(
        connections: relayConnections,
        existingSmartRules: kept,
        abandonedHosts: abandonedHosts,
        fallbackMatcher: fallbackMatcher,
        geoByHost: hostGeoCache,
        now: now)
      let existingAfterTCP = kept + candidates.map {
        SmartRule(host: $0.host, targetGroup: fallbackGroup?.name ?? "", reason: $0.reason, matchSuffix: $0.matchSuffix, createdAt: now)
      }
      let browserCandidates = SmartProxyDetector.detectBrowserFailures(
        events: recentBrowserEvents,
        connections: relayConnections,
        existingSmartRules: existingAfterTCP,
        abandonedHosts: abandonedHosts,
        fallbackMatcher: fallbackMatcher,
        geoByHost: hostGeoCache,
        now: now)
      candidates.append(contentsOf: browserCandidates)
      var newlyAdded: [SmartRule] = []
      if let fg = fallbackGroup {
        for c in candidates {
          let newRule = SmartRule(
            host: c.host, targetGroup: fg.name, reason: c.reason,
            matchSuffix: c.matchSuffix, createdAt: now, expiresAt: now.addingTimeInterval(3_600))
          kept.append(newRule)
          newlyAdded.append(newRule)
          smartDebug.appendAsync([SmartDebugRecord(event: "smart.add", host: c.host, target: fg.name, detail: "\(c.matchSuffix ? "suffix" : "host"): \(c.reason)")])
          rulesChanged = true
        }
      }
      if rulesChanged {
        smartRules = kept
        updateAttentionAndDockBadge()
        await reloadSmartRules()
        // Immediately close stuck direct sockets for newly rescued domains so browsers retry via proxy right away
        if !newlyAdded.isEmpty {
          let hostsToClose = Set(
            relayConnections
              .filter { c in c.isActive && newlyAdded.contains { $0.matches(host: c.displayHost) } }
              .map { DomainNameGrouping.normalize($0.displayHost) }
              .filter { !$0.isEmpty }
          )
          if !hostsToClose.isEmpty {
            await driver.closeRelayConnections(matchingHosts: hostsToClose)
          }
        }
      } else if countsChanged {
        smartRules = kept
        updateAttentionAndDockBadge()
      }
    }

    if directProbeEnabled {
      // Skip domains rescued by Smart Proxy or recently failed directly (prevents false direct suggestions on SNI-blocked sites)
      let recentDirectFailureCutoff = now.addingTimeInterval(-300)
      let recentlyFailedDirectHosts = Set(
        relayConnections
          .filter { $0.isDirectRoute && $0.isFailure && $0.lastActivityAt >= recentDirectFailureCutoff }
          .map { DomainNameGrouping.normalize($0.displayHost) }
      )
      // Safely probe non-sensitive proxied domains that had slow first-byte latency
      let recentSlow = relayConnections.filter {
        !$0.isDirectRoute && !$0.isRejectRoute && !$0.isFailure
          && ($0.firstByteDuration ?? 0) >= 0.08
          && now.timeIntervalSince($0.startedAt) <= 20
      }
      for conn in recentSlow.prefix(2) {
        let host = DomainNameGrouping.normalize(conn.displayHost)
        guard !host.isEmpty, !directDismissed.contains(host),
          !recentlyFailedDirectHosts.contains(host),
          !smartRules.contains(where: { $0.matches(host: host) }),
          !directSuggestions.contains(where: { $0.host == host })
        else { continue }
        let proxyMs = Int(((conn.firstByteDuration ?? 0) * 1_000).rounded())
        Task { [weak self] in
          guard let self else { return }
          if let suggestion = await self.directProbe.probeIfEligible(host: host, port: conn.port > 0 ? conn.port : 443, proxyMs: proxyMs) {
            if !self.directDismissed.contains(suggestion.host),
              !self.smartRules.contains(where: { $0.matches(host: suggestion.host) }),
              !self.directSuggestions.contains(where: { $0.host == suggestion.host })
            {
              self.directSuggestions.insert(suggestion, at: 0)
            }
          }
        }
      }
    }
  }

  func prefetchGeoIfNeeded<S: Sequence>(for hosts: S) where S.Element == String {
    let now = Date()
    for raw in hosts {
      let host = DomainNameGrouping.normalize(raw)
      guard !host.isEmpty else { continue }
      if let next = hostGeoNextCheck[host], next > now { continue }
      hostGeoNextCheck[host] = now.addingTimeInterval(30)
      Task { [weak self] in
        guard let self else { return }
        if let profile = await self.hostGeoClassifier.classifyIfNeeded(host: host) {
          self.hostGeoCache[host] = profile
          let ttl = profile == .unresolved ? HostGeoClassifier.unresolvedTTL : HostGeoClassifier.resolvedTTL
          self.hostGeoNextCheck[host] = Date().addingTimeInterval(ttl)
          if self.hostGeoCache.count > HostGeoClassifier.maxCacheEntries {
            let cutoff = Date()
            let expired = self.hostGeoNextCheck.filter { $0.value <= cutoff }.map(\.key)
            for k in expired {
              self.hostGeoCache.removeValue(forKey: k)
              self.hostGeoNextCheck.removeValue(forKey: k)
            }
          }
        }
      }
    }
  }

  func reloadSmartRules() async {
    if !smartProxyEnabled {
      smartRules.removeAll()
    } else if let fg = proxyGroups.first(where: { $0.id == smartFallbackGroupID }) ?? defaultGroup {
      for i in smartRules.indices where smartRules[i].origin == .automatic {
        smartRules[i].targetGroup = fg.name
      }
    }
    await reloadOrRestartCore()
  }

  func makeSmartRulesPermanent(_ ids: Set<UUID>, target: ProxyRouteTarget? = nil) async {
    let picked = smartRules.filter { ids.contains($0.id) }
    guard !picked.isEmpty else { return }

    func resolvedTarget(for groupName: String) -> ProxyRouteTarget {
      if groupName.uppercased() == "DIRECT" { return .direct }
      if groupName.uppercased().hasPrefix("REJECT") { return .reject }
      if let g = proxyGroups.first(where: { $0.name.caseInsensitiveCompare(groupName) == .orderedSame }) {
        return .group(g.id)
      }
      return defaultGroup.map { .group($0.id) } ?? .direct
    }

    var buckets: [ProxyRouteTarget: (suffix: [String], exact: [String])] = [:]
    for r in picked {
      let dest = target ?? resolvedTarget(for: r.targetGroup)
      if r.matchSuffix {
        buckets[dest, default: ([], [])].suffix.append(r.host)
      } else {
        buckets[dest, default: ([], [])].exact.append(r.host)
      }
    }
    for (dest, lists) in buckets {
      if !lists.suffix.isEmpty {
        await applyProxyRouting(hosts: lists.suffix, target: dest, scope: .suffix)
      }
      if !lists.exact.isEmpty {
        await applyProxyRouting(hosts: lists.exact, target: dest, scope: .exact)
      }
    }
  }

  func removeSmartRules(_ ids: Set<UUID>) async {
    let removed = smartRules.filter { ids.contains($0.id) }
    guard !removed.isEmpty else { return }
    for r in removed { smartManualAbandoned.insert(r.host) }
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

  func installBrowserIntegrationIfBundled(reportStatus: Bool = false) {
    guard let appURL = Bundle.main.bundleURL as URL?, appURL.pathExtension == "app" else {
      if reportStatus { lastError = "当前未从 .app 包启动，无法安装内置扩展。" }
      return
    }
    do {
      let res = try BrowserIntegrationInstaller.install(appBundleURL: appURL)
      browserExtensionURL = res.extensionDirectory
      if reportStatus {
        showStatus("已更新浏览器扩展（\(res.buildID)）与 Native Host 桥接")
      }
    } catch {
      if reportStatus { lastError = error.localizedDescription }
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
    let activeSmart = (routingMode == .rule && smartProxyEnabled) ? smartRules : []
    let baseCompiled = compiledRules
    let resolved: [BrowserRouteDecision]? = hosts.isEmpty ? nil : hosts.map { rawHost in
      var decision = resolver(rawHost)
      if !activeSmart.isEmpty, activeSmart.contains(where: { $0.matches(host: decision.host) }) {
        let baseHit = baseCompiled.match(host: decision.host)
        if baseHit == nil || baseHit?.isFallback == true {
          decision.isTemporary = true
        }
      }
      return decision
    }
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
      if !batch.events.isEmpty, debugLoggingEnabled || DebugMode.isEnabled {
        let pageHosts = browserStore.knownPageHosts(sessionId: batch.browserSessionId)
        extensionDebug.appendAsync(BrowserDebugRecordBuilder.records(from: batch, pageHosts: pageHosts))
      }
      // Prefetch IP geo immediately when a fallback-direct page/resource starts loading in browser
      if smartProxyEnabled && routingMode == .rule {
        let fallbackHosts = batch.events
          .filter { $0.phase == .pending || $0.phase == .failed }
          .map(\.host)
          .filter { host in
            guard let hit = compiledRules.match(host: host) else { return false }
            return hit.isFallback && hit.target.uppercased() == "DIRECT"
          }
        prefetchGeoIfNeeded(for: fallbackHosts)
      }
      // Event-driven fast path: immediately evaluate Smart Proxy when browser reports a transport error
      if smartProxyEnabled && routingMode == .rule,
        batch.events.contains(where: { $0.phase == .failed && $0.errorCode.map(SmartProxyDetector.browserTransportErrors.contains) == true })
      {
        Task { [weak self] in await self?.evaluateSmartAndDirectProbes() }
      }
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
