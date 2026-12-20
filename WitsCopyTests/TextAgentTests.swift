import AppKit
import Defaults
import SwiftData
import SwiftUI
import XCTest
@testable import WitsCopy

@MainActor
final class TextAgentTests: XCTestCase {
  let history = History.shared
  private var savedTags: [String] = []
  private var savedStyles: [String: WorkspaceTagStyle] = [:]

  override func setUpWithError() throws {
    guard LabRuntime.isUnitTestProcess, Storage.shared.isInMemory,
          Defaults.Keys.allowLocalAutomation.suite !== UserDefaults.standard else {
      throw XCTSkip("Requires isolated host and preferences")
    }
    TextAgent.stop()
    Defaults.reset(.allowLocalAutomation)
    savedTags = Defaults[.workspaceTagDirectory]
    savedStyles = Defaults[.workspaceTagStyles]
    Defaults[.workspaceTagStyles] = [:]
    AppState.shared.navigator.select()
    Defaults[.workspaceTagDirectory] = []
    // Other suites can leave pending inserts in the shared in-memory context. Batch delete
    // only sees committed rows, so flush those fixtures before resetting the model.
    try Storage.shared.save()
    history.clearAll()
    history.searchQuery = ""
    history.tagFilter = nil
    history.typeFilter = nil
    AppState.shared.workspaceSection = .all
    AppState.shared.panelPresented = false
    Clipboard.shared.copyProbe = { _, _ in XCTFail("Unexpected clipboard copy") }
  }

  override func tearDown() {
    Storage.shared.saveImplementation = nil
    Clipboard.shared.copyProbe = nil
    AppState.shared.storageError = nil
    history.searchQuery = ""
    history.tagFilter = nil
    history.typeFilter = nil
    if LabRuntime.isIsolated && Storage.shared.isInMemory {
      TextAgent.stop()
      Defaults.reset(.allowLocalAutomation)
      history.clearAll()
      Defaults[.workspaceTagDirectory] = savedTags
      Defaults[.workspaceTagStyles] = savedStyles
      AppState.shared.navigator.select()
    }
  }

  private func request(_ tag: String, _ title: String, _ text: String? = nil) throws -> Data {
    var values = ["tag": tag, "title": title]
    values["text"] = text
    return try JSONEncoder().encode(values)
  }

  private func fails(_ expected: TextAgent.Failure, _ command: TextAgent.Command, _ data: Data) {
    XCTAssertThrowsError(try TextAgent.perform(command, input: data)) {
      XCTAssertEqual($0 as? TextAgent.Failure, expected)
    }
  }

  func testRefreshAndPersistenceWithoutRevealingOrSelecting() async throws {
    let row = try XCTUnwrap(history.createTextItem(title: "Match original", text: "first", tag: "A"))
    history.searchQuery = "Match"
    history.typeFilter = .text
    history.settleSearchForOpen()
    AppState.shared.navigator.select(item: row)
    let before = Clipboard.shared.changeCount
    let body = "\u{FEFF}\t  中文🔖\r\n" + String(repeating: "e\u{301}", count: 20000) + "\n\n"
    let add = try request("A", "Match new", body)
    XCTAssertEqual(try TextAgent.perform(.add, input: add), Data("ok\n".utf8))
    XCTAssertEqual(history.items.map(\.item.title), ["Match new", "Match original"])
    XCTAssertEqual(AppState.shared.menuIconText, "")
    _ = try TextAgent.perform(.add, input: request("B", "Match new", body))
    XCTAssertEqual(history.items.count, 2)
    XCTAssertEqual(history.knownTags, ["A", "B"])
    XCTAssertEqual(Defaults[.workspaceTagDirectory], ["A", "B"])
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.id, row.id)
    XCTAssertEqual(history.tagFilter, "A")
    XCTAssertEqual(history.typeFilter, .text)
    XCTAssertEqual(history.searchQuery, "Match")
    XCTAssertFalse(AppState.shared.panelPresented)
    XCTAssertFalse(Clipboard.shared.isMonitoring)
    XCTAssertEqual(Clipboard.shared.changeCount, before)
    let saved = try ModelContext(Storage.shared.container).fetch(FetchDescriptor<HistoryItem>())
    XCTAssertEqual(saved.count, 3)
    XCTAssertEqual(saved.filter { $0.application == LabRuntime.snippetSource && $0.pin == nil }.count, 3)
    try await history.load()
    XCTAssertEqual(try TextAgent.perform(.get, input: request("B", "Match new")), Data(body.utf8))
  }

  func testExactKeyAndConflictsIncludingHiddenAndNonTextRows() throws {
    _ = try TextAgent.perform(.add, input: request("Work", "Key", "original"))
    history.tagFilter = "Other"
    fails(.notFound, .get, try request("Work", "Ke"))
    fails(.notFound, .get, try request("Work", "key"))
    fails(.notFound, .get, try request("Wor", "Key"))
    fails(.conflict, .add, try request("WORK", "Key", "overwrite"))
    XCTAssertEqual(try TextAgent.perform(.get, input: request("work", "Key")), Data("original".utf8))
    _ = history.createTextItem(title: "Key", text: "another", tag: "work")
    fails(.conflict, .get, try request("Work", "Key"))
    let image = HistoryItem(contents: [HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: Data([1]))])
    image.tags = ["Art"]
    image.setCustomTitle("Other")
    history.add(image)
    fails(.notText, .get, try request("Art", "Other"))
    fails(.conflict, .add, try request("Art", "Other", "new"))
    XCTAssertEqual(history.all.count, 3)
  }

  func testValidationAndFailedSaveDoNotPublish() throws {
    for data in try [Data(), Data("{".utf8), request("A", "title"), request("two words", "title", "x"),
                     request("", "title", "x"), request("A", "", "x"), request("A", " title", "x"),
                     request("A", "title", " \n"), request("A", "title", "a\0b")] {
      fails(.invalid, .add, data)
    }
    fails(.invalid, .get, try request("A", "title", "extra"))
    fails(.tooLarge, .add, Data(repeating: 0, count: TextAgent.limit + 1))
    Storage.shared.saveImplementation = { throw CocoaError(.fileWriteUnknown) }
    fails(.saveFailed, .add, try request("A", "title", "x"))
    XCTAssertTrue(history.all.isEmpty)
    XCTAssertTrue(history.items.isEmpty)
    XCTAssertTrue(Defaults[.workspaceTagDirectory].isEmpty)
    Storage.shared.saveImplementation = nil
    try Storage.shared.save()
    XCTAssertEqual(try Storage.shared.context.fetchCount(FetchDescriptor<HistoryItem>()), 0)
  }

  // Run the actual bundled CLI against this in-memory host only. A second installed copy with
  // the same bundle ID must never be chosen. Do not inherit XCTest's bundle injection settings.
  private nonisolated static func cli(_ command: String, _ data: Data = Data()) throws -> (Int32, Data, String) {
    let process = Process()
    process.executableURL = Bundle.main.executableURL
    process.arguments = ["agent", command]
    process.environment = [:]
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    try stdin.fileHandleForWriting.write(contentsOf: data)
    try stdin.fileHandleForWriting.close()
    let out = stdout.fileHandleForReading.readDataToEndOfFile()
    let err = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, out, String(decoding: err, as: UTF8.self))
  }

  private var socketExists: Bool {
    var dir = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard confstr(_CS_DARWIN_USER_TEMP_DIR, &dir, dir.count) > 0 else { return false }
    return access(String(cString: dir) + "WitsCopy-\(getpid()).sock", F_OK) == 0
  }

  private func waitForSocket() async throws {
    for _ in 0..<100 {
      if socketExists { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw TextAgent.Failure.unavailable
  }

  private func assertDenied() async throws {
    XCTAssertFalse(socketExists)
    for verb in ["list", "search", "update", "delete", "items", "item-update", "tags", "tag-add", "tag-update", "tag-merge", "tag-delete"] {
      try await invoke(verb, ["tag": "Lab"], code: 8)
    }
    for (command, input) in try [("status", Data()), ("add", request("Lab", "Off", "blocked")),
                                 ("get", request("Lab", "On"))] {
      let result = try await Task.detached { try Self.cli(command, input) }.value
      XCTAssertEqual(result.0, 8)
      XCTAssertTrue(result.1.isEmpty)
      XCTAssertEqual(result.2, "WitsCopy: unavailable\n")
    }
  }

  func testVolatileDefaultCannotOptIn() async throws {
    let pref = Defaults.Keys.allowLocalAutomation
    let domain = UserDefaults.argumentDomain
    let previous = pref.suite.volatileDomain(forName: domain)
    defer { pref.suite.setVolatileDomain(previous, forName: domain) }
    var injected = previous
    injected[pref.name] = true
    pref.suite.setVolatileDomain(injected, forName: domain)
    XCTAssertTrue(pref.suite.bool(forKey: pref.name))
    XCTAssertFalse(TextAgent.hasConsent)
    TextAgent.startIfAllowed()
    try await assertDenied()
  }

  func testDefaultOffToggleReopenAndRestoreOnlyPersistedConsent() async throws {
    let pref = Defaults.Keys.allowLocalAutomation
    XCTAssertFalse(Defaults[pref])
    TextAgent.startIfAllowed()
    try await assertDenied()
    XCTAssertTrue(history.all.isEmpty)
    // A quick reversal before the load task runs must not leave a late listener behind.
    TextAgent.setEnabled(true)
    TextAgent.setEnabled(false)
    try await assertDenied()
    TextAgent.setEnabled(true)
    try await waitForSocket()
    let input = try request("Lab", "On", "fixture")
    let write = try await Task.detached { try Self.cli("add", input) }.value
    XCTAssertEqual(write.0, 0)
    TextAgent.setEnabled(false)
    XCTAssertFalse(socketExists, "no event-loop turn is needed to remove the socket")
    try await assertDenied()
    TextAgent.setEnabled(true)
    try await waitForSocket()
    let key = try request("Lab", "On")
    for _ in 0..<2 {
      let read = try await Task.detached { try Self.cli("get", key) }.value
      XCTAssertEqual(read.0, 0)
      XCTAssertEqual(read.1, Data("fixture".utf8))
      TextAgent.stop()
      XCTAssertFalse(socketExists)
      let domain = try XCTUnwrap(UserDefaults(suiteName: LabRuntime.isolatedDefaultsSuite))
      XCTAssertTrue(domain.bool(forKey: pref.name))
      TextAgent.startIfAllowed()
      try await waitForSocket()
    }
    TextAgent.setEnabled(false)
    TextAgent.stop()
    TextAgent.startIfAllowed()
    try await assertDenied()
    XCTAssertEqual(history.all.count, 1)
  }

#if DEBUG
  func testAlreadyConnectedRequestCannotSurviveOffOnCycle() async throws {
    TextAgent.setEnabled(true)
    try await waitForSocket()
    var revoked = false
    TextAgent.beforeRequestProbe = {
      TextAgent.beforeRequestProbe = nil
      TextAgent.setEnabled(false)
      XCTAssertFalse(self.socketExists)
      TextAgent.setEnabled(true)
      revoked = true
    }
    defer { TextAgent.beforeRequestProbe = nil }
    let input = try request("Lab", "Pending", "must not be committed")
    let result = try await Task.detached { try Self.cli("add", input) }.value
    XCTAssertTrue(revoked)
    XCTAssertEqual(result.0, 8)
    XCTAssertTrue(result.1.isEmpty)
    try await waitForSocket()
    let key = try request("Lab", "Pending")
    let read = try await Task.detached { try Self.cli("get", key) }.value
    XCTAssertEqual(read.0, 3)
    XCTAssertTrue(history.all.isEmpty)
    XCTAssertEqual(try Storage.shared.context.fetchCount(FetchDescriptor<HistoryItem>()), 0)
  }
#endif

  func testPrivacyControlIsLocalizedAndTogglesTheLiveService() async throws {
    for language in ["en", "zh-Hans"] {
      let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacySettings", withExtension: "strings",
                                              subdirectory: nil, localization: language))
      let table = try XCTUnwrap(try PropertyListSerialization.propertyList(
        from: Data(contentsOf: url), format: nil) as? [String: String])
      XCTAssertEqual(table["AllowLocalAutomation"], language == "en" ? "Allow local automation access" : "允许本地自动化访问")
      let warning = try XCTUnwrap(table["LocalAutomationDescription"])
      for word in language == "en" ? ["same macOS user", "Other apps", "read", "add", "edit", "delete", "tag", "title", "metadata", "pins"]
                                   : ["同一 macOS 用户", "其他程序", "读取", "新增", "修改", "删除", "标签", "标题", "元数据", "置顶"] {
        XCTAssertTrue(warning.contains(word))
      }
    }
    let pane = PrivacySettingsPane()
    let host = NSHostingView(rootView: pane)
    XCTAssertGreaterThan(host.fittingSize.height, 0)
    let toggle = pane.automationAccess
    XCTAssertFalse(toggle.wrappedValue)
    toggle.wrappedValue = true
    try await waitForSocket()
    XCTAssertTrue(Defaults[.allowLocalAutomation])
    toggle.wrappedValue = false
    XCTAssertFalse(Defaults[.allowLocalAutomation])
    XCTAssertFalse(socketExists)
    XCTAssertNil(host.window)
  }

  func testRealCLIConcurrentAddsAndPrivateResponses() async throws {
    TextAgent.setEnabled(true)
    try await waitForSocket()
    let status = try await Task.detached { try Self.cli("status") }.value
    XCTAssertEqual(status.0, 0, status.2)
    guard status.0 == 0, String(decoding: status.1, as: UTF8.self).hasSuffix("pid \(getpid())\n") else {
      return XCTFail("CLI did not select the in-memory test host")
    }
    let body = "  一\n" + String(repeating: "synthetic", count: 25000) + "\t\n"
    let add = try request("Lab", "Title", body)
    let key = try request("Lab", "Title")
    let a = Task.detached { try Self.cli("add", add) }
    let b = Task.detached { try Self.cli("add", add) }
    let results = try await [a.value, b.value].sorted { $0.0 < $1.0 }
    XCTAssertEqual(results.map(\.0), [0, 4])
    XCTAssertEqual(results[0].1, Data("ok\n".utf8))
    XCTAssertEqual(results[0].2, "")
    XCTAssertTrue(results[1].1.isEmpty)
    XCTAssertEqual(results[1].2, "WitsCopy: conflict\n")
    let read = try await Task.detached { try Self.cli("get", key) }.value
    XCTAssertEqual(read.0, 0, read.2)
    XCTAssertEqual(read.1, Data(body.utf8))
    XCTAssertEqual(read.2, "")
    XCTAssertEqual(history.all.count, 1)
    let bad = try await Task.detached { try Self.cli("get", Data("not json".utf8)) }.value
    XCTAssertEqual(bad.0, 2)
    XCTAssertTrue(bad.1.isEmpty)
    XCTAssertEqual(bad.2, "WitsCopy: invalid\n")
  }
}

extension TextAgentTests {
  private struct Item: Decodable {
    let id: String, version: String, title: String?, tags: [String], plain: Bool, pinned: Bool, shortcut: String?, kind: String
    var identity: [String: String] { ["id": id, "version": version] }
  }

  private struct Catalog: Decodable {
    struct Tag: Decodable {
      let tag: String, count: Int, color: String, symbol: String
    }
    let version: String, tags: [Tag], colors: [String], symbols: [String]
  }

  @discardableResult
  private func invoke(_ command: String, _ fields: [String: String], code: Int32 = 0,
                      file: StaticString = #filePath, line: UInt = #line) async throws -> Data {
    let data = try JSONEncoder().encode(fields)
    let result = try await Task.detached { try Self.cli(command, data) }.value
    XCTAssertEqual(result.0, code, command + ": " + result.2, file: file, line: line)
    if code == 0 {
      XCTAssertEqual(result.2, "", file: file, line: line)
      if !["list", "search", "get", "items", "tags"].contains(command) {
        XCTAssertEqual(result.1, Data("ok\n".utf8), file: file, line: line)
      }
    } else {
      XCTAssertTrue(result.1.isEmpty, file: file, line: line)
      let error = try XCTUnwrap(TextAgent.Failure(rawValue: UInt8(code)))
      XCTAssertEqual(result.2, "WitsCopy: \(error)\n", file: file, line: line)
    }
    return result.1
  }

  private func catalog(_ fields: [String: String] = [:]) async throws -> Catalog {
    let data = try await invoke("tags", fields)
    return try JSONDecoder().decode(Catalog.self, from: data)
  }

  private func rows(_ command: String, _ fields: [String: String]) async throws -> [Item] {
    let output = try await invoke(command, fields)
    let raw = String(decoding: output, as: UTF8.self)
    for sample in ["SECRET", "file://", "\"text\":", "\"application\":"] { XCTAssertFalse(raw.contains(sample)) }
    return try JSONDecoder().decode([Item].self, from: output)
  }

  private func one(_ command: String, _ fields: [String: String]) async throws -> Item {
    let matches = try await rows(command, fields)
    XCTAssertEqual(matches.count, 1)
    return try XCTUnwrap(matches.first)
  }

  private func enable() async throws {
    TextAgent.setEnabled(true)
    try await waitForSocket()
    let status = try await Task.detached { try Self.cli("status") }.value
    guard status.0 == 0, String(decoding: status.1, as: UTF8.self).hasSuffix("pid \(getpid())\n") else {
      throw TextAgent.Failure.unavailable
    }
  }

  func testCLITextCASSearchMoveAndSingleDelete() async throws {
    try await enable()
    let key = ["title": "Orchid", "tag": "Lab"]
    try await invoke("add", ["tag": "Lab", "title": "Orchid", "text": "SECRET first"])
    try await invoke("add", ["tag": "Lab", "title": "Tulip", "text": "SECRET other"])
    try await invoke("add", ["tag": "Archive", "title": "Orchid", "text": "SECRET third"])
    history.tagFilter = "Lab"
    let row = try XCTUnwrap(history.items.first { $0.title == "Orchid" })
    AppState.shared.navigator.select(item: row)
    let original = try await one("search", ["tag": "LAB", "query": "CHI"])
    let miss = try await rows("search", ["tag": "Lab", "query": "SECRET"])
    XCTAssertTrue(miss.isEmpty)
    XCTAssertEqual(original.id, row.id.uuidString)
    let initial = key.merging(["version": original.version]) { $1 }
    try await invoke("update", initial, code: 2)
    try await invoke("delete", key, code: 2)
    try await invoke("delete", ["tag": "Lab", "version": original.version], code: 2)
    try await invoke("update", initial.merging(["newTitle": "Tulip"]) { $1 }, code: 4)
    try await invoke("update", initial.merging(["newTag": "Archive"]) { $1 }, code: 4)
    let body = "\u{FEFF}SECRET 改写\r\n\t"
    try await invoke("update", initial.merging(["text": body]) { $1 })
    XCTAssertEqual(row.contentRevision, 1)
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.id, row.id)
    try await invoke("get", initial, code: 9)
    try await invoke("update", initial.merging(["text": "stale"]) { $1 }, code: 9)
    try await invoke("delete", initial, code: 9)
    let fresh = try await one("list", key)
    XCTAssertNotEqual(fresh.version, original.version)
    let changed = try await invoke("get", key.merging(["version": fresh.version]) { $1 })
    XCTAssertEqual(changed, Data(body.utf8))
    try await invoke("update", key.merging(["version": fresh.version, "newTag": "Archive", "newTitle": "Rose"]) { $1 })
    XCTAssertEqual(row.title, "Rose")
    XCTAssertEqual(history.items.map(\.title), ["Tulip"])
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.title, "Tulip")
    XCTAssertEqual(history.tagFilter, "Lab")
    try await invoke("get", key, code: 3)
    let next = ["tag": "Archive", "title": "Rose"]
    let moved = try await one("list", next)
    XCTAssertEqual(moved.id, original.id)
    try await invoke("update", next.merging(["version": moved.version, "removeTag": "Archive"]) { $1 })
    let loose = ["scope": "untagged", "title": "Rose"]
    let free = try await one("list", loose)
    let read = try await invoke("get", loose)
    XCTAssertEqual(read, Data(body.utf8))
    let deletion = loose.merging(["version": free.version]) { $1 }
    try await invoke("delete", deletion)
    XCTAssertTrue(row.isRemoved)
    try await history.load()
    XCTAssertEqual(history.all.count, 2)
    XCTAssertEqual(try Storage.shared.context.fetchCount(FetchDescriptor<HistoryItemContent>()), 2)
    try await invoke("add", loose.merging(["text": body]) { $1 })
    try await invoke("delete", deletion, code: 9) // A replacement with identical bytes is a different row.
    XCTAssertEqual(history.all.count, 3)
    XCTAssertFalse(AppState.shared.panelPresented)
  }

  func testCLITagDirectoryLifecycleAndAssociations() async throws {
    try await enable()
    try await invoke("tag-add", ["tag": "First", "symbol": "folder.fill", "color": "1"])
    try await invoke("tag-add", ["tag": "FIRST"], code: 4)
    try await invoke("tag-add", ["tag": "Bad", "symbol": "fictional"], code: 2)
    try await invoke("tag-add", ["tag": "Bad", "color": "6"], code: 2)
    try await invoke("tag-add", ["tag": "Last", "before": "missing"], code: 3)
    try await invoke("tag-add", ["tag": "Last", "before": "First"])
    let empty = try await catalog()
    XCTAssertEqual(empty.tags.map(\.tag), ["Last", "First"])
    XCTAssertEqual(empty.tags.map(\.count), [0, 0])
    XCTAssertTrue(empty.symbols.contains("folder.fill"))
    XCTAssertTrue(empty.colors.contains("1"))
    XCTAssertTrue(history.all.isEmpty)
    try await invoke("add", ["tag": "First", "title": "Moon", "text": "SECRET moon"])
    let image = HistoryItem(contents: [HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: Data([1, 2]))])
    image.tags = ["FIRST", "Spare"]
    image.title = "SECRET image"
    image.pin = ""
    try history.insertIntoStorage(image)
    try await history.load()
    history.tagFilter = "First"
    let selected = try XCTUnwrap(history.items.last)
    AppState.shared.navigator.select(item: selected)
    try await invoke("tag-delete", ["tag": "First", "version": empty.version], code: 9)
    let first = try await catalog(["query": "irS"])
    XCTAssertEqual(first.tags.map(\.count), [2])
    XCTAssertEqual(first.tags.first?.color, "1")
    try await invoke("tag-update", ["tag": "First", "newTag": "LAST", "version": first.version], code: 4)
    try await invoke("tag-update", ["tag": "First", "newTag": "New", "version": first.version,
                                    "color": "5", "symbol": "star.fill", "before": "Last"])
    XCTAssertEqual(history.tagFilter, "New")
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.id, selected.id)
    XCTAssertEqual(history.items.count, 2)
    XCTAssertEqual(image.tags, ["New", "Spare"])
    let updated = try await catalog()
    XCTAssertEqual(updated.tags.map(\.tag), ["New", "Last", "Spare"])
    XCTAssertEqual(updated.tags.first?.symbol, "star.fill")
    XCTAssertEqual(updated.tags.first?.color, "5")
    try await invoke("tag-update", ["tag": "New", "version": first.version, "color": "auto"], code: 9)
    try await invoke("tag-update", ["tag": "New", "version": updated.version,
                                    "color": "auto", "symbol": "dot", "before": ""])
    let reset = try await catalog()
    XCTAssertEqual(reset.tags.map(\.tag), ["Last", "Spare", "New"])
    XCTAssertEqual(reset.tags.last?.symbol, "dot")
    XCTAssertEqual(reset.tags.last?.color, "auto")
    try await invoke("tag-merge", ["tag": "New", "into": "Last", "version": reset.version])
    XCTAssertEqual(history.tagFilter, "Last")
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.id, selected.id)
    XCTAssertEqual(image.tags, ["Last", "Spare"])
    let merged = try await catalog(["tag": "LAST"])
    XCTAssertEqual(merged.tags.map(\.count), [2])
    try await invoke("tag-delete", ["tag": "Last", "version": merged.version])
    XCTAssertNil(history.tagFilter)
    try await history.load()
    XCTAssertEqual(history.all.count, 2)
    XCTAssertEqual(image.tags, ["Spare"])
    XCTAssertEqual(image.contents.first?.value, Data([1, 2]))
    XCTAssertEqual(image.pin, "")
    let body = try await invoke("get", ["scope": "untagged", "title": "Moon"])
    XCTAssertEqual(body, Data("SECRET moon".utf8))
    XCTAssertEqual(Defaults[.workspaceTagDirectory], ["Spare"])
    XCTAssertTrue(Defaults[.workspaceTagStyles].isEmpty)
    TextAgent.setEnabled(false)
    try await assertDenied()
    try await enable()
    let reopened = try await catalog()
    XCTAssertEqual(reopened.tags.map(\.tag), ["Spare"])
  }

  func testCLIMetadataForUnnamedRichAndFileItemsPreservesPayload() async throws {
    func content(_ type: NSPasteboard.PasteboardType, _ string: String) -> HistoryItemContent {
      HistoryItemContent(type: type.rawValue, value: Data(string.utf8))
    }
    let unnamed = HistoryItem(contents: [content(.string, "SECRET untitled")])
    unnamed.title = "SECRET untitled"
    let rich = HistoryItem(contents: [content(.string, "SECRET fallback"), content(.rtf, "SECRET rich")])
    rich.tags = ["Lab", "Other"]
    rich.setCustomTitle("Notes")
    let file = HistoryItem(contents: [content(.fileURL, "file:///fictional/SECRET.pdf")])
    file.title = "SECRET.pdf"
    for item in [unnamed, rich, file] { try history.insertIntoStorage(item) }
    try await history.load()
    try await enable()
    let short = try XCTUnwrap(HistoryItem.supportedPins.sorted().first)
    let automatic = try await rows("items", ["scope": "untitled"])
    XCTAssertEqual(automatic.count, 2)
    XCTAssertTrue(automatic.allSatisfy { $0.title == nil })
    let a = try await one("items", ["scope": "untagged", "kind": "text"])
    XCTAssertTrue(a.plain)
    try await invoke("item-update", a.identity.merging(["pin": short, "newTitle": "Note", "newTag": "Lab"]) { $1 })
    try await invoke("item-update", a.identity.merging(["pin": "off"]) { $1 }, code: 9)
    let pinned = try await one("items", ["scope": "pinned"])
    XCTAssertEqual(pinned.id, a.id)
    XCTAssertEqual(pinned.shortcut, short)
    let managed = try await one("list", ["tag": "Lab"])
    XCTAssertEqual(managed.title, "Note")
    let r = try await one("items", ["tag": "Lab", "query": "tes"])
    XCTAssertFalse(r.plain)
    let richKey = ["tag": "Lab", "title": "Notes"]
    let fallback = try await invoke("get", richKey)
    XCTAssertEqual(fallback, Data("SECRET fallback".utf8))
    try await invoke("update", richKey.merging(["version": r.version, "text": "replace"]) { $1 }, code: 5)
    try await invoke("delete", richKey.merging(["version": r.version]) { $1 }, code: 5)
    try await invoke("item-update", r.identity.merging(["text": "replace"]) { $1 }, code: 2)
    try await invoke("item-update", r.identity.merging(["newTag": "Folder"]) { $1 }, code: 4)
    try await invoke("item-update", r.identity.merging(["newTag": "Folder", "fromTag": "Lab"]) { $1 })
    XCTAssertEqual(rich.tags, ["Folder", "Other"])
    let attachment = try await one("items", ["scope": "all", "kind": "file"])
    try await invoke("item-update", attachment.identity.merging(["pin": short]) { $1 }, code: 4)
    try await invoke("item-update", attachment.identity.merging(["pin": "on", "newTitle": "Map", "newTag": "Folder"]) { $1 })
    let reread = try await one("items", ["id": attachment.id])
    XCTAssertTrue(reread.pinned)
    XCTAssertFalse(reread.plain)
    XCTAssertNil(reread.shortcut)
    try await invoke("item-update", reread.identity.merging(["removeTag": "Folder", "pin": "off"]) { $1 })
    try await invoke("item-update", pinned.identity.merging(["titleMode": "auto", "pin": "none"]) { $1 })
    let restored = try await one("items", ["id": a.id])
    XCTAssertNil(restored.title)
    XCTAssertTrue(restored.pinned)
    XCTAssertNil(restored.shortcut)
    try await history.load()
    XCTAssertNil(file.pin)
    XCTAssertTrue(file.tags.isEmpty)
    XCTAssertEqual(file.contents.first?.value, Data("file:///fictional/SECRET.pdf".utf8))
    XCTAssertEqual(Set(rich.contents.compactMap(\.value)), [Data("SECRET rich".utf8), Data("SECRET fallback".utf8)])
    XCTAssertEqual(unnamed.contents.first?.value, Data("SECRET untitled".utf8))
    XCTAssertFalse(unnamed.isTitleCustom)
  }

  func testCLIMergeAmbiguityAndBusyEditorsAreNonDestructive() async throws {
    try await enable()
    for tag in ["A", "B"] { try await invoke("add", ["tag": tag, "title": "Same", "text": "SECRET \(tag)"]) }
    let before = try await catalog()
    try await invoke("tag-merge", ["tag": "A", "into": "B", "version": before.version], code: 4)
    let entry = try await one("list", ["tag": "A"])
    let row = try XCTUnwrap(history.all.first { $0.id.uuidString == entry.id })
    let key = ["tag": "A", "title": "Same", "version": entry.version]
    AppState.shared.retainTextDraft(OriginalTextDraft(title: "Same", body: "draft"), itemID: row.id)
    defer { AppState.shared.discardTextDraft(itemID: row.id) }
    try await invoke("delete", key, code: 4)
    try await invoke("tag-delete", ["tag": "A", "version": before.version], code: 4)
    XCTAssertNotNil(AppState.shared.textDraft(for: row.id))
    AppState.shared.discardTextDraft(itemID: row.id)
    _ = try XCTUnwrap(history.createTextItem(title: "Same", text: "SECRET duplicate", tag: "A"))
    let ambiguous = try await rows("list", ["tag": "A"])
    XCTAssertTrue(ambiguous.isEmpty)
    try await invoke("update", key.merging(["newTitle": "Other"]) { $1 }, code: 4)
    try await invoke("delete", key, code: 4)
    try await invoke("item-update", entry.identity.merging(["newTitle": "Unique"]) { $1 })
    XCTAssertEqual(row.item.title, "Unique")
    XCTAssertEqual(history.all.count, 3)
    XCTAssertEqual(Defaults[.workspaceTagDirectory], ["A", "B"])
  }

  func testCLIMergeUnnamedImagesRetainsSharedLinksAndDestinationStyle() async throws {
    try await enable()
    try await invoke("tag-add", ["tag": "North", "symbol": "star.fill"])
    try await invoke("tag-add", ["tag": "South", "symbol": "folder.fill"])
    let links = [["North"], ["South"], ["North", "Keep", "South"]]
    for (index, tags) in links.enumerated() {
      let data = HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: Data([UInt8(index)]))
      let image = HistoryItem(contents: [data])
      image.tags = tags
      try history.insertIntoStorage(image)
    }
    try await history.load()
    let before = try await catalog()
    try await invoke("tag-merge", ["tag": "North", "into": "South", "version": before.version])
    let merged = try await catalog()
    XCTAssertEqual(merged.tags.map(\.tag), ["South", "Keep"])
    XCTAssertEqual(merged.tags.map(\.count), [3, 1])
    XCTAssertEqual(merged.tags.first?.symbol, "folder.fill")
    let images = try await rows("items", ["tag": "South", "kind": "image"])
    XCTAssertEqual(images.count, 3)
    XCTAssertTrue(images.allSatisfy { $0.title == nil && !$0.plain })
    XCTAssertEqual(images.filter { $0.tags == ["Keep", "South"] }.count, 1)
    XCTAssertEqual(images.filter { $0.tags == ["South"] }.count, 2)
    XCTAssertEqual(try Storage.shared.context.fetchCount(FetchDescriptor<HistoryItemContent>()), 3)
  }

  func testCLIDoesNotCommitUnrelatedChangesOrInvalidateARichDraft() async throws {
    let item = HistoryItem(contents: [HistoryItemContent(type: NSPasteboard.PasteboardType.rtf.rawValue, value: Data([1]))])
    item.tags = ["A"]
    try history.insertIntoStorage(item)
    try await history.load()
    try await enable()
    let row = try await one("items", ["tag": "A"])
    let identity = RichTextIdentity.modelKey(item)
    RichTextDraftStore.shared.retain(RichTextDraft(identity: identity, generation: 1, body: "draft", title: "",
                                                 baselineBody: "", baselineTitle: "", baselineRepresentations: []))
    defer { RichTextDraftStore.shared.discard(identity: identity) }
    try await invoke("item-update", row.identity.merging(["newTitle": "Blocked"]) { $1 }, code: 4)
    XCTAssertEqual(RichTextDraftStore.shared.draft(for: identity)?.body, "draft")
    // Exercise a single synchronous host turn, before SwiftData autosave can run.
    item.pin = ""
    fails(.conflict, .add, try request("B", "Another", "new"))
    XCTAssertTrue(Storage.shared.context.hasChanges)
    XCTAssertEqual(item.pin, "")
    XCTAssertEqual(history.all.count, 1)
    Storage.shared.context.rollback()
  }

  func testCLISaveFailuresRollbackModelDirectoryVersionsAndPanel() async throws {
    try await enable()
    try await invoke("tag-add", ["tag": "Lab", "symbol": "folder.fill"])
    try await invoke("add", ["tag": "Lab", "title": "One", "text": "SECRET old"])
    try await invoke("add", ["tag": "Lab", "title": "Two", "text": "SECRET second"])
    let before = try await catalog()
    let key = ["tag": "Lab", "title": "One"]
    let item = try await one("list", key)
    let selector = key.merging(["version": item.version]) { $1 }
    let row = try XCTUnwrap(history.all.first { $0.id.uuidString == item.id })
    history.tagFilter = "Lab"
    AppState.shared.navigator.select(item: row)
    let styles = Defaults[.workspaceTagStyles]
    Storage.shared.saveImplementation = { throw CocoaError(.fileWriteUnknown) }
    try await invoke("update", selector.merging(["text": "new", "newTitle": "New", "newTag": "Next"]) { $1 }, code: 6)
    try await invoke("item-update", item.identity.merging(["pin": "on"]) { $1 }, code: 6)
    try await invoke("delete", selector, code: 6)
    try await invoke("tag-update", ["tag": "Lab", "newTag": "Next", "color": "3", "version": before.version], code: 6)
    try await invoke("tag-delete", ["tag": "Lab", "version": before.version], code: 6)
    Storage.shared.saveImplementation = nil
    XCTAssertFalse(Storage.shared.context.hasChanges)
    XCTAssertFalse(row.isRemoved)
    XCTAssertFalse(row.isPinned)
    XCTAssertEqual(row.contentRevision, 0)
    XCTAssertEqual(row.tagRevision, 0)
    XCTAssertEqual(row.title, "One")
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.id, row.id)
    XCTAssertEqual(history.tagFilter, "Lab")
    XCTAssertEqual(history.items.count, 2)
    XCTAssertEqual(Defaults[.workspaceTagStyles], styles)
    XCTAssertEqual(Defaults[.workspaceTagDirectory], ["Lab"])
    let after = try await catalog()
    XCTAssertEqual(after.version, before.version)
    let saved = try await invoke("get", selector)
    XCTAssertEqual(saved, Data("SECRET old".utf8))
    try await invoke("delete", selector)
    XCTAssertEqual(history.items.map(\.title), ["Two"])
    XCTAssertEqual(AppState.shared.navigator.leadHistoryItem?.title, "Two")
    let persisted = try ModelContext(Storage.shared.container).fetch(FetchDescriptor<HistoryItem>())
    XCTAssertEqual(persisted.map(\.title), ["Two"])
  }
}
