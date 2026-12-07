import Foundation
import Testing

@testable import ZoomAPI

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

@Test func observedRWGCommandShapes() {
  #expect(RWGCommand.heartbeat.message(sequence: 2) == ["evt": .integer(0), "seq": .integer(2)])
  #expect(
    RWGCommand.join(meetingToken: "synthetic-token").message(sequence: 3) == [
      "evt": .integer(4097), "seq": .integer(3),
      "body": .object(["meetingtoken": .string("synthetic-token")]),
    ])
  #expect(
    RWGCommand.leave.message(sequence: 4) == [
      "evt": .integer(4103), "seq": .integer(4), "body": .object([:]),
    ])
}

@Test func jsonRoundTripPreservesUnknownFields() throws {
  let json = Data(
    #"{"evt":90000,"body":{"future":[true,null,1.5,"文字"],"id":9007199254740993}}"#.utf8)
  let value = try JSONDecoder().decode(JSONValue.self, from: json)
  #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value)) == value)
}

@Test(arguments: ["ws://zoom.us/wc", "https://zoom.us/wc", "wss://user:secret@zoom.us/wc"])
func rejectsInvalidWebSocketEndpoint(endpoint: String) throws {
  #expect(throws: CommunicationError.invalidEndpoint) {
    try RWGConnection(endpoint: #require(URL(string: endpoint)))
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func loopbackHTTPAndWebSocket() async throws {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
  let session = URLSession(configuration: .ephemeral)
  defer { session.invalidateAndCancel() }
  let info = try await MeetingClient(httpClient: session, baseURL: base).fetchMeetingInfo(
    fields: ["userName": "Swift 調査", "passWord": "a+b&%"]
  )
  #expect(info.status)
  #expect(
    info.result
      == .object([
        "userName": .string("Swift 調査"), "passWord": .string("a+b&%"),
      ]))

  let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/rwg"))
  let connection = try RWGConnection(endpoint: endpoint)
  #expect(try await connection.send(.heartbeat) == 2)
  #expect(try await connection.receive() == .json(["evt": .integer(0), "seq": .integer(2)]))
  #expect(try await connection.send(.join(meetingToken: "synthetic-token")) == 3)
  #expect(
    try await connection.receive()
      == .json(RWGCommand.join(meetingToken: "synthetic-token").message(sequence: 3)))
  #expect(try await connection.send(.leave) == 4)
  #expect(try await connection.receive() == .json(RWGCommand.leave.message(sequence: 4)))
  #expect(try await connection.receive() == .binary(Data([0, 1, 255])))
  await connection.close()
  await connection.close()
  await #expect(throws: CommunicationError.closed) { try await connection.send(.heartbeat) }
  await #expect(throws: CommunicationError.closed) { try await connection.receive() }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func malformedMessageClosesConnection() async throws {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/malformed"))
  let connection = try RWGConnection(endpoint: endpoint)
  await #expect(throws: DecodingError.self) { try await connection.receive() }
  await #expect(throws: CommunicationError.closed) { try await connection.send(.heartbeat) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func cancellingReceiveClosesConnection() async throws {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/rwg"))
  let connection = try RWGConnection(endpoint: endpoint)
  #expect(try await connection.send(.heartbeat) == 2)
  _ = try await connection.receive()
  let pending = Task { try await connection.receive() }
  pending.cancel()
  await #expect(throws: (any Error).self) { try await pending.value }
  await #expect(throws: CommunicationError.closed) { try await connection.send(.heartbeat) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func concurrentSendsPreserveWireSequenceOrder() async throws {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/rwg"))
  let connection = try RWGConnection(endpoint: endpoint)
  try await withThrowingTaskGroup(of: Int64.self) { group in
    for _ in 0..<20 { group.addTask { try await connection.send(.heartbeat) } }
    var sequences: [Int64] = []
    for try await sequence in group { sequences.append(sequence) }
    #expect(sequences.sorted() == Array(2...21).map(Int64.init))
  }
  for sequence in 2...21 {
    #expect(
      try await connection.receive()
        == .json([
          "evt": .integer(0), "seq": .integer(Int64(sequence)),
        ]))
  }
  await connection.close()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func cancellingSendDoesNotWaitForWebSocketUpgrade() async throws {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/handshake-delay"))
  let connection = try RWGConnection(endpoint: endpoint)
  let pending = Task { try await connection.send(.heartbeat) }
  try await Task.sleep(for: .milliseconds(50))
  let cancelledAt = ContinuousClock.now
  pending.cancel()
  await #expect(throws: (any Error).self) { try await pending.value }
  #expect(cancelledAt.duration(to: .now) < .seconds(1))
  await connection.close()
}

@Test(
  .enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil),
  arguments: ["upgrade-eof", "upgrade-response-eof"])
func peerClosingDuringUpgradeFinishesReceive(path: String) async throws {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  for _ in 0..<10 {
    let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/\(path)"))
    let connection = try RWGConnection(endpoint: endpoint)
    let started = ContinuousClock.now
    let receive = Task { try await connection.receive() }
    let deadline = Task {
      try await Task.sleep(for: .seconds(2))
      await connection.close()
    }
    defer { deadline.cancel() }
    await #expect(throws: (any Error).self) { try await receive.value }
    #expect(started.duration(to: .now) < .seconds(1))
    await connection.close()
  }
}
