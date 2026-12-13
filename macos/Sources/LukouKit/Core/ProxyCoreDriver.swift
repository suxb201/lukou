import Foundation

public enum CoreDriverError: Error, LocalizedError, Sendable {
  case executableNotFound(String)
  case startupTimeout(String)
  case processExited(Int32, String)
  case controllerUnavailable(String)
  case invalidConfiguration(String)

  public var errorDescription: String? {
    switch self {
    case .executableNotFound(let p): "未找到 Mihomo 可执行文件：\(p)"
    case .startupTimeout(let detail): "核心启动超时：\(detail)"
    case .processExited(let code, let detail): "核心异常退出（\(code)）：\(detail)"
    case .controllerUnavailable(let detail): "核心控制接口不可用：\(detail)"
    case .invalidConfiguration(let detail): "配置无效：\(detail)"
    }
  }
}

public protocol ProxyCoreDriving: Actor {
  func start(
    nodes: [ProxyNode], groups: [ProxyGroupDefinition], selectedNodeID: UUID?,
    mixedPort: Int, mode: RoutingMode, rules: [String], sendAnyTLSClientMetadata: Bool
  ) async throws -> CoreRuntimeInfo

  func stop() async

  func reload(
    nodes: [ProxyNode], groups: [ProxyGroupDefinition], selectedNodeID: UUID?,
    mixedPort: Int, mode: RoutingMode, rules: [String], sendAnyTLSClientMetadata: Bool
  ) async throws

  func changePort(to mixedPort: Int) async throws -> CoreRuntimeInfo
  func selectProxyGroup(groupID: String) async throws
  func selectNode(_ nodeID: UUID, inGroup groupID: String) async throws
  func testNodeDelay(_ nodeID: UUID, timeoutMs: Int, url: String) async -> DelayTestResult
  nonisolated func testNodeDelays(
    _ nodeIDs: [UUID], timeoutMs: Int, url: String, maxConcurrency: Int
  ) -> AsyncStream<(UUID, DelayTestResult)>
  func testGroupDelay(groupID: String, timeoutMs: Int, url: String) async -> [UUID: Int]
  func pollRuntimeConnections() async throws -> [RelayConnection]
  func closeRelayConnections(matchingHosts hosts: Set<String>) async
  func closeRelayConnections(inGroup groupID: String) async
  func closeAllRelayConnections() async
  func closeRelayConnection(id: UUID) async
  func clearConnectionHistory() async
  func flushDNSCache() async throws
}
