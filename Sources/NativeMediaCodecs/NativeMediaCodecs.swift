#if canImport(CNativeCodecs)
  import CNativeCodecs
  /// Native codec contexts remain confined to the session executor.
  @MainActor
  public final class H264Codec: H264Coding {
    private let encoder: OpaquePointer
    private let decoder: OpaquePointer
    private let width: Int
    private let height: Int
    public init(
      width: Int, height: Int, fps: Int = 15, bitrate: Int = 500_000,
      profile: H264Profile = .baseline
    ) throws {
      guard (2...4096).contains(width), (2...4096).contains(height), width % 2 == 0,
        height % 2 == 0,
        (1...120).contains(fps), (10_000...100_000_000).contains(bitrate)
      else { throw CodecError.invalidFrame }
      guard
        let e = zmc_video_encoder_create(
          Int32(width), Int32(height), Int32(fps), Int32(bitrate), profile == .high ? 1 : 0)
      else { throw CodecError.unavailable }
      guard let d = zmc_video_decoder_create() else {
        zmc_video_encoder_free(e)
        throw CodecError.unavailable
      }
      encoder = e
      decoder = d
      self.width = width
      self.height = height
    }
    isolated deinit {
      zmc_video_encoder_free(encoder)
      zmc_video_decoder_free(decoder)
    }
    public func encode(_ frame: VideoFrame, forceKeyframe: Bool = false) throws -> [VideoAccessUnit]
    {
      guard frame.width == width, frame.height == height, frame.bgra.count == width * height * 4
      else { throw CodecError.invalidFrame }
      let result = frame.bgra.withUnsafeBufferPointer {
        zmc_video_encoder_send(
          encoder, $0.baseAddress, $0.count, Int32(width * 4),
          frame.timestamp90k, forceKeyframe ? 1 : 0)
      }
      guard result >= 0 else { throw CodecError.native(result) }
      var packets: [VideoAccessUnit] = []
      while true {
        var buffer = ZMCBuffer()
        let status = zmc_video_encoder_receive(encoder, &buffer)
        defer { zmc_buffer_free(&buffer) }
        if status == 0 { return packets }
        guard status > 0, let bytes = buffer.data else { throw CodecError.native(status) }
        packets.append(
          VideoAccessUnit(
            annexB: Array(UnsafeBufferPointer(start: bytes, count: buffer.length)),
            timestamp90k: buffer.timestamp, isKeyframe: buffer.keyframe != 0))
      }
    }
    public func decode(_ unit: VideoAccessUnit) throws -> [VideoFrame] {
      let result = unit.annexB.withUnsafeBufferPointer {
        zmc_video_decoder_send(decoder, $0.baseAddress, $0.count, unit.timestamp90k)
      }
      guard result >= 0 else { throw CodecError.native(result) }
      var frames: [VideoFrame] = []
      while true {
        var buffer = ZMCBuffer()
        let status = zmc_video_decoder_receive(decoder, &buffer)
        defer { zmc_buffer_free(&buffer) }
        if status == 0 { return frames }
        guard status > 0, let bytes = buffer.data else { throw CodecError.native(status) }
        frames.append(
          VideoFrame(
            width: Int(buffer.width), height: Int(buffer.height),
            bgra: Array(UnsafeBufferPointer(start: bytes, count: buffer.length)),
            timestamp90k: buffer.timestamp))
      }
    }
  }

  @MainActor
  public final class OpusCodec: OpusCoding {
    private let encoder: OpaquePointer
    private let decoder: OpaquePointer
    private let channels: Int
    public init(channels: Int = 1, bitrate: Int = 32_000) throws {
      guard (1...2).contains(channels), (6_000...512_000).contains(bitrate)
      else { throw CodecError.invalidFrame }
      guard let e = zmc_audio_encoder_create(Int32(channels), Int32(bitrate)) else {
        throw CodecError.unavailable
      }
      guard let d = zmc_audio_decoder_create(Int32(channels)) else {
        zmc_audio_encoder_free(e)
        throw CodecError.unavailable
      }
      encoder = e
      decoder = d
      self.channels = channels
    }
    isolated deinit {
      zmc_audio_encoder_free(encoder)
      zmc_audio_decoder_free(decoder)
    }
    public func encode(_ frame: AudioFrame) throws -> [UInt8] {
      guard frame.channels == channels, frame.pcm48k.count == 960 * channels else {
        throw CodecError.invalidFrame
      }
      var buffer = ZMCBuffer()
      let result = frame.pcm48k.withUnsafeBufferPointer {
        zmc_audio_encoder_encode(encoder, $0.baseAddress, $0.count, &buffer)
      }
      defer { zmc_buffer_free(&buffer) }
      guard result > 0, let bytes = buffer.data else { throw CodecError.native(result) }
      return Array(UnsafeBufferPointer(start: bytes, count: buffer.length))
    }
    public func decode(_ packet: [UInt8]) throws -> AudioFrame {
      guard !packet.isEmpty, packet.count <= 1276 else { throw CodecError.invalidFrame }
      var buffer = ZMCBuffer()
      let result = packet.withUnsafeBufferPointer {
        zmc_audio_decoder_decode(decoder, $0.baseAddress, $0.count, &buffer)
      }
      defer { zmc_buffer_free(&buffer) }
      guard result > 0, let bytes = buffer.data else { throw CodecError.native(result) }
      let pcm = UnsafeRawPointer(bytes).assumingMemoryBound(to: Int16.self)
      return AudioFrame(
        channels: channels,
        pcm48k: Array(UnsafeBufferPointer(start: pcm, count: buffer.length / 2)))
    }
  }

#endif
