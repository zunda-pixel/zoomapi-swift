@_exported import NativeMediaCodecs

public typealias VideoFrame = NativeMediaCodecs.VideoFrame
public typealias AudioFrame = NativeMediaCodecs.AudioFrame

public struct ParticipantVideoFrame: Sendable {
  public let participantID: Int64
  public let frame: VideoFrame
  public init(participantID: Int64, frame: VideoFrame) {
    self.participantID = participantID
    self.frame = frame
  }
}
