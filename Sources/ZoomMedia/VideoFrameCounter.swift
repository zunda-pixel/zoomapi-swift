#if canImport(WebRTC)
  import Foundation
  import Synchronization
  @preconcurrency import WebRTC

  /// Keeps receiving and decoding active even when a tile is off screen. Retains no frames.
  final class VideoFrameCounter: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let count = Mutex(UInt64(0))
    var frames: UInt64 { count.withLock { $0 } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
      if frame != nil { count.withLock { $0 &+= 1 } }
    }
  }
#endif
