import Foundation
import HTTPClient
import HTTPTypes
import HTTPTypesFoundation

extension Client {
  /// Executes the Web SDK's observed form POST to `/api/v1/wc/info`.
  ///
  /// Low-level fields are explicit. Prefer `authenticate` and `join` for normal use.
  public func fetchMeetingInfo(fields: [String: String]) async throws -> MeetingInfoResponse {
    let endpoint = baseURL.appending(path: "api/v1/wc/info")
    try validateEndpoint(endpoint, schemes: ["https"])
    let request = HTTPRequest(
      method: .post,
      url: endpoint,
      headerFields: [.contentType: "application/x-www-form-urlencoded"]
    )
    let (data, response) = try await httpClient.execute(
      for: request, from: FormEncoding.encode(fields)
    )
    guard (200..<300).contains(response.status.code) else {
      throw CommunicationError.httpStatus(response.status.code)
    }
    return try JSONDecoder().decode(MeetingInfoResponse.self, from: data)
  }
}

/// Preserves unknown result fields until their semantics are established.
public struct MeetingInfoResponse: Sendable, Hashable, Decodable {
  public var status: Bool
  public var errorCode: Int?
  public var errorMessage: String?
  public var result: JSONValue?
}

enum FormEncoding {
  static func encode(_ fields: [String: String]) -> Data {
    Data(
      fields.sorted { $0.key < $1.key }
        .map { escape($0.key) + "=" + escape($0.value) }
        .joined(separator: "&").utf8
    )
  }

  private static func escape(_ string: String) -> String {
    let hex = Array("0123456789ABCDEF".utf8)
    let bytes: [UInt8] = string.utf8.flatMap { byte -> [UInt8] in
      return switch byte {
      case 65...90, 97...122, 48...57, 42, 45, 46, 95: [byte]
      case 32: [43]
      default: [37, hex[Int(byte >> 4)], hex[Int(byte & 15)]]
      }
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}
