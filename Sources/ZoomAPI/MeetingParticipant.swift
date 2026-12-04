import Foundation

public struct MeetingParticipant: Identifiable, Sendable, Equatable {
  public let id: Int64
  public let displayName: String
  public let isVideoOn: Bool
  public let isMuted: Bool
  public let isInWaitingRoom: Bool

  init(id: Int64, fields: [String: JSONValue], previous: MeetingParticipant?) {
    self.id = id
    displayName =
      fields["dn2"]?.stringValue.flatMap(Self.decodeName)
      ?? previous?.displayName ?? "Participant \(id)"
    if case .bool(let value) = fields["bVideoOn"] {
      isVideoOn = value
    } else {
      isVideoOn = previous?.isVideoOn ?? false
    }
    if case .bool(let value) = fields["muted"] {
      isMuted = value
    } else {
      isMuted = previous?.isMuted ?? false
    }
    if case .bool(let value) = fields["bHold"] {
      isInWaitingRoom = value
    } else {
      isInWaitingRoom = previous?.isInWaitingRoom ?? false
    }
  }

  private static func decodeName(_ value: String) -> String? {
    let encoded = (value.removingPercentEncoding ?? value)
      .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let padded = encoded + String(repeating: "=", count: (4 - encoded.count % 4) % 4)
    guard let data = Data(base64Encoded: padded) else { return nil }
    return String(data: data, encoding: .utf8)
  }
}
