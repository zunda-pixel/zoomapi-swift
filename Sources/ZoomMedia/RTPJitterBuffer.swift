/// A bounded 60 ms reorder window; sequence comparison follows RTP half-space rules.
struct RTPJitterBuffer<Element> {
  private var expected: UInt16?
  private var waiting: [UInt16: Element] = [:]
  private var blockedSince: UInt64?
  mutating func push(sequence: UInt16, value: Element, now: UInt64) -> [Element] {
    if expected == nil { expected = sequence }
    guard let expected, sequence &- expected < 32768 else { return [] }
    waiting[sequence] = value
    var ready: [Element] = []
    while let next = self.expected {
      if let value = waiting.removeValue(forKey: next) {
        ready.append(value)
        self.expected = next &+ 1
        blockedSince = nil
      } else if waiting.isEmpty {
        blockedSince = nil
        break
      } else {
        if blockedSince == nil { blockedSince = now }
        guard waiting.count >= 64 || now &- blockedSince! >= 60_000_000 else { break }
        self.expected = waiting.keys.min { $0 &- next < $1 &- next }
        blockedSince = nil
      }
    }
    return ready
  }
}
