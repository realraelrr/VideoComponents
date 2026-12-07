import SwiftUI

/// A host-owned, already loaded picture. The host controls source validation and layer binding.
public struct PreparedVideoPresentation {
  let aspectRatio: CGFloat
  let isAvailable: Bool
  let picture: AnyView
  let accessories: (Bool) -> AnyView

  public init<Picture: View>(
    aspectRatio: CGFloat, isAvailable: Bool, @ViewBuilder picture: () -> Picture
  ) {
    self.init(aspectRatio: aspectRatio, isAvailable: isAvailable, picture: picture) { _ in EmptyView() }
  }

  public init<Picture: View, Accessories: View>(
    aspectRatio: CGFloat, isAvailable: Bool, @ViewBuilder picture: () -> Picture,
    @ViewBuilder accessories: @escaping (Bool) -> Accessories
  ) {
    self.aspectRatio = aspectRatio
    self.isAvailable = isAvailable
    self.picture = AnyView(picture())
    self.accessories = { AnyView(accessories($0)) }
  }
}
