/// JSON payload values, preserving integer identifiers and unknown protocol fields.
public enum JSONValue: Sendable, Hashable, Codable {
  case null
  case bool(Bool)
  case integer(Int64)
  case number(Double)
  case string(String)
  case array([Self])
  case object([String: Self])

  public init(from decoder: any Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() {
      self = .null
    } else if let decoded = try? value.decode(Bool.self) {
      self = .bool(decoded)
    } else if let decoded = try? value.decode(Int64.self) {
      self = .integer(decoded)
    } else if let decoded = try? value.decode(Double.self) {
      self = .number(decoded)
    } else if let decoded = try? value.decode(String.self) {
      self = .string(decoded)
    } else if let decoded = try? value.decode([Self].self) {
      self = .array(decoded)
    } else {
      self = .object(try value.decode([String: Self].self))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var value = encoder.singleValueContainer()
    switch self {
    case .null: try value.encodeNil()
    case .bool(let decoded): try value.encode(decoded)
    case .integer(let decoded): try value.encode(decoded)
    case .number(let decoded): try value.encode(decoded)
    case .string(let decoded): try value.encode(decoded)
    case .array(let decoded): try value.encode(decoded)
    case .object(let decoded): try value.encode(decoded)
    }
  }
}
