#if canImport(WebRTC)
  import Foundation
  import Synchronization
  @preconcurrency import WebRTC

  /// Counts captured frames without retaining camera images.
  final class CameraCaptureRelay: NSObject, RTCVideoCapturerDelegate, @unchecked Sendable {
    struct Metrics: Sendable {
      var frames = 0
      var nonBlackSamples = 0
      var width: Int32 = 0
      var height: Int32 = 0
    }
    private let source: RTCVideoSource
    private let metrics = Mutex(Metrics())

    init(source: RTCVideoSource) { self.source = source }

    var snapshot: Metrics { metrics.withLock { $0 } }

    func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame) {
      source.capturer(capturer, didCapture: frame)
      let sample = metrics.withLock { value in
        value.frames += 1
        value.width = frame.width
        value.height = frame.height
        return value.frames % 15 == 1
      }
      guard sample else { return }
      let buffer = frame.buffer.toI420()
      guard buffer.width > 0, buffer.height > 0 else { return }
      var nonBlack = false
      for y in 1...3 {
        for x in 1...3 {
          let offset = Int(buffer.height) * y / 4 * Int(buffer.strideY) + Int(buffer.width) * x / 4
          if buffer.dataY[offset] > 24 { nonBlack = true }
        }
      }
      if nonBlack { metrics.withLock { $0.nonBlackSamples += 1 } }
    }
  }
#endif
