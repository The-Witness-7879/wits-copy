// swiftlint:disable file_length
import AppKit
import Defaults
import Foundation
import Logging
import Observation
import SwiftData

@Observable
class History: ItemsContainer { // swiftlint:disable:this type_body_length
  static let shared = History()
  let logger = Logger(label: "local.thewitness.WitsCopy")

  var items: [HistoryItemDecorator] = []
  var pasteStack: PasteStack?

  var pinnedItems: [HistoryItemDecorator] { items.filter(\.isPinned) }
  var unpinnedItems: [HistoryItemDecorator] { items.filter(\.isUnpinned) }

  var searchQuery: String = "" {
    didSet {
      // Reassigning the same query must not reset the user's selection.
      guard searchQuery != oldValue else { return }
      throttler.throttle { [self] in
        applySearch(highlightFirst: true)
      }
    }
  }

  var tagFilter: String? {
    didSet {
      guard tagFilter != oldValue else { return }
      applySearch(highlightFirst: true, landOnFirst: true)
    }
  }

  var typeFilter: HistoryItem.ContentKind? {
    didSet {
      guard typeFilter != oldValue else { return }
      applySearch(highlightFirst: true, landOnFirst: true)
    }
  }

  var pressedShortcutItem: HistoryItemDecorator? {
    guard let event = NSApp.currentEvent else {
      return nil
    }

    let modifierFlags = ItemShortcutKey.actionFlags(for: event)

    guard HistoryItemAction(modifierFlags) != .unknown else {
      return nil
    }

    let key = ItemShortcutKey.key(for: event)
    return items.first { $0.shortcuts.contains(where: { $0.key == key }) }
  }

  @ObservationIgnored private var appliedQuery = ""

  /// A suspended/debounced search may not have run while the popup was hidden.
  /// Do not re-filter the ordinary unchanged list just to open it.
  func settleSearchForOpen() {
    throttler.cancel()
    if appliedQuery != searchQuery { applySearch(highlightFirst: false) }
  }

  private let search = Search()
  private let sorter = Sorter()
  private let throttler = Throttler(minimumDelay: 0.2)

  @ObservationIgnored
  private var sessionLog: [Int: HistoryItem] = [:]

  // The distinction between `all` and `items` is the following:
  // - `all` stores all history items, even the ones that are currently hidden by a search
  // - `items` stores only visible history items, updated during a search
  @ObservationIgnored
  var all: [HistoryItemDecorator] = []

  init() {
    Task {
      for await _ in Defaults.updates(.pasteByDefault, initial: false) {
        updateShortcuts()
      }
    }

    Task {
      for await _ in Defaults.updates(.sortBy, initial: false) {
        try? await load()
      }
    }

    Task {
      for await _ in Defaults.updates(.pinTo, initial: false) {
        try? await load()
      }
    }

    Task {
      for await _ in Defaults.updates(.showSpecialSymbols, initial: false) {
        await refreshAutomaticTitles()
      }
    }

    Task {
      for await _ in Defaults.updates(.imageMaxHeight, initial: false) {
        for item in items {
          await item.cleanupImages()
        }
      }
    }
  }

  @ObservationIgnored private var hasLoaded = false

  @MainActor
  func loadIfNeeded() async throws {
    if !hasLoaded { try await load() }
  }

  @MainActor
  func load() async throws {
    let descriptor = FetchDescriptor<HistoryItem>()
    let results = try Storage.shared.context.fetch(descriptor)
    let legacy = results.filter { $0.titleIsCustom == nil }
    if !legacy.isEmpty {
      legacy.forEach { $0.migrateLegacyTitleSource() }
      do {
        try Storage.shared.save()
        clearSaveFailure()
      } catch {
        // A failed migration is still pending. Do not publish decorators as if it persisted.
        legacy.forEach { $0.titleIsCustom = nil }
        reportSaveFailure(error)
        throw error
      }
    }
    let sorted = sorter.sort(results)
    var kept: [PersistentIdentifier: HistoryItemDecorator] = [:]
    for decorator in all where !decorator.isRemoved {
      kept[decorator.item.persistentModelID] = decorator
    }
    all = sorted.map { model in
      kept[model.persistentModelID] ?? HistoryItemDecorator(model)
    }
    if LabRuntime.isSmoke && all.isEmpty {
      installSmokeSamples()
    }
    refreshVisibleItems(highlightFirst: false)

    limitHistorySize(to: Defaults[.size])

    updateShortcuts()
    hasLoaded = true
  }

  @MainActor
  private func limitHistorySize(to maxSize: Int) {
    let disposable = all
      .filter { $0.item.isDisposable }
      .sorted { $0.item.lastCopiedAt > $1.item.lastCopiedAt }
    guard disposable.count > maxSize else { return }
    disposable[maxSize...].forEach(delete)
  }

  @MainActor
  func insertIntoStorage(_ item: HistoryItem) throws {
    Storage.shared.context.insert(item)
    Storage.shared.context.processPendingChanges()
    try Storage.shared.save()
  }

  @discardableResult
  @MainActor
  func add(_ item: HistoryItem) -> HistoryItemDecorator {
    if #available(macOS 15.0, *) {
      do {
        try insertIntoStorage(item)
      } catch {
        reportSaveFailure(error)
      }
    } else {
      // On macOS 14 the history item needs to be inserted into storage directly after creating it.
      // It was already inserted after creation in Clipboard.swift
    }

    var removedItemIndex: Int?
    var replaced: HistoryItemDecorator?
    if let existingHistoryItem = findSimilarItem(item) {
      if isModified(item) == nil {
        // The new copy adopts the stored contents. Its own freshly captured
        // contents would otherwise stay in the store with no parent item:
        // one orphaned copy of every re-copied image, forever.
        let discarded = item.contents
        item.contents = existingHistoryItem.contents
        discarded.forEach { Storage.shared.context.delete($0) }
      }
      item.firstCopiedAt = existingHistoryItem.firstCopiedAt
      item.numberOfCopies += existingHistoryItem.numberOfCopies
      item.pin = existingHistoryItem.pin
      item.tags = HistoryItem.unionTags(existingHistoryItem.tags, item.tags)
      item.inheritTitle(from: existingHistoryItem)
      if !item.fromWitsCopy {
        item.application = existingHistoryItem.application
      }
      removedItemIndex = all.firstIndex(where: { $0.item == existingHistoryItem })
      if let removedItemIndex {
        replaced = all[removedItemIndex]
        if let removed = replaced {
          AppState.shared.stashTextDraft(from: removed.id, onto: item)
          _ = RichTextDraftStore.shared.rebind(
            from: RichTextIdentity.modelKey(existingHistoryItem),
            to: RichTextIdentity.modelKey(item)
          )
        }
        cleanup(all[removedItemIndex])
      }
      Storage.shared.context.delete(existingHistoryItem)
      if let removedItemIndex {
        all.remove(at: removedItemIndex)
      }
      do {
        try Storage.shared.save()
      } catch {
        reportSaveFailure(error)
      }
    } else if !LabRuntime.isSmoke {
      Task {
        Notifier.notify(body: item.title, sound: .write)
      }
    }

    // Remove exceeding items. Do this after the item is added to avoid removing something
    // if a duplicate was found as then the size already stayed the same.
    limitHistorySize(to: Defaults[.size] - 1)

    sessionLog[Clipboard.shared.changeCount] = item

    var itemDecorator: HistoryItemDecorator
    if item.pin != nil {
      let pin = item.pin ?? ""
      let shortcuts = pin.isEmpty ? [] : KeyShortcut.create(character: pin)
      itemDecorator = HistoryItemDecorator(item, shortcuts: shortcuts)
      if let removedItemIndex {
        // If pin to bottom -> last element should be inserted to the removedItemIndex - 1
        // Or to the last all array place.
        all.insert(itemDecorator, at: min(removedItemIndex, all.count))
      } else {
        // New snippets are created already pinned. Upstream only reinserted a pin
        // when replacing a duplicate, so a fresh pinned item never appeared.
        let sortedItems = sorter.sort(all.map(\.item) + [item])
        if let index = sortedItems.firstIndex(of: item) {
          all.insert(itemDecorator, at: index)
        }
      }
      applySearch(highlightFirst: false)
      updateShortcuts()
    } else {
      itemDecorator = HistoryItemDecorator(item)

      let sortedItems = sorter.sort(all.map(\.item) + [item])
      if let index = sortedItems.firstIndex(of: item) {
        all.insert(itemDecorator, at: index)
      }

      applySearch(highlightFirst: false)
      updateUnpinnedShortcuts()
    }

    // Dedup deletes the selected decorator and inserts a new id. Point the lead
    // at the survivor before the next main-queue update, or reopen falls back
    // to the first unpinned row and the pin chrome collapses.
    retargetReplacedSelection(replaced, with: itemDecorator)
    AppState.shared.claimStashedDraft(for: item, decoratorID: itemDecorator.id)
    return itemDecorator
  }

  @MainActor
  private func withLogging(_ msg: String, _ block: () throws -> Void) rethrows {
    func dataCounts() -> String {
      let historyItemCount = try? Storage.shared.context.fetchCount(FetchDescriptor<HistoryItem>())
      let historyContentCount = try? Storage.shared.context.fetchCount(FetchDescriptor<HistoryItemContent>())
      return "HistoryItem=\(historyItemCount ?? 0) HistoryItemContent=\(historyContentCount ?? 0)"
    }

    logger.info("\(msg) Before: \(dataCounts())")
    try? block()
    logger.info("\(msg) After: \(dataCounts())")
  }

  @MainActor
  func clear() {
    withLogging("Clearing history") {
      let removing = all.filter { $0.item.isDisposable }
      removing.forEach(cleanup)
      all.removeAll { $0.item.isDisposable }
      sessionLog.removeValues { $0.isDisposable }
      items = all

      try? Storage.shared.context.transaction {
        removing.forEach { Storage.shared.context.delete($0.item) }
      }
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }
    Storage.shared.compactInBackground()

    Clipboard.shared.clear()
    AppState.shared.popup.close()
  }

  @MainActor
  func clearAll(keepingTagged: Bool = false) {
    if keepingTagged {
      clearUntagged()
      return
    }
    withLogging("Clearing all history") {
      all.forEach { item in
        cleanup(item)
      }
      all.removeAll()
      sessionLog.removeAll()
      items = all

      // Batch deletes skip relationship delete rules, so removing HistoryItem
      // alone leaves every content row (image bytes included) behind.
      try? Storage.shared.context.delete(model: HistoryItem.self)
      try? Storage.shared.context.delete(model: HistoryItemContent.self)
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }
    Storage.shared.compactInBackground()

    Clipboard.shared.clear()
    AppState.shared.popup.close()
  }

  /// Clear All with the storage setting on: tagged rows stay, including pinned ones that have a tag.
  @MainActor
  private func clearUntagged() {
    withLogging("Clearing untagged history") {
      let removing = all.filter { $0.item.tags.isEmpty }
      removing.forEach(cleanup)
      let doomed = Set(removing.map { ObjectIdentifier($0.item) })
      all.removeAll { $0.item.tags.isEmpty }
      sessionLog.removeValues { doomed.contains(ObjectIdentifier($0)) }
      items = all
      try? Storage.shared.context.transaction {
        removing.forEach { Storage.shared.context.delete($0.item) }
      }
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }
    updateUnpinnedShortcuts()
    Storage.shared.compactInBackground()
    Clipboard.shared.clear()
    AppState.shared.popup.close()
  }

  @MainActor
  func delete(_ item: HistoryItemDecorator?) {
    guard let item, !item.isRemoved else { return }

    cleanup(item)
    withLogging("Removing history item") {
      Storage.shared.context.delete(item.item)
      Storage.shared.context.processPendingChanges()
      try? Storage.shared.context.save()
    }

    all.removeAll { $0 == item }
    items.removeAll { $0 == item }
    sessionLog.removeValues { $0 == item.item }

    updateUnpinnedShortcuts()
  }

  @MainActor
  private func cleanup(_ item: HistoryItemDecorator) {
    if AppState.shared.titleEditorItem?.id == item.id {
      AppState.shared.clearTitleEditor()
    }
    item.prepareForRemoval()
    if AppState.shared.tagEditorItem?.id == item.id {
      AppState.shared.clearTagEditor()
    }
    if AppState.shared.ocrItemID == item.id {
      AppState.shared.closeOCR()
    }
    AppState.shared.cancelPinRecording(itemID: item.id)
    AppState.shared.discardTextDraft(itemID: item.id)
    AppState.shared.clearTextEditError(itemID: item.id)
  }

  /// Keep the logical item selected after a duplicate replaces its decorator.
  @MainActor
  private func retargetReplacedSelection(
    _ removed: HistoryItemDecorator?,
    with survivor: HistoryItemDecorator
  ) {
    guard let removed, AppState.shared.navigator.leadHistoryItem?.id == removed.id else { return }
    if items.contains(where: { $0.id == survivor.id }) {
      AppState.shared.navigator.select(item: survivor)
    } else {
      AppState.shared.navigator.select(item: unpinnedItems.first ?? pinnedItems.first)
    }
  }

  @MainActor
  func select(_ item: HistoryItemDecorator?, flags modifierFlags: NSEvent.ModifierFlags) {
    guard let item, !item.isRemoved else {
      return
    }

    let shouldClose = PanelClosePolicy.decide(
      .copyCommit,
      context: AppState.shared.focusContext
    ) == .close
    if shouldClose {
      AppState.shared.popup.close()
    }

    if modifierFlags.isEmpty {
      Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
      if Defaults[.pasteByDefault] {
        Clipboard.shared.paste()
      }
    } else {
      switch HistoryItemAction(modifierFlags) {
      case .copy:
        Clipboard.shared.copy(item.item)
      case .paste:
        Clipboard.shared.copy(item.item)
        Clipboard.shared.paste()
      case .pasteWithoutFormatting:
        Clipboard.shared.copy(item.item, removeFormatting: true)
        Clipboard.shared.paste()
      case .unknown:
        return
      }
    }

    if PanelClosePolicy.clearsSearchAfterCopy(windowPinned: AppState.shared.windowPinned) {
      Task {
        searchQuery = ""
      }
    }
  }

  @MainActor
  func startPasteStack(selection: inout Selection<HistoryItemDecorator>, flags modifierFlags: NSEvent.ModifierFlags) {
    guard AppState.shared.multiSelectionEnabled else { return }
    guard let item = selection.first else { return }
    PasteStack.initializeIfNeeded()

    let stack = PasteStack(items: selection.items, modifierFlags: modifierFlags)
    pasteStack = stack

    logger.info("Initialising PasteStack with \(stack.items.count) items")

    if modifierFlags.isEmpty {
      if PanelClosePolicy.decide(.copyCommit, context: AppState.shared.focusContext) == .close {
        AppState.shared.popup.close()
      }
      Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
    } else {
      switch HistoryItemAction(modifierFlags) {
      case .copy:
        if PanelClosePolicy.decide(.copyCommit, context: AppState.shared.focusContext) == .close {
          AppState.shared.popup.close()
        }
        Clipboard.shared.copy(item.item)
      case .paste:
        if PanelClosePolicy.decide(.copyCommit, context: AppState.shared.focusContext) == .close {
          AppState.shared.popup.close()
        }
        Clipboard.shared.copy(item.item)
      case .pasteWithoutFormatting:
        if PanelClosePolicy.decide(.copyCommit, context: AppState.shared.focusContext) == .close {
          AppState.shared.popup.close()
        }
        Clipboard.shared.copy(item.item, removeFormatting: true)
        Clipboard.shared.paste()
      case .unknown:
        return
      }
    }

    if PanelClosePolicy.clearsSearchAfterCopy(windowPinned: AppState.shared.windowPinned) {
      Task {
        searchQuery = ""
      }
    }
  }

  func handlePasteStack() {
    guard let stack = pasteStack else {
      return
    }

    guard !stack.items.isEmpty else {
      pasteStack = nil
      logger.info("PasteStack is empty")
      return
    }

    stack.items.removeFirst()

    guard let item = stack.items.first else {
      pasteStack = nil
      logger.info("PasteStack is empty")
      return
    }

    Task {
      if stack.modifierFlags.isEmpty {
        await Clipboard.shared.copy(item.item, removeFormatting: Defaults[.removeFormattingByDefault])
      } else {
        switch HistoryItemAction(stack.modifierFlags) {
        case .copy:
          await Clipboard.shared.copy(item.item)
        case .paste:
          await Clipboard.shared.copy(item.item)
        case .pasteWithoutFormatting:
          await Clipboard.shared.copy(item.item, removeFormatting: true)
        case .unknown:
          return
        }
      }
    }
  }

  func interruptPasteStack() {
    guard pasteStack != nil else {
      return
    }
    logger.info("Interrupting PasteStack")
    pasteStack = nil
  }

  @MainActor
  func togglePin(_ item: HistoryItemDecorator?) {
    guard let item, !item.isRemoved else { return }

    item.togglePin()
    if item.isUnpinned {
      AppState.shared.cancelPinRecording(itemID: item.id)
    }

    // Rebuild from the sorter. Removing then inserting at the pre-removal
    // index is off by one when the new index is after the old one.
    resortDecorators()

    updateUnpinnedShortcuts()
    applySearch(highlightFirst: false)
    if item.isUnpinned, items.contains(where: { $0.id == item.id }) {
      AppState.shared.navigator.scrollTarget = item.id
    }
  }

  @MainActor
  func selectTag(_ name: String?) {
    guard let name, let normalized = HistoryItem.normalizedTag(name) else {
      tagFilter = nil
      return
    }
    tagFilter = normalized
  }

  @discardableResult
  @MainActor
  func renameTag(from rawFrom: String, to rawTo: String) -> Bool {
    guard WorkspaceTagCatalog.rename([rawFrom], from: rawFrom, to: rawTo) != nil else { return false }
    guard let from = HistoryItem.normalizedTag(rawFrom),
          let to = HistoryItem.normalizedTag(rawTo) else { return false }
    let snapshots = all.map { ($0, $0.item.tags) }
    var changed = false
    for item in all {
      guard let next = WorkspaceTagCatalog.rename(item.item.tags, from: from, to: to) else { continue }
      if next != item.item.tags {
        item.item.tags = next
        item.noteTagsChanged()
        changed = true
      }
    }
    if tagFilter?.caseInsensitiveCompare(from) == .orderedSame {
      tagFilter = to
    }
    guard changed else { return true }
    do {
      try Storage.shared.save()
    } catch {
      for (item, tags) in snapshots {
        item.item.tags = tags
        item.noteTagsChanged()
      }
      reportSaveFailure(error)
      return false
    }
    clearSaveFailure()
    applySearch(highlightFirst: false)
    return true
  }

  @discardableResult
  @MainActor
  func deleteTag(named raw: String) -> Bool {
    guard let name = HistoryItem.normalizedTag(raw) else { return false }
    let snapshots = all.map { ($0, $0.item.tags) }
    var changed = false
    for item in all {
      guard let next = WorkspaceTagCatalog.remove(item.item.tags, named: name) else { continue }
      if next != item.item.tags {
        item.item.tags = next
        item.noteTagsChanged()
        changed = true
      }
    }
    if tagFilter?.caseInsensitiveCompare(name) == .orderedSame {
      tagFilter = nil
    }
    guard changed else { return true }
    do {
      try Storage.shared.save()
    } catch {
      for (item, tags) in snapshots {
        item.item.tags = tags
        item.noteTagsChanged()
      }
      reportSaveFailure(error)
      return false
    }
    clearSaveFailure()
    applySearch(highlightFirst: false)
    return true
  }

  func refreshVisibleItems(highlightFirst: Bool = false) {
    applySearch(highlightFirst: highlightFirst)
  }

  private func scopedPool() -> [HistoryItemDecorator] {
    let section = AppState.shared.workspaceSection
    guard section.showsHistory else { return [] }
    var pool = all
    switch section {
    case .all, .ignore:
      break
    case .tags:
      // Not a rail page. Kept so a direct assignment still means "tagged items" until resolvedForOpen.
      pool = pool.filter { !$0.item.tags.isEmpty }
    case .pins:
      pool = pool.filter(\.isPinned)
    }
    if let typeFilter {
      pool = pool.filter { $0.item.contentKind == typeFilter }
    }
    return pool
  }

  var knownTags: [String] {
    var seen: [String] = []
    for item in all {
      for tag in item.item.tags {
        if !seen.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
          seen.append(tag)
        }
      }
    }
    return seen.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }

  /// 双击粘贴等于再用一次：把它提到最前，而不是复制出第二份。
  @MainActor
  func bumpToFront(_ item: HistoryItemDecorator) {
    item.item.lastCopiedAt = .now
    do {
      try Storage.shared.save()
    } catch {
      reportSaveFailure(error)
    }
    applySearch(highlightFirst: false)
  }

  @discardableResult
  @MainActor
  func assignTag(_ item: HistoryItemDecorator?, named raw: String) -> Bool {
    guard let item, let name = HistoryItem.normalizedTag(raw) else { return false }
    if item.item.tags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
      return true
    }
    let previous = item.item.tags
    item.item.tags.append(name)
    item.noteTagsChanged()
    do {
      try Storage.shared.save()
    } catch {
      item.item.tags = previous
      item.noteTagsChanged()
      reportSaveFailure(error)
      return false
    }
    clearSaveFailure()
    applySearch(highlightFirst: false)
    return true
  }

  @discardableResult
  @MainActor
  func removeTag(_ item: HistoryItemDecorator?, named raw: String) -> Bool {
    guard let item, let name = HistoryItem.normalizedTag(raw) else { return false }
    guard let index = item.item.tags.firstIndex(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
      return false
    }
    let previous = item.item.tags
    item.item.tags.remove(at: index)
    item.noteTagsChanged()
    do {
      try Storage.shared.save()
    } catch {
      item.item.tags = previous
      item.noteTagsChanged()
      reportSaveFailure(error)
      return false
    }
    clearSaveFailure()
    applySearch(highlightFirst: false)
    return true
  }

  /// Empty check uses trim. The stored body keeps indentation and surrounding newlines.
  /// `pin` may be `""`: that is a pin with no shortcut, and it is not disposable.
  @MainActor
  static func makeSnippetItem(title: String, text: String, pin: String) -> HistoryItem? {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let item = HistoryItem(contents: [
      HistoryItemContent(
        type: NSPasteboard.PasteboardType.string.rawValue,
        value: Data(text.utf8)
      )
    ])
    item.applyTitleEdit(title)
    item.pin = pin
    item.application = LabRuntime.snippetSource
    return item
  }

  @discardableResult
  @MainActor
  func createSnippet(title: String, text: String) -> HistoryItemDecorator? {
    guard let item = Self.makeSnippetItem(
      title: title,
      text: text,
      pin: HistoryItem.randomAvailablePin
    ) else { return nil }
    let decorator = add(item)
    do {
      try Storage.shared.save()
    } catch {
      reportSaveFailure(error)
      delete(decorator)
      return nil
    }
    clearSaveFailure()
    return decorator
  }

  /// User-authored text is a new record, not a clipboard capture to deduplicate.
  /// Publish at the front of ordinary rows only after saving; later loads still honor the user's sorter.
  @discardableResult
  @MainActor
  func createTextItem(title: String, text: String, tag: String?, reveal: Bool = true) -> HistoryItemDecorator? {
    guard let item = Self.makeSnippetItem(title: title, text: text, pin: "") else { return nil }
    item.pin = nil
    item.tags = tag.flatMap(HistoryItem.normalizedTag).map { [$0] } ?? []
    do {
      // Unlike the clipboard-capture add path, creation must insert on macOS 14 too.
      try insertIntoStorage(item)
    } catch {
      // Undo only this unsaved insertion, never unrelated edits or an existing same-body item.
      let contents = item.contents
      Storage.shared.context.delete(item)
      contents.forEach { Storage.shared.context.delete($0) }
      Storage.shared.context.processPendingChanges()
      reportSaveFailure(error)
      return nil
    }

    clearSaveFailure()
    let decorator = HistoryItemDecorator(item)
    let index = all.firstIndex(where: \.isUnpinned) ?? (Defaults[.pinTo] == .top ? all.count : 0)
    all.insert(decorator, at: index)

    // Background creation refreshes the current scope without changing selection or filters.
    guard reveal else {
      applySearch(highlightFirst: false)
      return decorator
    }

    // Reveal the saved row even if creation began under a non-text or search filter.
    AppState.shared.workspaceSection = .all
    searchQuery = ""
    throttler.cancel()
    typeFilter = nil
    tagFilter = item.tags.first
    applySearch(highlightFirst: false)
    AppState.shared.navigator.select(item: decorator)
    return decorator
  }

  private func resortDecorators() {
    let sortedItems = sorter.sort(all.map(\.item))
    let decorators = Dictionary(uniqueKeysWithValues: all.map { (ObjectIdentifier($0.item), $0) })
    all = sortedItems.compactMap { decorators[ObjectIdentifier($0)] }
  }

  /// Automated edits must not commit or roll back unrelated, unsaved panel changes.
  /// Only publish decorator revisions, deletion and selection changes after a successful save.
  @MainActor
  func commitAgentChanges(_ edits: [TextAgent.Edit], deleting removed: HistoryItemDecorator? = nil) throws {
    let affected = edits.map(\.row) + [removed].compactMap { $0 }
    guard !affected.isEmpty else { return }
    let state = AppState.shared, storage = Storage.shared
    let context = storage.context
    guard !context.hasChanges, !state.deleteConfirmationPresented, !state.directoryFormPresented else {
      throw TextAgent.Failure.conflict
    }
    for row in affected {
      guard !row.isRemoved, state.textDraft(for: row.id) == nil,
            RichTextDraftStore.shared.draft(for: RichTextIdentity.modelKey(row.item)) == nil,
            state.titleEditorItem?.id != row.id, state.tagEditorItem?.id != row.id,
            state.pinRecordingItemID != row.id, state.previewShortcutItemID != row.id,
            pasteStack?.items.contains(row) != true else { throw TextAgent.Failure.conflict }
    }
    let nav = state.navigator
    let lead = nav.leadHistoryItem
    let oldOrder = visibleItems
    let retagged = edits.filter { $0.row.item.tags != $0.tags }
    let repinned = edits.filter { $0.row.item.pin != $0.pin }
    do {
      if let removed { context.delete(removed.item) }
      for edit in edits {
        if let text = edit.text { OriginalTextPayload.sync(edit.row.item, body: text) }
        if let title = edit.title { edit.row.item.applyTitleEdit(title) }
      }
      for edit in retagged { edit.row.item.tags = edit.tags }
      for edit in repinned { edit.row.item.pin = edit.pin }
      try storage.save()
    } catch {
      context.rollback()
      reportSaveFailure(error)
      throw TextAgent.Failure.saveFailed
    }
    clearSaveFailure()
    if let removed {
      cleanup(removed)
      all.removeAll { $0 === removed }
      sessionLog.removeValues { $0 === removed.item }
    }
    for edit in edits where edit.title != nil || edit.text != nil {
      edit.row.title = edit.row.item.title
      edit.row.attributedTitle = nil
      edit.row.noteContentChanged()
    }
    for edit in retagged { edit.row.noteTagsChanged() }
    if !repinned.isEmpty {
      for edit in repinned { edit.row.noteContentChanged() }
      resortDecorators()
    }
    applySearch(highlightFirst: false)
    updateShortcuts()
    let visible = Set(visibleItems.map(\.id))
    let lost = Set(affected.map(\.id)).subtracting(visible)
    let survivors = nav.selection.items.filter { !lost.contains($0.id) }
    if let lead, lost.contains(lead.id) {
      let next = oldOrder.nearest(to: lead) { visible.contains($0.id) }
      nav.select(item: survivors.first ?? next ?? firstVisibleItem)
      if !survivors.isEmpty { nav.selection = Selection(items: survivors) }
    } else if survivors.count != nav.selection.count {
      nav.selection = Selection(items: survivors)
    }
    if let scroll = nav.scrollTarget, lost.contains(scroll) { nav.scrollTarget = nil }
  }

  @MainActor
  private func reportSaveFailure(_ error: Error) {
    logger.error("Save failed")
    AppState.shared.storageError = NSLocalizedString("save_failed", comment: "")
  }

  @MainActor
  private func clearSaveFailure() {
    AppState.shared.storageError = nil
  }

  private func applySearch(highlightFirst: Bool, landOnFirst: Bool = false) {
    appliedQuery = searchQuery
    let pool = scopedPool()
    updateItems(search.search(string: searchQuery, within: pool, tag: tagFilter))
    if highlightFirst {
      if landOnFirst {
        // A new category is a new list. Do not keep or scroll to the previous row.
        AppState.shared.navigator.scrollTarget = nil
        AppState.shared.selectFirstInScope()
      } else if searchQuery.isEmpty && tagFilter == nil {
        // Keep the item the user is on when it is still visible; only fall back to row 1.
        AppState.shared.restoreSearchSelection()
      } else {
        AppState.shared.navigator.highlightFirst()
      }
    }
  }

  @MainActor
  private func installSmokeSamples() {
    func textItem(_ text: String, pin: String? = nil, tags: [String] = [], application: String? = nil) {
      let item = HistoryItem(contents: [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.string.rawValue,
          value: Data(text.utf8)
        )
      ])
      item.restoreAutomaticTitle()
      item.pin = pin
      item.tags = tags
      item.application = application
      _ = add(item)
    }
    textItem("Office address — 88 Lab Street", pin: "o", application: "com.apple.finder")
    textItem("Company billing address", tags: ["addr"], application: "com.apple.Safari")
    textItem("Standup notes for Monday", application: "com.apple.TextEdit")
    textItem("#release-2.7 checklist", application: "com.apple.TextEdit")
    textItem("Wi-Fi lab-guest", pin: "w", tags: ["net"], application: "com.apple.finder")
    if CommandLine.arguments.contains("--lab-title-no-excerpt-smoke") {
      let text = NSAttributedString(string: "合成无摘要标题")
      if let rtf = text.rtf(from: NSRange(location: 0, length: text.length), documentAttributes: [:]) {
        let item = HistoryItem(contents: [
          HistoryItemContent(type: NSPasteboard.PasteboardType.rtf.rawValue, value: rtf)
        ])
        item.restoreAutomaticTitle()
        item.application = LabRuntime.snippetSource
        _ = add(item)
      }
    }
    if LabRuntime.isLinkSmoke {
      textItem("https://example.com/wits-copy-smoke", application: "com.apple.Safari")
    }
    installSmokeRichText()
    installSmokeImage()
    installSmokeFiles()
    if LabRuntime.isManySmoke {
      for index in 1...30 {
        textItem("合成填充条目 \(index)")
      }
    }
  }

  @MainActor
  private func installSmokeRichText() {
    guard LabRuntime.isRichSmoke else { return }
    let display = NSMutableAttributedString(string: "合成粗体保留")
    display.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 18), range: NSRange(location: 0, length: 2))
    guard let rtf = display.rtf(from: NSRange(location: 0, length: display.length), documentAttributes: [:]) else {
      return
    }
    let item = HistoryItem(contents: [
      HistoryItemContent(type: NSPasteboard.PasteboardType.rtf.rawValue, value: rtf),
      HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("合成粗体保留".utf8))
    ])
    item.setCustomTitle("合成富文本")
    item.application = LabRuntime.snippetSource
    _ = add(item)
  }

  @MainActor
  private func installSmokeImage() {
    func addImageData(_ data: Data, title: String, type: String) {
      let item = HistoryItem(contents: [
        HistoryItemContent(type: type, value: data)
      ])
      item.setCustomTitle(title)
      item.application = "com.apple.Preview"
      _ = add(item)
    }
    let image = NSImage(size: NSSize(width: 96, height: 56))
    image.lockFocus()
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 96, height: 56).fill()
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
      return
    }
    let item = HistoryItem(contents: [
      HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: png)
    ])
    item.setCustomTitle("合成色块")
    item.application = "com.apple.Preview"
    _ = add(item)
    if LabRuntime.isImageSmoke {
      if let png = LabSmokeCanvas.png(pixels: NSSize(width: 2400, height: 1500)) {
        addImageData(png, title: "合成大图", type: NSPasteboard.PasteboardType.png.rawValue)
      }
      if let png = LabSmokeCanvas.png(pixels: NSSize(width: 900, height: 2400)) {
        addImageData(png, title: "合成肖像", type: NSPasteboard.PasteboardType.png.rawValue)
      }
      if let gif = LabSmokeCanvas.gif(pixels: NSSize(width: 240, height: 720), frames: 3),
         let url = LabSmokeCanvas.write(gif, name: "synthetic.gif") {
        let item = HistoryItem(contents: [
          HistoryItemContent(type: NSPasteboard.PasteboardType.fileURL.rawValue, value: url.dataRepresentation),
          HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data("synthetic.gif".utf8))
        ])
        item.setCustomTitle("合成动图")
        item.application = "com.apple.finder"
        _ = add(item)
      }
    }
    if let url = LabRuntime.fixturesDirectory?.appending(path: "ocr-bilingual.png"),
       let data = try? Data(contentsOf: url) {
      let raw = HistoryItem(contents: [
        HistoryItemContent(type: NSPasteboard.PasteboardType.png.rawValue, value: data)
      ])
      raw.setCustomTitle("合成识别图片")
      raw.application = "com.apple.Preview"
      _ = add(raw)
    }
  }

  @MainActor
  private func installSmokeFiles() {
    guard let dir = LabRuntime.fixturesDirectory else { return }
    var names = ["note.txt", "sample.png", "sample.pdf", "sample.mp4"]
    let manifest = dir.appending(path: "manifest.json")
    if let data = try? Data(contentsOf: manifest),
       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let entries = object["fixtures"] as? [[String: Any]] {
      names += entries.prefix(64).compactMap { entry in
        guard let name = entry["name"] as? String,
              URL(fileURLWithPath: name).lastPathComponent == name else { return nil }
        return name
      }
    }
    var seen = Set<String>()
    for name in names where seen.insert(name).inserted {
      let url = dir.appending(path: name)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      let item = HistoryItem(contents: [
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.fileURL.rawValue,
          value: url.dataRepresentation
        ),
        HistoryItemContent(
          type: NSPasteboard.PasteboardType.string.rawValue,
          value: Data(name.utf8)
        )
      ])
      item.restoreAutomaticTitle()
      item.application = "com.apple.finder"
      _ = add(item)
    }
  }

  @MainActor
  private func findSimilarItem(_ item: HistoryItem) -> HistoryItem? {
    if let duplicate = all.first(where: { $0.item != item && $0.item.supersedes(item) }) {
      return duplicate.item
    }

    return isModified(item)
  }

  private func isModified(_ item: HistoryItem) -> HistoryItem? {
    if let modified = item.modified, sessionLog.keys.contains(modified) {
      return sessionLog[modified]
    }

    return nil
  }

  private func updateItems(_ newItems: [Search.SearchResult]) {
    items = newItems.map { result in
      let item = result.object
      item.highlight(searchQuery, result.ranges)

      return item
    }

    updateUnpinnedShortcuts()
  }

  private func updateShortcuts() {
    for item in pinnedItems {
      if let pin = item.item.pin, !pin.isEmpty {
        item.shortcuts = KeyShortcut.create(character: pin)
      } else if item.item.pin != nil {
        item.shortcuts = []
      }
    }

    updateUnpinnedShortcuts()
  }

  /// Refresh the complete pool, not just search-visible rows. Persist as one change.
  @discardableResult
  @MainActor
  func refreshAutomaticTitles() -> Bool {
    let previous = all.filter { !$0.isRemoved && !$0.item.isTitleCustom }.map {
      ($0, $0.item.title, $0.item.titleIsCustom, $0.attributedTitle)
    }
    guard !previous.isEmpty else { return true }
    for (row, _, _, _) in previous {
      row.item.syncAutomaticTitle()
      row.title = row.item.title
      row.attributedTitle = nil
    }
    do {
      try Storage.shared.save()
    } catch {
      for (row, title, source, highlight) in previous {
        row.item.title = title
        row.item.titleIsCustom = source
        row.title = title
        row.attributedTitle = highlight
      }
      reportSaveFailure(error)
      return false
    }
    clearSaveFailure()
    applySearch(highlightFirst: false)
    return true
  }

  @discardableResult
  @MainActor
  func renameTitle(_ item: HistoryItemDecorator, to name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    return saveTitle(item, name: trimmed)
  }

  @discardableResult
  @MainActor
  func restoreAutomaticTitle(_ item: HistoryItemDecorator) -> Bool {
    saveTitle(item, name: "")
  }

  @MainActor
  private func saveTitle(_ row: HistoryItemDecorator, name: String) -> Bool {
    guard !row.isRemoved, all.contains(where: { $0.id == row.id }) else { return false }
    do {
      try row.saveTitle(name)
    } catch {
      reportSaveFailure(error)
      return false
    }
    clearSaveFailure()
    applySearch(highlightFirst: false)
    return true
  }

  private func updateUnpinnedShortcuts() {
    let visibleUnpinnedItems = unpinnedItems.filter(\.isVisible)
    for item in visibleUnpinnedItems {
      item.shortcuts = []
    }

    var index = 1
    for item in visibleUnpinnedItems.prefix(9) {
      item.shortcuts = KeyShortcut.create(character: String(index))
      index += 1
    }
  }
}
