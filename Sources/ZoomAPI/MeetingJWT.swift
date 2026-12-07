public import Foundation
import JWTKit

public enum MeetingRole: Int, Sendable, Codable {
  case participant = 0
  case host = 1
}

/// Signs Meeting SDK JWTs. Keep the secret on a trusted server or local research host.
public struct MeetingJWT: Sendable {
  public let clientID: String
  private let secret: String

  public init(clientID: String, clientSecret: String) throws {
    guard !clientID.isEmpty, !clientSecret.isEmpty else {
      throw AuthenticationError.emptyCredentials
    }
    guard clientSecret.utf8.count >= 32 else { throw AuthenticationError.invalidSecretLength }
    self.clientID = clientID
    self.secret = clientSecret
  }

  /// Generates the cross-platform claims documented by Zoom, signed using HS256.
  public func sign(
    meetingNumber: String,
    role: MeetingRole = .participant,
    issuedAt: Date = .now,
    lifetime: Int = 7200
  ) async throws -> String {
    guard (1800...172800).contains(lifetime) else { throw AuthenticationError.invalidLifetime }
    guard !meetingNumber.isEmpty, meetingNumber.utf8.allSatisfy({ (48...57).contains($0) }) else {
      throw AuthenticationError.invalidMeetingNumber
    }
    let seconds = issuedAt.timeIntervalSince1970.rounded(.down)
    guard seconds.isFinite, seconds >= 0, seconds < 253_402_128_000 else {
      throw AuthenticationError.invalidIssueDate
    }
    let timestamp = Int64(seconds)
    let payload = MeetingJWTPayload(
      appKey: clientID, mn: meetingNumber, role: role,
      iat: timestamp, exp: timestamp + Int64(lifetime), tokenExp: timestamp + Int64(lifetime)
    )
    let keys = JWTKeyCollection()
    await keys.add(hmac: HMACKey(from: secret), digestAlgorithm: .sha256)
    return try await keys.sign(payload)
  }
}

struct MeetingJWTPayload: JWTPayload {
  let appKey: String
  let mn: String
  let role: MeetingRole
  let iat: Int64
  let exp: Int64
  let tokenExp: Int64

  func verify(using algorithm: some JWTAlgorithm) async throws {
    guard exp > Int64(Date.now.timeIntervalSince1970), tokenExp >= exp, iat < exp else {
      throw AuthenticationError.invalidIssueDate
    }
  }
}

public enum AuthenticationError: Error, Sendable, Equatable {
  case emptyCredentials
  case invalidSecretLength
  case invalidLifetime
  case invalidMeetingNumber
  case invalidIssueDate
  case rejected(code: Int?)
  case malformedResponse
  case unsupportedResponse
}
