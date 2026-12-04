import Foundation
import ZoomAPI

struct MediaStreamRequest {
  enum Kind: String {
    case mainVideo = "MainVideo"
    case mainAudio = "MainAudio"
    case shareAudio = "ShareAudio"
  }
  struct Stream {
    let kind: Kind
    let userID: Int64?
    let mid: String?
    var fields: [String: JSONValue]

    func merging(previous: Stream?, section: MediaSessionDescription.Section?) throws -> Stream {
      var merged = previous?.fields ?? [:]
      merged.merge(fields) { old, new in new == .null ? old : new }
      if case .object = merged["ssrcs"] {
      } else if let section {
        let primary: Int64?
        if let group = section.lines.first(where: { $0.hasPrefix("a=ssrc-group:FID ") }) {
          primary = group.split(separator: " ").dropFirst().first.flatMap { Int64($0) }
        } else if let line = section.lines.first(where: { $0.hasPrefix("a=ssrc:") }) {
          primary = Int64(line.dropFirst(7).prefix(while: { $0.isNumber }))
        } else {
          primary = nil
        }
        if let primary { merged["ssrcs"] = .object(["rtp": .integer(primary)]) }
      }
      return try Stream(.object(merged), requiresMid: true)
    }

    init(_ value: JSONValue, requiresMid: Bool) throws {
      guard case .object(let fields) = value,
        let name = fields["media_type"]?.streamString, let kind = Kind(rawValue: name)
      else { throw MediaError.negotiationFailed }
      self.kind = kind
      self.fields = fields
      mid = fields["mid"]?.streamString
      if requiresMid && (mid?.isEmpty != false) { throw MediaError.negotiationFailed }
      if let mid, mid.contains(where: { $0.isWhitespace }) { throw MediaError.negotiationFailed }
      if case .object(let ssrcs) = fields["ssrcs"] {
        for value in ssrcs.values {
          if let number = value.streamInteger, !(1...Int64(UInt32.max)).contains(number) {
            throw MediaError.negotiationFailed
          }
        }
      }
      if case .object(let user) = fields["user_id"], let node = user["node_id"]?.streamInteger,
        node > 0
      {
        userID =
          user["is_current"] == .integer(0) || user["is_current"] == .bool(false)
          ? node | 1 : node
      } else {
        userID = nil
      }
    }
  }
  let index: Int64
  let create: [Stream]
  let associate: [Stream]
  let delete: [String]

  init(_ fields: [String: JSONValue]) throws {
    guard let index = fields["stream_request_msg_index"]?.streamInteger, index >= 0 else {
      throw MediaError.negotiationFailed
    }
    self.index = index
    func array(_ name: String) throws -> [JSONValue] {
      guard let value = fields[name], value != .null else { return [] }
      guard case .array(let entries) = value, entries.count <= 128 else {
        throw MediaError.negotiationFailed
      }
      return entries
    }
    create = try array("create").map { try Stream($0, requiresMid: false) }
    associate = try array("associate").map { try Stream($0, requiresMid: true) }
    delete = try array("delete").map {
      guard let mid = $0.streamString, !mid.isEmpty else { throw MediaError.negotiationFailed }
      return mid
    }
    guard Set(delete).count == delete.count,
      Set(associate.compactMap(\.mid)).count == associate.count
    else { throw MediaError.negotiationFailed }
  }
}
extension JSONValue {
  var streamString: String? { if case .string(let value) = self { value } else { nil } }
  var streamInteger: Int64? { if case .integer(let value) = self { value } else { nil } }
}
