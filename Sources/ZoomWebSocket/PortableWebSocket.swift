public import Foundation

#if os(Linux)
  import NIOCore
  import NIOHTTP1
  import NIOPosix
  import NIOWebSocket
  import WebSocketKit
  import Synchronization
#endif

public final class PortableWebSocket: Sendable {
  public enum Message: Sendable {
    case string(String)
    case data(Data)
  }
  public enum Failure: Error { case closed, overflow, concurrentReceive }

  #if os(Linux)
    private let state: SocketState
    private let reader: Reader

    private final class SocketState: Sendable {
      struct State {
        var socket: WebSocket?
        var closed = false
        var failure: (any Error)?
        var waiters: [CheckedContinuation<WebSocket, any Error>] = []
      }
      let value = Mutex(State())
      func finish(_ error: any Error) {
        let waiters = value.withLock { state in
          state.failure = error
          let waiters = state.waiters
          state.waiters = []
          return waiters
        }
        for waiter in waiters { waiter.resume(throwing: error) }
      }
      func connection() async throws -> WebSocket {
        try await withCheckedThrowingContinuation { continuation in
          let result: Result<WebSocket, any Error>? = value.withLock { state in
            if state.closed { return .failure(Failure.closed) }
            if let error = state.failure { return .failure(error) }
            if let socket = state.socket { return .success(socket) }
            state.waiters.append(continuation)
            return nil
          }
          if let result { continuation.resume(with: result) }
        }
      }

    }
    private actor Reader {
      var iterator: AsyncThrowingStream<Message, any Error>.Iterator
      var receiving = false
      init(_ stream: AsyncThrowingStream<Message, any Error>) {
        iterator = stream.makeAsyncIterator()
      }
      func next() async throws -> Message {
        guard !receiving else { throw Failure.concurrentReceive }
        receiving = true
        var iterator = self.iterator
        defer {
          self.iterator = iterator
          receiving = false
        }
        guard let message = try await iterator.next(isolation: self) else { throw Failure.closed }
        return message
      }
    }
    private let continuation: AsyncThrowingStream<Message, any Error>.Continuation

    public init(endpoint: URL, origin: String? = nil) {
      let state = SocketState()
      self.state = state
      let pair = AsyncThrowingStream<Message, any Error>.makeStream(
        bufferingPolicy: .bufferingOldest(256))
      continuation = pair.continuation
      reader = Reader(pair.stream)
      let continuation = pair.continuation
      do {
        let group = MultiThreadedEventLoopGroup.singleton
        var configuration = WebSocketClient.Configuration(maxFrameSize: 1_048_576)
        configuration.maxAccumulatedFrameSize = 1_048_576
        configuration.maxAccumulatedFrameCount = 1024
        let headers: HTTPHeaders = origin.map { ["Origin": $0] } ?? [:]
        WebSocket.connect(to: endpoint, headers: headers, configuration: configuration, on: group) {
          socket in
          let (closed, waiters) = state.value.withLock { state in
            state.socket = socket
            let waiters = state.waiters
            state.waiters = []
            return (state.closed, waiters)
          }
          let deliver: @Sendable (Message) -> Void = { [weak socket] message in
            if case .dropped = continuation.yield(message) {
              continuation.finish(throwing: Failure.overflow)
              socket?.close(promise: nil)
            }
          }
          socket.onText { _, text in deliver(.string(text)) }
          socket.onBinary { _, bytes in deliver(.data(Data(bytes.readableBytesView))) }
          socket.onClose.whenComplete { _ in continuation.finish(throwing: Failure.closed) }
          if closed { socket.close(promise: nil) }
          for waiter in waiters {
            if closed {
              waiter.resume(throwing: Failure.closed)
            } else {
              waiter.resume(returning: socket)
            }
          }
        }.whenFailure { error in
          continuation.finish(throwing: error)
          state.finish(error)
        }
      }
    }
    public var peerCloseCode: Int? {
      state.value.withLock { $0.socket?.closeCode.map { Int(UInt16(webSocketErrorCode: $0)) } }
    }
    public func send(_ message: Message) async throws {
      try await withTaskCancellationHandler {
        let socket = try await state.connection()
        try Task.checkCancellation()
        guard !state.value.withLock({ $0.closed }) else { throw Failure.closed }
        switch message {
        case .string(let text): try await socket.send(text)
        case .data(let bytes): try await socket.send(Array(bytes))
        }
      } onCancel: {
        self.close(code: 1001)
      }
    }
    public func receive() async throws -> Message {
      try await withTaskCancellationHandler {
        try await reader.next()
      } onCancel: {
        self.close(code: 1001)
      }
    }
    public func close(code: Int = 1000) {
      let socket = state.value.withLock { state in
        state.closed = true
        return state.socket
      }
      socket?.close(code: WebSocketErrorCode(codeNumber: code), promise: nil)
      continuation.finish(throwing: Failure.closed)
      state.finish(Failure.closed)
    }
    deinit {
      state.value.withLock { state in
        state.closed = true
        return state.socket
      }?.close(promise: nil)
      continuation.finish()
      state.finish(Failure.closed)
    }
  #else
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    public init(endpoint: URL, origin: String? = nil) {
      session = URLSession(configuration: .ephemeral)
      var request = URLRequest(url: endpoint)
      if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
      socket = session.webSocketTask(with: request)
      socket.maximumMessageSize = 1_048_576
      socket.resume()
    }
    public var peerCloseCode: Int? {
      socket.closeCode == .invalid ? nil : socket.closeCode.rawValue
    }
    public func send(_ message: Message) async throws {
      switch message {
      case .string(let text): try await socket.send(.string(text))
      case .data(let bytes): try await socket.send(.data(bytes))
      }
    }
    public func receive() async throws -> Message {
      switch try await socket.receive() {
      case .string(let text): return .string(text)
      case .data(let bytes): return .data(bytes)
      @unknown default: throw Failure.closed
      }
    }
    public func close(code: Int = 1000) {
      socket.cancel(with: .init(rawValue: code) ?? .normalClosure, reason: nil)
      session.invalidateAndCancel()
    }
    deinit {
      socket.cancel(with: .goingAway, reason: nil)
      session.invalidateAndCancel()
    }
  #endif
}
