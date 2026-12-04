import Observation
import ZoomMedia

/// Local capture has no peer connection or network publication.
@MainActor
@Observable
final class WaitingCamera {
  private(set) var frame: VideoFrame?
  private let capture = CameraCapture()
  private var reader: Task<Void, Never>?
  isolated deinit { reader?.cancel() }
  func start() async throws {
    try await capture.start()
    try Task.checkCancellation()
    reader = Task { [weak self, capture] in
      for await frame in capture.frames {
        guard let self else { return }
        self.frame = frame
      }
    }
  }
  func hide() {
    frame = nil
    reader?.cancel()
  }
  func stop() async {
    hide()
    await capture.stop()
  }
}
