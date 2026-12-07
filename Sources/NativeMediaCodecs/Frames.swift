public enum H264Profile: Sendable { case baseline, high }

public struct VideoFrame: Sendable {
  public let width: Int
  public let height: Int
  public let bgra: [UInt8]
  public let timestamp90k: Int64
  public init(width: Int, height: Int, bgra: [UInt8], timestamp90k: Int64) {
    self.width = width
    self.height = height
    self.bgra = bgra
    self.timestamp90k = timestamp90k
  }
}
public struct VideoAccessUnit: Sendable {
  public let annexB: [UInt8]
  public let timestamp90k: Int64
  public let isKeyframe: Bool
  public init(annexB: [UInt8], timestamp90k: Int64, isKeyframe: Bool = false) {
    self.annexB = annexB
    self.timestamp90k = timestamp90k
    self.isKeyframe = isKeyframe
  }
}
public struct AudioFrame: Sendable {
  public let channels: Int
  public let pcm48k: [Int16]
  public init(channels: Int, pcm48k: [Int16]) {
    self.channels = channels
    self.pcm48k = pcm48k
  }
}
public enum CodecError: Error, Sendable, Equatable {
  case unavailable, invalidFrame
  case native(Int32)
}

/// BGRA / Annex B adapter implemented with VideoToolbox on Apple and FFmpeg on Linux.
@MainActor
public protocol H264Coding: AnyObject {
  func encode(_ frame: VideoFrame, forceKeyframe: Bool) throws -> [VideoAccessUnit]
  func decode(_ unit: VideoAccessUnit) throws -> [VideoFrame]
}
/// 48 kHz PCM / Opus adapter implemented with AVAudioConverter on Apple and libopus on Linux.
@MainActor
public protocol OpusCoding: AnyObject {
  func encode(_ frame: AudioFrame) throws -> [UInt8]
  func decode(_ packet: [UInt8]) throws -> AudioFrame
}

/// RFC 6716 TOC duration at the WebRTC 48 kHz RTP clock.
func opusPacketSampleCount(_ packet: [UInt8]) throws -> Int {
  guard let toc = packet.first else { throw CodecError.invalidFrame }
  let configuration = Int(toc >> 3)
  let samplesPerFrame: Int
  if configuration >= 16 {
    samplesPerFrame = 120 << (configuration & 3)
  } else if configuration >= 12 {
    samplesPerFrame = 480 << (configuration & 1)
  } else {
    samplesPerFrame = (configuration & 3) == 3 ? 2880 : 480 << (configuration & 3)
  }
  let count: Int
  switch toc & 3 {
  case 0: count = 1
  case 1, 2: count = 2
  default:
    guard packet.count >= 2 else { throw CodecError.invalidFrame }
    count = Int(packet[1] & 0x3f)
  }
  guard count > 0, count * samplesPerFrame <= 5760 else { throw CodecError.invalidFrame }
  return count * samplesPerFrame
}
