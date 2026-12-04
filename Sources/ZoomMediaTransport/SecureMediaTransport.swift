import Foundation
import NIOUDPTransport
import Synchronization
import WebRTC

public struct MediaICEParameters: Sendable {
  public let usernameFragment: String
  public let password: String
  public init(usernameFragment: String, password: String) {
    self.usernameFragment = usernameFragment
    self.password = password
  }
}

public struct RemoteMediaPeer: Sendable {
  public let host: String
  public let port: Int
  public let fingerprint: [UInt8]
  public let ice: MediaICEParameters
  public let isDTLSClient: Bool

  public init(
    host: String, port: Int, fingerprint: [UInt8], ice: MediaICEParameters, isDTLSClient: Bool
  ) {
    self.host = host
    self.port = port
    self.fingerprint = fingerprint
    self.ice = ice
    self.isDTLSClient = isDTLSClient
  }
}

public struct AuthenticatedRTP: Sendable {
  let wirePacket: WebRTCRTPPacket
  public let bytes: [UInt8]
  public let payload: [UInt8]
  public let payloadType: UInt8
  public let sequenceNumber: UInt16
  public let timestamp: UInt32
  public let ssrc: UInt32
  public let marker: Bool
  init(_ packet: WebRTCRTPPacket) {
    wirePacket = packet
    bytes = packet.bytes
    payload = Array(packet.payload)
    let header = packet.layout.fixedHeader
    payloadType = header.payloadType
    sequenceNumber = header.sequenceNumber
    timestamp = header.timestamp
    ssrc = header.synchronizationSource
    marker = header.marker
  }
  public func unwrappingRTX(payloadType: UInt8, ssrc: UInt32) throws -> AuthenticatedRTP {
    AuthenticatedRTP(
      try wirePacket.unwrappingRTX(payloadType: payloadType, synchronizationSource: ssrc))
  }

}

public enum MediaTransportError: Error {
  case invalidPeer, unsupportedCodecs, invalidICE, noCandidates, invalidFingerprint, alreadyStarted,
    closed, timedOut
}

/// One ICE-nominated UDP path, mutually authenticated DTLS and SRTP generation.
public final class SecureMediaTransport: Sendable {
  public let localICE: MediaICEParameters
  public let localFingerprint: [UInt8]
  public let localPort: Int
  public let incomingRTP: AsyncStream<AuthenticatedRTP>
  public let incomingRTCP: AsyncStream<[UInt8]>
  private let rtpContinuation: AsyncStream<AuthenticatedRTP>.Continuation
  private let rtcpContinuation: AsyncStream<[UInt8]>.Continuation
  private let certificate: WebRTCCertificate
  private let wire: UDPWire
  private let state = Mutex(State())
  private struct State {
    var connection: WebRTCConnection?
    var started = false
    var closed = false
  }

  public init(bindHost: String = "0.0.0.0", port: Int = 0) async throws {
    certificate = try WebRTCCertificate.generateSelfSigned()
    localFingerprint = certificate.fingerprint.bytes
    let credentials = ICECredentials()
    localICE = MediaICEParameters(
      usernameFragment: credentials.localUfrag, password: credentials.localPassword)
    (incomingRTP, rtpContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(512))
    (incomingRTCP, rtcpContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    let wire = UDPWire(host: bindHost, port: port)
    try await wire.start()
    self.wire = wire
    guard let boundPort = await wire.localAddress?.port else {
      try await wire.close()
      throw MediaTransportError.invalidPeer
    }
    localPort = boundPort
  }

  deinit {
    state.withLock { $0.connection }?.close()
    rtpContinuation.finish()
    rtcpContinuation.finish()
    let wire = wire
    Task { try? await wire.close() }
  }

  public func connect(
    to remote: RemoteMediaPeer, payloadTypes: [UInt8], controllingICE: Bool = true,
    timeout: Duration = .seconds(15)
  ) async throws {
    guard remote.fingerprint.count == 32, (1...65535).contains(remote.port),
      !payloadTypes.isEmpty, payloadTypes.allSatisfy({ $0 < 128 })
    else {
      throw MediaTransportError.invalidPeer
    }
    try state.withLock {
      guard !$0.closed else { throw MediaTransportError.closed }
      guard !$0.started else { throw MediaTransportError.alreadyStarted }
      $0.started = true
    }
    do {
      let address = try SocketAddress(ipAddress: remote.host, port: remote.port)
      let fingerprint = CertificateFingerprint(algorithm: .sha256, bytes: remote.fingerprint)
      let credentials = ICECredentials(
        localUfrag: localICE.usernameFragment, localPassword: localICE.password,
        remoteUfrag: remote.ice.usernameFragment, remotePassword: remote.ice.password)
      let ice =
        controllingICE
        ? WebRTCICEConfiguration.controlling(credentials: credentials)
        : .lite(credentials: credentials)
      let media = try WebRTCMediaConfiguration(
        rtpPayloadTypes: payloadTypes, allowsReducedSizeRTCP: true, dataChannelsEnabled: false)
      let connection: WebRTCConnection
      if remote.isDTLSClient {
        connection = try WebRTCConnection.asServer(
          certificate: certificate, remoteFingerprint: fingerprint, iceConfiguration: ice,
          mediaConfiguration: media, sendHandler: { [wire] in wire.admit($0) })
      } else {
        connection = try WebRTCConnection.asClient(
          certificate: certificate, remoteFingerprint: fingerprint, iceConfiguration: ice,
          mediaConfiguration: media, sendHandler: { [wire] in wire.admit($0) })
      }
      try state.withLock {
        guard !$0.closed else {
          connection.close()
          throw MediaTransportError.closed
        }
        $0.connection = connection
      }
      connection.setRTPHandler { [rtpContinuation] packet in
        rtpContinuation.yield(AuthenticatedRTP(packet))
      }
      connection.setRTCPHandler { [rtcpContinuation] packet in rtcpContinuation.yield(packet.bytes)
      }
      try wire.attach(connection, remote: address)
      try await connection.establishICEConnectivity(timeout: timeout)
      try Task.checkCancellation()
      // A controlled endpoint can receive ClientHello while the controlling peer's check completes.
      if connection.state == .new || connection.state == .connecting { try connection.start() }
      let deadline = ContinuousClock.now.advanced(by: timeout)
      while !connection.isMediaReady {
        try Task.checkCancellation()
        if let failure = connection.terminalFailure { throw failure }
        guard connection.state != .closed else { throw MediaTransportError.closed }
        guard ContinuousClock.now < deadline else { throw MediaTransportError.timedOut }
        try await Task.sleep(for: .milliseconds(10))
      }
    } catch {
      try? await close()
      throw error
    }
  }

  public var isConnected: Bool {
    state.withLock { !$0.closed && $0.connection?.isMediaReady == true }
  }

  public func sendRTP(_ packet: consuming [UInt8]) throws {
    guard let connection = state.withLock({ $0.closed ? nil : $0.connection }) else {
      throw MediaTransportError.closed
    }
    try connection.sendRTP(packet)
  }

  public func sendRTCP(_ packet: consuming [UInt8]) throws {
    guard let connection = state.withLock({ $0.closed ? nil : $0.connection }) else {
      throw MediaTransportError.closed
    }
    try connection.sendRTCP(packet)
  }

  public func close() async throws {
    let connection = state.withLock { state -> WebRTCConnection? in
      state.closed = true
      let connection = state.connection
      state.connection = nil
      return connection
    }
    connection?.close()
    rtpContinuation.finish()
    rtcpContinuation.finish()
    try await wire.close()
  }
}
