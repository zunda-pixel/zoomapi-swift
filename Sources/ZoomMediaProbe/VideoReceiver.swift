#if canImport(WebRTC)
  import Foundation
  import Synchronization
  import WebRTC

  /// Reads only the probe's synthetic video; no media bytes are retained.
  final class VideoReceiver: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let counts = Mutex((frames: 0, coloredFrames: 0, red: 0, green: 0, blue: 0))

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
        if u < 140 && v > 170 { value.red += 1 }
        if u < 110 && v < 110 { value.green += 1 }
        if u > 170 && v < 160 { value.blue += 1 }
      }
    }

    var frames: Int { counts.withLock { $0.frames } }
    func frames(forSourceIndex index: Int) -> Int {
      counts.withLock { value in
        switch index {
        case 0: value.red
        case 1: value.green
        default: value.blue
        }
      }
    }
    var coloredFrames: Int { counts.withLock { $0.coloredFrames } }
  }
#endif
