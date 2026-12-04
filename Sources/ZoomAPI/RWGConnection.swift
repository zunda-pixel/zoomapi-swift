public import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Low-level WebSocket transport for observed RWG JSON messages.
///
/// The caller supplies an authenticated endpoint. Starting a socket or sending a
/// join command does not establish meeting membership. Read and interpret replies.
/// `MeetingSession` handles heartbeat and participant lifecycle. Reconnect is not implemented.
public actor RWGConnection {
  private let session: URLSession
  private let socket: URLSessionWebSocketTask
  private var sequence: Int64 = 1
  private var closed = false
  private var lastSend: Task<Void, any Error>?
  private var receiving = false
  private(set) var peerCloseCode: Int?

  /// Starts the WebSocket handshake; the first I/O reports handshake failures.
  public init(endpoint: URL) throws {
    try validateEndpoint(endpoint, schemes: ["wss"])
    let session = URLSession(configuration: .ephemeral)
    self.session = session
    self.socket = session.webSocketTask(with: endpoint)
    self.socket.resume()
  }

  deinit {
    socket.cancel(with: .goingAway, reason: nil)
    session.invalidateAndCancel()
  }

  /// Returns the transmitted sequence number, starting at 2 as in the Web SDK.
  @discardableResult
  public func send(_ command: RWGCommand) async throws -> Int64 {
    guard !closed else { throw CommunicationError.closed }
    sequence += 1
    let sentSequence = sequence
    let data = try JSONEncoder().encode(command.message(sequence: sentSequence))
    let previous = lastSend
    let socket = self.socket
    let pending = Task {
      try await previous?.value
      try Task.checkCancellation()
      try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
    lastSend = pending
    do {
      try await withTaskCancellationHandler {
        try await pending.value
      } onCancel: {
        pending.cancel()
        socket.cancel(with: .goingAway, reason: nil)
      }
      try Task.checkCancellation()
      guard !closed else { throw CommunicationError.closed }
      return sentSequence
    } catch {
      if socket.closeCode != .invalid { peerCloseCode = socket.closeCode.rawValue }
      close()
      throw error
    }
  }

  /// Receives text JSON or preserves a binary message without interpreting it.
  public func receive() async throws -> RWGIncomingMessage {
    guard !closed else { throw CommunicationError.closed }
    guard !receiving else { throw CommunicationError.concurrentReceive }
    receiving = true
    defer { receiving = false }
    do {
      let message = try await withTaskCancellationHandler {
        try await socket.receive()
      } onCancel: {
        socket.cancel(with: .goingAway, reason: nil)
      }
      try Task.checkCancellation()
      guard !closed else { throw CommunicationError.closed }
      switch message {
      case .string(let text):
        return .json(try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)))
      case .data(let bytes): return .binary(bytes)
      @unknown default: throw CommunicationError.unsupportedWebSocketMessage
      }
    } catch {
      if socket.closeCode != .invalid { peerCloseCode = socket.closeCode.rawValue }
      close()
      throw error
    }
  }

  public func close() {
    guard !closed else { return }
    closed = true
    lastSend?.cancel()
    lastSend = nil
    socket.cancel(with: .normalClosure, reason: nil)
    session.invalidateAndCancel()
  }
}

public enum RWGIncomingMessage: Sendable, Hashable {
  case json([String: JSONValue])
  case binary(Data)
}
