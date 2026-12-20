import SwiftUI

private struct HoverSelectionModifier: ViewModifier {
  @State private var hovered = false

  func body(content: Content) -> some View {
    content
      .background(hovered ? Color.primary.opacity(0.05) : Color.clear)
      .onHover { inside in
        hovered = inside
      }
  }
}

extension View {
  func rowHoverTint() -> some View {
    modifier(HoverSelectionModifier())
  }
}
