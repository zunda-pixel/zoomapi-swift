public import Foundation
import ZoomWebSocket

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Low-level WebSocket transport for observed RWG JSON messages.
///
/// The caller supplies an authenticated endpoint. Starting a socket or sending a
/// join command does not establish meeting membership. Read and interpret replies.
/// `MeetingSession` handles heartbeat and participant lifecycle. Reconnect is not implemented.
public actor RWGConnection {
  private let socket: PortableWebSocket
  private var sequence: Int64 = 1
  private var closed = false
  private var lastSend: Task<Void, any Error>?
  private var receiving = false
  private(set) var peerCloseCode: Int?

  /// Starts the WebSocket handshake; the first I/O reports handshake failures.
  public init(endpoint: URL) throws {
    try validateEndpoint(endpoint, schemes: ["wss"])
    let origin =
      endpoint.host == "zoom.us" || endpoint.host?.hasSuffix(".zoom.us") == true
      ? "https://zoom.us" : nil
    socket = PortableWebSocket(endpoint: endpoint, origin: origin)
  }

  deinit { socket.close(code: 1001) }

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
        socket.close(code: 1001)
      }
      try Task.checkCancellation()
      guard !closed else { throw CommunicationError.closed }
      return sentSequence
    } catch {
      if let code = socket.peerCloseCode { peerCloseCode = code }
      close()
      throw error
    }
  }

  /// Reply to the binary liveness probe used by RWG alongside JSON heartbeats.
  func echoHeartbeat(_ data: Data) async throws {
    guard !closed, data.count == 8, data.prefix(4).allSatisfy({ $0 == 0 }) else {
      throw CommunicationError.closed
    }
    try await socket.send(.data(data))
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
        socket.close(code: 1001)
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
      if let code = socket.peerCloseCode { peerCloseCode = code }
      close()
      throw error
    }
  }

  public func close() {
    guard !closed else { return }
    closed = true
    lastSend?.cancel()
    lastSend = nil
    socket.close()
  }
}

public enum RWGIncomingMessage: Sendable, Hashable {
  case json([String: JSONValue])
  case binary(Data)
}
