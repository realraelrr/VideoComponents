import SwiftUI

/// The player zoom gestures for a still frame with viewport-relative markers and selection.
public struct ZoomableVideoFrame<Picture: View, Markers: View>: View {
  let aspectRatio: CGFloat
  let picture: Picture
  let markers: (CGRect) -> Markers
  let onSelect: (@MainActor (CGPoint, CGRect) -> Void)?
  let selectionAccessibility: AnyView
  @State private var isZooming = false
  @State private var isPinching = false

  public init<SelectionAccessibility: View>(
    aspectRatio: CGFloat,
    onSelect: (@MainActor (CGPoint, CGRect) -> Void)?,
    @ViewBuilder picture: () -> Picture,
    @ViewBuilder markers: @escaping (CGRect) -> Markers,
    @ViewBuilder selectionAccessibility: () -> SelectionAccessibility
  ) {
    self.aspectRatio = aspectRatio
    self.picture = picture()
    self.markers = markers
    self.onSelect = onSelect
    self.selectionAccessibility = AnyView(selectionAccessibility())
  }

  public var body: some View {
    ZoomableVideoContainer(
      contentAspectRatio: aspectRatio,
      isZooming: $isZooming,
      isMultiTouchGestureActive: $isPinching,
      isGestureEnabled: onSelect != nil,
      cornerRadius: 12,
      shouldReceivePlaybackTouch: nil,
      onLongPressStateChanged: { _ in },
      onDoubleTap: nil,
      onSingleTap: onSelect,
      gestureAccessibility: selectionAccessibility
    ) {
      picture
    } overlay: { zoom in
      markers(zoom.contentRect)
        .allowsHitTesting(false)
      VideoChromeOverlay(
        isZooming: zoom.isZooming, isMultiTouchGestureActive: zoom.isMultiTouchGestureActive,
        isBlockingStatusOverlayVisible: false, playbackRateText: nil, onResetZoom: zoom.resetZoom
      ) { EmptyView() }
    }
    .clipped()
  }
}
