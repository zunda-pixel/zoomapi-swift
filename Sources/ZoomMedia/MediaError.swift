/// Failures at the media transport and capture boundaries.
public enum MediaError: Error, Sendable, Equatable {
  case invalidConfiguration
  case unavailable
  case remoteDescriptionRejected
  case serverEnded
  case negotiationFailed
  case timedOut
  case disconnected
  case permissionDenied
  case captureInProgress
  case cameraFramesUnavailable
  case cameraInterrupted
  case cameraUnavailable
}
