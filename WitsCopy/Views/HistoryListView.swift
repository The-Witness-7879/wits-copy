import Defaults
import SwiftUI

struct HistoryListView: View {
  @Binding var searchQuery: String
  @FocusState.Binding var searchFocused: Bool

  @Environment(AppState.self) private var appState
  @Environment(ModifierFlags.self) private var modifierFlags
  @Environment(\.scenePhase) private var scenePhase
  @Default(.pinTo) private var pinTo

  private var pinnedItems: [HistoryItemDecorator] {
    appState.history.pinnedItems.filter(\.isVisible)
  }
  private var unpinnedItems: [HistoryItemDecorator] {
    appState.history.unpinnedItems.filter(\.isVisible)
  }

  private var pinsVisible: Bool {
    return !pinnedItems.isEmpty
  }

  @State private var filterEpoch = 0

  /// 从长列表切进短分类时丢掉旧滚动位置，否则行会排在可视区外面。
  /// 回到「全部」不再换身份：短列表本来就在顶部，拆掉滚动视图再重建每一行就是那一下卡顿。
  private func noteFilterChange(enteringFilter: Bool) {
    if enteringFilter { filterEpoch += 1 }
  }

  private var pasteStackVisible: Bool {
    if let stack = appState.history.pasteStack,
       !stack.items.isEmpty {
      return true
    }
    return false
  }

  private var topPadding: CGFloat {
    return WorkspaceInsets.columnTop
  }

  private var bottomPadding: CGFloat {
    return WorkspaceInsets.listBottom
  }

  private func topSeparator() -> some View {
    Divider()
      .padding(.horizontal, Popup.horizontalSeparatorPadding)
      .padding(.top, Popup.verticalSeparatorPadding)
  }

  @ViewBuilder
  private func bottomSeparator() -> some View {
    Divider()
      .padding(.horizontal, Popup.horizontalSeparatorPadding)
      .padding(.bottom, Popup.verticalSeparatorPadding)
  }

  @ViewBuilder
  private func separator() -> some View {
    Divider()
      .padding(.horizontal, Popup.horizontalSeparatorPadding)
      .padding(.vertical, Popup.verticalSeparatorPadding)
  }

  var body: some View {
    let topPinsVisible = pinTo == .top && pinsVisible
    let bottomPinsVisible = pinTo == .bottom && pinsVisible
    let historyEmpty = unpinnedItems.isEmpty
    let topSeparatorVisible = !historyEmpty && (topPinsVisible || pasteStackVisible)
    let bottomSeparatorVisible = !historyEmpty && bottomPinsVisible
    let hasLeadingBlock = pasteStackVisible || topPinsVisible
    let scrollTopPadding = topSeparatorVisible ? Popup.verticalSeparatorPadding : topPadding
    let scrollBottomPadding = bottomPadding

    VStack(spacing: 0) {
      if let stack = appState.history.pasteStack,
         !stack.items.isEmpty {
        PasteStackView(stack: stack)

        if topPinsVisible {
          separator()
        }
      }

      if topPinsVisible {
        PinsView(items: pinnedItems)
      }

      if topSeparatorVisible {
        topSeparator()
      }
    }
    .padding(.top, hasLeadingBlock ? topPadding : 0)
    .padding(.leading, WorkspaceInsets.listOuter)
    .readHeight(appState, into: \.popup.extraTopHeight)

    ScrollView {
        ScrollViewReader { proxy in
          MultipleSelectionListView(items: unpinnedItems) { previous, item, next, index in
            HistoryItemView(item: item, previous: previous, next: next, index: index)
          }
          .padding(.top, scrollTopPadding)
          .padding(.bottom, scrollBottomPadding)
          .padding(.trailing, WorkspaceInsets.listTrailing)
          .task(id: appState.navigator.scrollTarget) {
            guard appState.navigator.scrollTarget != nil else { return }

            try? await Task.sleep(for: .milliseconds(10))
            guard !Task.isCancelled else { return }

            if let selection = appState.navigator.scrollTarget {
              proxy.scrollTo(selection)
              appState.navigator.scrollTarget = nil
            }
          }
          .onChange(of: scenePhase) {
            if scenePhase == .active {
              appState.preview.enableAutoOpen()
              appState.preview.resetAutoOpenSuppression()
              appState.preview.startAutoOpen()
            } else {
              modifierFlags.flags = []
              appState.preview.cancelAutoOpen()
            }
          }
        }
        .contentMargins(.leading, 10, for: .scrollIndicators)
        .contentMargins(.top, scrollTopPadding, for: .scrollIndicators)
        .contentMargins(.bottom, scrollBottomPadding, for: .scrollIndicators)
      }
      .accessibilityIdentifier("history-scroll-view")
      .id(filterEpoch)
      .onChange(of: appState.history.tagFilter) { _, new in
        noteFilterChange(enteringFilter: new != nil)
      }
      .onChange(of: appState.history.typeFilter) { _, new in
        noteFilterChange(enteringFilter: new != nil)
      }
      .onChange(of: appState.workspaceSection) { _, new in
        noteFilterChange(enteringFilter: new != .all)
      }
      .padding(.leading, WorkspaceInsets.listOuter)
      .padding(.trailing, -WorkspaceInsets.scrollerFlushOffset)

    VStack(spacing: 0) {
      if bottomSeparatorVisible {
        bottomSeparator()
      }

      if bottomPinsVisible {
        PinsView(items: pinnedItems)
      }
    }
    .padding(.bottom, bottomPinsVisible ? bottomPadding : 0)
    .padding(.leading, WorkspaceInsets.listOuter)
    .padding(.bottom, WorkspaceInsets.listOuter)
    .readHeight(appState, into: \.popup.extraBottomHeight)
  }
}
