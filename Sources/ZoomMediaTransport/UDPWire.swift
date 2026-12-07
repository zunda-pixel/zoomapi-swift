import Foundation
import NIOUDPTransport
import Synchronization
import WebRTC

/// One bounded queue is the synchronous ownership boundary required by WebRTC.
final class UDPWire: Sendable {
  let transport: NIOUDPTransport
  private let queue: AsyncStream<[UInt8]>
  private let continuation: AsyncStream<[UInt8]>.Continuation
  private let state = Mutex(State())
  private struct State {
    var reader: Task<Void, Never>?
    var writer: Task<Void, Never>?
    var closed = false
  }

  init(host: String, port: Int) {
    transport = NIOUDPTransport(
      configuration: UDPConfiguration(
        bindAddress: .specific(host: host, port: port), streamBufferSize: 512))
    (queue, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
  }

  func start() async throws { try await transport.start() }
  var localAddress: SocketAddress? { get async { await transport.localAddress } }

  func admit(_ bytes: consuming [UInt8]) -> Result<Void, WebRTCDatagramSendFailure> {
    guard bytes.count <= 65_507 else {
      return .failure(.datagramTooLarge(actualByteCount: bytes.count, maximumByteCount: 65_507))
    }
    switch continuation.yield(bytes) {
    case .enqueued: return .success(())
    case .dropped: return .failure(.backpressured)
    case .terminated: return .failure(.closed)
    @unknown default: return .failure(.transportUnavailable)
    }
  }

  func attach(_ connection: WebRTCConnection, remote: SocketAddress) throws {
    guard let host = remote.ipAddress, let port = remote.port else {
      throw MediaTransportError.invalidPeer
    }
    let peerAddress = try LocalIPAddress.wireAddress(host: host, port: port)
    let writer = Task { [transport, queue] in
      do {
        for await bytes in queue {
          try Task.checkCancellation()
          try await transport.send(Data(bytes), to: remote)
        }
      } catch {
        if !Task.isCancelled { connection.transportDidFail(.transportUnavailable) }
      }
    }
    let reader = Task { [transport] in
      do {
        for await datagram in transport.incomingDatagrams {
          try Task.checkCancellation()
          guard datagram.remoteAddress == remote else { continue }
          try connection.receive(
            Array(datagram.buffer.readableBytesView), remoteAddress: peerAddress)
        }
      } catch {
        if !Task.isCancelled { connection.transportDidFail(.transportUnavailable) }
      }
    }
    state.withLock {
      if $0.closed {
        reader.cancel()
        writer.cancel()
      } else {
        $0.reader = reader
        $0.writer = writer
      }
    }
  }

  func close() async throws {
    continuation.finish()
    let tasks = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?)? in
      guard !state.closed else { return nil }
      state.closed = true
      let tasks = (state.reader, state.writer)
      state.reader = nil
      state.writer = nil
      return tasks
    }
    guard let tasks else { return }
    tasks.0?.cancel()
    tasks.1?.cancel()
    try await transport.shutdown()
    await tasks.0?.value
    await tasks.1?.value
  }
}
