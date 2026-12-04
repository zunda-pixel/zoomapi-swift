import Foundation
import NativeMediaCodecs
import Observation
import ZoomAPI
import ZoomMediaTransport
import ZoomWebSocket

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Zoom media signaling and portable ICE/DTLS/SRTP with owned BGRA/PCM frames.
@MainActor
@Observable
public final class MediaSession {
  public enum State: Sendable { case idle, negotiating, connected, failed, closed }
  public private(set) var state: State = .idle
  public private(set) var failure: MediaError?
  public private(set) var videoSubscriptions: Set<Int64> = []
  public private(set) var remoteVideoFramesByParticipant: [Int64: VideoFrame] = [:]
  public private(set) var localVideoFrame: VideoFrame?
  public private(set) var isVideoPublished = false
  public private(set) var isMicrophoneEnabled = false
  private let configuration: ZoomAPI.WebRTCMediaConfiguration
  private var meeting: MeetingSession?
  private var transport: SecureMediaTransport?
  private var negotiation: MediaNegotiation?
  private var socket: PortableWebSocket?
  private var reader: Task<Void, Never>?
  private var mediaReader: Task<Void, Never>?
  private var controlReader: Task<Void, Never>?
  private var monitor: Task<Void, Never>?
  private var diagnosticPhase = "waitingAnswer"
  private var answerReceived = false
  private var remoteDescription: MediaSessionDescription?
  private var bindings: [String: MediaStreamRequest.Stream] = [:]
  private var lastRequestIndex: Int64 = -1
  private var statusIndex: Int64 = 0
  private var lastStreamStatus: [String: JSONValue]?
  private var nextMID = 7
  private var videoEncoder: H264Codec?
  private var encoderWidth = 0
  private var encoderHeight = 0
  private var videoDecoders: [UInt32: H264Codec] = [:]
  private var videoReceivers: [UInt32: VideoDepacketizer] = [:]
  private var audioEncoder: OpusCodec?
  private var audioDecoders: [UInt32: OpusCodec] = [:]
  private var audioJitter: [UInt32: RTPJitterBuffer<AuthenticatedRTP>] = [:]
  private var videoSender: VideoPacketizer?
  private var audioSender: AudioPacketizer?
  private var videoPublicationGeneration = UUID()
  private var audioPublicationGeneration = UUID()
  private var forceKeyframe = true
  private var lastVideoReceived: [UInt32: ContinuousClock.Instant] = [:]
  private var lastKeyframeRequest: [UInt32: ContinuousClock.Instant] = [:]
  private var counters = Statistics()
  private var incomingAudioContinuation: AsyncStream<AudioFrame>.Continuation?
  public let incomingAudio: AsyncStream<AudioFrame>
  public let incomingVideo: AsyncStream<ParticipantVideoFrame>
  private let incomingVideoContinuation: AsyncStream<ParticipantVideoFrame>.Continuation
  #if canImport(AVFoundation)
    private var camera: CameraCapture?
    private var cameraTask: Task<Void, Never>?
    private var microphone: MicrophoneCapture?
    private var microphoneTask: Task<Void, Never>?
    private var playback: AudioPlayback?
  #endif

  public convenience init(meeting: MeetingSession) async throws {
    try self.init(configuration: await meeting.webRTCMediaConfiguration())
    self.meeting = meeting
  }

  public init(configuration: ZoomAPI.WebRTCMediaConfiguration) throws {
    guard configuration.endpoint.scheme == "wss", let host = configuration.endpoint.host,
      host == "zoom.us" || host.hasSuffix(".zoom.us")
    else { throw MediaError.invalidConfiguration }
    self.configuration = configuration
    let pair = AsyncStream<AudioFrame>.makeStream(bufferingPolicy: .bufferingNewest(100))
    incomingAudio = pair.stream
    incomingAudioContinuation = pair.continuation
    let video = AsyncStream<ParticipantVideoFrame>.makeStream(
      bufferingPolicy: .bufferingNewest(128))
    incomingVideo = video.stream
    incomingVideoContinuation = video.continuation
  }

  isolated deinit {
    #if canImport(AVFoundation)
      cameraTask?.cancel()
      microphoneTask?.cancel()
      microphone?.stop()
    #endif
    reader?.cancel()
    mediaReader?.cancel()
    controlReader?.cancel()
    monitor?.cancel()
    socket?.close(code: 1001)
    incomingAudioContinuation?.finish()
    incomingVideoContinuation.finish()
    if let transport { Task { try? await transport.close() } }
  }

  public func connect(timeout: Duration = .seconds(30)) async throws {
    guard state == .idle else { throw MediaError.invalidConfiguration }
    state = .negotiating
    do {
      let wire = try await SecureMediaTransport()
      transport = wire
      let offer = try MediaNegotiation(transport: wire, advertisedHost: LocalIPAddress.ipv4())
      negotiation = offer
      videoSender = try VideoPacketizer(payloadType: 96, ssrc: offer.videoSSRC)
      audioSender = try AudioPacketizer(payloadType: 111, ssrc: offer.audioSSRC)
      try await meeting?.setAudioSources(
        normal: Int64(offer.audioSSRC), share: Int64(offer.shareAudioSSRC))
      let socket = PortableWebSocket(endpoint: configuration.endpoint, origin: "https://zoom.us")
      self.socket = socket
      reader = Task { [weak self] in
        do {
          while !Task.isCancelled {
            let message = try await socket.receive()
            guard let self else { return }
            try await receive(message)
          }
        } catch { if !Task.isCancelled { self?.fail(error) } }
      }
      try await send(type: 4, extra: ["sdp": .string("")])
      try await send(
        type: 1,
        extra: [
          "sdp": .string(offer.sdp), "sdpEncoding": .integer(0),
          "featureToggles": .array([
            .object(["key": .string("webrtc_dynamic_egress_media_streams"), "value": .bool(true)])
          ]),
        ])
      let deadline = ContinuousClock.now.advanced(by: timeout)
      while state != .connected {
        try Task.checkCancellation()
        guard state == .negotiating else { throw failure ?? MediaError.negotiationFailed }
        guard ContinuousClock.now < deadline else { throw MediaError.timedOut }
        try await Task.sleep(for: .milliseconds(20))
      }
      try await meeting?.setAudioJoined(true, muted: true)
      mediaReader = Task { [weak self] in
        for await packet in wire.incomingRTP {
          guard let self else { return }
          do { try receiveRTP(packet) } catch {
            if packet.payloadType == 96 { requestKeyFrame(for: packet.ssrc) }
          }
        }
      }
      controlReader = Task { [weak self] in
        for await packet in wire.incomingRTCP { self?.receiveRTCP(packet) }
      }
      #if canImport(AVFoundation)
        playback = try? AudioPlayback()
      #endif
      monitor = Task { [weak self] in
        do {
          while !Task.isCancelled {
            try await Task.sleep(for: .seconds(1))
            guard let self else { return }
            guard wire.isConnected else {
              fail(MediaError.disconnected)
              return
            }
            if let meeting {
              guard await meeting.state == .joined, await meeting.admission == .admitted else {
                close()
                return
              }
            }
            sendFeedback()
          }
        } catch {}
      }
    } catch {
      fail(error)
      throw error
    }
  }

  private func receive(_ message: PortableWebSocket.Message) async throws {
    switch message {
    case .data(let bytes):
      if bytes.count >= 4, bytes.prefix(4).allSatisfy({ $0 == 0 }) {
        try await socket?.send(.data(bytes))
      }
    case .string(let text):
      let fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8))
      guard [.integer(32769), .integer(32770)].contains(fields["evt"]),
        case .object(let body) = fields["body"]
      else { return }
      if ProcessInfo.processInfo.environment["ZOOM_MEDIA_TRACE"] == "1" {
        let numbers = body.compactMapValues { $0.streamInteger }
        print("Media response keys=\(body.keys.sorted()) numbers=\(numbers)")
      }
      switch body["type"] {
      case .integer(2):
        guard body["msgID"] == .integer(1) else { return }
        if answerReceived {
          try await send(type: 3)
          return
        }
        guard case .string(let encoded) = body["sdp"], let transport else {
          throw MediaError.negotiationFailed
        }
        let answer = try SDPCompression.decode(
          encoded, encoding: body["sdpEncoding"]?.streamInteger ?? 0)
        if ProcessInfo.processInfo.environment["ZOOM_MEDIA_TRACE"] == "1" {
          let lines = answer.utf8.split(whereSeparator: { $0 == 13 || $0 == 10 }).map {
            String(decoding: $0, as: UTF8.self)
          }
          let caps = Set(
            lines.filter {
              $0.hasPrefix("m=") || $0.hasPrefix("a=rtpmap:") || $0.hasPrefix("a=setup:")
            })
          let names = ["a=ice-ufrag:", "a=ice-pwd:", "a=fingerprint:"]
          let lengths = names.map { prefix in
            lines.filter { $0.hasPrefix(prefix) }.map { $0.count - prefix.count }
          }
          print(
            "Media answer capabilities=\(caps.sorted()) securityLengths=\(lengths) securityVariants=\(names.map { prefix in Set(lines.filter { $0.hasPrefix(prefix) }).count }) groups=\(lines.filter { $0.hasPrefix("a=group:BUNDLE") }) candidates=\(lines.filter { $0.hasPrefix("a=candidate:") }.count)"
          )
        }
        diagnosticPhase = "parsePeer"
        let remote = try MediaNegotiation.remotePeer(from: answer)
        diagnosticPhase = "parseDescription"
        remoteDescription = try MediaSessionDescription(answer)
        answerReceived = true
        try await send(type: 3)
        diagnosticPhase = "iceAndDTLS"
        try await transport.connect(to: remote, payloadTypes: [96, 97, 111, 63])
        try Task.checkCancellation()
        guard state == .negotiating else { throw CancellationError() }
        state = .connected
      case .integer(7): try await handleStreamRequest(MediaStreamRequest(body))
      case .integer(4): if body["msgID"] == .integer(1) { throw MediaError.serverEnded }
      default: break
      }
    @unknown default: throw MediaError.negotiationFailed
    }
  }

  private func send(type: Int64, extra: [String: JSONValue] = [:]) async throws {
    var body: [String: JSONValue] = [
      "type": .integer(type), "confID": .string(configuration.connectionID),
      "sessionID": .integer(2), "peerID": .integer(0), "msgID": .integer(1),
    ]
    body.merge(extra) { _, new in new }
    try await sendBody(body)
  }
  private func sendBody(_ body: [String: JSONValue]) async throws {
    guard let socket else { throw MediaError.disconnected }
    let bytes = try JSONEncoder().encode(["evt": .integer(32769), "body": JSONValue.object(body)])
    try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
  }

  private func handleStreamRequest(_ request: MediaStreamRequest) async throws {
    guard request.index > lastRequestIndex else {
      if request.index == lastRequestIndex, let lastStreamStatus {
        try await sendBody(lastStreamStatus)
      }
      return
    }
    guard let answer = remoteDescription else { throw MediaError.negotiationFailed }
    var created: [[String: JSONValue]] = []
    for source in request.create {
      let kind = source.kind == .mainVideo ? "video" : "audio"
      guard
        let template = answer.sections.first(where: { $0.kind == kind && $0.sends && !$0.rejected })
      else { throw MediaError.negotiationFailed }
      let mid = String(nextMID)
      nextMID += 1
      let (_, fields) = try template.assigning(mid: mid, fields: source.fields)
      created.append(fields)
    }
    if !created.isEmpty || !request.delete.isEmpty {
      var status: [String: JSONValue] = [
        "type": .integer(8), "confID": .string(configuration.connectionID),
        "last_stream_request_msg_index": .integer(request.index),
        "stream_status_msg_index": .integer(statusIndex),
      ]
      if !created.isEmpty { status["created"] = .array(created.map(JSONValue.object)) }
      if !request.delete.isEmpty {
        status["deleted"] = .array(request.delete.map(JSONValue.string))
      }
      try await sendBody(status)
      lastStreamStatus = status
      statusIndex += 1
    } else {
      lastStreamStatus = nil
    }
    for mid in request.delete { bindings.removeValue(forKey: mid) }
    for fields in created {
      try bind(MediaStreamRequest.Stream(.object(fields), requiresMid: true))
    }
    for stream in request.associate { try bind(stream) }
    lastRequestIndex = request.index
    let activeIDs = Set(bindings.values.filter { $0.kind == .mainVideo }.compactMap(\.userID))
    remoteVideoFramesByParticipant = remoteVideoFramesByParticipant.filter {
      activeIDs.contains($0.key)
    }
    sendFeedback()
  }
  private func bind(_ stream: MediaStreamRequest.Stream) throws {
    guard let mid = stream.mid else { return }
    let bound = try stream.merging(
      previous: bindings[mid], section: remoteDescription?.sections.first { $0.mid == mid })
    if let userID = bound.userID {
      bindings = bindings.filter {
        $0.key == mid || $0.value.kind != bound.kind || $0.value.userID != userID
      }
    }
    bindings[mid] = bound
  }

  public func setVideoSubscriptions(_ userIDs: Set<Int64>) async throws {
    guard state == .connected, let meeting else { throw MediaError.disconnected }
    guard userIDs.count <= 128, userIDs.allSatisfy({ $0 > 0 }),
      !userIDs.contains(try await meeting.ownUserID())
    else { throw MediaError.invalidConfiguration }
    for id in videoSubscriptions.subtracting(userIDs) {
      try await meeting.unsubscribeVideo(userID: id)
    }
    if !userIDs.isEmpty, userIDs != videoSubscriptions {
      try await meeting.subscribeVideos(userIDs: userIDs.sorted())
    }
    videoSubscriptions = userIDs
    remoteVideoFramesByParticipant = remoteVideoFramesByParticipant.filter {
      userIDs.contains($0.key)
    }
  }

  public func sendVideoFrame(_ frame: VideoFrame) throws {
    guard state == .connected, let transport, isVideoPublished else {
      throw MediaError.disconnected
    }
    guard frame.timestamp90k >= 0,
      UInt64(frame.timestamp90k) / 90000 < UInt64.max / 1_000_000_000
    else { throw MediaError.invalidConfiguration }
    if videoEncoder == nil || encoderWidth != frame.width || encoderHeight != frame.height {
      videoEncoder = try H264Codec(width: frame.width, height: frame.height, profile: .high)
      encoderWidth = frame.width
      encoderHeight = frame.height
      forceKeyframe = true
    }
    for unit in try videoEncoder!.encode(frame, forceKeyframe: forceKeyframe) {
      let ticks = UInt64(unit.timestamp90k)
      let nanoseconds = ticks / 90000 * 1_000_000_000 + ticks % 90000 * 1_000_000_000 / 90000
      try videoSender?.send(
        annexB: unit.annexB, captureTimeNanoseconds: nanoseconds, through: transport)
      counters.videoBytesSent += UInt64(unit.annexB.count)
      counters.videoFramesEncoded += 1
    }
    forceKeyframe = false
    localVideoFrame = frame
  }

  public func pauseVideoSending() {
    videoPublicationGeneration = UUID()
    isVideoPublished = false
  }
  public func pauseAudioSending() {
    audioPublicationGeneration = UUID()
    isMicrophoneEnabled = false
  }

  public func sendAudioFrame(_ frame: AudioFrame) throws {
    guard state == .connected, let transport, isMicrophoneEnabled else {
      throw MediaError.disconnected
    }
    if audioEncoder == nil { audioEncoder = try OpusCodec(channels: frame.channels) }
    let packet = try audioEncoder!.encode(frame)
    try audioSender?.send(opus: packet, sampleCount: 960, through: transport)
    counters.audioBytesSent += UInt64(packet.count)
  }

  private func receiveRTP(_ packet: AuthenticatedRTP) throws {
    if packet.payloadType == 97 {
      guard
        let stream = bindings.values.first(where: { source in
          guard case .object(let values) = source.fields["ssrcs"] else { return false }
          return values["rtx"]?.streamInteger == Int64(packet.ssrc)
        }), case .object(let values) = stream.fields["ssrcs"],
        let primary = values["rtp"]?.streamInteger
      else { return }
      try receiveRTP(packet.unwrappingRTX(payloadType: 96, ssrc: UInt32(clamping: primary)))
      return
    }
    if packet.payloadType == 96 {
      counters.videoBytesReceived += UInt64(packet.payload.count)
      guard
        let source = bindings.values.first(where: { stream in
          guard case .object(let ssrcs) = stream.fields["ssrcs"] else { return false }
          return ssrcs["rtp"]?.streamInteger == Int64(packet.ssrc)
        }), let id = source.userID, videoSubscriptions.contains(id)
      else { return }
      if videoReceivers[packet.ssrc] == nil {
        videoReceivers[packet.ssrc] = try VideoDepacketizer(payloadType: 96, ssrc: packet.ssrc)
      }
      if videoDecoders[packet.ssrc] == nil {
        videoDecoders[packet.ssrc] = try H264Codec(width: 640, height: 360)
      }
      for unit in try videoReceivers[packet.ssrc]!.receive(
        packet, arrivalTimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
      {
        for frame in try videoDecoders[packet.ssrc]!.decode(
          VideoAccessUnit(annexB: unit.bytes, timestamp90k: Int64(unit.timestamp)))
        {
          lastVideoReceived[packet.ssrc] = .now
          remoteVideoFramesByParticipant[id] = frame
          incomingVideoContinuation.yield(ParticipantVideoFrame(participantID: id, frame: frame))
          counters.videoFramesDecoded += 1
          counters.videoFramesReceivedByParticipant[id, default: 0] += 1
        }
      }
    } else if packet.payloadType == 111 || packet.payloadType == 63 {
      counters.audioBytesReceived += UInt64(packet.payload.count)
      guard audioJitter[packet.ssrc] != nil || audioJitter.count < 128 else { return }
      let ready = audioJitter[packet.ssrc, default: RTPJitterBuffer()].push(
        sequence: packet.sequenceNumber, value: packet, now: DispatchTime.now().uptimeNanoseconds)
      for packet in ready {
        if audioDecoders[packet.ssrc] == nil { audioDecoders[packet.ssrc] = try OpusCodec() }
        let opus =
          try packet.payloadType == 63 ? RTPRedundancy.primary(packet.payload) : packet.payload
        let frame = try audioDecoders[packet.ssrc]!.decode(opus)
        counters.audioSamplesReceived += UInt64(frame.pcm48k.count / frame.channels)
        incomingAudioContinuation?.yield(frame)
        #if canImport(AVFoundation)
          try playback?.play(frame, source: packet.ssrc)
        #endif
      }
    }
  }

  private func receiveRTCP(_ bytes: [UInt8]) {
    var offset = 0
    while offset + 4 <= bytes.count {
      let words = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
      let length = (words + 1) * 4
      guard length >= 4, length <= bytes.count - offset else { return }
      if length >= 12, bytes[offset + 1] == 206, bytes[offset] & 31 == 1 { forceKeyframe = true }
      offset += length
    }
  }
  private func requestKeyFrame(for ssrc: UInt32) {
    guard let transport, let negotiation else { return }
    if let last = lastKeyframeRequest[ssrc], last.duration(to: .now) < .seconds(1) { return }
    lastKeyframeRequest[ssrc] = .now
    try? transport.sendRTCP(
      [0x81, 206, 0, 2] + Self.bytes(negotiation.videoSSRC) + Self.bytes(ssrc))
  }
  private func sendFeedback() {
    guard let transport, let negotiation else { return }
    for source in bindings.values where source.kind == .mainVideo {
      guard case .object(let ssrcs) = source.fields["ssrcs"],
        let ssrc = ssrcs["rtp"]?.streamInteger, let id = source.userID
      else { continue }
      let sourceSSRC = UInt32(clamping: ssrc)
      if remoteVideoFramesByParticipant[id] == nil
        || lastVideoReceived[sourceSSRC].map({ $0.duration(to: .now) > .seconds(2) }) == true
      {
        requestKeyFrame(for: sourceSSRC)
      }
    }
    if isVideoPublished, let report = videoSender?.senderReport() {
      try? transport.sendRTCP(report)
    }
    if isMicrophoneEnabled, let report = audioSender?.senderReport() {
      try? transport.sendRTCP(report)
    }
    try? transport.sendRTCP([0x80, 201, 0, 1] + Self.bytes(negotiation.videoSSRC))
  }
  private static func bytes(_ value: UInt32) -> [UInt8] {
    [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
  }

  public func setVideoPublished(_ enabled: Bool) async throws {
    let token = UUID()
    videoPublicationGeneration = token
    if !enabled { isVideoPublished = false }
    guard state == .connected else {
      if !enabled { return }
      throw MediaError.disconnected
    }
    try await meeting?.setVideoMuted(!enabled)
    try Task.checkCancellation()
    guard state == .connected, videoPublicationGeneration == token else {
      throw CancellationError()
    }
    isVideoPublished = enabled
    if enabled { forceKeyframe = true }
  }

  public func startCamera() async throws {
    #if canImport(AVFoundation)
      guard state == .connected else { throw MediaError.disconnected }
      if camera != nil {
        try await setVideoPublished(true)
        return
      }
      let capture = CameraCapture()
      camera = capture
      do {
        try await capture.start()
        try await setVideoPublished(true)
        cameraTask = Task { [weak self] in
          for await frame in capture.frames {
            guard let self else { return }
            guard isVideoPublished else { continue }
            do { try sendVideoFrame(frame) } catch {
              if !Task.isCancelled { fail(error) }
              return
            }
          }
        }
      } catch {
        await capture.stop()
        camera = nil
        throw error
      }
    #else
      throw MediaError.cameraUnavailable
    #endif
  }
  public func stopCamera() async throws {
    isVideoPublished = false
    #if canImport(AVFoundation)
      cameraTask?.cancel()
      cameraTask = nil
      await camera?.stop()
      camera = nil
    #endif
    localVideoFrame = nil
    try await setVideoPublished(false)
  }
  /// Publishes caller-supplied PCM without opening a microphone device.
  public func setAudioPublished(_ enabled: Bool) async throws {
    let token = UUID()
    audioPublicationGeneration = token
    if !enabled { isMicrophoneEnabled = false }
    guard state == .connected else {
      if !enabled { return }
      throw MediaError.disconnected
    }
    try await meeting?.setAudioMuted(!enabled)
    try Task.checkCancellation()
    guard state == .connected, audioPublicationGeneration == token else {
      throw CancellationError()
    }
    isMicrophoneEnabled = enabled
  }

  public func setMicrophoneEnabled(_ enabled: Bool) async throws {
    guard state == .connected else { throw MediaError.disconnected }
    if !enabled {
      isMicrophoneEnabled = false
      #if canImport(AVFoundation)
        microphoneTask?.cancel()
        microphoneTask = nil
        microphone?.stop()
        microphone = nil
      #endif
      try await setAudioPublished(false)
      return
    }
    #if canImport(AVFoundation)
      if microphone != nil { return }
      let capture = MicrophoneCapture()
      microphone = capture
      do {
        try await capture.start()
        try await setAudioPublished(true)
        microphoneTask = Task { [weak self] in
          for await frame in capture.frames {
            guard let self else { return }
            guard isMicrophoneEnabled else { continue }
            do { try sendAudioFrame(frame) } catch {
              if !Task.isCancelled { fail(error) }
              return
            }
          }
        }
      } catch {
        capture.stop()
        microphone = nil
        isMicrophoneEnabled = false
        throw error
      }
    #else
      try await setAudioPublished(true)
    #endif
  }

  public struct Statistics: Sendable {
    public var cameraFramesCaptured = 0
    public var cameraNonBlackSamples = 0
    public var cameraCaptureRunning = false
    public var cameraCaptureInterrupted = false
    public var videoBytesSent: UInt64 = 0
    public var videoBytesReceived: UInt64 = 0
    public var videoFramesEncoded: UInt64 = 0
    public var videoFramesDecoded: UInt64 = 0
    public var audioBytesSent: UInt64 = 0
    public var audioBytesReceived: UInt64 = 0
    public var audioSamplesReceived: UInt64 = 0
    public var audioSamplesPlayed: UInt64 = 0
    public var videoFramesReceivedByParticipant: [Int64: UInt64] = [:]
  }
  public func statistics() async -> Statistics {
    var snapshot = counters
    #if canImport(AVFoundation)
      snapshot.audioSamplesPlayed = playback?.playedSampleCount ?? 0
      snapshot.cameraFramesCaptured = camera?.frameCount ?? 0
      snapshot.cameraNonBlackSamples = camera?.nonBlackSampleCount ?? 0
      snapshot.cameraCaptureRunning = camera?.isRunning ?? false
      snapshot.cameraCaptureInterrupted = camera?.isInterrupted ?? false
    #endif
    return snapshot
  }

  private func fail(_ error: any Error) {
    if ProcessInfo.processInfo.environment["ZOOM_MEDIA_TRACE"] == "1" {
      let kind = String(describing: error).prefix { $0.isLetter || $0 == "." }
      if String(reflecting: type(of: error)) == "WebRTC.WebRTCError" {
        let detail = String(describing: error).replacingOccurrences(
          of: #"([0-9A-Fa-f]{2}:){15,}[0-9A-Fa-f]{2}"#, with: "[fingerprint]",
          options: .regularExpression)
        print("DTLS diagnostic: \(detail.prefix(600))")
      }
      print(
        "Media failed phase=\(diagnosticPhase) type=\(String(reflecting: type(of: error))) kind=\(kind) code=\((error as NSError).code)"
      )
    }
    failure = error as? MediaError ?? .negotiationFailed
    close()
    state = .failed
  }
  public func close() {
    state = .closed
    reader?.cancel()
    reader = nil
    mediaReader?.cancel()
    mediaReader = nil
    controlReader?.cancel()
    controlReader = nil
    monitor?.cancel()
    monitor = nil
    #if canImport(AVFoundation)
      cameraTask?.cancel()
      cameraTask = nil
      if let camera { Task { await camera.stop() } }
      camera = nil
      microphoneTask?.cancel()
      microphoneTask = nil
      microphone?.stop()
      microphone = nil
      playback?.stop()
      playback = nil
    #endif
    socket?.close(code: 1001)
    socket = nil
    if let transport { Task { try? await transport.close() } }
    transport = nil
    isVideoPublished = false
    isMicrophoneEnabled = false
    localVideoFrame = nil
    remoteVideoFramesByParticipant = [:]
    incomingAudioContinuation?.finish()
    incomingVideoContinuation.finish()
    videoDecoders = [:]
    audioDecoders = [:]
    videoReceivers = [:]
  }
}
