import Testing

@testable import ZoomMediaTransport

@Test func actualUDPAuthenticatesBothDirectionsForVideoAndAudio() async throws {
  let left = try await SecureMediaTransport(bindHost: "127.0.0.1")
  let right = try await SecureMediaTransport(bindHost: "127.0.0.1")
  do {
    async let a: Void = left.connect(
      to: RemoteMediaPeer(
        host: "127.0.0.1", port: right.localPort, fingerprint: right.localFingerprint,
        ice: right.localICE, isDTLSClient: false), payloadTypes: [96, 97, 111])
    async let b: Void = right.connect(
      to: RemoteMediaPeer(
        host: "127.0.0.1", port: left.localPort, fingerprint: left.localFingerprint,
        ice: left.localICE, isDTLSClient: true), payloadTypes: [96, 97, 111], controllingICE: false)
    try await a
    try await b
    #expect(left.isConnected && right.isConnected)
    for source in [left, right] {
      try source.sendRTP([0x80, 96, 0, 1, 0, 0, 0, 1, 0, 0, 0, 7, 0x65, 1, 2, 3])
      try source.sendRTP([0x80, 111, 0, 1, 0, 0, 0, 2, 0, 0, 0, 8, 0xf8, 0xff, 0xfe])
      try source.sendRTP([0x80, 97, 0, 1, 0, 0, 0, 1, 0, 0, 0, 9, 0, 1, 0x65, 1, 2, 3])
    }
    for target in [left, right] {
      let packets = try await withThrowingTaskGroup(of: [AuthenticatedRTP].self) { group in
        group.addTask {
          var received: [AuthenticatedRTP] = []
          for await packet in target.incomingRTP {
            received.append(packet)
            if received.count == 3 { return received }
          }
          return received
        }
        group.addTask {
          try await Task.sleep(for: .seconds(5))
          throw MediaTransportError.timedOut
        }
        defer { group.cancelAll() }
        return try await group.next()!
      }
      #expect(packets.map(\.payloadType) == [96, 111, 97])
      #expect(packets.map(\.ssrc) == [7, 8, 9])
      let repaired = try packets[2].unwrappingRTX(payloadType: 96, ssrc: 7)
      #expect(repaired.payload == packets[0].payload)
      #expect(repaired.sequenceNumber == packets[0].sequenceNumber)
      #expect(repaired.ssrc == packets[0].ssrc)

    }
    try await left.close()
    try await right.close()
    #expect(!left.isConnected && !right.isConnected)
  } catch {
    try? await left.close()
    try? await right.close()
    throw error
  }
}
