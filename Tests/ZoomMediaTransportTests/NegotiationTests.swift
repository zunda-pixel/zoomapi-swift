import Foundation
import Testing

@testable import ZoomMediaTransport

private func answer(_ extra: [String] = []) -> String {
  ([
    "v=0", "a=group:BUNDLE 0 1", "a=ice-ufrag:localPeer", "a=ice-pwd:abcdefghijklmnopqrstuvwx",
    "a=fingerprint:sha-256 " + Array(repeating: "AB", count: 32).joined(separator: ":"),
    "a=setup:active", "m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=mid:0", "a=rtpmap:111 opus/48000/2",
    "a=candidate:1 1 udp 100 127.0.0.1 4000 typ host", "m=video 9 UDP/TLS/RTP/SAVPF 96", "a=mid:1",
    "a=rtpmap:96 H264/90000",
  ] + extra).joined(separator: "\r\n") + "\r\n"
}

@Test func mediaAnswerWithCRLFSelectsAuthenticatedBundledPeer() throws {
  let peer = try MediaNegotiation.remotePeer(from: answer())
  #expect(peer.host == "127.0.0.1")
  #expect(peer.port == 4000)
  #expect(peer.fingerprint == Array(repeating: 0xab, count: 32))
  #expect(peer.isDTLSClient)
}

@Test(arguments: [
  "a=ice-pwd:anotherDifferentPassword", "a=setup:passive", "a=fingerprint:sha-256 broken",
])
func conflictingBundledSecurityParametersAreRejected(line: String) throws {
  let prefix = String(line.prefix { $0 != ":" }) + ":"
  let base = try #require(answer().components(separatedBy: "\r\n").first { $0.hasPrefix(prefix) })
  let invalid = answer().replacingOccurrences(
    of: "a=mid:0", with: "a=mid:0\r\n" + base + "\r\n" + line)
  #expect(throws: (any Error).self) { try MediaNegotiation.remotePeer(from: invalid) }
}

@Test func dataChannelOnlyDescriptionCannotStandInForMedia() {
  #expect(throws: (any Error).self) {
    try MediaNegotiation.remotePeer(
      from: answer().replacingOccurrences(of: "a=rtpmap:96 H264/90000", with: "a=sctp-port:5000"))
  }
}
