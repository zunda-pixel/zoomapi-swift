public import Foundation
import HTTPClient
import HTTPTypes
import HTTPTypesFoundation

/// Authorized signaling configuration. Treat it as a credential, not diagnostic output.
public struct AuthorizedMeeting: Sendable {
  let endpoint: URL
  let launchParameters: [String: JSONValue]
  public var signalingHost: String? { endpoint.host }
}

extension Client {
  public func resolveMeeting(
    _ response: MeetingInfoResponse, request: MeetingJoinRequest, webRTCMedia: Bool = false,
    excludingRWGHosts: Set<String> = []
  ) async throws -> AuthorizedMeeting {
    guard response.status, case .object(let result) = response.result else {
      throw AuthenticationError.rejected(code: response.errorCode)
    }
    if case .object(let rs) = result["rsRes"], rs["status"] == .bool(false) {
      throw AuthenticationError.rejected(code: rs["errorCode"]?.integerValue.map(Int.init))
    }
    let routing = try JSONDecoder().decode(
      RoutingCredentials.self, from: JSONEncoder().encode(result))
    guard
      ![routing.auth, routing.ts, routing.mid, routing.tid, routing.sign].contains(where: \.isEmpty)
    else { throw AuthenticationError.malformedResponse }
    let auth = routing.auth
    let timestamp = routing.ts
    let meetingID = routing.mid
    let tid = routing.tid
    let options = try result.decodeJSON(MeetingOptions.self, forKey: "meetingOptions")
    var candidates: [(String, String)] = []
    if options.isEnableGeoFenceRWC == true {
      let entries = try result.decodeJSON([GeoRWC].self, forKey: "encryptedGEORWC")
      candidates = entries.map { ($0.rwc, $0.rwcToken) }
    } else {
      candidates = try result.decodeJSON([String: String].self, forKey: "encryptedRWC")
        .sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    guard !candidates.isEmpty else { throw AuthenticationError.malformedResponse }
    var lastError: any Error = AuthenticationError.malformedResponse
    for (host, token) in candidates {
      do {
        var ping = try zoomEndpoint(
          host: host, path: "/wc/ping/\(request.meetingNumber)", scheme: "https")
        let mediaOption =
          webRTCMedia
          ? routing.webclientFeatureOptions?.reversed().dropFirst(16).first.map(
            String.init) ?? "0"
          : "0"
        ping.queryItems = [
          .init(name: "ts", value: timestamp),
          .init(name: "auth", value: auth),
          .init(name: "rwcToken", value: token),
          .init(name: "dmz", value: "1"),
          .init(name: "option", value: mediaOption),
          .init(name: "tid", value: tid),
        ]
        let url = try ping.encodedQueryURL()
        let (data, http) = try await httpClient.execute(
          for: HTTPRequest(method: .get, url: url, headerFields: [.cacheControl: "no-cache"]),
          from: nil)
        guard (200..<300).contains(http.status.code) else {
          throw CommunicationError.httpStatus(http.status.code)
        }
        let server = try JSONDecoder().decode(RWCPingResponse.self, from: data)
        let rwg = server.rwg
        if excludingRWGHosts.contains(rwg.lowercased()) {
          lastError = MeetingSessionError.webRTCUnavailable
          continue
        }
        var endpoint = try zoomEndpoint(
          host: rwg, path: "/wc/api/\(request.meetingNumber)", scheme: "wss")
        var query: [String: String] = [
          "dn2": base64URL(request.displayName),
          "auth": auth,
          "trackAuth": routing.trackAuth ?? "",
          "mid": meetingID,
          "tid": tid,
          "lang": request.language,
          "ts": timestamp,
          "ZM-CID": UUID().uuidString,
          "customer_key": "",
          "cfs": "0",
          "islch": "1",
          "browser": "Swift",
          "as_type": webRTCMedia ? "2" : "0",
          "clientCaps": webRTCMedia ? "524352" : "0",
          "clientCapsEx": "2",
          "clientCaps3": "0",
          "useWBVideo": webRTCMedia ? "1" : "0",
          "isCamera": "0",
          "clientOS": "mac",
          "audioFeature": webRTCMedia ? "4" : "0",
          "supportPS": "0",
          "jscv": "6.10.5",
          "wccv": "6.10.5",
          "mpwd": routing.passWord ?? request.password,
        ]
        if webRTCMedia { query["useABAudio"] = "3" }
        if let rwcAuth = server.rwcAuth {
          query["rwcAuth"] = rwcAuth
        } else {
          query["rwcToken"] = server.rwcToken ?? token
        }
        endpoint.queryItems = query.sorted { $0.key < $1.key }.map {
          .init(name: $0.key, value: $0.value)
        }
        let launch: [String: JSONValue] = [
          "signType": .string("sdk"),
          "sign": .string(routing.sign),
          "dn2": .string(base64URL(request.displayName)),
          "mpwd": .string(encodeURIComponent(routing.passWord ?? request.password)),
          "mid": .string(meetingID),
          "auth": .string(auth),
          "ts": .string(timestamp),
          "tid": .string(tid),
          "trackAuth": .string(routing.trackAuth ?? ""),
          "email": .string(encodeURIComponent(request.email)),
          "zak": request.zak.map(JSONValue.string) ?? .null,
          "tk": .string(routing.tk ?? ""),
        ]
        return AuthorizedMeeting(endpoint: try endpoint.encodedQueryURL(), launchParameters: launch)
      } catch is CancellationError { throw CancellationError() } catch {
        try Task.checkCancellation()
        lastError = error
      }
    }
    throw lastError
  }
}

func zoomEndpoint(host: String, path: String, scheme: String) throws -> URLComponents {
  // Server-provided hosts receive authorization material. Restrict them to Zoom.
  guard let authority = URLComponents(string: "\(scheme)://\(host)"),
    let hostname = authority.host?.lowercased(),
    hostname == "zoom.us" || hostname.hasSuffix(".zoom.us"),
    authority.user == nil, authority.password == nil, authority.path.isEmpty,
    authority.query == nil, authority.fragment == nil, authority.port == nil
  else { throw CommunicationError.invalidEndpoint }
  var url = authority
  url.path = path
  return url
}

func base64URL(_ value: String) -> String {
  Data(value.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

extension JSONValue {
  var stringValue: String? { if case .string(let value) = self { value } else { nil } }
  var integerValue: Int64? { if case .integer(let value) = self { value } else { nil } }
}

extension Optional {
  func unwrap() throws -> Wrapped {
    guard let value = self else { throw AuthenticationError.malformedResponse }
    return value
  }
}

extension URLComponents {
  /// Zoom parses query strings as form data, where an unescaped plus is a space.
  func encodedQueryURL() throws -> URL {
    var components = self
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(
      of: "+", with: "%2B")
    return try components.url.unwrap()
  }
}

private struct MeetingOptions: Decodable {
  let isEnableGeoFenceRWC: Bool?
}

private struct GeoRWC: Decodable {
  let rwc: String
  let rwcToken: String
}

private struct RWCPingResponse: Decodable {
  let rwg: String
  let rwcAuth: String?
  let rwcToken: String?
}

extension Dictionary where Key == String, Value == JSONValue {
  func decodeJSON<Decoded: Decodable>(_ type: Decoded.Type, forKey key: String) throws -> Decoded {
    guard let value = self[key] else { throw AuthenticationError.malformedResponse }
    let data: Data
    if case .string(let string) = value {
      data = Data(string.utf8)
    } else {
      data = try JSONEncoder().encode(value)
    }
    return try JSONDecoder().decode(type, from: data)
  }
}

private struct RoutingCredentials: Decodable {
  enum CodingKeys: String, CodingKey {
    case auth, ts, mid, tid, sign, passWord, webclientFeatureOptions, tk
    case trackAuth = "track_auth"
  }

  let auth: String
  let ts: String
  let mid: String
  let tid: String
  let sign: String
  let passWord: String?
  let trackAuth: String?
  let webclientFeatureOptions: String?
  let tk: String?
}
