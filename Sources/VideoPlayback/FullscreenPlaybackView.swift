import AVFoundation
import SwiftUI

public struct FullscreenPlaybackView<TrailingAccessory: View, StatusOverlay: View>: View {
  @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject var playbackSession: PlaybackSession
  let allowsHoldBoost: Bool
  let onClose: @MainActor @Sendable () -> Void
  let isCloseEnabled: Bool
  let labels: VideoPlaybackLabels
  let highQualityControl: VideoHighQualityControl?
  let trailingAccessory: () -> TrailingAccessory
  let statusOverlay: (CGRect) -> StatusOverlay
  let placeholderImage: (@MainActor () -> UIImage?)?
  let sourceIdentity: AnyHashable?
  let preparedVideo: PreparedVideoPresentation?

  @State private var isMultiTouchGestureActive = false
  @State private var isChromeVisible = true
  @State private var isVideoTouchActive = false
  @State private var interactionID = UUID()

  public init(
    playbackSession: PlaybackSession,
    allowsHoldBoost: Bool = true,
    onClose: @escaping @MainActor @Sendable () -> Void,
    isCloseEnabled: Bool = true,
    labels: VideoPlaybackLabels = .init(),
    placeholderImage: (@MainActor () -> UIImage?)? = nil,
    sourceIdentity: AnyHashable? = nil,
    preparedVideo: PreparedVideoPresentation? = nil,
    highQualityControl: VideoHighQualityControl? = nil,
    @ViewBuilder trailingAccessory: @escaping () -> TrailingAccessory,
    @ViewBuilder statusOverlay: @escaping () -> StatusOverlay
  ) {
    self.init(
      playbackSession: playbackSession, allowsHoldBoost: allowsHoldBoost, onClose: onClose,
      isCloseEnabled: isCloseEnabled, labels: labels, placeholderImage: placeholderImage,
      sourceIdentity: sourceIdentity, preparedVideo: preparedVideo, highQualityControl: highQualityControl,
      trailingAccessory: trailingAccessory, visibleVideoOverlay: { _ in statusOverlay() })
  }

  /// The overlay receives the displayed video rectangle clipped to the viewport, including live zoom and pan.
  public init(
    playbackSession: PlaybackSession,
    allowsHoldBoost: Bool = true,
    onClose: @escaping @MainActor @Sendable () -> Void,
    isCloseEnabled: Bool = true,
    labels: VideoPlaybackLabels = .init(),
    placeholderImage: (@MainActor () -> UIImage?)? = nil,
    sourceIdentity: AnyHashable? = nil,
    preparedVideo: PreparedVideoPresentation? = nil,
    highQualityControl: VideoHighQualityControl? = nil,
    @ViewBuilder trailingAccessory: @escaping () -> TrailingAccessory,
    @ViewBuilder visibleVideoOverlay: @escaping (CGRect) -> StatusOverlay
  ) {
    self.playbackSession = playbackSession
    self.allowsHoldBoost = allowsHoldBoost
    self.onClose = onClose
    self.isCloseEnabled = isCloseEnabled
    self.labels = labels
    self.highQualityControl = highQualityControl
    self.trailingAccessory = trailingAccessory
    self.statusOverlay = visibleVideoOverlay
    self.placeholderImage = placeholderImage
    self.sourceIdentity = sourceIdentity
    self.preparedVideo = preparedVideo
  }

  public var body: some View {
    GeometryReader { proxy in
      fullscreenBody(safeAreaInsets: proxy.safeAreaInsets)
    }
    .background(
      FullscreenContactObserver { active in
        isVideoTouchActive = active
        interactionID = UUID()
      }
    )
    .onAppear {
      playbackSession.cancelHold()
      showChrome()
    }
    .onDisappear {
      playbackSession.cancelHold()
    }
    .onChange(of: canUsePlaybackGestures) { _, _ in showChrome() }
    .onChange(of: playbackSession.isPlaybackRequested) { _, _ in showChrome() }
    .onChange(of: scenePhase) { _, _ in showChrome() }
    .task(id: autoHideRequestID) {
      guard let request = autoHideRequestID else { return }
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      guard !Task.isCancelled, autoHideRequestID == request else { return }
      isChromeVisible = false
    }
    .statusBarHidden(true)
  }

  private func fullscreenBody(safeAreaInsets: EdgeInsets) -> some View {
    let identity = displayedSourceIdentity
    let presentationID = playbackSession.sourcePresentationID
    return ZStack {
      Color.black.ignoresSafeArea()

      ZoomableVideoContainer(
        contentAspectRatio: preparedVideo?.aspectRatio ?? playbackSession.videoAspectRatio,
        isZooming: .constant(false),
        isMultiTouchGestureActive: $isMultiTouchGestureActive,
        isGestureEnabled: canUsePlaybackGestures,
        cornerRadius: 0,
        allowsHoldGesture: allowsHoldBoost,
        shouldReceivePlaybackTouch: shouldReceiveFullscreenPlaybackTouch,
        onLongPressStateChanged: { state in
          if state == .began { showChrome() }
          playbackSession.handleHoldGestureStateChanged(state, allowsHoldBoost: allowsHoldBoost)
        },
        onDoubleTap: {
          showChrome()
          playbackSession.togglePlayback()
        },
        onSingleTap: { _, _ in
          isChromeVisible.toggle()
          interactionID = UUID()
        }
      ) {
        if let preparedVideo {
          preparedVideo.picture
        } else {
          InlineVideoPlayerLayer(
            player: layerPlayer,
            videoGravity: .resizeAspect,
            placeholderImage: placeholderImageValue,
            isPlayerReady: playbackSession.isPlayerReady,
            sourceIdentity: identity,
            waitsForPlayback: true,
            hasPresentedVideo: identity == playbackSession.currentSourceIdentity && playbackSession.hasPresentedVideo,
            onVideoPresented: { [weak playbackSession] _ in
              guard let identity else { return }
              playbackSession?.didPresentVideo(for: identity, sourcePresentationID: presentationID)
            }
          )
        }
      } overlay: { zoomContext in
        ZStack {
          statusOverlay(zoomContext.visibleContentRect)
            .allowsHitTesting(playbackSession.status.allowsHitTesting)
          fullscreenChrome(zoomContext: zoomContext, safeAreaInsets: safeAreaInsets)
        }
      }
      .ignoresSafeArea()

      fullscreenOverlay
    }
  }

  private var placeholderImageValue: UIImage? {
    if let placeholderImage { return placeholderImage() }
    return playbackSession.thumbnailImage
  }

  private var displayedSourceIdentity: AnyHashable? {
    sourceIdentity ?? playbackSession.currentSourceIdentity
  }

  private var layerPlayer: AVPlayer? {
    guard let identity = displayedSourceIdentity, playbackSession.isCurrentSource(identity),
      playbackSession.hasCurrentItem
    else { return nil }
    return playbackSession.player
  }

  private var fullscreenOverlay: some View {
    VStack(spacing: 0) {
      Spacer()

      if canShowTransport {
        fullscreenControls
          .opacity(showsPlaybackControls ? 1 : 0)
          .allowsHitTesting(showsPlaybackControls)
          .accessibilityHidden(!showsPlaybackControls)
          .padding(.horizontal, 16)
          .padding(.bottom, 20)
      }
    }
  }

  private func fullscreenChrome(
    zoomContext: VideoZoomContext,
    safeAreaInsets: EdgeInsets
  ) -> some View {
    VideoChromeOverlay(
      isZooming: zoomContext.isZooming,
      isMultiTouchGestureActive: zoomContext.isMultiTouchGestureActive,
      isBlockingStatusOverlayVisible: playbackSession.status.allowsHitTesting,
      safeAreaInsets: safeAreaInsets,
      playbackRateText: nil,
      labels: labels,
      onResetZoom: {
        zoomContext.resetZoom()
        showChrome()
      },
      leadingAction: {
        VideoChromeIconButton(
          systemName: "xmark",
          accessibilityLabel: labels.close,
          action: onClose
        )
        .disabled(!isCloseEnabled)
        .opacity(isCloseEnabled ? 1 : 0.4)
      },
      trailingAction: {
        if showsPlaybackControls {
          HStack(spacing: 8) {
            if let playbackRateText = playbackSession.playbackRateIndicatorText {
              VideoPlaybackRateBadge(text: playbackRateText)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            }
            if let highQualityControl {
              VideoHighQualityButton(control: highQualityControl, labels: labels)
            }
          }
        }

        if preparedVideo?.isAvailable != false { trailingAccessory() }
      }
    )
    .opacity(showsChrome ? 1 : 0)
    .allowsHitTesting(showsChrome)
    .accessibilityHidden(!showsChrome)
  }

  private var fullscreenControls: some View {
    VideoPlaybackControls(
      playbackSession: playbackSession,
      style: .fullscreen,
      labels: labels,
      tint: .white,
      fullscreenAction: nil
    )
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 10))
  }

  private func shouldReceiveFullscreenPlaybackTouch(_ touch: UITouch, in view: UIView) -> Bool {
    guard !playbackSession.status.allowsHitTesting else { return false }
    if !showsChrome { return true }
    let location = touch.location(in: view)
    return VideoGestureRegion.containsFullscreenPoint(
      y: location.y,
      height: view.bounds.height,
      safeAreaTop: view.safeAreaInsets.top,
      safeAreaBottom: view.safeAreaInsets.bottom
    )
  }

  private var canShowTransport: Bool {
    playbackSession.canTogglePlayback && (preparedVideo?.isAvailable ?? true)
  }

  private var canUsePlaybackGestures: Bool {
    playbackSession.canUsePlaybackControls && (preparedVideo?.isAvailable ?? true)
  }

  private var showsChrome: Bool {
    isChromeVisible || isVoiceOverEnabled || !canUsePlaybackGestures
  }

  private var showsPlaybackControls: Bool {
    canShowTransport && showsChrome && !isMultiTouchGestureActive
  }

  private var autoHideRequestID: UUID? {
    guard isChromeVisible, canUsePlaybackGestures,
      !isVideoTouchActive, !isMultiTouchGestureActive,
      !isVoiceOverEnabled, scenePhase == .active
    else { return nil }
    return interactionID
  }

  private func showChrome() {
    isChromeVisible = true
    interactionID = UUID()
  }

}

/// Observes contact across video and controls without recognizing or competing with their gestures.
private struct FullscreenContactObserver: UIViewRepresentable {
  let onContactChanged: @MainActor (Bool) -> Void

  func makeUIView(context: Context) -> ContactView {
    let view = ContactView()
    view.isUserInteractionEnabled = false
    view.recognizer.onContactChanged = onContactChanged
    return view
  }

  func updateUIView(_ view: ContactView, context: Context) {
    view.recognizer.onContactChanged = onContactChanged
  }

  static func dismantleUIView(_ view: ContactView, coordinator: ()) {
    view.recognizer.view?.removeGestureRecognizer(view.recognizer)
    view.recognizer.finishContact()
  }

  final class ContactView: UIView {
    let recognizer = ContactRecognizer()
    override func didMoveToWindow() {
      super.didMoveToWindow()
      recognizer.view?.removeGestureRecognizer(recognizer)
      recognizer.finishContact()
      window?.addGestureRecognizer(recognizer)
    }
  }

  final class ContactRecognizer: UIGestureRecognizer {
    var onContactChanged: @MainActor (Bool) -> Void = { _ in }
    private var contacts: Set<UITouch> = []

    init() {
      super.init(target: nil, action: nil)
      cancelsTouchesInView = false
      delaysTouchesBegan = false
      delaysTouchesEnded = false
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      contacts.formUnion(touches)
      onContactChanged(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      endContact(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
      endContact(touches)
    }

    override func reset() { finishContact() }

    func finishContact() {
      guard !contacts.isEmpty else { return }
      contacts.removeAll()
      onContactChanged(false)
    }

    private func endContact(_ touches: Set<UITouch>) {
      contacts.subtract(touches)
      if contacts.isEmpty {
        onContactChanged(false)
        state = .failed
      }
    }
  }
}
