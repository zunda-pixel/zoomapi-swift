import Dispatch
import Foundation

struct RTPReportState: Sendable {
  let ssrc: UInt32
  let clockRate: UInt64
  var timestamp: UInt32 = 0
  var packets: UInt32 = 0
  var octets: UInt32 = 0
  var sentAt: UInt64 = 0

  mutating func sent(timestamp: UInt32, packets: Int, payloadBytes: Int) {
    self.timestamp = timestamp
    self.packets &+= UInt32(truncatingIfNeeded: packets)
    octets &+= UInt32(truncatingIfNeeded: payloadBytes)
    sentAt = DispatchTime.now().uptimeNanoseconds
  }

  func senderReport() -> [UInt8]? {
    guard sentAt != 0 else { return nil }
    let unixTime = Date().timeIntervalSince1970
    let seconds = unixTime.rounded(.down)
    guard seconds >= 0 else { return nil }
    let ntpSeconds = UInt32(truncatingIfNeeded: UInt64(seconds) + 2_208_988_800)
    let fraction = UInt32((unixTime - seconds) * 4_294_967_296)
    let now = DispatchTime.now().uptimeNanoseconds
    let elapsed = now >= sentAt ? now - sentAt : 0
    let ticks =
      elapsed / 1_000_000_000 * clockRate + elapsed % 1_000_000_000 * clockRate / 1_000_000_000
    let currentTimestamp = timestamp &+ UInt32(truncatingIfNeeded: ticks)
    return [0x80, 200, 0, 6] + Self.bytes(ssrc) + Self.bytes(ntpSeconds) + Self.bytes(fraction)
      + Self.bytes(currentTimestamp) + Self.bytes(packets) + Self.bytes(octets)
      + Self.sourceDescription(ssrc)
  }

  static func sourceDescription(_ ssrc: UInt32) -> [UInt8] {
    let name = Array("swift-media".utf8)
    var chunk = bytes(ssrc) + [1, UInt8(name.count)] + name + [0]
    while chunk.count % 4 != 0 { chunk.append(0) }
    return [0x81, 202, 0, UInt8(chunk.count / 4)] + chunk
  }
  static func bytes(_ value: UInt32) -> [UInt8] {
    [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
  }
}
