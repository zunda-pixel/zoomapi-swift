#if canImport(WebRTC)
  import AVFoundation
  import ZoomMedia
  @preconcurrency import WebRTC

  /// A local capture source with no peer connection or network publication.
  @MainActor
  final class WaitingCamera {
    let track: RTCVideoTrack
    private let factory: RTCPeerConnectionFactory
    private let source: RTCVideoSource
    private let capturer: RTCCameraVideoCapturer

    init() {
      factory = RTCPeerConnectionFactory()
      source = factory.videoSource()
      track = factory.videoTrack(with: source, trackId: "waiting-camera")
      track.isEnabled = false
      capturer = RTCCameraVideoCapturer(delegate: source)
    }

    isolated deinit { capturer.stopCapture(completionHandler: nil) }

    func start() async throws {
      guard await AVCaptureDevice.requestAccess(for: .video) else {
        throw MediaError.permissionDenied
      }
      try Task.checkCancellation()
      let devices = RTCCameraVideoCapturer.captureDevices()
      guard let device = devices.first(where: { $0.position == .front }) ?? devices.first,
        let format = RTCCameraVideoCapturer.supportedFormats(for: device).min(by: {
          abs(CMVideoFormatDescriptionGetDimensions($0.formatDescription).width - 640)
            < abs(CMVideoFormatDescriptionGetDimensions($1.formatDescription).width - 640)
        })
      else { throw MediaError.cameraUnavailable }
      let fps = min(15, Int(format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 15))
      do {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          capturer.startCapture(with: device, format: format, fps: max(1, fps)) { error in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
          }
        }
        try Task.checkCancellation()
        track.isEnabled = true
      } catch {
        await stop()
        throw error
      }
    }

    func stop() async {
      track.isEnabled = false
      await capturer.stopCapture()
    }
  }
#endif
