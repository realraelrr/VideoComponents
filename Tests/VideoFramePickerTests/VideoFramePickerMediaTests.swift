import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import VideoFramePicker

@MainActor
final class VideoFramePickerMediaTests: XCTestCase {
  func testViewDeliversInitialPreviewAndClearsItOnSourceSwitchAndStop() async throws {
    let asset = try await makeVideo(width: 128, height: 96, frameCount: 3)
    let secondLoad = PickerGate<Void>()
    var invalidate: (@MainActor () -> Void)?
    var previews: [VideoFrameSelection?] = []
    func picker(_ identity: String) -> VideoFramePickerView<EmptyView> {
      VideoFramePickerView(
        source: .init(identity: identity, onInvalidation: { callback in
          invalidate = callback
          return { invalidate = nil }
        }, load: {
          if identity == "second" { try await secondLoad.run() }
          return .init(asset: asset)
        }),
        initialTime: 0, onPreviewChanged: { previews.append($0) },
        onFailure: { XCTFail("Unexpected picker failure: \($0)") },
        onSelection: { _ in XCTFail("Initial preview must not commit a user selection") }
      )
    }
    let host = UIHostingController(rootView: picker("first"))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      secondLoad.finish(.failure(CancellationError()))
    }
    try await waitForPicker { previews.count == 1 }
    let first = try XCTUnwrap(previews[0])
    try first.validate()
    XCTAssertEqual(first.actualTime, .zero)

    host.rootView = picker("second")
    try await waitForPicker { secondLoad.started && previews.count == 2 }
    XCTAssertNil(previews[1])
    XCTAssertThrowsError(try first.validate())

    secondLoad.finish(.success(()))
    try await waitForPicker { previews.count == 3 }
    let second = try XCTUnwrap(previews[2])
    try second.validate()
    XCTAssertEqual(second.actualTime, first.actualTime)
    try XCTUnwrap(invalidate)()
    try await waitForPicker { previews.count == 4 }
    XCTAssertNil(previews[3])
    XCTAssertThrowsError(try second.validate())
  }

  func testViewReportsNewPreviewAtSameTimeAndClearsOnDisappearance() async throws {
    let fixture = PickerFixture()
    var previews: [VideoFrameSelection?] = []
    let host = UIHostingController(rootView: VideoFramePickerView(
      source: .init(identity: "repeat", load: { .init(asset: fixture.asset) }),
      onPreviewChanged: { previews.append($0) }, onSelection: { _ in },
      statusOverlay: { _ in EmptyView() }, usesDefaultSourcePresentation: false, owner: fixture.owner
    ))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; fixture.stop() }
    try await waitForPicker { fixture.frames.requests.count == 1 }
    fixture.frames.succeed(0)
    try await waitForPicker { previews.count == 1 }
    let first = try XCTUnwrap(previews[0])

    fixture.owner.beginScrubbing()
    fixture.owner.endScrubbing(onFailure: fixture.callbacks.onFailure)
    try await waitForPicker { fixture.frames.requests.count == 2 }
    fixture.frames.succeed(1)
    try await waitForPicker { previews.count == 2 }
    let second = try XCTUnwrap(previews[1])
    XCTAssertEqual(second.requestedSeconds, first.requestedSeconds)
    XCTAssertEqual(second.actualTime, first.actualTime)
    XCTAssertThrowsError(try first.validate())
    try second.validate()

    window.rootViewController = nil
    try await waitForPicker { previews.count == 3 }
    XCTAssertNil(previews[2])
    XCTAssertThrowsError(try second.validate())
  }

  func testRealCompositionProducesExactFrameInPausedPlayer() async throws {
    let source = try await makeVideo(width: 128, height: 96, frameCount: 30)
    let asset = AVMutableComposition()
    let duration = try await source.load(.duration)
    try await asset.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: .zero)
    let owner = VideoFramePickerOwner()
    defer { owner.stop() }
    owner.start(source: VideoFramePickerSource(identity: "composition", load: { .init(asset: asset) }),
      initialTime: 0, maximumFrameSize: CGSize(width: 1280, height: 1280), onFailure: { _ in })
    try await waitForPicker { owner.preview != nil || owner.failure != nil }
    XCTAssertNil(owner.failure)
    XCTAssertNotNil(owner.player)
    XCTAssertNotNil(owner.preview)
  }

  func testRealInitialPipelineHandlesLandscapePortraitRotationAndFrameBudget() async throws {
    let fixtures: [(Int, Int, Bool)] = [(1600, 900, false), (96, 128, false), (128, 96, true)]
    for (width, height, rotated) in fixtures {
      let asset = try await makeVideo(width: width, height: height, frameCount: 1, rotated: rotated)
      let owner = VideoFramePickerOwner()
      owner.start(
        source: VideoFramePickerSource(identity: UUID(), load: { .init(asset: asset) }),
        initialTime: 0, maximumFrameSize: CGSize(width: 1280, height: 1280), onFailure: { _ in }
      )
      try await waitForPicker { owner.preview != nil || owner.failure != nil }
      XCTAssertNil(owner.failure)
      XCTAssertEqual(owner.previewAspectRatio, 4 / 3)
      let preview = try XCTUnwrap(owner.preview)
      XCTAssertEqual(preview.requestedSeconds, 0)
      XCTAssertEqual(preview.actualTime.seconds, 0, accuracy: 0.001)
      XCTAssertLessThanOrEqual(preview.image.width, 1280)
      XCTAssertLessThanOrEqual(preview.image.height, 1280)
      if rotated || height > width {
        XCTAssertLessThan(preview.image.width, preview.image.height)
      } else {
        XCTAssertGreaterThan(preview.image.width, preview.image.height)
        XCTAssertEqual(preview.image.width, 1280)
      }
      XCTAssertFalse(owner.hasPendingSelection)
      owner.stop()
    }
  }

  func testRealUserSelectionReturnsDecodedFrameInPausedMutedPlayer() async throws {
    let asset = try await makeVideo(width: 128, height: 96, frameCount: 30)
    let owner = VideoFramePickerOwner()
    defer { owner.stop() }
    var selections: [VideoFrameSelection] = []
    owner.start(
      source: VideoFramePickerSource(identity: "real", load: { .init(asset: asset) }),
      initialTime: 0, maximumFrameSize: CGSize(width: 1280, height: 1280), onFailure: { _ in }
    )
    try await waitForPicker { owner.preview != nil || owner.failure != nil }
    XCTAssertNil(owner.failure)
    owner.changeSeconds(0.5, callbacks: VideoFramePickerCallbacks(
      onFailure: { _ in XCTFail("Expected a decodable frame at 0.5 seconds") },
      onSelection: { selections.append($0) }
    ))
    try await waitForPicker { selections.count == 1 || owner.failure != nil }
    let selection = try XCTUnwrap(selections.first)
    XCTAssertEqual(selection.requestedSeconds, 0.5)
    XCTAssertEqual(selection.actualTime.seconds, 0.5, accuracy: 0.001)
    XCTAssertEqual(selection.image.width, 128)
    XCTAssertEqual(selection.image.height, 96)
    XCTAssertEqual(owner.player?.rate, 0)
    XCTAssertTrue(owner.player?.isMuted == true)
    XCTAssertFalse(owner.hasPendingSelection)
  }

  func testComposedPreviewAndSettledSelectionUsePortraitCanvas() async throws {
    let asset = try await makeVideo(width: 128, height: 96, frameCount: 30, rotated: true)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: try XCTUnwrap(tracks.first))
    layer.setOpacity(0, at: .zero)
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
    instruction.layerInstructions = [layer]
    instruction.backgroundColor = UIColor.green.cgColor
    let composition = AVMutableVideoComposition()
    composition.instructions = [instruction]
    composition.frameDuration = CMTime(value: 1, timescale: 30)
    composition.renderSize = CGSize(width: 720, height: 1280)

    var allowed = true
    let source = VideoFramePickerSource(identity: "portrait") {
      .init(asset: asset, videoComposition: composition, validate: {
        if !allowed { throw PickerTestError.failed }
      })
    }
    let owner = VideoFramePickerOwner()
    defer { owner.stop() }
    XCTAssertEqual(owner.previewAspectRatio, 4 / 3)
    let size = CGSize(width: 180, height: 320)
    let onFailure: @MainActor (VideoFramePickerFailure) -> Void = { XCTFail("Picker failed: \($0)") }
    owner.start(source: source, initialTime: 0, maximumFrameSize: size, onFailure: onFailure)
    try await waitForPicker { owner.preview != nil || owner.failure != nil }
    let installed = try XCTUnwrap(owner.player?.currentItem?.videoComposition)
    XCTAssertEqual(installed.renderSize, composition.renderSize)
    XCTAssertEqual(owner.previewAspectRatio, 9 / 16)

    // Measure the player layer after SwiftUI lays out the real picker card.
    let host = UIHostingController(rootView: VideoFramePickerView(
      source: source, maximumFrameSize: size, onSelection: { _ in }, owner: owner))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil }
    func playerLayer(in layer: CALayer) -> AVPlayerLayer? {
      if let player = layer as? AVPlayerLayer { return player }
      return layer.sublayers?.lazy.compactMap { playerLayer(in: $0) }.first
    }
    try await waitForPicker {
      host.view.layoutIfNeeded()
      return (playerLayer(in: host.view.layer)?.bounds.height ?? 0) > 0
    }
    let bounds = try XCTUnwrap(playerLayer(in: host.view.layer)).bounds
    XCTAssertEqual(bounds.width / bounds.height, 9 / 16, accuracy: 0.002)

    var selected: VideoFrameSelection?
    owner.beginScrubbing()
    owner.changeSeconds(0.5, callbacks: .init(onFailure: onFailure, onSelection: { selected = $0 }))
    XCTAssertTrue(owner.isShowingPlayerPreview)
    XCTAssertNil(selected)
    owner.endScrubbing(onFailure: onFailure)
    try await waitForPicker { selected != nil || owner.failure != nil }
    let selection = try XCTUnwrap(selected)
    XCTAssertEqual(selection.actualTime.seconds, 0.5, accuracy: 0.001)
    XCTAssertEqual(selection.image.width, 180)
    XCTAssertEqual(selection.image.height, 320)
    var rgba = [UInt8](repeating: 0, count: 4)
    CIContext().render(CIImage(cgImage: selection.image), toBitmap: &rgba, rowBytes: 4,
      bounds: CGRect(x: 90, y: 160, width: 1, height: 1), format: .RGBA8,
      colorSpace: CGColorSpaceCreateDeviceRGB())
    XCTAssertLessThan(rgba[0], 50)
    XCTAssertGreaterThan(rgba[1], 200)
    XCTAssertLessThan(rgba[2], 50)
    try selection.validate()
    allowed = false
    XCTAssertThrowsError(try selection.validate()) { XCTAssertEqual($0 as? PickerTestError, .failed) }
    owner.stop()
    XCTAssertEqual(owner.previewAspectRatio, 4 / 3)
    XCTAssertThrowsError(try selection.validate()) { XCTAssertTrue($0 is CancellationError) }
  }

  func testRealEndpointReturnsActualEncodedTimeOrTypedFrameFailure() async throws {
    let asset = try await makeVideo(width: 128, height: 96, frameCount: 3)
    let owner = VideoFramePickerOwner()
    defer { owner.stop() }
    var selection: VideoFrameSelection?
    owner.start(
      source: VideoFramePickerSource(identity: "endpoint", load: { .init(asset: asset) }),
      initialTime: 0, maximumFrameSize: CGSize(width: 1280, height: 1280), onFailure: { _ in }
    )
    try await waitForPicker { owner.preview != nil || owner.failure != nil }
    XCTAssertNil(owner.failure)
    let duration = owner.duration
    owner.changeSeconds(duration, callbacks: VideoFramePickerCallbacks(
      onFailure: { _ in }, onSelection: { selection = $0 }
    ))
    try await waitForPicker { !owner.hasPendingSelection }
    if let selection {
      XCTAssertEqual(selection.requestedSeconds, duration)
      XCTAssertTrue(selection.actualTime.isNumeric)
      XCTAssertTrue((0..<duration).contains(selection.actualTime.seconds))
    } else {
      guard case .frame = owner.failure else { return XCTFail("Expected a typed frame failure") }
      XCTAssertEqual(owner.preview?.requestedSeconds, 0, "Keep the last usable image")
    }
  }

  func testRealMissingVideoAndUnreadableFileProduceSourceFailure() async throws {
    let badURL = temporaryURL()
    try Data("invalid video".utf8).write(to: badURL)
    for asset in [AVMutableComposition(), AVURLAsset(url: badURL)] as [AVAsset] {
      let owner = VideoFramePickerOwner()
      owner.start(
        source: VideoFramePickerSource(identity: UUID(), load: { .init(asset: asset) }),
        initialTime: 0, maximumFrameSize: CGSize(width: 1280, height: 1280), onFailure: { _ in }
      )
      try await waitForPicker { owner.failure != nil }
      guard case .source = owner.failure else {
        owner.stop()
        return XCTFail("Expected a source failure")
      }
      XCTAssertNil(owner.player)
      XCTAssertNil(owner.preview)
      XCTAssertTrue(owner.isSliderDisabled)
      owner.stop()
    }
  }

  private func makeVideo(
    width: Int, height: Int, frameCount: Int, rotated: Bool = false
  ) async throws -> AVURLAsset {
    let url = temporaryURL()
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
    ])
    if rotated {
      input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0)
    }
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
    ])
    writer.add(input)
    XCTAssertTrue(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<frameCount {
      while !input.isReadyForMoreMediaData {
        guard writer.status == .writing else { throw try XCTUnwrap(writer.error) }
        await Task.yield()
      }
      var buffer: CVPixelBuffer?
      XCTAssertEqual(
        CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer), kCVReturnSuccess
      )
      let pixel = try XCTUnwrap(buffer)
      CVPixelBufferLockBaseAddress(pixel, [])
      let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
      let stride = CVPixelBufferGetBytesPerRow(pixel)
      for y in 0..<height {
        for x in 0..<width {
          let position = y * stride + x * 4
          let value: UInt8 = (x / 8 + y / 8).isMultiple(of: 2) ? 220 : 30
          bytes[position] = value
          bytes[position + 1] = value
          bytes[position + 2] = UInt8(40 + frame)
          bytes[position + 3] = 255
        }
      }
      CVPixelBufferUnlockBaseAddress(pixel, [])
      XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
    }
    writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: 30))
    input.markAsFinished()
    await writer.finishWriting()
    XCTAssertEqual(writer.status, .completed)
    return AVURLAsset(url: url)
  }

  private func temporaryURL() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("picker-media-\(UUID()).mov")
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }
}
