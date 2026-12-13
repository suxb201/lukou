import LukouKit
import SwiftUI

struct OutboundsView: View {
  let model: AppModel

  private enum SidebarChoice: Hashable { case group(String), allNodes }

  @State private var choice: SidebarChoice = .allNodes
  @State private var hasInitializedChoice = false
  @State private var searchText = ""
  @State private var selectedNodeIDs: Set<UUID> = []
  @State private var sortOrder: [KeyPathComparator<NodeRow>] = [.init(\.delayRank, order: .forward)]
  @State private var editingGroup: ProxyGroupDefinition?
  @State private var creatingGroup = false
  @State private var showingImport = false

  struct NodeRow: Identifiable {
    let id: UUID
    let node: ProxyNode
    let name: String
    let proto: String
    let server: String
    let groupSummary: String
    let isActiveInSelectedGroup: Bool
    let delayStatus: NodeDelayStatus?
    let delayRank: Int
  }

  private var selectedGroup: ProxyGroupDefinition? {
    if case .group(let id) = choice { return model.proxyGroups.first { $0.id == id } }
    return nil
  }

  private var filteredRows: [NodeRow] {
    let sourceNodes: [ProxyNode]
    let activeID: UUID?
    if let g = selectedGroup {
      let memberIDs = g.resolvedNodeIDs(in: model.nodes)
      sourceNodes = memberIDs.compactMap { model.nodeByID[$0] }
      activeID = g.activeNodeID(in: model.nodes)
    } else {
      sourceNodes = model.nodes
      activeID = model.defaultGroup?.activeNodeID(in: model.nodes)
    }

    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let rows = sourceNodes.compactMap { node -> NodeRow? in
      if !query.isEmpty,
        !node.name.lowercased().contains(query),
        !node.server.lowercased().contains(query),
        !node.kind.shortName.lowercased().contains(query)
      { return nil }
      let groups = (model.groupsByNodeID[node.id] ?? []).map(\.name).joined(separator: " / ")
      let status = model.nodeDelays[node.id]
      return NodeRow(
        id: node.id, node: node, name: node.name, proto: node.kind.shortName,
        server: node.endpointDescription, groupSummary: groups.isEmpty ? "—" : groups,
        isActiveInSelectedGroup: node.id == activeID,
        delayStatus: status, delayRank: status?.sortValue ?? (Int.max - 3))
    }
    return rows.sorted(using: sortOrder)
  }

  var body: some View {
    HSplitView {
      sidebar
        .frame(minWidth: 195, idealWidth: 215, maxWidth: 250)
      detailPane
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .navigationTitle("节点")
    .onAppear {
      if !hasInitializedChoice {
        hasInitializedChoice = true
        if case .allNodes = choice, let def = model.defaultGroup {
          choice = .group(def.id)
        }
      }
    }
    .sheet(item: $editingGroup) { group in
      GroupEditorSheet(model: model, existing: group)
    }
    .sheet(isPresented: $creatingGroup) {
      GroupEditorSheet(model: model, existing: nil)
    }
    .sheet(isPresented: $showingImport) {
      ImportProxySheet(model: model)
    }
  }

  private var sidebar: some View {
    List(selection: $choice) {
      Section("用途分组") {
        ForEach(model.proxyGroups) { group in
          let style = GroupBadge.style(for: group.name)
          let activeID = group.activeNodeID(in: model.nodes)
          let activeName = activeID.flatMap { model.nodeByID[$0]?.name } ?? "无可用节点"
          let memberCount = group.resolvedNodeIDs(in: model.nodes).count

          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
              Image(systemName: style.symbol).foregroundStyle(style.tint)
              Text(style.label).font(.body.weight(.medium))
              if group.isDefault {
                Text("默认")
                  .font(.caption2)
                  .padding(.horizontal, 5).padding(.vertical, 1)
                  .background(style.tint.opacity(0.2), in: Capsule())
                  .foregroundStyle(style.tint)
              }
              Spacer()
              Text("\(memberCount)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack {
              Text(activeName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
              Spacer()
              if let activeID { DelayBadge(status: model.nodeDelays[activeID]) }
            }
          }
          .padding(.vertical, 2)
          .tag(SidebarChoice.group(group.id))
          .contextMenu {
            Button("编辑分组…") { editingGroup = group }
            if !group.isDefault {
              Button("设为默认分组") { Task { await model.setDefaultGroup(group.id) } }
            }
            Button("一键选最快") { Task { await model.selectFastestNode(inGroup: group.id) } }
              .disabled(!model.isConnected)
            Divider()
            Button("删除分组", role: .destructive) {
              let next = model.proxyGroups.first { $0.id != group.id }
              Task {
                await model.deleteGroup(group.id)
                if case .group(let cid) = choice, cid == group.id {
                  choice = next.map { .group($0.id) } ?? .allNodes
                }
              }
            }
            .disabled(model.proxyGroups.count <= 1)
          }
        }
      }

      Section("节点池") {
        HStack {
          Label("全部节点", systemImage: "server.rack")
          Spacer()
          Text("\(model.nodes.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .tag(SidebarChoice.allNodes)
      }
    }
    .safeAreaInset(edge: .bottom) {
      HStack {
        Button { creatingGroup = true } label: { Label("新建分组", systemImage: "plus") }
          .buttonStyle(.borderless)
        Spacer()
        Button { showingImport = true } label: { Label("导入", systemImage: "square.and.arrow.down") }
          .buttonStyle(.borderless)
      }
      .padding(10)
      .background(.bar)
    }
  }

  private var detailPane: some View {
    let rows = filteredRows
    let testableIDs = rows.map(\.id)

    return VStack(spacing: 0) {
      HStack(spacing: 8) {
        if let g = selectedGroup {
          let style = GroupBadge.style(for: g.name)
          Label(style.label, systemImage: style.symbol)
            .font(.headline)
            .foregroundStyle(style.tint)
            .lineLimit(1)
            .fixedSize()
          if let f = g.filter {
            Text("正则：\(f.include)")
              .font(.caption).foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.tail)
              .layoutPriority(-1)
              .help(f.include)
          }
        } else {
          Text("全部节点").font(.headline).fixedSize()
        }

        Spacer(minLength: 6)

        TextField("筛选节点 / 服务器", text: $searchText)
          .textFieldStyle(.roundedBorder)
          .frame(minWidth: 120, idealWidth: 155, maxWidth: 175)

        if let prog = model.delayProgress {
          Button { model.cancelDelayTests() } label: {
            Label("取消 (\(prog.done)/\(prog.total))", systemImage: "xmark.circle")
          }
          .controlSize(.small)
          .fixedSize()
        } else {
          Button { model.testDelays(for: testableIDs) } label: {
            Label("测延迟", systemImage: "speedometer")
          }
          .disabled(!model.isConnected || testableIDs.isEmpty)
          .controlSize(.small)
          .fixedSize()
        }

        if let g = selectedGroup {
          Button { Task { await model.selectFastestNode(inGroup: g.id) } } label: {
            Label("选最快", systemImage: "bolt.fill")
          }
          .disabled(!model.isConnected || testableIDs.isEmpty)
          .controlSize(.small)
          .fixedSize()

          Button("编辑") { editingGroup = g }
            .controlSize(.small)
            .fixedSize()
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      Divider()

      if rows.isEmpty {
        ContentUnavailableView(
          "暂无匹配节点",
          systemImage: "server.rack",
          description: Text(model.nodes.isEmpty ? "点击左下角「导入」添加代理节点或订阅。" : "调整筛选条件或编辑分组规则。"))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Table(rows, selection: $selectedNodeIDs, sortOrder: $sortOrder) {
          TableColumn("节点", value: \.name) { row in
            HStack(spacing: 6) {
              if row.isActiveInSelectedGroup {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(LukouPalette.green)
                  .font(.caption)
              }
              Text(row.name).lineLimit(1)
            }
          }
          .width(min: 118, ideal: 138)

          TableColumn("协议", value: \.proto) { row in
            Text(row.proto).font(.caption.monospaced()).foregroundStyle(.secondary)
          }
          .width(50)

          TableColumn("服务器", value: \.server) { row in
            Text(row.server).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
          }
          .width(min: 115, ideal: 138)

          TableColumn("所属分组", value: \.groupSummary) { row in
            Text(row.groupSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
          .width(min: 74, ideal: 92)

          TableColumn("延迟", value: \.delayRank) { row in
            DelayBadge(status: row.delayStatus)
          }
          .width(56)

          TableColumn("操作") { row in
            if let g = selectedGroup ?? model.defaultGroup {
              let isMember = selectedGroup != nil || (model.groupsByNodeID[row.id]?.contains(where: { $0.id == g.id }) == true)
              if row.isActiveInSelectedGroup {
                Text("当前").font(.caption).foregroundStyle(LukouPalette.green)
              } else if isMember {
                Button("使用") {
                  Task { await model.selectNode(row.id, inGroup: g.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
              }
            }
          }
          .width(56)
        }
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: UUID.self) { ids in
          let targets = ids.isEmpty ? [] : Array(ids)
          if let g = selectedGroup, let first = targets.first {
            Button("设为「\(g.name)」当前节点") {
              Task { await model.selectNode(first, inGroup: g.id) }
            }
          } else if let first = targets.first, let memberGroups = model.groupsByNodeID[first], !memberGroups.isEmpty {
            ForEach(memberGroups) { g in
              Button("设为「\(g.name)」当前节点") {
                Task { await model.selectNode(first, inGroup: g.id) }
              }
            }
          }
          Button("测所选节点延迟") { model.testDelays(for: targets) }
            .disabled(!model.isConnected || targets.isEmpty)
          Divider()
          Button("从 proxies.conf 删除", role: .destructive) {
            Task { await model.deleteNodes(ids) }
          }
          .disabled(targets.isEmpty)
        } primaryAction: { ids in
          if let g = selectedGroup, let first = ids.first {
            Task { await model.selectNode(first, inGroup: g.id) }
          }
        }
      }
    }
  }
}

// MARK: - Unified Group + Filter + Members Editor Sheet (Stays Open on Validation Error)

private struct GroupEditorSheet: View {
  let model: AppModel
  let existing: ProxyGroupDefinition?
  @Environment(\.dismiss) private var dismiss

  @State private var name: String
  @State private var includeRegex: String
  @State private var excludeRegex: String
  @State private var manualNodeIDs: Set<UUID>
  @State private var filterText = ""
  @State private var errorMessage: String?
  @State private var isSaving = false

  init(model: AppModel, existing: ProxyGroupDefinition?) {
    self.model = model
    self.existing = existing
    _name = State(initialValue: existing?.name ?? "")
    _includeRegex = State(initialValue: existing?.filter?.include ?? "")
    _excludeRegex = State(initialValue: existing?.filter?.exclude ?? "")
    _manualNodeIDs = State(initialValue: Set(existing?.nodeIDs ?? []))
  }

  private var compiledPreviewFilter: NodeNameFilter.Compiled? {
    let inc = includeRegex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !inc.isEmpty else { return nil }
    let exc = excludeRegex.trimmingCharacters(in: .whitespacesAndNewlines)
    return NodeNameFilter.Compiled(NodeNameFilter(include: inc, exclude: exc.isEmpty ? nil : exc))
  }

  private var previewMatchCount: Int {
    let inc = includeRegex.trimmingCharacters(in: .whitespacesAndNewlines)
    let exc = excludeRegex.trimmingCharacters(in: .whitespacesAndNewlines)
    let filter: NodeNameFilter? = inc.isEmpty ? nil : NodeNameFilter(include: inc, exclude: exc.isEmpty ? nil : exc)
    let temp = ProxyGroupDefinition(id: "tmp", name: "tmp", nodeIDs: Array(manualNodeIDs), filter: filter)
    return temp.resolvedNodeIDs(in: model.nodes).count
  }

  var body: some View {
    let compiled = compiledPreviewFilter
    VStack(alignment: .leading, spacing: 12) {
      Text(existing == nil ? "新建用途分组" : "编辑分组「\(existing!.name)」").font(.headline)

      Form {
        TextField("分组名称（如：通用代理、自定义分组）", text: $name)
        TextField("正则包含（留空则仅用手动节点）", text: $includeRegex)
        TextField("正则排除（可选）", text: $excludeRegex)
      }
      .formStyle(.grouped)
      .fixedSize(horizontal: false, vertical: true)

      HStack {
        Text("手动附加节点（已选 \(manualNodeIDs.count) · 总命中 \(previewMatchCount)）").font(.subheadline)
        Spacer()
        TextField("搜索节点", text: $filterText).textFieldStyle(.roundedBorder).frame(width: 170)
      }

      List {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        ForEach(model.nodes.filter { q.isEmpty || $0.name.lowercased().contains(q) }) { node in
          HStack {
            Toggle(node.name, isOn: Binding(
              get: { manualNodeIDs.contains(node.id) },
              set: { if $0 { manualNodeIDs.insert(node.id) } else { manualNodeIDs.remove(node.id) } }
            ))
            if compiled?.matches(node.name) == true {
              Spacer()
              Text("正则命中")
                .font(.caption2)
                .foregroundStyle(LukouPalette.green)
            }
          }
        }
      }
      .frame(height: 190)

      if let err = errorMessage {
        Text(err).font(.callout).foregroundStyle(LukouPalette.red)
      }

      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存") {
          isSaving = true
          Task {
            let err = await model.saveGroup(
              existingID: existing?.id, name: name,
              nodeIDs: Array(manualNodeIDs), include: includeRegex, exclude: excludeRegex)
            isSaving = false
            if let err { errorMessage = err } else { dismiss() }
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(isSaving)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(18)
    .frame(width: 520)
  }
}

private struct ImportProxySheet: View {
  let model: AppModel
  @Environment(\.dismiss) private var dismiss
  @State private var input = ""
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("导入代理节点或 HTTPS 订阅").font(.headline)
      TextEditor(text: $input)
        .font(.system(.body, design: .monospaced))
        .frame(height: 180)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
      if let err = errorMessage {
        Text(err).font(.callout).foregroundStyle(LukouPalette.red)
      }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(model.isImportingProxies ? "导入中…" : "导入") {
          Task {
            let err = await model.importProxies(input: input)
            if let err { errorMessage = err } else { dismiss() }
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.isImportingProxies || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(18)
    .frame(width: 520)
  }
}
