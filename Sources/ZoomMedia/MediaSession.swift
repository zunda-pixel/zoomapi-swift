#if canImport(WebRTC)
  import Foundation
  import AVFoundation
  @preconcurrency import WebRTC
  import ZoomAPI

  /// Experimental Zoom WebRTC transport. Capture starts only through explicit calls.
  @MainActor
  public final class MediaSession: NSObject {
    public enum State: Sendable { case idle, negotiating, connected, failed, closed }
    public private(set) var state: State = .idle
    public private(set) var remoteVideoTracks: [RTCVideoTrack] = []
    public private(set) var remoteVideoTracksByParticipant: [Int64: RTCVideoTrack] = [:]
    public private(set) var videoSubscriptions: Set<Int64> = []
    private var videoCounters: [Int64: (track: RTCVideoTrack, counter: VideoFrameCounter)] = [:]
    private var streamBindings: [String: MediaStreamRequest.Stream] = [:]
    private var remoteDescription: MediaSessionDescription?
    private var lastStreamRequestIndex: Int64 = -1
    private var streamStatusIndex: Int64 = 0
    private var lastStreamStatus: [String: JSONValue]?
    public private(set) var remoteAudioTracks: [RTCAudioTrack] = []
    public let localVideoTrack: RTCVideoTrack
    public private(set) var localAudioTrack: RTCAudioTrack?
    private var audioSender: RTCRtpSender?
    private let factory: RTCPeerConnectionFactory
    private let videoSource: RTCVideoSource
    private var peer: RTCPeerConnection!
    private let configuration: WebRTCMediaConfiguration
    private var socket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var reader: Task<Void, Never>?
    private var camera: RTCCameraVideoCapturer?
    private var captureRelay: CameraCaptureRelay?
    private var cameraStarting = false
    private var cameraGeneration = UUID()
    private var microphoneGeneration = UUID()
    private var videoPublicationGeneration = UUID()
    private var meetingMonitor: Task<Void, Never>?
    public private(set) var failure: MediaError?
    private var answerReceived = false
    private var meeting: MeetingSession?
    private var frameCapturer: RTCVideoCapturer!

    public convenience init(meeting: MeetingSession) async throws {
      try self.init(configuration: await meeting.webRTCMediaConfiguration())
      self.meeting = meeting
    }

    public init(configuration: WebRTCMediaConfiguration) throws {
      guard configuration.endpoint.scheme == "wss",
        let host = configuration.endpoint.host,
        host == "zoom.us" || host.hasSuffix(".zoom.us")
      else { throw MediaError.invalidConfiguration }
      self.configuration = configuration
      factory = RTCPeerConnectionFactory(
        encoderFactory: RTCDefaultVideoEncoderFactory(),
        decoderFactory: RTCDefaultVideoDecoderFactory())
      videoSource = factory.videoSource()
      localVideoTrack = factory.videoTrack(with: videoSource, trackId: "camera")
      localVideoTrack.isEnabled = false
      super.init()
      frameCapturer = RTCVideoCapturer(delegate: videoSource)
      let settings = RTCConfiguration()
      settings.sdpSemantics = .unifiedPlan
      settings.bundlePolicy = .maxBundle
      guard
        let peer = factory.peerConnection(
          with: settings,
          constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
          delegate: self)
      else { throw MediaError.unavailable }
      self.peer = peer
      // Match WMSC's main/share audio senders and initial receiver slots.
      let audioOptions = RTCRtpTransceiverInit()
      audioOptions.direction = .sendOnly
      audioOptions.streamIds = ["swift-media"]
      audioSender = peer.addTransceiver(of: .audio, init: audioOptions)?.sender
      add(.audio, direction: .sendOnly)
      for _ in 0..<3 { add(.audio, direction: .recvOnly) }
      add(localVideoTrack, direction: .sendOnly)
      add(.video, direction: .recvOnly)
    }

    isolated deinit {
      reader?.cancel()
      meetingMonitor?.cancel()
      camera?.stopCapture(completionHandler: nil)
      socket?.cancel(with: .goingAway, reason: nil)
      urlSession?.invalidateAndCancel()
      for sink in videoCounters.values { sink.track.remove(sink.counter) }
      peer?.close()
    }

    private func add(_ track: RTCMediaStreamTrack, direction: RTCRtpTransceiverDirection) {
      let options = RTCRtpTransceiverInit()
      options.direction = direction
      options.streamIds = ["swift-media"]
      peer.addTransceiver(with: track, init: options)
    }

    private func add(_ type: RTCRtpMediaType, direction: RTCRtpTransceiverDirection) {
      let options = RTCRtpTransceiverInit()
      options.direction = direction
      peer.addTransceiver(of: type, init: options)
    }

    /// Waits for ICE/DTLS connection; a WebSocket upgrade alone is insufficient.
    public func connect(timeout: Duration = .seconds(30)) async throws {
      guard state == .idle else { throw MediaError.invalidConfiguration }
      state = .negotiating
      let timeoutTask = Task { [weak self] in
        do {
          try await Task.sleep(for: timeout)
          guard let self, state == .negotiating else { return }
          failure = .timedOut
          fail()
        } catch {}
      }
      defer { timeoutTask.cancel() }
      let transportConfiguration = URLSessionConfiguration.ephemeral
      let session = URLSession(configuration: transportConfiguration)
      urlSession = session
      var request = URLRequest(url: configuration.endpoint)
      request.setValue("https://zoom.us", forHTTPHeaderField: "Origin")
      let socket = session.webSocketTask(with: request)
      self.socket = socket
      socket.resume()
      reader = Task { [weak self] in
        do {
          while !Task.isCancelled {
            let message = try await socket.receive()
            guard let self else { return }
            try await self.receive(message)
          }
        } catch {
          self?.failure = error as? MediaError ?? .disconnected
          self?.fail()
        }
      }
      do {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        trace("initial offer")
        let offer = try await offer()
        try await setDescription(offer, local: true)
        // This protocol sends a complete offer rather than trickle ICE messages.
        while peer.iceGatheringState != .complete {
          try check(deadline)
          try await Task.sleep(for: .milliseconds(20))
        }
        trace("ICE gathered")
        guard let sdp = peer.localDescription?.sdp else { throw MediaError.negotiationFailed }
        let audioSSRCs = sdp.components(separatedBy: "m=").filter {
          $0.hasPrefix("audio ") && $0.contains("a=sendonly")
        }.compactMap { section -> Int64? in
          guard
            let line = section.components(separatedBy: "\r\n").first(where: {
              $0.hasPrefix("a=ssrc:")
            })
          else { return nil }
          return Int64(line.dropFirst(7).prefix(while: { $0.isNumber }))
        }
        if audioSSRCs.count == 2 {
          try await meeting?.setAudioSources(normal: audioSSRCs[0], share: audioSSRCs[1])
        }
        try await send(type: 4, extra: ["sdp": .string("")])
        try await send(
          type: 1,
          extra: [
            "sdp": .string(sdp), "sdpEncoding": .integer(0),
            "featureToggles": .array([
              .object([
                "key": .string("webrtc_dynamic_egress_media_streams"), "value": .bool(true),
              ])
            ]),
          ])
        while state != .connected {
          try check(deadline)
          try await Task.sleep(for: .milliseconds(20))
        }
        try await meeting?.setAudioJoined(true, muted: true)
        if let meeting {
          meetingMonitor = Task { [weak self] in
            do {
              while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                let sessionState = await meeting.state
                let admission = await meeting.admission
                if sessionState != .joined || admission != .admitted {
                  self?.close()
                  return
                }
              }
            } catch {}
          }
        }
      } catch {
        close()
        state = .failed
        throw error
      }
    }

    private func check(_ deadline: ContinuousClock.Instant) throws {
      try Task.checkCancellation()
      guard state == .negotiating || state == .connected else {
        throw failure ?? MediaError.disconnected
      }
      guard ContinuousClock.now < deadline else { throw MediaError.timedOut }
    }

    private func offer() async throws -> RTCSessionDescription {
      try await withCheckedThrowingContinuation { continuation in
        peer.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) {
          sdp, error in
          if let error {
            continuation.resume(throwing: error)
          } else if let sdp {
            continuation.resume(returning: sdp)
          } else {
            continuation.resume(throwing: MediaError.negotiationFailed)
          }
        }
      }
    }

    private func setDescription(_ sdp: RTCSessionDescription, local: Bool) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let completion: @Sendable (Error?) -> Void = { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
        if local {
          peer.setLocalDescription(sdp, completionHandler: completion)
        } else {
          peer.setRemoteDescription(sdp, completionHandler: completion)
        }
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
      let data = try JSONEncoder().encode(["evt": JSONValue.integer(32769), "body": .object(body)])
      guard let socket else { throw MediaError.disconnected }
      try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func receive(_ message: URLSessionWebSocketTask.Message) async throws {
      switch message {
      case .data(let data):
        if data.count >= 4, data.prefix(4).allSatisfy({ $0 == 0 }) {
          try await socket?.send(.data(data))
        }
      case .string(let text):
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8))
        guard [.integer(32769), .integer(32770)].contains(fields["evt"]),
          case .object(let body) = fields["body"]
        else {
          return
        }
        if [2, 4, 7].contains(body["type"]?.streamInteger) {
          trace(
            "incoming evt=\(fields["evt"]?.streamInteger ?? 0) type=\(body["type"]?.streamInteger ?? 0) keys=\(body.keys.sorted())"
          )
        }
        switch body["type"] {
        case .integer(7):
          try await handleStreamRequest(MediaStreamRequest(body))
        case .integer(2):
          guard body["msgID"] == .integer(1) else { return }
          if answerReceived {
            try await send(type: 3)
            return
          }
          guard case .string(let encodedSDP) = body["sdp"] else {
            throw MediaError.negotiationFailed
          }
          let encoding: Int64
          if case .integer(let value) = body["sdpEncoding"] {
            encoding = value
          } else {
            encoding = 0
          }
          let sdp = try SDPCompression.decode(encodedSDP, encoding: encoding)
          answerReceived = true
          do {
            try await setDescription(
              RTCSessionDescription(type: .answer, sdp: SDPCodecNormalization.normalize(sdp)),
              local: false)
          } catch { throw MediaError.remoteDescriptionRejected }
          trace("initial answer accepted")
          if let accepted = peer.remoteDescription?.sdp {
            remoteDescription = try MediaSessionDescription(accepted)
          }
          refreshRemoteTracks()
          try await send(type: 3)
        case .integer(4):
          if body["msgID"] == .integer(1) { throw MediaError.serverEnded }
        default: break
        }
      @unknown default: throw MediaError.negotiationFailed
      }
    }

    /// Keeps all requested participants subscribed independently of the visible tile.
    public func setVideoSubscriptions(_ userIDs: Set<Int64>) async throws {
      guard state == .connected, let meeting else { throw MediaError.disconnected }
      guard userIDs.count <= 128, userIDs.allSatisfy({ $0 > 0 }),
        !userIDs.contains(try await meeting.ownUserID())
      else { throw MediaError.invalidConfiguration }
      for userID in videoSubscriptions.subtracting(userIDs).sorted() {
        try await meeting.unsubscribeVideo(userID: userID)
        videoSubscriptions.remove(userID)
        streamBindings = streamBindings.filter {
          $0.value.kind != .mainVideo || $0.value.userID != userID
        }
      }
      if !userIDs.isEmpty, userIDs != videoSubscriptions {
        try await meeting.subscribeVideos(userIDs: userIDs.sorted())
        videoSubscriptions = userIDs
      }
      refreshRemoteTracks()
    }

    private func refreshRemoteTracks() {
      var videos: [RTCVideoTrack] = []
      var audio: [RTCAudioTrack] = []
      var byParticipant: [Int64: RTCVideoTrack] = [:]
      for transceiver in peer.transceivers
      where transceiver.direction == .recvOnly && !transceiver.isStopped {
        if let video = transceiver.receiver.track as? RTCVideoTrack {
          videos.append(video)
          if let binding = streamBindings[transceiver.mid],
            binding.kind == .mainVideo, let userID = binding.userID
          {
            byParticipant[userID] = video
          }
        }
        if let track = transceiver.receiver.track as? RTCAudioTrack { audio.append(track) }
      }
      remoteVideoTracks = videos
      remoteAudioTracks = audio
      for (id, sink) in videoCounters where byParticipant[id] !== sink.track {
        sink.track.remove(sink.counter)
        videoCounters.removeValue(forKey: id)
      }
      for (id, track) in byParticipant where videoCounters[id] == nil {
        let counter = VideoFrameCounter()
        videoCounters[id] = (track, counter)
        track.add(counter)
      }
      remoteVideoTracksByParticipant = byParticipant
    }

    private func bind(_ stream: MediaStreamRequest.Stream) {
      guard let mid = stream.mid else { return }
      if let userID = stream.userID {
        streamBindings = streamBindings.filter {
          $0.key == mid || $0.value.kind != stream.kind || $0.value.userID != userID
        }
      }
      streamBindings[mid] = stream
    }

    private func handleStreamRequest(_ request: MediaStreamRequest) async throws {
      trace(
        "request start index=\(request.index) create=\(request.create.count) associate=\(request.associate.count) delete=\(request.delete.count)"
      )
      guard request.index > lastStreamRequestIndex else {
        if request.index == lastStreamRequestIndex, let lastStreamStatus {
          try await sendBody(lastStreamStatus)
        }
        return
      }
      guard var answer = remoteDescription else { throw MediaError.negotiationFailed }
      var created: [[String: JSONValue]] = []
      if !request.create.isEmpty || !request.delete.isEmpty {
        let templates = Dictionary(
          grouping: answer.sections.filter { $0.sends && !$0.rejected }, by: \.kind)
        for mid in request.delete {
          peer.transceivers.first { $0.mid == mid && $0.direction == .recvOnly }?.stopInternal()
        }
        let additions = try request.create.map {
          stream -> (MediaStreamRequest.Stream, RTCRtpTransceiver) in
          let options = RTCRtpTransceiverInit()
          options.direction = .recvOnly
          let kind: RTCRtpMediaType = stream.kind == .mainVideo ? .video : .audio
          guard let transceiver = peer.addTransceiver(of: kind, init: options) else {
            throw MediaError.unavailable
          }
          return (stream, transceiver)
        }
        trace("stream offer")
        let local = try await offer()
        try await setDescription(local, local: true)
        guard let localSDP = peer.localDescription?.sdp else { throw MediaError.negotiationFailed }
        var sections: [String: MediaSessionDescription.Section] = [:]
        for (source, transceiver) in additions {
          let kind = source.kind == .mainVideo ? "video" : "audio"
          let mid = transceiver.mid
          guard !mid.isEmpty, let template = templates[kind]?.first else {
            throw MediaError.negotiationFailed
          }
          let (section, fields) = try template.assigning(mid: mid, fields: source.fields)
          sections[mid] = section
          created.append(fields)
        }
        try answer.synchronize(
          with: MediaSessionDescription(localSDP), additions: sections, deleted: Set(request.delete)
        )
        try await setDescription(
          RTCSessionDescription(type: .answer, sdp: SDPCodecNormalization.normalize(answer.string)),
          local: false)
        trace("stream answer accepted")
        remoteDescription = answer
        var status: [String: JSONValue] = [
          "type": .integer(8), "confID": .string(configuration.connectionID),
          "last_stream_request_msg_index": .integer(request.index),
          "stream_status_msg_index": .integer(streamStatusIndex),
        ]
        if !created.isEmpty { status["created"] = .array(created.map(JSONValue.object)) }
        if !request.delete.isEmpty {
          status["deleted"] = .array(request.delete.map(JSONValue.string))
        }
        try await sendBody(status)
        lastStreamStatus = status
        streamStatusIndex += 1
      } else {
        lastStreamStatus = nil
      }
      for mid in request.delete { streamBindings.removeValue(forKey: mid) }
      for fields in created {
        bind(try MediaStreamRequest.Stream(.object(fields), requiresMid: true))
      }
      for stream in request.associate { bind(stream) }
      lastStreamRequestIndex = request.index
      refreshRemoteTracks()
      trace(
        "request applied index=\(request.index) create=\(created.count) delete=\(request.delete.count) associate=\(request.associate.count) videoParticipants=\(remoteVideoTracksByParticipant.count)"
      )
    }

    private func trace(_ message: String) {
      #if DEBUG
        if ProcessInfo.processInfo.environment["ZOOM_MEDIA_TRACE"] == "1" {
          FileHandle.standardOutput.write(Data(("[Streams] " + message + "\n").utf8))
        }
      #endif
    }

    /// Submits a video frame. WebRTC retains the buffer; do not mutate it after submission.
    public func sendVideoFrame(_ frame: RTCVideoFrame) throws {
      guard state == .connected else { throw MediaError.disconnected }
      videoSource.capturer(frameCapturer, didCapture: frame)
    }

    public func setVideoPublished(_ enabled: Bool) async throws {
      let generation = UUID()
      videoPublicationGeneration = generation
      if !enabled { localVideoTrack.isEnabled = false }
      guard state == .connected else {
        if !enabled { return }
        throw MediaError.disconnected
      }
      try await meeting?.setVideoMuted(!enabled)
      if enabled {
        guard state == .connected, videoPublicationGeneration == generation else {
          throw CancellationError()
        }
        localVideoTrack.isEnabled = true
      }
    }

    public func startCamera() async throws {
      guard state == .connected else { throw MediaError.disconnected }
      guard !cameraStarting else { throw MediaError.captureInProgress }
      if camera != nil {
        try await setVideoPublished(true)
        return
      }
      cameraStarting = true
      defer { cameraStarting = false }
      let generation = UUID()
      cameraGeneration = generation
      guard await AVCaptureDevice.requestAccess(for: .video) else {
        throw MediaError.permissionDenied
      }
      try Task.checkCancellation()
      guard state == .connected, cameraGeneration == generation else { throw CancellationError() }
      let devices = RTCCameraVideoCapturer.captureDevices()
      guard let device = devices.first(where: { $0.position == .front }) ?? devices.first,
        let format = RTCCameraVideoCapturer.supportedFormats(for: device).min(by: {
          abs(CMVideoFormatDescriptionGetDimensions($0.formatDescription).width - 640)
            < abs(CMVideoFormatDescriptionGetDimensions($1.formatDescription).width - 640)
        })
      else { throw MediaError.cameraUnavailable }
      let relay = CameraCaptureRelay(source: videoSource)
      captureRelay = relay
      let capturer = RTCCameraVideoCapturer(delegate: relay)
      camera = capturer
      let maximumFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 15
      do {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          capturer.startCapture(with: device, format: format, fps: max(1, min(15, Int(maximumFPS))))
          { error in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
          }
        }
        let captureDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while relay.snapshot.frames == 0 {
          try Task.checkCancellation()
          guard cameraGeneration == generation else { throw CancellationError() }
          #if os(iOS)
            if capturer.captureSession.isInterrupted { throw MediaError.cameraInterrupted }
          #endif
          guard ContinuousClock.now < captureDeadline else {
            throw MediaError.cameraFramesUnavailable
          }
          try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard cameraGeneration == generation else { throw CancellationError() }
        try await setVideoPublished(true)
        guard cameraGeneration == generation else { throw CancellationError() }
      } catch {
        await capturer.stopCapture()
        camera = nil
        localVideoTrack.isEnabled = false
        throw error
      }
    }

    public func stopCamera() async throws {
      cameraGeneration = UUID()
      videoPublicationGeneration = UUID()
      localVideoTrack.isEnabled = false
      await camera?.stopCapture()
      camera = nil
      try await setVideoPublished(false)
    }

    public func setMicrophoneEnabled(_ enabled: Bool) async throws {
      guard state == .connected else { throw MediaError.disconnected }
      let generation = UUID()
      microphoneGeneration = generation
      if !enabled {
        audioSender?.track = nil
        localAudioTrack = nil
        try await meeting?.setAudioMuted(true)
        return
      }
      guard await AVCaptureDevice.requestAccess(for: .audio) else {
        throw MediaError.permissionDenied
      }
      try Task.checkCancellation()
      guard state == .connected, microphoneGeneration == generation else {
        throw CancellationError()
      }
      try await meeting?.setAudioMuted(false)
      guard state == .connected, microphoneGeneration == generation else {
        throw CancellationError()
      }
      if localAudioTrack == nil { localAudioTrack = factory.audioTrack(withTrackId: "microphone") }
      audioSender?.track = localAudioTrack
    }

    public struct Statistics: Sendable {
      public var cameraFramesCaptured: Int = 0
      public var cameraNonBlackSamples: Int = 0
      public var cameraCaptureRunning = false
      public var cameraCaptureInterrupted = false
      public var videoFramesReceivedByParticipant: [Int64: UInt64] = [:]
      public var videoFramesDecodedByParticipant: [Int64: UInt64] = [:]
      public var videoBytesReceivedByParticipant: [Int64: UInt64] = [:]
      public var videoBytesSent: UInt64 = 0
      public var videoBytesReceived: UInt64 = 0
      public var audioBytesSent: UInt64 = 0
      public var audioBytesReceived: UInt64 = 0
      public var audioSamplesReceived: UInt64 = 0
      public var audioSamplesPlayed: UInt64 = 0
      public var videoFramesDecoded: UInt64 = 0
      public var videoFramesEncoded: UInt64 = 0
    }

    public func statistics() async -> Statistics {
      let captured = captureRelay?.snapshot
      let running = camera?.captureSession.isRunning ?? false
      #if os(iOS)
        let interrupted = camera?.captureSession.isInterrupted ?? false
      #else
        let interrupted = false
      #endif
      let bindings = streamBindings
      let receivedFrames = videoCounters.mapValues { $0.counter.frames }
      return await withCheckedContinuation { continuation in
        peer.statistics { report in
          var result = Statistics()
          result.videoFramesReceivedByParticipant = receivedFrames
          result.cameraFramesCaptured = captured?.frames ?? 0
          result.cameraNonBlackSamples = captured?.nonBlackSamples ?? 0
          result.cameraCaptureRunning = running
          result.cameraCaptureInterrupted = interrupted
          for item in report.statistics.values {
            let values = item.values
            let kind = values["kind"] as? String ?? values["mediaType"] as? String
            func number(_ key: String) -> UInt64 { (values[key] as? NSNumber)?.uint64Value ?? 0 }
            if item.type == "outbound-rtp" {
              if kind == "video" {
                result.videoBytesSent += number("bytesSent")
                result.videoFramesEncoded += number("framesEncoded")
              }
              if kind == "audio" { result.audioBytesSent += number("bytesSent") }
            }
            if item.type == "inbound-rtp" {
              if kind == "video" {
                result.videoBytesReceived += number("bytesReceived")
                result.videoFramesDecoded += number("framesDecoded")
                if let mid = values["mid"] as? String, let binding = bindings[mid],
                  binding.kind == .mainVideo, let userID = binding.userID
                {
                  var expectedSSRC: Int64?
                  if case .object(let ssrcs) = binding.fields["ssrcs"] {
                    expectedSSRC = ssrcs["rtp"]?.streamInteger
                  }
                  if expectedSSRC.map({ UInt64($0) == number("ssrc") }) ?? true {
                    result.videoFramesDecodedByParticipant[userID, default: 0] += number(
                      "framesDecoded")
                    result.videoBytesReceivedByParticipant[userID, default: 0] += number(
                      "bytesReceived")
                  }
                }
              }
              if kind == "audio" {
                result.audioBytesReceived += number("bytesReceived")
                result.audioSamplesReceived += number("totalSamplesReceived")
                result.audioSamplesPlayed += number("jitterBufferEmittedCount")
              }
            }
          }
          continuation.resume(returning: result)
        }
      }
    }

    public func close() {
      cameraGeneration = UUID()
      microphoneGeneration = UUID()
      videoPublicationGeneration = UUID()
      meetingMonitor?.cancel()
      meetingMonitor = nil
      camera?.stopCapture(completionHandler: nil)
      camera = nil
      audioSender?.track = nil
      localAudioTrack = nil
      localVideoTrack.isEnabled = false
      reader?.cancel()
      reader = nil
      socket?.cancel(with: .normalClosure, reason: nil)
      socket = nil
      urlSession?.invalidateAndCancel()
      urlSession = nil
      for sink in videoCounters.values { sink.track.remove(sink.counter) }
      videoCounters = [:]
      peer.close()
      remoteVideoTracks = []
      remoteVideoTracksByParticipant = [:]
      streamBindings = [:]
      videoSubscriptions = []
      remoteDescription = nil
      remoteAudioTracks = []
      state = .closed
    }

    private func fail() {
      guard state != .closed else { return }
      close()
      state = .failed
    }
  }

  extension MediaSession: RTCPeerConnectionDelegate {
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream
    ) {}
    nonisolated public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel
    ) {}
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState
    ) {
      Task { @MainActor [weak self] in
        guard let self, state != .closed, state != .failed else { return }
        trace("peer state=\(newState.rawValue)")
        if newState == .connected {
          state = .connected
        } else if newState == .failed || newState == .closed {
          fail()
        }
      }
    }
    nonisolated public func peerConnection(
      _ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver,
      streams: [RTCMediaStream]
    ) {
      Task { @MainActor [weak self] in
        guard let self, state != .closed, state != .failed else { return }
        refreshRemoteTracks()
      }
    }
  }
#endif
