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
    let auth = try result.requiredString("auth")
    let timestamp = try result.requiredString("ts")
    let meetingID = try result.requiredString("mid")
    let tid = try result.requiredString("tid")
    let options = try result.decodeJSON(MeetingOptions.self, forKey: "meetingOptions")
    var candidates: [(String, String)] = []
    if options.isEnableGeoFenceRWC == true {
      let entries = try result.decodeJSON([GeoRWC].self, forKey: "encryptedGEORWC")
      candidates = entries.map { ($0.rwc, $0.rwcToken) }
    } else {
      candidates = try result.jsonObject("encryptedRWC").sorted { $0.key < $1.key }.map {
        guard case .string(let token) = $0.value else {
          throw AuthenticationError.malformedResponse
        }
        return ($0.key, token)
      }
    }
    guard !candidates.isEmpty else { throw AuthenticationError.malformedResponse }
    var lastError: any Error = AuthenticationError.malformedResponse
    for (host, token) in candidates {
      do {
        var ping = try zoomEndpoint(
          host: host, path: "/wc/ping/\(request.meetingNumber)", scheme: "https")
        let mediaOption =
          webRTCMedia
          ? result["webclientFeatureOptions"]?.stringValue?.reversed().dropFirst(16).first.map(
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
          "trackAuth": result["track_auth"]?.stringValue ?? "",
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
          "mpwd": result["passWord"]?.stringValue ?? request.password,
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
          "sign": .string(try result.requiredString("sign")),
          "dn2": .string(base64URL(request.displayName)),
          "mpwd": .string(encodeURIComponent(result["passWord"]?.stringValue ?? request.password)),
          "mid": .string(meetingID),
          "auth": .string(auth),
          "ts": .string(timestamp),
          "tid": .string(tid),
          "trackAuth": result["track_auth"] ?? .string(""),
          "email": .string(encodeURIComponent(request.email)),
          "zak": request.zak.map(JSONValue.string) ?? .null,
          "tk": .string(result["tk"]?.stringValue ?? ""),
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

extension Dictionary where Key == String, Value == JSONValue {
  func requiredString(_ key: String) throws -> String {
    guard let string = self[key]?.stringValue, !string.isEmpty else {
      throw AuthenticationError.malformedResponse
    }
    return string
  }

  func decodedJSON(_ key: String) throws -> JSONValue {
    guard let value = self[key] else { throw AuthenticationError.malformedResponse }
    if case .string(let string) = value {
      return try JSONDecoder().decode(JSONValue.self, from: Data(string.utf8))
    }
    return value
  }

  func jsonObject(_ key: String) throws -> [String: JSONValue] {
    guard case .object(let value) = try decodedJSON(key) else {
      throw AuthenticationError.malformedResponse
    }
    return value
  }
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
