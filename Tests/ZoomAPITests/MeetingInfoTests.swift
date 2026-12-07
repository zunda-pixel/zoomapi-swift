import Foundation
import HTTPClient
import HTTPTypes
import HTTPTypesFoundation
import Testing

@testable import ZoomAPI

private struct StubHTTPClient: HTTPClientProtocol {
  var handler: @Sendable (HTTPRequest, Data?) throws -> (Data, HTTPResponse)

  func execute(for request: HTTPRequest, from body: Data?) async throws -> (Data, HTTPResponse) {
    try handler(request, body)
  }
}

@Test func fetchMeetingInfoUsesObservedFormRequest() async throws {
  let http = StubHTTPClient { request, body in
    #expect(request.method == .post)
    #expect(request.url?.absoluteString == "https://zoom.us/api/v1/wc/info")
    #expect(request.headerFields[.contentType] == "application/x-www-form-urlencoded")
    let body = try #require(body)
    #expect(
      String(data: body, encoding: .utf8)
        == "passWord=a%2Bb%26%25&userName=%E5%90%8D+%7E")
    return (
      Data(#"{"status":true,"result":{"unknown":null,"id":9007199254740993}}"#.utf8),
      HTTPResponse(status: .ok)
    )
  }
  let response = try await MeetingClient(httpClient: http).fetchMeetingInfo(
    fields: ["userName": "名 ~", "passWord": "a+b&%"]
  )
  #expect(response.status)
  #expect(response.result == .object(["unknown": .null, "id": .integer(9_007_199_254_740_993)]))
}

@Test func apiRejectionIsDistinctFromTransportSuccess() async throws {
  let http = StubHTTPClient { _, _ in
    (
      Data(
        #"{"status":false,"errorCode":-1,"errorMessage":"500 Internal Server Error","result":null}"#
          .utf8),
      HTTPResponse(status: .ok)
    )
  }
  let response = try await MeetingClient(httpClient: http).fetchMeetingInfo(fields: [:])
  #expect(!response.status)
  #expect(response.errorCode == -1)
  #expect(response.result == nil)
}

@Test func httpErrorDoesNotBecomeADecodingError() async throws {
  let http = StubHTTPClient { _, _ in
    (Data("not JSON".utf8), HTTPResponse(status: .tooManyRequests))
  }
  await #expect(throws: CommunicationError.httpStatus(429)) {
    try await MeetingClient(httpClient: http).fetchMeetingInfo(fields: [:])
  }
}

@Test func invalidJSONRemainsADecodingError() async throws {
  let http = StubHTTPClient { _, _ in
    (Data("not JSON".utf8), HTTPResponse(status: .ok))
  }
  await #expect(throws: DecodingError.self) {
    try await MeetingClient(httpClient: http).fetchMeetingInfo(fields: [:])
  }
}

@Test func transportErrorPropagates() async throws {
  let http = StubHTTPClient { _, _ in throw URLError(.timedOut) }
  await #expect(throws: URLError(.timedOut)) {
    try await MeetingClient(httpClient: http).fetchMeetingInfo(fields: [:])
  }
}

@Test(arguments: ["http://zoom.us", "https://user:secret@zoom.us", "https://zoom.us/#fragment"])
func rejectsInvalidHTTPEndpoint(base: String) async throws {
  let http = StubHTTPClient { _, _ in
    Issue.record("Invalid endpoint reached transport")
    return (Data(), HTTPResponse(status: .ok))
  }
  await #expect(throws: CommunicationError.invalidEndpoint) {
    try await MeetingClient(httpClient: http, baseURL: #require(URL(string: base)))
      .fetchMeetingInfo(fields: [:])
  }
}

@Test func authenticationSignsJWTAndEncodesPasswordTwice() async throws {
  let http = StubHTTPClient { _, body in
    let body = try #require(body)
    let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
    let items = try #require(URLComponents(string: "https://zoom.us/?" + text)?.queryItems)
    let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    #expect(fields["apiKey"] == "test-client")
    #expect(fields["signatureType"] == "sdk")
    #expect(fields["passWord"] == "a%2Bb%26")
    #expect(fields["meetingNumber"] == "12345678901")
    #expect(fields["signature"]?.split(separator: ".").count == 3)
    return (Data(#"{"status":true,"result":{}}"#.utf8), HTTPResponse(status: .ok))
  }
  let credentials = try MeetingJWT(
    clientID: "test-client", clientSecret: String(repeating: "a", count: 32))
  let response = try await MeetingClient(httpClient: http).authenticate(
    MeetingJoinRequest(meetingNumber: "12345678901", displayName: "Test", password: "a+b&"),
    credentials: credentials
  )
  #expect(response.status)
}

@Test(arguments: [true, false], [true, false])
func resolvesAuthorizedRouteWithoutOfficialSDK(geoFence: Bool, embeddedAsString: Bool) async throws
{
  let http = StubHTTPClient { request, body in
    #expect(request.method == .get)
    #expect(request.url?.host == "rwc.test.zoom.us")
    #expect(request.url?.path == "/wc/ping/12345678901")
    #expect(body == nil)
    let query =
      URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems
      ?? []
    #expect(query.contains(.init(name: "rwcToken", value: "opaque+token")))
    return (
      Data(#"{"rwg":"rwg.test.zoom.us","rwcAuth":"route-auth"}"#.utf8), HTTPResponse(status: .ok)
    )
  }
  func embedded(_ value: JSONValue) throws -> JSONValue {
    if embeddedAsString {
      return .string(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }
    return value
  }
  let response = MeetingInfoResponse(
    status: true,
    result: .object([
      "auth": .string("auth"), "ts": .string("timestamp"), "mid": .string("meeting-id"),
      "tid": .string("tracking-id"), "sign": .string("signature"), "passWord": .string("pass+word"),
      "track_auth": .string("tracking-auth"),
      "unknown": .object(["preserved": .bool(true)]),
      "meetingOptions": try embedded(.object(["isEnableGeoFenceRWC": .bool(geoFence)])),
      "encryptedGEORWC": try embedded(
        .array([
          .object(["rwc": .string("rwc.test.zoom.us"), "rwcToken": .string("opaque+token")])
        ])),
      "encryptedRWC": try embedded(.object(["rwc.test.zoom.us": .string("opaque+token")])),
    ]))
  let meeting = try await MeetingClient(httpClient: http).resolveMeeting(
    response, request: MeetingJoinRequest(meetingNumber: "12345678901", displayName: "Test")
  )
  #expect(meeting.endpoint.scheme == "wss")
  #expect(meeting.endpoint.host == "rwg.test.zoom.us")
  #expect(meeting.endpoint.path == "/wc/api/12345678901")
  #expect(meeting.launchParameters["mpwd"] == .string("pass%2Bword"))
  #expect(meeting.launchParameters["sign"] == .string("signature"))
}
