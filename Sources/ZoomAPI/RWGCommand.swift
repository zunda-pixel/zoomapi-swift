/// Commands observed in Web Meeting SDK 6.10.5; not verified as native iOS packets.
public enum RWGCommand: Sendable, Hashable {
  case heartbeat
  case join(meetingToken: String)
  case launch(parameters: [String: JSONValue])
  case leave
  case admissionRejoin
  case audioSources(normal: Int64, share: Int64)
  case camera(userID: Int64, available: Bool)
  case videoMuted(userID: Int64, muted: Bool)
  case audioJoined(joined: Bool, muted: Bool)
  case audioMuted(userID: Int64, muted: Bool)
  case subscribeVideo(userID: Int64, size: Int64)
  case subscribeVideos(userIDs: [Int64], size: Int64)
  case unsubscribeVideo(userID: Int64)

  public func message(sequence: Int64) -> [String: JSONValue] {
    var fields: [String: JSONValue] = ["seq": .integer(sequence)]
    switch self {
    case .heartbeat:
      fields["evt"] = .integer(0)
    case .join(let token):
      fields["evt"] = .integer(4097)
      fields["body"] = .object(["meetingtoken": .string(token)])
    case .launch(let parameters):
      fields["evt"] = .integer(4301)
      fields["body"] = .object(parameters)
    case .audioSources(let normal, let share):
      fields["evt"] = .integer(32776)
      fields["body"] = .object(["normal_ssrc": .integer(normal), "share_ssrc": .integer(share)])
    case .camera(let id, let available):
      fields["evt"] = .integer(12307)
      fields["body"] = .object(["id": .integer(id), "bOn": .bool(available)])
    case .videoMuted(let id, let muted):
      fields["evt"] = .integer(12297)
      fields["body"] = .object(["id": .integer(id), "bOn": .bool(muted)])
    case .audioJoined(let joined, let muted):
      fields["evt"] = .integer(8203)
      fields["body"] = .object(["bOn": .bool(joined), "mute": .bool(muted)])
    case .audioMuted(let id, let muted):
      fields["evt"] = .integer(8193)
      fields["body"] = .object(["id": .integer(id), "bMute": .bool(muted)])
    case .subscribeVideo(let id, let size):
      return RWGCommand.subscribeVideos(userIDs: [id], size: size).message(sequence: sequence)
    case .subscribeVideos(let ids, let size):
      fields["evt"] = .integer(12303)
      fields["body"] = .object([
        "subInfoList": .array(
          ids.map { id in
            .object(["id": .integer(id), "size": .integer(size), "bOn": .bool(false)])
          })
      ])
    case .unsubscribeVideo(let id):
      fields["evt"] = .integer(12305)
      fields["body"] = .object(["subIDList": .array([.object(["id": .integer(id)])])])
    case .admissionRejoin:
      fields["evt"] = .integer(4370)
    case .leave:
      fields["evt"] = .integer(4103)
      fields["body"] = .object([:])
    }
    return fields
  }
}
