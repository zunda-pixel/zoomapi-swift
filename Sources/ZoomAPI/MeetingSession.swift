public import Foundation

public enum MeetingSessionState: Sendable, Equatable {
  case connecting
  case joining
  case joined
  case leaving
  case left
  case closed
  case failed
}

public enum MeetingAdmission: Sendable, Equatable {
  case unknown, waiting, admitted
}

public enum MeetingSessionError: Error, Sendable, Equatable {
  case invalidState
  case waitingForAdmission
  case webRTCUnavailable
  case timedOut
  case rejected(code: Int64)
  case invalidParameters
  case malformedResponse
  case disconnected(closeCode: Int?)
  case transport(domain: String, code: Int)
  case ended(reason: Int64)
}

/// A signaling-only participant. It never opens microphones, cameras, or media channels.
public actor MeetingSession {
  public private(set) var failure: MeetingSessionError?
  public private(set) var admission: MeetingAdmission = .unknown
  public private(set) var state: MeetingSessionState = .connecting
  /// One consumer per session. Bounded to the newest 256 server messages; may contain credentials.
  public nonisolated let events: AsyncStream<[String: JSONValue]>
  private let eventContinuation: AsyncStream<[String: JSONValue]>.Continuation
  public private(set) var participants: [Int64: MeetingParticipant] = [:]
  public private(set) var joinResponse: [String: JSONValue]?
  private let connection: RWGConnection
  private let signalingEndpoint: URL
  private let supportsInPlaceAdmission: Bool
  private let requiresWebRTCMedia: Bool
  private var pendingAdmissionRejoin = false
  private let parameters: [String: JSONValue]
  private var joinWaiter: CheckedContinuation<Void, any Error>?
  private var leaveWaiter: CheckedContinuation<Void, any Error>?
  private var reader: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private var deadlineID: UUID?
  private var lastReceived = ContinuousClock.now

  private init(meeting: AuthorizedMeeting) throws {
    let stream = AsyncStream<[String: JSONValue]>.makeStream(bufferingPolicy: .bufferingNewest(256))
    self.events = stream.stream
    self.eventContinuation = stream.continuation
    self.connection = try RWGConnection(endpoint: meeting.endpoint)
    self.signalingEndpoint = meeting.endpoint
    self.supportsInPlaceAdmission =
      URLComponents(url: meeting.endpoint, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == "clientCapsEx" })?.value.flatMap(Int.init).map { $0 & 2 != 0 }
      ?? false
    self.requiresWebRTCMedia =
      URLComponents(url: meeting.endpoint, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == "useWBVideo" })?.value == "1"
    self.parameters = meeting.launchParameters
  }

  deinit {
    eventContinuation.finish()
    reader?.cancel()
    heartbeat?.cancel()
    deadline?.cancel()
  }

  /// Returns only after Zoom's 4098 response has `body.res == 0`.
  public static func join(
    _ meeting: AuthorizedMeeting, timeout: Duration = .seconds(30)
  ) async throws -> MeetingSession {
    let session = try MeetingSession(meeting: meeting)
    try await session.start(timeout: timeout)
    return session
  }

  /// Credential-bearing endpoint for the independently implemented WebRTC media channel.
  public func webRTCMediaConfiguration() throws -> WebRTCMediaConfiguration {
    guard state == .joined, let body = joinResponse,
      let connectionID = body["conID"]?.stringValue,
      let host = body["svcUrl"]?.stringValue ?? signalingEndpoint.host,
      let number = body["mn"]?.stringValue ?? body["mn"]?.integerValue.map(String.init),
      !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) })
    else { throw MeetingSessionError.invalidState }
    guard admission == .admitted else { throw MeetingSessionError.waitingForAdmission }
    var endpoint = try zoomEndpoint(host: host, path: "/wc/media/\(number)", scheme: "wss")
    endpoint.queryItems = [
      .init(name: "type", value: "v"), .init(name: "cid", value: connectionID),
      .init(name: "mode", value: "16"),
    ]
    return WebRTCMediaConfiguration(
      endpoint: try endpoint.encodedQueryURL(), connectionID: connectionID)
  }

  public func waitForAdmission(timeout: Duration = .seconds(120)) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while admission != .admitted || state == .joining {
      try Task.checkCancellation()
      guard state == .joined || state == .joining else {
        throw failure ?? MeetingSessionError.invalidState
      }
      guard ContinuousClock.now < deadline else { throw MeetingSessionError.timedOut }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard state == .joined else { throw failure ?? MeetingSessionError.invalidState }
  }

  private func requireAdmission() throws {
    guard state == .joined else { throw MeetingSessionError.invalidState }
    guard admission == .admitted else { throw MeetingSessionError.waitingForAdmission }
  }

  public func setAudioSources(normal: Int64, share: Int64) async throws {
    try requireAdmission()
    guard (1...Int64(UInt32.max)).contains(normal), (1...Int64(UInt32.max)).contains(share) else {
      throw MeetingSessionError.invalidParameters
    }
    try await connection.send(.audioSources(normal: normal, share: share))
  }

  public func setVideoMuted(_ muted: Bool) async throws {
    try requireAdmission()
    let id = try ownUserID()
    try await connection.send(.camera(userID: id, available: !muted))
    try await connection.send(.videoMuted(userID: id, muted: muted))
  }

  public func setAudioJoined(_ joined: Bool, muted: Bool = true) async throws {
    try requireAdmission()
    try await connection.send(.audioJoined(joined: joined, muted: muted))
  }

  public func setAudioMuted(_ muted: Bool) async throws {
    try requireAdmission()
    try await connection.send(.audioMuted(userID: ownUserID(), muted: muted))
  }

  public func subscribeVideo(userID: Int64, size: Int64 = 2) async throws {
    try requireAdmission()
    guard userID > 0, (0...4).contains(size) else { throw MeetingSessionError.invalidParameters }
    try await connection.send(.subscribeVideo(userID: userID, size: size))
  }

  public func subscribeVideos(userIDs: [Int64], size: Int64 = 2) async throws {
    try requireAdmission()
    guard !userIDs.isEmpty, userIDs.count <= 128, Set(userIDs).count == userIDs.count,
      userIDs.allSatisfy({ $0 > 0 }), (0...4).contains(size)
    else { throw MeetingSessionError.invalidParameters }
    try await connection.send(.subscribeVideos(userIDs: userIDs, size: size))
  }

  public func unsubscribeVideo(userID: Int64) async throws {
    try requireAdmission()
    guard userID > 0 else { throw MeetingSessionError.invalidParameters }
    try await connection.send(.unsubscribeVideo(userID: userID))
  }

  public func ownUserID() throws -> Int64 {
    guard state == .joined, let id = joinResponse?["userID"]?.integerValue else {
      throw MeetingSessionError.invalidState
    }
    return id
  }

  private func start(timeout: Duration) async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        joinWaiter = continuation
        armDeadline(timeout)
        let connection = self.connection
        reader = Task.detached { [weak self] in
          do {
            while !Task.isCancelled {
              let message = try await connection.receive()
              try await self?.handle(message)
            }
          } catch { await self?.handleReceiveFailure(error) }
        }
        heartbeat = Task.detached { [weak self] in
          do {
            while !Task.isCancelled {
              try await Task.sleep(for: .seconds(15))
              try await self?.sendHeartbeat()
            }
          } catch is CancellationError {
          } catch { await self?.fail(error) }
        }
      }
    } onCancel: {
      Task { await self.fail(CancellationError()) }
    }
  }

  private func handle(_ message: RWGIncomingMessage) async throws {
    lastReceived = .now
    if case .binary(let data) = message {
      if data.count == 8, data.prefix(4).allSatisfy({ $0 == 0 }) {
        try await connection.echoHeartbeat(data)
      }
      return
    }
    guard case .json(let fields) = message, let event = fields["evt"]?.integerValue else { return }
    eventContinuation.yield(fields)
    let body: [String: JSONValue]
    if case .object(let value) = fields["body"] { body = value } else { body = [:] }
    switch event {
    case 4128:
      if case .string = body["meetingtoken"] {
        joinResponse?["meetingtoken"] = body["meetingtoken"]
      }
    case 7942:
      if case .bool(let held) = body["bHold"] { updateAdmission(held: held) }
    case 16129:
      if let id = body["id"]?.integerValue, participants[id] != nil {
        updateParticipants(["update": .array([.object(body)])])
      }
    case 7937:
      updateParticipants(body)
      if let id = joinResponse?["userID"] {
        for key in ["add", "update"] {
          if case .array(let entries) = body[key] {
            for case .object(let entry) in entries where entry["id"] == id {
              if case .bool(let held) = entry["bHold"] { updateAdmission(held: held) }
            }
          }
        }
      }
    case 0:
      if body["test"]?.stringValue == "invalid parameters!" {
        throw MeetingSessionError.invalidParameters
      }
      if body["status"]?.stringValue == "READY", state == .connecting || state == .joined {
        let token = joinResponse?["meetingtoken"]?.stringValue
        state = .joining
        armDeadline(.seconds(30))
        try await connection.send(.launch(parameters: parameters))
        if let token { try await connection.send(.join(meetingToken: token)) }
      }
    case 4098 where state == .joining || state == .joined:
      guard let result = body["res"]?.integerValue else {
        throw MeetingSessionError.malformedResponse
      }
      guard result == 0 else { throw MeetingSessionError.rejected(code: result) }
      if requiresWebRTCMedia, body["useWBVideo"] == .bool(false) {
        _ = try? await connection.send(.leave)
        throw MeetingSessionError.webRTCUnavailable
      }
      joinResponse = body
      if pendingAdmissionRejoin {
        participants.removeAll()
        pendingAdmissionRejoin = false
        admission = .admitted
      }
      state = .joined
      deadline?.cancel()
      deadline = nil
      deadlineID = nil
      joinWaiter?.resume()
      joinWaiter = nil
    case 4104 where state == .leaving:
      if let result = body["res"]?.integerValue, result != 0 {
        throw MeetingSessionError.rejected(code: result)
      }
      await finishLeave()
    case 7939:
      guard let reason = body["reason"]?.integerValue else {
        throw MeetingSessionError.malformedResponse
      }
      if reason == 5, body["subReason"] == .integer(1) {
        if supportsInPlaceAdmission {
          guard state != .leaving, !pendingAdmissionRejoin else { return }
          pendingAdmissionRejoin = true
          admission = .unknown
          state = .joining
          armDeadline(.seconds(30))
          try await connection.send(.admissionRejoin)
          return
        }
      }
      if state == .leaving, reason == 1 || reason == 2 {
        await finishLeave()
      } else {
        throw MeetingSessionError.ended(reason: reason)
      }
    default: break
    }
  }

  private func updateParticipants(_ body: [String: JSONValue]) {
    for key in ["add", "update"] {
      if case .array(let entries) = body[key] {
        for case .object(let entry) in entries {
          guard let id = entry["id"]?.integerValue, id > 0 else { continue }
          participants[id] = MeetingParticipant(id: id, fields: entry, previous: participants[id])
        }
      }
    }
    if case .array(let entries) = body["remove"] {
      for entry in entries {
        let id: Int64?
        if case .object(let fields) = entry {
          id = fields["id"]?.integerValue
        } else {
          id = entry.integerValue
        }
        if let id { participants.removeValue(forKey: id) }
      }
    }
  }

  private func updateAdmission(held: Bool) {
    if !held, admission == .waiting, supportsInPlaceAdmission, state == .joined {
      state = .joining
      armDeadline(.seconds(30))
    }
    admission = held ? .waiting : .admitted
  }

  private func finishLeave() async {
    state = .left
    stopTasks()
    await connection.close()
    leaveWaiter?.resume()
    leaveWaiter = nil
  }

  /// Waits for the server's leave response. A transport write alone is not a leave acknowledgment.
  public func leave(timeout: Duration = .seconds(15)) async throws {
    if state == .left { return }
    guard state == .joined else { throw MeetingSessionError.invalidState }
    state = .leaving
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        leaveWaiter = continuation
        armDeadline(timeout)
        Task {
          do { try await connection.send(.leave) } catch { await fail(error) }
        }
      }
    } onCancel: {
      Task { await self.fail(CancellationError()) }
    }
  }

  /// Closes the transport without claiming a server-confirmed leave.
  public func close() async {
    guard state != .closed, state != .left else { return }
    state = .closed
    stopTasks()
    await connection.close()
    joinWaiter?.resume(throwing: CommunicationError.closed)
    leaveWaiter?.resume(throwing: CommunicationError.closed)
    joinWaiter = nil
    leaveWaiter = nil
  }

  private func sendHeartbeat() async throws {
    guard state == .joined || state == .joining else { return }
    guard lastReceived.duration(to: .now) < .seconds(45) else { throw MeetingSessionError.timedOut }
    try await connection.send(.heartbeat)
  }

  private func armDeadline(_ timeout: Duration) {
    deadline?.cancel()
    let id = UUID()
    deadlineID = id
    deadline = Task.detached { [weak self] in
      do {
        try await Task.sleep(for: timeout)
        try Task.checkCancellation()
        await self?.expireDeadline(id)
      } catch {}
    }
  }

  private func expireDeadline(_ id: UUID) async {
    guard deadlineID == id else { return }
    await fail(MeetingSessionError.timedOut)
  }

  private func fail(_ error: any Error) async {
    guard state != .left, state != .closed, state != .failed else { return }
    if let sessionFailure = error as? MeetingSessionError {
      failure = sessionFailure
    } else {
      let transportFailure = error as NSError
      failure = .transport(domain: transportFailure.domain, code: transportFailure.code)
    }
    state = .failed
    stopTasks()
    await connection.close()
    joinWaiter?.resume(throwing: error)
    leaveWaiter?.resume(throwing: error)
    joinWaiter = nil
    leaveWaiter = nil
  }

  private func handleReceiveFailure(_ error: any Error) async {
    let code = await connection.peerCloseCode
    if state == .leaving, code == 1000 {
      state = .left
      stopTasks()
      leaveWaiter?.resume()
      leaveWaiter = nil
      return
    }
    if let code {
      await fail(MeetingSessionError.disconnected(closeCode: code))
    } else {
      await fail(error)
    }
  }

  private func stopTasks() {
    eventContinuation.finish()
    reader?.cancel()
    heartbeat?.cancel()
    deadline?.cancel()
    reader = nil
    heartbeat = nil
    deadline = nil
    deadlineID = nil
  }
}

extension Client {
  public func join(
    _ request: MeetingJoinRequest, credentials: MeetingJWT, webRTCMedia: Bool = false,
    timeout: Duration = .seconds(30)
  ) async throws -> MeetingSession {
    let info = try await authenticate(request, credentials: credentials)
    var excluded: Set<String> = []
    for _ in 0..<8 {
      let meeting = try await resolveMeeting(
        info, request: request, webRTCMedia: webRTCMedia, excludingRWGHosts: excluded)
      do {
        return try await MeetingSession.join(meeting, timeout: timeout)
      } catch MeetingSessionError.webRTCUnavailable {
        guard webRTCMedia, let host = meeting.signalingHost else {
          throw MeetingSessionError.webRTCUnavailable
        }
        excluded.insert(host.lowercased())
      }
    }
    throw MeetingSessionError.webRTCUnavailable
  }
}

/// Never log this configuration: the connection ID authorizes the media socket.
public struct WebRTCMediaConfiguration: Sendable {
  public let endpoint: URL
  public let connectionID: String
}
