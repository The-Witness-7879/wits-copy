import AppKit
import CryptoKit

extension TextAgent {
  struct Edit {
    let row: HistoryItemDecorator
    var title: String?
    var text: String?
    var tags: [String]
    var pin: String?

    init(_ row: HistoryItemDecorator) {
      self.row = row
      tags = row.item.tags
      pin = row.item.pin
    }
  }

  /// Never include generated titles (often a body sample or file path), excerpts or source apps.
  private struct Metadata: Encodable {
    let id: UUID
    let version: String
    let title: String?
    let tags: [String]
    let kind: String
    let plain: Bool
    let pinned: Bool
    let shortcut: String?
    let created: Date
    let lastCopied: Date
    let copies: Int
  }

  // A process-local key makes versions opaque, not reusable hashes of potentially short texts.
  private static let versionKey = SymmetricKey(size: .bits256)
  static let ok = Data("ok\n".utf8)

  static func token<T: Encodable>(_ state: T, bytes: Data? = nil) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var mac = HMAC<SHA256>(key: versionKey)
    mac.update(data: try encoder.encode(state))
    if let bytes { mac.update(data: bytes) }
    return Data(mac.finalize()).base64EncodedString()
  }

  static func validName(_ value: String) -> Bool {
    !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
      && value.rangeOfCharacter(from: .controlCharacters) == nil
  }

  static func validTag(_ value: String) -> Bool {
    validName(value) && HistoryItem.normalizedTag(value) == value
  }

  static func sameTag(_ lhs: String, _ rhs: String) -> Bool {
    lhs.caseInsensitiveCompare(rhs) == .orderedSame
  }

  /// Narrower than legacy `get`: never strip another representation, attachment or unknown type.
  private static func plainBytes(_ item: HistoryItem) -> Data? {
    guard item.contents.count == 1, let data = OriginalTextEdit.stringBytes(in: item),
          data.count <= limit, !data.contains(0), String(data: data, encoding: .utf8) != nil else { return nil }
    return data
  }

  private static func version(_ row: HistoryItemDecorator, bytes: Data?) throws -> String {
    // Live identity prevents delete/recreate ABA. Include the exact plain bytes even for edits
    // outside the agent. For other formats only metadata is mutable, not the payload.
    let item = row.item
    let state = [row.id.uuidString, String(row.contentRevision), String(row.tagRevision),
                 item.isTitleCustom ? "manual" : "auto", item.title, item.pin ?? "\u{0}",
                 bytes == nil ? "metadata" : "plain"] + item.tags
    return try token(state, bytes: bytes)
  }

  private static func metadata(_ rows: [HistoryItemDecorator], fields: [String: String], allKinds: Bool) throws -> Data {
    // Count hidden and non-text collisions too. `items` can still distinguish them by live ID.
    let counts = rows.reduce(into: [String: Int]()) { $0[$1.item.title, default: 0] += 1 }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    var output = Data("[".utf8)
    for row in rows {
      let item = row.item
      let name = item.isTitleCustom && validName(item.title) ? item.title : nil
      if let exact = fields["title"], name != exact { continue }
      if let query = fields["query"], name?.range(of: query, options: .caseInsensitive) == nil { continue }
      if !allKinds && (name == nil || counts[item.title] != 1) { continue }
      let bytes = plainBytes(item)
      guard allKinds || bytes != nil else { continue }
      let kind = item.contentKind.rawValue
      if let filter = fields["kind"], filter != kind { continue }
      let entry = Metadata(id: row.id, version: try version(row, bytes: bytes), title: name, tags: item.tags,
                           kind: kind, plain: bytes != nil, pinned: row.isPinned,
                           shortcut: item.pin?.isEmpty == false ? item.pin : nil, created: item.firstCopiedAt,
                           lastCopied: item.lastCopiedAt, copies: item.numberOfCopies)
      if output.count > 1 { output.append(0x2C) }
      output.append(try encoder.encode(entry))
      guard output.count <= limit - 2 else { throw Failure.tooLarge }
    }
    output.append(contentsOf: "]\n".utf8)
    return output
  }

  @MainActor
  static func manage(_ command: Command, fields: [String: String]) throws -> Data {
    let history = History.shared
    let live = history.all.filter { !$0.isRemoved }
    let keys = Set(fields.keys)
    guard keys.intersection(["tag", "scope", "id"]).count == 1 else { throw Failure.invalid }
    for key in ["tag", "newTag", "removeTag", "fromTag"] {
      if let value = fields[key], !validTag(value) { throw Failure.invalid }
    }
    for key in ["title", "newTitle", "query", "version"] {
      if let value = fields[key], !validName(value) { throw Failure.invalid }
    }
    if let text = fields["text"], text.utf8.contains(0) || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw Failure.invalid
    }
    let scoped: [HistoryItemDecorator]
    if let tag = fields["tag"] {
      scoped = live.filter { $0.item.tags.contains { sameTag($0, tag) } }
    } else if fields["scope"] == "untagged" {
      scoped = live.filter { $0.item.tags.isEmpty }
    } else if let raw = fields["id"], let id = UUID(uuidString: raw), command == .items || command == .itemUpdate {
      scoped = live.filter { $0.id == id }
    } else if command == .items {
      switch fields["scope"] {
      case "all": scoped = live
      case "pinned": scoped = live.filter(\.isPinned)
      case "untitled": scoped = live.filter { !$0.item.isTitleCustom }
      default: throw Failure.invalid
      }
    } else { throw Failure.invalid }

    switch command {
    case .items:
      guard keys.isSubset(of: ["tag", "scope", "id", "query", "kind"]),
            fields["kind"].map({ HistoryItem.ContentKind(rawValue: $0) != nil }) ?? true else { throw Failure.invalid }
      return try metadata(scoped, fields: fields, allKinds: true)
    case .list, .search:
      let filter = command == .list ? "title" : "query"
      guard keys.isSubset(of: ["tag", "scope", filter]), command == .list || fields[filter] != nil else {
        throw Failure.invalid
      }
      return try metadata(scoped, fields: fields, allKinds: false)
    case .itemUpdate:
      guard fields["id"] != nil, fields["version"] != nil, keys.count > 2,
            keys.isSubset(of: ["id", "version", "newTitle", "newTag", "fromTag", "removeTag", "pin", "titleMode"]) else {
        throw Failure.invalid
      }
      guard let row = scoped.first else { throw Failure.notFound }
      guard try version(row, bytes: plainBytes(row.item)) == fields["version"] else { throw Failure.stale }
      return try update(row, fields: fields)
    default: break
    }

    guard let title = fields["title"] else { throw Failure.invalid }
    let matches = scoped.filter { $0.item.title == title }
    if command == .add {
      guard keys.count == 3, let text = fields["text"] else { throw Failure.invalid }
      guard matches.isEmpty else { throw Failure.conflict }
      let tag = fields["tag"]
      try Catalog.including(tag).commit {
        guard history.createTextItem(title: title, text: text, tag: tag, reveal: false) != nil else {
          throw Failure.saveFailed
        }
      }
      return ok
    }
    let key: Set<String> = ["tag", "scope", "title", "version"]
    switch command {
    case .update:
      guard fields["version"] != nil, keys.count > 3,
            keys.isSubset(of: key.union(["text", "newTitle", "newTag", "removeTag"])) else { throw Failure.invalid }
    case .delete: guard fields["version"] != nil, keys.count == 3 else { throw Failure.invalid }
    case .get: guard keys.isSubset(of: key) else { throw Failure.invalid }
    default: throw Failure.invalid
    }
    guard let row = matches.first else { throw Failure.notFound }
    guard matches.count == 1 else { throw Failure.conflict }
    let item = row.item
    if command == .get && fields["version"] == nil && fields["tag"] != nil {
      // Preserve legacy exact reads, including plain fallbacks for rich clipboard text.
      guard item.contentKind == .text, let text = item.text else { throw Failure.notText }
      let original = OriginalTextEdit.stringBytes(in: item)
      let bytes = original.flatMap { String(data: $0, encoding: .utf8) == nil ? nil : $0 } ?? Data(text.utf8)
      guard bytes.count <= limit else { throw Failure.tooLarge }
      return bytes
    }
    guard item.isTitleCustom, let bytes = plainBytes(item) else { throw Failure.notText }
    if let expected = fields["version"], try version(row, bytes: bytes) != expected { throw Failure.stale }
    if command == .get { return bytes }
    if command == .delete {
      try history.commitAgentChanges([], deleting: row)
      return ok
    }
    return try update(row, fields: fields)
  }

  @MainActor
  private static func update(_ row: HistoryItemDecorator, fields: [String: String]) throws -> Data {
    let history = History.shared
    var edit = Edit(row)
    edit.title = fields["newTitle"]
    edit.text = fields["text"]
    if let mode = fields["titleMode"] {
      guard mode == "auto", edit.title == nil, plainBytes(row.item) != nil else { throw Failure.invalid }
      edit.title = ""
    }
    if let value = fields["pin"] {
      switch value {
      case "off": edit.pin = nil
      case "on": edit.pin = edit.pin ?? ""
      case "none": edit.pin = ""
      default:
        guard HistoryItem.supportedPins.contains(value) else { throw Failure.invalid }
        guard !history.all.contains(where: { $0 !== row && !$0.isRemoved && $0.item.pin?.lowercased() == value }) else {
          throw Failure.conflict
        }
        edit.pin = value
      }
    }
    let destination = fields["newTag"]
    if let removed = fields["removeTag"] {
      guard destination == nil, fields["fromTag"] == nil,
            fields["tag"].map({ sameTag($0, removed) }) ?? true,
            let index = edit.tags.firstIndex(where: { sameTag($0, removed) }) else { throw Failure.invalid }
      edit.tags.remove(at: index)
    } else if let destination {
      if let from = fields["tag"] ?? fields["fromTag"] {
        guard let index = edit.tags.firstIndex(where: { sameTag($0, from) }) else { throw Failure.notFound }
        guard !edit.tags.indices.contains(where: { $0 != index && sameTag(edit.tags[$0], destination) }) else {
          throw Failure.conflict
        }
        edit.tags[index] = destination
      } else {
        guard edit.tags.count <= 1 else { throw Failure.conflict }
        edit.tags = [destination]
      }
    } else if fields["fromTag"] != nil { throw Failure.invalid }

    if edit.title != nil || edit.tags != row.item.tags {
      let name = edit.title == "" ? row.item.generateTitle() : (edit.title ?? row.item.title)
      // A rename affects every tag, not just the one used to look up the row.
      let occupied = history.all.contains { other in
        guard other !== row, !other.isRemoved, other.item.title == name else { return false }
        if edit.tags.isEmpty { return other.item.tags.isEmpty }
        return other.item.tags.contains { existing in edit.tags.contains { sameTag(existing, $0) } }
      }
      if !name.isEmpty && occupied { throw Failure.conflict }
    }
    try Catalog.including(destination).commit { try history.commitAgentChanges([edit]) }
    return ok
  }
}
