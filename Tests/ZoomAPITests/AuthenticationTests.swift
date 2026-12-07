import Foundation
import JWTKit
import Testing

@testable import ZoomAPI

@Test func jwtHasZoomClaimsAndValidHS256Signature() async throws {
  let credentials = try MeetingJWT(
    clientID: "test-client", clientSecret: String(repeating: "a", count: 32))
  let issued = Date(timeIntervalSince1970: 2_000_000_000)
  let token = try await credentials.sign(meetingNumber: "12345678901", issuedAt: issued)
  let parts = token.split(separator: ".")
  #expect(parts.count == 3)
  let header = try JSONDecoder().decode(
    [String: String].self, from: decodeBase64URL(String(parts[0])))
  #expect(header["alg"] == "HS256")
  #expect(header["typ"] == "JWT")
  let keys = JWTKeyCollection()
  await keys.add(hmac: HMACKey(from: String(repeating: "a", count: 32)), digestAlgorithm: .sha256)
  let payload = try await keys.verify(token, as: MeetingJWTPayload.self)
  #expect(payload.appKey == "test-client")
  #expect(payload.mn == "12345678901")
  #expect(payload.role == .participant)
  #expect(payload.iat == 2_000_000_000)
  #expect(payload.exp == 2_000_007_200)
  #expect(payload.tokenExp == payload.exp)
  let wrongKey = JWTKeyCollection()
  await wrongKey.add(
    hmac: HMACKey(from: String(repeating: "b", count: 32)), digestAlgorithm: .sha256)
  await #expect(throws: (any Error).self) {
    try await wrongKey.verify(token, as: MeetingJWTPayload.self)
  }
  let altered =
    String(parts[0]) + "."
    + Data(
      #"{"appKey":"test-client","mn":"12345678901","role":1,"iat":2000000000,"exp":2000007200,"tokenExp":2000007200}"#
        .utf8
    ).base64EncodedString().replacingOccurrences(of: "=", with: "") + "." + parts[2]
  await #expect(throws: (any Error).self) {
    try await keys.verify(altered, as: MeetingJWTPayload.self)
  }
}

@Test(arguments: [1799, 172801, -1])
func rejectsInvalidJWTLifetime(lifetime: Int) async throws {
  let credentials = try MeetingJWT(clientID: "id", clientSecret: String(repeating: "a", count: 32))
  await #expect(throws: AuthenticationError.invalidLifetime) {
    try await credentials.sign(meetingNumber: "12345678901", lifetime: lifetime)
  }
}

@Test(arguments: ["", "123/evil", "１２３４５６７８９０１"])
func rejectsInvalidMeetingNumber(number: String) async throws {
  let credentials = try MeetingJWT(clientID: "id", clientSecret: String(repeating: "a", count: 32))
  await #expect(throws: AuthenticationError.invalidMeetingNumber) {
    try await credentials.sign(meetingNumber: number)
  }
}

@Test func rejectsEmptyCredentials() {
  #expect(throws: AuthenticationError.emptyCredentials) {
    try MeetingJWT(clientID: "", clientSecret: "secret")
  }
  #expect(throws: AuthenticationError.emptyCredentials) {
    try MeetingJWT(clientID: "id", clientSecret: "")
  }
}

@Test func rejectsShortHMACKeyBeforeCallingJWTKit() {
  #expect(throws: AuthenticationError.invalidSecretLength) {
    try MeetingJWT(clientID: "id", clientSecret: "short")
  }
}

@Test(arguments: [
  "evil.example", "zoom.us.evil.example", "user@zoom.us", "zoom.us/path", "zoom.us?x=1",
])
func rejectsServerHostsOutsideZoom(host: String) {
  #expect(throws: CommunicationError.invalidEndpoint) {
    try zoomEndpoint(host: host, path: "/wc/ping/123", scheme: "https")
  }
}

private func decodeBase64URL(_ value: String) throws -> Data {
  let padded =
    value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    + String(repeating: "=", count: (4 - value.count % 4) % 4)
  return try #require(Data(base64Encoded: padded))
}
