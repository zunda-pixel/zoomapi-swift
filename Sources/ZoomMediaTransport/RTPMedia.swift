import Synchronization
import WebRTC
import WebRTCMedia

public enum RTPMediaError: Error {
  case transport(any Error)
  case invalidPacket
}

public struct EncodedVideoFrame: Sendable {
  public let bytes: [UInt8]
  public let timestamp: UInt32
  public let ssrc: UInt32
  public let isKeyFrame: Bool
}

public final class VideoPacketizer: Sendable {
  private let sender: H264RTPSenderSession
  private let report: Mutex<RTPReportState>
  public init(payloadType: UInt8, ssrc: UInt32) throws {
    report = Mutex(RTPReportState(ssrc: ssrc, clockRate: 90000))
    sender = H264RTPSenderSession(
      configuration: try H264RTPSenderConfiguration(
        payloadType: payloadType, synchronizationSource: ssrc,
        protectionTrailerByteCount: 10, initialSequenceNumber: UInt16.random(in: .min ... .max),
        initialTimestamp: UInt32.random(in: .min ... .max)))
  }

  @discardableResult
  public func send(
    annexB: [UInt8], captureTimeNanoseconds: UInt64, through transport: SecureMediaTransport
  ) throws -> Int {
    let ranges = try H264ByteStreamParser().nalUnitRanges(in: annexB.span, format: .annexB)
    let extensionBytes: [UInt8] = [0x40, 0x35, 0, 0]
    let result = sender.sendAccessUnit(
      annexB.span, nalUnitRanges: ranges.span, captureTimeNanoseconds: captureTimeNanoseconds,
      extensionProfile: 0xBEDE, extensionData: extensionBytes.span,
      sink: { (bytes: consuming [UInt8]) -> Result<Void, RTPMediaError> in
        do {
          try transport.sendRTP(bytes)
          return .success(())
        } catch { return .failure(.transport(error)) }
      })
    let sent = try result.get()
    report.withLock {
      $0.sent(
        timestamp: sent.timestamp, packets: sent.packetCount,
        payloadBytes: sent.plaintextByteCount - 20 * sent.packetCount)
    }
    return sent.packetCount
  }
  public func senderReport() -> [UInt8]? { report.withLock { $0.senderReport() } }

}

public final class VideoDepacketizer: Sendable {
  private let receiver: H264RTPReceiverSession
  public init(payloadType: UInt8, ssrc: UInt32) throws {
    receiver = H264RTPReceiverSession(
      configuration: try H264RTPReceiverConfiguration(
        payloadType: payloadType, synchronizationSource: ssrc))
  }

  public func receive(_ packet: AuthenticatedRTP, arrivalTimeNanoseconds: UInt64) throws
    -> [EncodedVideoFrame]
  {
    var frames: [EncodedVideoFrame] = []
    _ = try receiver.receive(
      packet.bytes, layout: packet.wirePacket.layout,
      arrivalTimeNanoseconds: arrivalTimeNanoseconds,
      sink: { (unit: consuming H264RTPAccessUnit) -> Result<Void, Never> in
        frames.append(
          EncodedVideoFrame(
            bytes: unit.bytes, timestamp: unit.rtpTimestamp,
            ssrc: unit.synchronizationSource, isKeyFrame: unit.containsInstantaneousDecoderRefresh))
        return .success(())
      }
    ).get()
    return frames
  }
}

public final class AudioPacketizer: Sendable {
  public let payloadType: UInt8
  public let ssrc: UInt32
  private let report: Mutex<RTPReportState>
  private let state = Mutex(
    (sequence: UInt16.random(in: .min ... .max), timestamp: UInt32.random(in: .min ... .max)))
  public init(payloadType: UInt8, ssrc: UInt32) throws {
    guard payloadType < 128, !(64...95).contains(payloadType) else {
      throw RTPMediaError.invalidPacket
    }
    self.payloadType = payloadType
    self.ssrc = ssrc
    report = Mutex(RTPReportState(ssrc: ssrc, clockRate: 48000))
  }

  public func send(opus: [UInt8], sampleCount: UInt32, through transport: SecureMediaTransport)
    throws
  {
    guard !opus.isEmpty, opus.count <= 1188, sampleCount > 0, sampleCount <= 5760 else {
      throw RTPMediaError.invalidPacket
    }
    // One reservation burns the sequence even if transport admission fails.
    let header = state.withLock { state in
      let header = (state.sequence, state.timestamp)
      state.sequence &+= 1
      state.timestamp &+= sampleCount
      return header
    }
    let packet: [UInt8] =
      [
        0x90, payloadType, UInt8(truncatingIfNeeded: header.0 >> 8),
        UInt8(truncatingIfNeeded: header.0),
      ]
      + Self.bytes(header.1) + Self.bytes(ssrc) + [0xbe, 0xde, 0, 1, 0x40, 0x30, 0, 0] + opus
    try transport.sendRTP(packet)
    report.withLock { $0.sent(timestamp: header.1, packets: 1, payloadBytes: opus.count) }
  }

  public func senderReport() -> [UInt8]? { report.withLock { $0.senderReport() } }

  private static func bytes(_ value: UInt32) -> [UInt8] {
    [
      UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
      UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
    ]
  }
}
