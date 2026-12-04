#if canImport(VideoToolbox)
  import AVFoundation
  import CoreMedia
  import VideoToolbox
  import Synchronization

  private final class VideoCollector: @unchecked Sendable {
    struct State {
      var units: [VideoAccessUnit] = []
      var frames: [VideoFrame] = []
      var error: OSStatus?
    }
    let state = Mutex(State())
    func fail(_ error: OSStatus) { state.withLock { $0.error = error } }
    func takeUnits() throws -> [VideoAccessUnit] {
      try state.withLock { state in
        if let error = state.error {
          state.error = nil
          throw CodecError.native(error)
        }
        let value = state.units
        state.units.removeAll(keepingCapacity: true)
        return value
      }
    }
    func takeFrames() throws -> [VideoFrame] {
      try state.withLock { state in
        if let error = state.error {
          state.error = nil
          throw CodecError.native(error)
        }
        let value = state.frames
        state.frames.removeAll(keepingCapacity: true)
        return value
      }
    }
  }

  private func encodedFrame(
    _ context: UnsafeMutableRawPointer?, _ source: UnsafeMutableRawPointer?, _ status: OSStatus,
    _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?
  ) {
    guard let context else { return }
    let collector = Unmanaged<VideoCollector>.fromOpaque(context).takeUnretainedValue()
    guard status == noErr, let sample else {
      collector.fail(status)
      return
    }
    guard let block = CMSampleBufferGetDataBuffer(sample),
      let format = CMSampleBufferGetFormatDescription(sample)
    else {
      collector.fail(-1)
      return
    }
    let length = CMBlockBufferGetDataLength(block)
    guard length > 0, length <= 4 * 1024 * 1024 else {
      collector.fail(-1)
      return
    }
    var bytes = [UInt8](repeating: 0, count: length)
    let copyStatus = bytes.withUnsafeMutableBytes {
      CMBlockBufferCopyDataBytes(
        block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
    }
    guard copyStatus == noErr else {
      collector.fail(copyStatus)
      return
    }
    let attachments =
      CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
      as? [[String: Any]]
    let keyframe = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
    var result: [UInt8] = []
    if keyframe {
      var count = 0
      var nalLengthSize: Int32 = 0
      var parameter: UnsafePointer<UInt8>?
      var parameterLength = 0
      guard
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          format, parameterSetIndex: 0,
          parameterSetPointerOut: &parameter, parameterSetSizeOut: &parameterLength,
          parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLengthSize) == noErr,
        nalLengthSize == 4
      else {
        collector.fail(-1)
        return
      }
      for index in 0..<count {
        guard
          CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: index,
            parameterSetPointerOut: &parameter, parameterSetSizeOut: &parameterLength,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let parameter
        else {
          collector.fail(-1)
          return
        }
        result += [0, 0, 0, 1]
        result += UnsafeBufferPointer(start: parameter, count: parameterLength)
      }
    }
    var cursor = 0
    while cursor + 4 <= bytes.count {
      let count =
        Int(bytes[cursor]) << 24 | Int(bytes[cursor + 1]) << 16 | Int(bytes[cursor + 2]) << 8
        | Int(bytes[cursor + 3])
      cursor += 4
      guard count > 0, count <= bytes.count - cursor else {
        collector.fail(-1)
        return
      }
      result += [0, 0, 0, 1]
      result += bytes[cursor..<(cursor + count)]
      cursor += count
    }
    guard cursor == bytes.count else {
      collector.fail(-1)
      return
    }
    let time = CMTimeConvertScale(
      CMSampleBufferGetPresentationTimeStamp(sample), timescale: 90000, method: .default)
    collector.state.withLock {
      $0.units.append(
        VideoAccessUnit(annexB: result, timestamp90k: time.value, isKeyframe: keyframe))
    }
  }

  private func decodedFrame(
    _ context: UnsafeMutableRawPointer?, _ source: UnsafeMutableRawPointer?, _ status: OSStatus,
    _ flags: VTDecodeInfoFlags, _ image: CVImageBuffer?, _ time: CMTime, _ duration: CMTime
  ) {
    guard let context else { return }
    let collector = Unmanaged<VideoCollector>.fromOpaque(context).takeUnretainedValue()
    guard status == noErr, let image else {
      collector.fail(status)
      return
    }
    guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA else {
      collector.fail(-1)
      return
    }
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    let width = CVPixelBufferGetWidth(image)
    let height = CVPixelBufferGetHeight(image)
    guard (1...4096).contains(width), (1...4096).contains(height),
      let source = CVPixelBufferGetBaseAddress(image)
    else {
      collector.fail(-1)
      return
    }
    let stride = CVPixelBufferGetBytesPerRow(image)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { destination in
      for row in 0..<height {
        destination.baseAddress!.advanced(by: row * width * 4).copyMemory(
          from: source.advanced(by: row * stride), byteCount: width * 4)
      }
    }
    let timestamp = CMTimeConvertScale(time, timescale: 90000, method: .default).value
    collector.state.withLock {
      $0.frames.append(
        VideoFrame(width: width, height: height, bgra: bytes, timestamp90k: timestamp))
    }
  }

  @MainActor
  public final class H264Codec: H264Coding {
    private var encoder: VTCompressionSession?
    private var decoder: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps: [UInt8] = [], pps: [UInt8] = []
    private let encoded = VideoCollector(), decoded = VideoCollector()
    private let width: Int, height: Int, fps: Int

    public init(
      width: Int, height: Int, fps: Int = 15, bitrate: Int = 500_000,
      profile: H264Profile = .baseline
    ) throws {
      guard (2...4096).contains(width), (2...4096).contains(height), width % 2 == 0,
        height % 2 == 0,
        (1...120).contains(fps), (10_000...100_000_000).contains(bitrate)
      else { throw CodecError.invalidFrame }
      self.width = width
      self.height = height
      self.fps = fps
      let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
        codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
        compressedDataAllocator: nil, outputCallback: encodedFrame,
        refcon: Unmanaged.passUnretained(encoded).toOpaque(), compressionSessionOut: &encoder)
      guard status == noErr, let encoder else { throw CodecError.native(status) }
      do {
        for (key, value) in [
          (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef),
          (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse as CFTypeRef),
          (
            kVTCompressionPropertyKey_ProfileLevel,
            (profile == .high
              ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_H264_Baseline_AutoLevel)
              as CFTypeRef
          ),
          (kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber),
          (kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber),
          (kVTCompressionPropertyKey_MaxKeyFrameInterval, fps * 2 as CFNumber),
        ] {
          let result = VTSessionSetProperty(encoder, key: key, value: value)
          guard result == noErr else { throw CodecError.native(result) }
        }
        let result = VTCompressionSessionPrepareToEncodeFrames(encoder)
        guard result == noErr else { throw CodecError.native(result) }
      } catch {
        VTCompressionSessionInvalidate(encoder)
        self.encoder = nil
        throw error
      }
    }
    isolated deinit {
      if let encoder { VTCompressionSessionInvalidate(encoder) }
      if let decoder { VTDecompressionSessionInvalidate(decoder) }
    }
    public func encode(_ frame: VideoFrame, forceKeyframe: Bool = false) throws -> [VideoAccessUnit]
    {
      guard frame.width == width, frame.height == height, frame.bgra.count == width * height * 4,
        let encoder
      else { throw CodecError.invalidFrame }
      var pixel: CVPixelBuffer?
      var status = CVPixelBufferCreate(
        kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
        nil, &pixel)
      guard status == noErr, let pixel else { throw CodecError.native(status) }
      CVPixelBufferLockBaseAddress(pixel, [])
      guard let destination = CVPixelBufferGetBaseAddress(pixel) else {
        CVPixelBufferUnlockBaseAddress(pixel, [])
        throw CodecError.invalidFrame
      }
      let stride = CVPixelBufferGetBytesPerRow(pixel)
      frame.bgra.withUnsafeBytes { bytes in
        for row in 0..<height {
          destination.advanced(by: row * stride).copyMemory(
            from: bytes.baseAddress!.advanced(by: row * width * 4), byteCount: width * 4)
        }
      }
      CVPixelBufferUnlockBaseAddress(pixel, [])
      let properties =
        forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
      status = VTCompressionSessionEncodeFrame(
        encoder, imageBuffer: pixel,
        presentationTimeStamp: CMTime(value: frame.timestamp90k, timescale: 90000),
        duration: CMTime(value: Int64(90000 / fps), timescale: 90000), frameProperties: properties,
        sourceFrameRefcon: nil, infoFlagsOut: nil)
      guard status == noErr else { throw CodecError.native(status) }
      status = VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
      guard status == noErr else { throw CodecError.native(status) }
      return try encoded.takeUnits()
    }

    public func decode(_ unit: VideoAccessUnit) throws -> [VideoFrame] {
      guard !unit.annexB.isEmpty, unit.annexB.count <= 4 * 1024 * 1024 else {
        throw CodecError.invalidFrame
      }
      let nals = try splitAnnexB(unit.annexB)
      var newSPS = sps
      var newPPS = pps
      for nal in nals {
        switch nal[0] & 0x1f {
        case 7: newSPS = nal
        case 8: newPPS = nal
        default: break
        }
      }
      if format == nil || newSPS != sps || newPPS != pps {
        guard !newSPS.isEmpty, !newPPS.isEmpty else { throw CodecError.invalidFrame }
        if let decoder {
          VTDecompressionSessionInvalidate(decoder)
          self.decoder = nil
        }
        sps = newSPS
        pps = newPPS
        let status = sps.withUnsafeBufferPointer { spsBytes in
          pps.withUnsafeBufferPointer { ppsBytes in
            var pointers = [spsBytes.baseAddress!, ppsBytes.baseAddress!]
            var sizes = [spsBytes.count, ppsBytes.count]
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
              allocator: kCFAllocatorDefault,
              parameterSetCount: 2, parameterSetPointers: &pointers, parameterSetSizes: &sizes,
              nalUnitHeaderLength: 4, formatDescriptionOut: &format)
          }
        }
        guard status == noErr, let format else { throw CodecError.native(status) }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0, dimensions.width <= 4096,
          dimensions.height <= 4096
        else { throw CodecError.invalidFrame }
        var record = VTDecompressionOutputCallbackRecord(
          decompressionOutputCallback: decodedFrame,
          decompressionOutputRefCon: Unmanaged.passUnretained(decoded).toOpaque())
        let result = VTDecompressionSessionCreate(
          allocator: kCFAllocatorDefault, formatDescription: format,
          decoderSpecification: nil,
          imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
            as CFDictionary,
          outputCallback: &record, decompressionSessionOut: &decoder)
        guard result == noErr else { throw CodecError.native(result) }
      }
      guard let decoder, let format else { throw CodecError.unavailable }
      let mediaNALs = nals.filter {
        let type = $0[0] & 0x1f
        return type != 7 && type != 8
      }
      guard !mediaNALs.isEmpty else { return [] }
      var avcc: [UInt8] = []
      for nal in mediaNALs {
        let length = UInt32(nal.count)
        avcc += [
          UInt8(length >> 24), UInt8(truncatingIfNeeded: length >> 16),
          UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
        ]
        avcc += nal
      }
      var block: CMBlockBuffer?
      var status = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil,
        blockLength: avcc.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
        offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block)
      guard status == noErr, let block else { throw CodecError.native(status) }
      status = avcc.withUnsafeBytes {
        CMBlockBufferReplaceDataBytes(
          with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count)
      }
      guard status == noErr else { throw CodecError.native(status) }
      var timing = CMSampleTimingInfo(
        duration: .invalid,
        presentationTimeStamp: CMTime(value: unit.timestamp90k, timescale: 90000),
        decodeTimeStamp: .invalid)
      var size = avcc.count
      var sample: CMSampleBuffer?
      status = CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: block,
        formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
      guard status == noErr, let sample else { throw CodecError.native(status) }
      status = VTDecompressionSessionDecodeFrame(
        decoder, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil)
      guard status == noErr else { throw CodecError.native(status) }
      status = VTDecompressionSessionWaitForAsynchronousFrames(decoder)
      guard status == noErr else { throw CodecError.native(status) }
      return try decoded.takeFrames()
    }
  }

  private func splitAnnexB(_ bytes: [UInt8]) throws -> [[UInt8]] {
    var starts: [(Int, Int)] = []
    var i = 0
    while i + 2 < bytes.count {
      if bytes[i] == 0 && bytes[i + 1] == 0 {
        if i + 3 < bytes.count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
          starts.append((i, i + 4))
          i += 4
          continue
        }
        if bytes[i + 2] == 1 {
          starts.append((i, i + 3))
          i += 3
          continue
        }
      }
      i += 1
    }
    guard starts.first?.0 == 0, starts.count <= 2048 else { throw CodecError.invalidFrame }
    return try starts.enumerated().map { index, start in
      let end = index + 1 < starts.count ? starts[index + 1].0 : bytes.count
      guard start.1 < end else { throw CodecError.invalidFrame }
      return Array(bytes[start.1..<end])
    }
  }

  @MainActor
  public final class OpusCodec: OpusCoding {
    private let encoder: AVAudioConverter
    private let decoder: AVAudioConverter
    private let pcmFormat: AVAudioFormat
    private let opusFormat: AVAudioFormat
    private let channels: Int

    public init(channels: Int = 1, bitrate: Int = 32_000) throws {
      guard (1...2).contains(channels), (6_000...512_000).contains(bitrate),
        let pcm = AVAudioFormat(
          commonFormat: .pcmFormatInt16, sampleRate: 48_000,
          channels: AVAudioChannelCount(channels), interleaved: true)
      else { throw CodecError.invalidFrame }
      var description = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
        mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
      guard let opus = AVAudioFormat(streamDescription: &description),
        let encoder = AVAudioConverter(from: pcm, to: opus),
        let decoder = AVAudioConverter(from: opus, to: pcm)
      else { throw CodecError.unavailable }
      self.channels = channels
      pcmFormat = pcm
      opusFormat = opus
      self.encoder = encoder
      self.decoder = decoder
      encoder.bitRate = bitrate
    }

    public func encode(_ frame: AudioFrame) throws -> [UInt8] {
      guard frame.channels == channels, frame.pcm48k.count == 960 * channels,
        let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 960),
        let destination = pcm.int16ChannelData?[0]
      else { throw CodecError.invalidFrame }
      pcm.frameLength = 960
      frame.pcm48k.withUnsafeBufferPointer { source in
        destination.update(from: source.baseAddress!, count: source.count)
      }
      let compressed = AVAudioCompressedBuffer(
        format: opusFormat, packetCapacity: 1, maximumPacketSize: 1276)
      var supplied = false
      var error: NSError?
      let status = encoder.convert(to: compressed, error: &error) { _, state in
        guard !supplied else {
          state.pointee = .noDataNow
          return nil
        }
        supplied = true
        state.pointee = .haveData
        return pcm
      }
      if let error { throw CodecError.native(Int32(truncatingIfNeeded: error.code)) }
      guard status != .error else { throw CodecError.unavailable }
      guard compressed.packetCount > 0 else { return [] }
      return Array(
        UnsafeRawBufferPointer(start: compressed.data, count: Int(compressed.byteLength)))
    }

    public func decode(_ packet: [UInt8]) throws -> AudioFrame {
      guard !packet.isEmpty, packet.count <= 1276,
        let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 5760)
      else { throw CodecError.invalidFrame }
      let packetSampleCount = try opusPacketSampleCount(packet)
      let compressed = AVAudioCompressedBuffer(
        format: opusFormat, packetCapacity: 1, maximumPacketSize: 1276)
      packet.withUnsafeBytes { bytes in
        compressed.data.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
      }
      compressed.byteLength = UInt32(packet.count)
      compressed.packetCount = 1
      compressed.packetDescriptions?[0] = AudioStreamPacketDescription(
        mStartOffset: 0,
        mVariableFramesInPacket: UInt32(packetSampleCount), mDataByteSize: UInt32(packet.count))
      var supplied = false
      var error: NSError?
      let status = decoder.convert(to: pcm, error: &error) { _, state in
        guard !supplied else {
          state.pointee = .noDataNow
          return nil
        }
        supplied = true
        state.pointee = .haveData
        return compressed
      }
      if let error { throw CodecError.native(Int32(truncatingIfNeeded: error.code)) }
      guard status != .error, let source = pcm.int16ChannelData?[0] else {
        throw CodecError.unavailable
      }
      return AudioFrame(
        channels: channels,
        pcm48k: Array(UnsafeBufferPointer(start: source, count: Int(pcm.frameLength) * channels)))
    }
  }
#endif
