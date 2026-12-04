#if canImport(WebRTC)
  import Foundation
  import Synchronization
  import WebRTC

  /// Reads only the probe's synthetic video; no media bytes are retained.
  final class VideoReceiver: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let counts = Mutex((frames: 0, coloredFrames: 0))

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
      guard let frame else { return }
      let buffer = frame.buffer.toI420()
      guard buffer.width >= 2, buffer.height >= 2 else { return }
      let u = buffer.dataU[Int(buffer.height / 4 * buffer.strideU + buffer.width / 4)]
      let v = buffer.dataV[Int(buffer.height / 4 * buffer.strideV + buffer.width / 4)]
      let colored = abs(Int(u) - 128) > 20 || abs(Int(v) - 128) > 20
      counts.withLock { value in
        value.frames += 1
        if colored { value.coloredFrames += 1 }
      }
    }

    var coloredFrames: Int { counts.withLock { $0.coloredFrames } }
  }
#endif
