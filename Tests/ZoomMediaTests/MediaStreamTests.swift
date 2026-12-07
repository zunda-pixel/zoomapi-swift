import Foundation
import Testing
import ZoomAPI

@testable import ZoomMedia

@Test func requestKeepsDistinctParticipantAndMidAssociations() throws {
  let request = try MediaStreamRequest([
    "stream_request_msg_index": .integer(12),
    "associate": .array([
      .object([
        "media_type": .string("MainVideo"), "mid": .string("6"),
        "user_id": .object(["node_id": .integer(2048), "is_current": .integer(1)]),
      ]),
      .object([
        "media_type": .string("MainVideo"), "mid": .string("7"),
        "user_id": .object(["node_id": .integer(3072), "is_current": .integer(1)]),
      ]),
    ]),
  ])
  #expect(request.associate.map(\.mid) == ["6", "7"])
  #expect(request.associate.map(\.userID) == [2048, 3072])
  #expect(request.create.isEmpty)
  #expect(request.delete.isEmpty)
}

@Test func nullOptionalListsAreEmpty() throws {
  let request = try MediaStreamRequest([
    "stream_request_msg_index": .integer(0),
    "associate": .array([
      .object(["media_type": .string("MainAudio"), "mid": .string("4")])
    ]), "delete": .null, "create": .null,
  ])
  #expect(request.associate.count == 1)
  #expect(request.delete.isEmpty)
  #expect(request.create.isEmpty)
}

@Test func staleParticipantIdentityIsDistinct() throws {
  let stream = try MediaStreamRequest.Stream(
    .object([
      "media_type": .string("MainVideo"), "mid": .string("6"),
      "user_id": .object(["node_id": .integer(2048), "is_current": .integer(0)]),
    ]), requiresMid: true)
  #expect(stream.userID == 2049)
}

@Test func malformedOrDuplicateStreamAssignmentIsRejected() {
  #expect(throws: MediaError.negotiationFailed) { try MediaStreamRequest([:]) }
  #expect(throws: MediaError.negotiationFailed) {
    try MediaStreamRequest([
      "stream_request_msg_index": .integer(1), "delete": .array([.integer(3)]),
    ])
  }
  let assignment: JSONValue = .object(["media_type": .string("MainVideo"), "mid": .string("6")])
  #expect(throws: MediaError.negotiationFailed) {
    try MediaStreamRequest([
      "stream_request_msg_index": .integer(1), "associate": .array([assignment, assignment]),
    ])
  }
}

private let answer = """
  v=0
  o=- 1 1 IN IP4 127.0.0.1
  s=-
  t=0 0
  a=group:BUNDLE 0 1
  m=audio 9 UDP/TLS/RTP/SAVPF 111
  c=IN IP4 0.0.0.0
  a=mid:0
  a=sendonly
  a=rtpmap:111 opus/48000/2
  m=video 9 UDP/TLS/RTP/SAVPF 96 97
  c=IN IP4 0.0.0.0
  a=mid:1
  a=sendonly
  a=rtpmap:96 H264/90000
  a=rtpmap:97 rtx/90000
  a=fmtp:97 apt=96
  a=msid:old-stream old-track
  a=ssrc:100 cname:old-stream
  """

@Test func dynamicVideoAdditionPreservesExistingSectionsAndCreatesDistinctSources() throws {
  var description = try MediaSessionDescription(answer)
  let template = try #require(description.sections.last)
  let first = try template.assigning(
    mid: "2",
    fields: [
      "media_type": .string("MainVideo"), "msid": .string("new-stream"),
      "ssrcs": .object(["rtp": .integer(200), "rtx": .integer(201), "flexfec": .integer(202)]),
    ])
  let second = try template.assigning(
    mid: "3",
    fields: [
      "media_type": .string("MainVideo"), "ssrcs": .object(["rtp": .integer(300)]),
    ])
  let offer = try MediaSessionDescription(
    answer
      + "\nm=video 9 UDP/TLS/RTP/SAVPF 96 97\na=mid:2\na=recvonly\nm=video 9 UDP/TLS/RTP/SAVPF 96 97\na=mid:3\na=recvonly\n"
  )
  try description.synchronize(with: offer, additions: ["2": first.0, "3": second.0], deleted: [])
  #expect(description.sections.count == 4)
  #expect(description.sections[1].lines.contains("a=ssrc:100 cname:old-stream"))
  #expect(description.sections[2].lines.contains("a=ssrc:200 cname:new-stream"))
  #expect(!description.sections[2].lines.contains { $0.contains("old-stream") })
  #expect(description.sections[3].lines.contains { $0.hasPrefix("a=ssrc:300 ") })
  #expect(description.session.contains("a=group:BUNDLE 0 1 2 3"))
  #expect(description.session.contains("o=- 1 2 IN IP4 127.0.0.1"))
  #expect(first.1["mid"] == .string("2"))
  #expect(second.1["mid"] == .string("3"))
}

@Test func removingOneSourceDoesNotRemoveOtherMedia() throws {
  var description = try MediaSessionDescription(answer)
  let offer = description
  try description.synchronize(with: offer, additions: [:], deleted: ["1"])
  #expect(description.sections[1].rejected)
  #expect(description.sections[1].lines.contains("a=inactive"))
  #expect(!description.sections[0].rejected)
}

@Test func invalidSDPAndInjectedStreamNamesAreRejected() throws {
  #expect(throws: MediaError.negotiationFailed) {
    try MediaSessionDescription("v=0\nm=video 9 UDP/TLS/RTP/SAVPF 96\n")
  }
  let template = try #require(MediaSessionDescription(answer).sections.last)
  #expect(throws: MediaError.negotiationFailed) {
    try template.assigning(mid: "2", fields: ["msid": .string("unsafe\r\na=mid:other")])
  }
  #expect(throws: MediaError.negotiationFailed) {
    try template.assigning(mid: "2", fields: ["ssrcs": .object(["rtp": .integer(-1)])])
  }
}

@Test func associationRetainsAllocatedSSRCAndInitialSDPSource() throws {
  let created = try MediaStreamRequest.Stream(
    .object([
      "media_type": .string("MainVideo"), "mid": .string("7"),
      "ssrcs": .object(["rtp": .integer(1234)]),
    ]), requiresMid: true)
  let associated = try MediaStreamRequest.Stream(
    .object([
      "media_type": .string("MainVideo"), "mid": .string("7"),
      "user_id": .object(["node_id": .integer(2048)]),
    ]), requiresMid: true)
  let merged = try associated.merging(previous: created, section: nil)
  #expect(merged.fields["ssrcs"] == created.fields["ssrcs"])
  #expect(merged.userID == 2048)
  let section = MediaSessionDescription.Section(lines: [
    "m=video 9 UDP/TLS/RTP/SAVPF 96", "a=mid:7", "a=ssrc:4567 cname:source",
  ])
  let initial = try associated.merging(previous: nil, section: section)
  #expect(initial.fields["ssrcs"] == .object(["rtp": .integer(4567)]))
}
