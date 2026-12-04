/// Commands observed in Web Meeting SDK 6.10.5; not verified as native iOS packets.
public enum RWGCommand: Sendable, Hashable {
  case heartbeat
  case join(meetingToken: String)
  case launch(parameters: [String: JSONValue])
  case leave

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
    case .leave:
      fields["evt"] = .integer(4103)
      fields["body"] = .object([:])
    }
    return fields
  }
}
