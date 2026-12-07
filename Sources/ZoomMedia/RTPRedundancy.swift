/// Extracts the primary block of RFC 2198 RED; redundant blocks are skipped.
enum RTPRedundancy {
  static func primary(_ bytes: [UInt8], payloadType: UInt8 = 111) throws -> [UInt8] {
    var cursor = 0
    var redundantLength = 0
    var blocks = 0
    while cursor < bytes.count, bytes[cursor] & 0x80 != 0 {
      guard cursor + 4 <= bytes.count, blocks < 16 else { throw MediaError.negotiationFailed }
      redundantLength += Int(bytes[cursor + 2] & 3) << 8 | Int(bytes[cursor + 3])
      cursor += 4
      blocks += 1
    }
    guard cursor < bytes.count, bytes[cursor] & 0x7f == payloadType else {
      throw MediaError.negotiationFailed
    }
    cursor += 1
    guard redundantLength < bytes.count - cursor else { throw MediaError.negotiationFailed }
    return Array(bytes[(cursor + redundantLength)...])
  }
}
