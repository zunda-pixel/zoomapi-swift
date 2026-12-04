import Foundation

public enum MeetingSessionState: Sendable, Equatable {
  case connecting
  case joining
  case joined
  case leaving
  case left
  case closed
  case failed
}

public enum MeetingSessionError: Error, Sendable, Equatable {
  case invalidState
  case timedOut
  case rejected(code: Int64)
  case invalidParameters
  case malformedResponse
  case disconnected(closeCode: Int?)
  case ended(reason: Int64)
}

/// A signaling-only participant. It never opens microphones, cameras, or media channels.
public actor MeetingSession {
  public private(set) var state: MeetingSessionState = .connecting
  public private(set) var joinResponse: [String: JSONValue]?
  private let connection: RWGConnection
  private let parameters: [String: JSONValue]
  private var joinWaiter: CheckedContinuation<Void, any Error>?
  private var leaveWaiter: CheckedContinuation<Void, any Error>?
  private var reader: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private var deadlineID: UUID?
  private var lastReceived = ContinuousClock.now

  private init(meeting: AuthorizedMeeting) throws {
    self.connection = try RWGConnection(endpoint: meeting.endpoint)
    self.parameters = meeting.launchParameters
  }

  deinit {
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
    guard case .json(let fields) = message, let event = fields["evt"]?.integerValue else { return }
    let body: [String: JSONValue]
    if case .object(let value) = fields["body"] { body = value } else { body = [:] }
    switch event {
    case 0:
      if body["test"]?.stringValue == "invalid parameters!" {
        throw MeetingSessionError.invalidParameters
      }
      if body["status"]?.stringValue == "READY", state == .connecting {
        state = .joining
        try await connection.send(.launch(parameters: parameters))
      }
    case 4098 where state == .joining:
      guard let result = body["res"]?.integerValue else {
        throw MeetingSessionError.malformedResponse
      }
      guard result == 0 else { throw MeetingSessionError.rejected(code: result) }
      joinResponse = body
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
      if state == .leaving, reason == 1 || reason == 2 {
        await finishLeave()
      } else {
        throw MeetingSessionError.ended(reason: reason)
      }
    default: break
    }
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
    _ request: MeetingJoinRequest, credentials: MeetingJWT, timeout: Duration = .seconds(30)
  ) async throws -> MeetingSession {
    let info = try await authenticate(request, credentials: credentials)
    let meeting = try await resolveMeeting(info, request: request)
    return try await MeetingSession.join(meeting, timeout: timeout)
  }
}
