import Defaults
import Foundation

extension TextAgent {
  private typealias Appearance = WorkspaceTagAppearance
  private typealias Directory = WorkspaceTagDirectory

  @MainActor
  struct Catalog {
    private static var generation = UUID()
    var names = Directory.ordered(stored: Defaults[.workspaceTagDirectory], itemTags: History.shared.knownTags)
    var styles = Defaults[.workspaceTagStyles]

    static func including(_ name: String?) -> Catalog {
      var catalog = Catalog()
      if let name, !catalog.names.contains(where: { sameTag($0, name) }) { catalog.names.append(name) }
      return catalog
    }

    // Bind even a filtered result to the full order, styles and associations, not just a count.
    func version(_ rows: [HistoryItemDecorator]) throws -> String {
      let members = rows.filter { !$0.item.tags.isEmpty }.map { row in
        [row.id.uuidString, String(row.tagRevision), row.item.title] + row.item.tags
      }.sorted { $0[0] < $1[0] }
      return try token([[Self.generation.uuidString, try token(styles)], names] + members)
    }

    // The native directory lives in Defaults, relationships in SwiftData. Verify the former
    // first and compensate on save failure. No suspension between validation and commit.
    func commit(_ save: () throws -> Void) throws {
      guard !AppState.shared.directoryFormPresented, !Storage.shared.context.hasChanges else { throw Failure.conflict }
      let oldNames = Defaults[.workspaceTagDirectory]
      let oldStyles = Defaults[.workspaceTagStyles]
      let namesChanged = names != oldNames, stylesChanged = styles != oldStyles
      if namesChanged && !DefaultsTagDirectoryWriter().saveNames(names) { throw Failure.saveFailed }
      if stylesChanged { Defaults[.workspaceTagStyles] = styles }
      do {
        guard Defaults[.workspaceTagStyles] == styles else { throw Failure.saveFailed }
        try save()
        if namesChanged || stylesChanged { Self.generation = UUID() }
      } catch {
        if stylesChanged { Defaults[.workspaceTagStyles] = oldStyles }
        if namesChanged { Defaults[.workspaceTagDirectory] = oldNames }
        throw error
      }
    }

    mutating func customize(_ name: String, fields: [String: String]) throws {
      var style = Appearance.style(for: name, in: styles)
      if let value = fields["color"] {
        if value == "auto" { style.colorIndex = nil }
        else if let index = Int(value), Appearance.selectableColorIndices.contains(index) { style.colorIndex = index }
        else { throw Failure.invalid }
      }
      if let symbol = fields["symbol"] {
        guard symbol == "dot" || Appearance.symbols.contains(symbol) else { throw Failure.invalid }
        style.symbol = symbol == "dot" ? nil : symbol
      }
      styles = Appearance.setting(style, for: name, in: styles)
      if let before = fields["before"] {
        guard before.isEmpty || (validTag(before) && !sameTag(before, name)) else { throw Failure.invalid }
        guard let ordered = Directory.placing(name, before: before.isEmpty ? nil : before, stored: names, itemTags: [])
        else { throw Failure.notFound }
        names = ordered
      }
    }
  }

  private struct TagInfo: Encodable {
    let tag: String
    let count: Int
    let color: String
    let resolvedColor: Int
    let symbol: String
  }

  private struct TagList: Encodable {
    let version: String
    let tags: [TagInfo]
    let colors = ["auto"] + Appearance.selectableColorIndices.map(String.init)
    let palette = WorkspaceTagDot.palette.map { [$0.r, $0.g, $0.b] }
    let symbols = ["dot"] + Appearance.symbols
  }

  @MainActor
  static func manageTags(_ command: Command, fields: [String: String]) throws -> Data {
    let keys = Set(fields.keys)
    for field in ["tag", "newTag", "into"] {
      if let value = fields[field], !validTag(value) { throw Failure.invalid }
    }
    let history = History.shared
    let rows = history.all.filter { !$0.isRemoved }
    var catalog = Catalog()
    func members(_ name: String) -> [HistoryItemDecorator] {
      rows.filter { row in row.item.tags.contains { sameTag($0, name) } }
    }
    if command == .tags {
      guard keys.count <= 1, keys.isSubset(of: ["tag", "query"]), fields["query"].map(validName) ?? true else {
        throw Failure.invalid
      }
      let result = catalog.names.compactMap { name -> TagInfo? in
        if let tag = fields["tag"], !sameTag(name, tag) { return nil }
        if let query = fields["query"], name.range(of: query, options: .caseInsensitive) == nil { return nil }
        let style = Appearance.style(for: name, in: catalog.styles)
        return TagInfo(tag: name, count: members(name).count, color: style.colorIndex.map(String.init) ?? "auto",
                       resolvedColor: style.colorIndex ?? WorkspaceTagDot.index(for: name), symbol: style.symbol ?? "dot")
      }
      var data = try JSONEncoder().encode(TagList(version: catalog.version(rows), tags: result))
      guard data.count < limit else { throw Failure.tooLarge }
      data.append(0x0A)
      return data
    }
    guard let tag = fields["tag"] else { throw Failure.invalid }
    let existing = catalog.names.first { sameTag($0, tag) }
    if command == .tagAdd {
      guard keys.isSubset(of: ["tag", "color", "symbol", "before"]) else { throw Failure.invalid }
      guard existing == nil else { throw Failure.conflict }
      catalog.names.append(tag)
      try catalog.customize(tag, fields: fields)
      try catalog.commit {}
      return ok
    }
    guard let version = fields["version"], validName(version) else { throw Failure.invalid }
    guard try catalog.version(rows) == version else { throw Failure.stale }
    guard let source = existing else { throw Failure.notFound }
    let target: String?
    switch command {
    case .tagUpdate:
      guard keys.count > 2, keys.isSubset(of: ["tag", "version", "newTag", "color", "symbol", "before"]) else {
        throw Failure.invalid
      }
      let name = fields["newTag"] ?? source
      guard sameTag(name, source) || !catalog.names.contains(where: { sameTag(name, $0) }) else { throw Failure.conflict }
      guard let names = Directory.renaming(catalog.names, from: source, to: name) else { throw Failure.invalid }
      catalog.names = names
      catalog.styles = Appearance.renaming(catalog.styles, from: source, to: name, merging: false)
      try catalog.customize(name, fields: fields)
      target = name
    case .tagDelete, .tagMerge:
      guard let names = Directory.removing(catalog.names, named: source) else { throw Failure.invalid }
      catalog.names = names // For a merge the destination keeps its slot and appearance.
      if command == .tagMerge {
        guard keys.count == 3, let into = fields["into"], !sameTag(into, source) else { throw Failure.invalid }
        guard let name = names.first(where: { sameTag($0, into) }) else { throw Failure.notFound }
        let destination = members(name)
        let ids = Set(destination.map(\.id))
        var seen = Set(destination.map(\.item.title))
        // Two untitled images can both have the empty title. No text key can address it.
        for row in members(source) where !ids.contains(row.id) && validName(row.item.title) {
          guard seen.insert(row.item.title).inserted else { throw Failure.conflict }
        }
        catalog.styles = Appearance.renaming(catalog.styles, from: source, to: name, merging: true)
        target = name
      } else {
        guard keys.count == 2 else { throw Failure.invalid }
        catalog.styles = Appearance.removing(catalog.styles, named: source)
        target = nil
      }
    default: throw Failure.invalid
    }
    var edits: [Edit] = []
    if target != source {
      for row in members(source) {
        var edit = Edit(row)
        // Do not re-normalize unrelated legacy labels. A row carrying both labels keeps
        // the destination only once, in its existing slot.
        if let target, !edit.tags.contains(where: { !sameTag($0, source) && sameTag($0, target) }) {
          edit.tags = edit.tags.map { sameTag($0, source) ? target : $0 }
        } else {
          edit.tags.removeAll { sameTag($0, source) }
        }
        edits.append(edit)
      }
    }
    let nav = AppState.shared.navigator
    let lead = nav.leadHistoryItem, selected = nav.selection.items
    try catalog.commit { try history.commitAgentChanges(edits) }
    if let filter = history.tagFilter, sameTag(filter, source), target != source {
      history.tagFilter = target
      // A background rename is not a navigation action. Follow the current row if still visible.
      let visible = Set(history.visibleItems.map(\.id))
      if let lead, visible.contains(lead.id) {
        nav.select(item: lead)
        let kept = selected.filter { visible.contains($0.id) }
        if !kept.isEmpty { nav.selection = Selection(items: kept) }
      }
    }
    return ok
  }
}
