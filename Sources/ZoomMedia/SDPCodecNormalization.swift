#if canImport(WebRTC)
  import Foundation
  /// WMSC answers may put different optional H.264 limits on bundled m-lines
  /// sharing a payload type. Native WebRTC requires identical codec parameters.
  enum SDPCodecNormalization {
    static func normalize(_ sdp: String) throws -> String {
      let lines = sdp.components(separatedBy: "\r\n")
      var video = false
      var h264: Set<String> = []
      for line in lines {
        if line.hasPrefix("m=") { video = line.hasPrefix("m=video ") }
        if video, line.hasPrefix("a=rtpmap:"), line.contains(" H264/90000") {
          h264.insert(String(line.dropFirst(9).prefix(while: { $0 != " " })))
        }
      }
      var parameters: [String: [String: String]] = [:]
      video = false
      for line in lines {
        if line.hasPrefix("m=") { video = line.hasPrefix("m=video ") }
        guard video, let (payload, entries) = parse(line), h264.contains(payload) else { continue }
        for entry in entries.split(separator: ";") {
          let pair = entry.split(separator: "=", maxSplits: 1)
          guard pair.count == 2 else { continue }
          let key = String(pair[0]).trimmingCharacters(in: .whitespaces)
          let value = String(pair[1])
          if ["profile-level-id", "packetization-mode", "level-asymmetry-allowed"].contains(key),
            let previous = parameters[payload]?[key], previous != value
          {
            throw MediaError.remoteDescriptionRejected
          }
          parameters[payload, default: [:]][key] = value
        }
      }
      video = false
      return lines.map { line in
        if line.hasPrefix("m=") { video = line.hasPrefix("m=video ") }
        guard video, let (payload, _) = parse(line), let entries = parameters[payload] else {
          return line
        }
        return "a=fmtp:\(payload) "
          + entries.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(
            separator: ";")
      }.joined(separator: "\r\n")
    }

    private static func parse(_ line: String) -> (String, Substring)? {
      guard line.hasPrefix("a=fmtp:"), let space = line.firstIndex(of: " ") else { return nil }
      return (
        String(line[line.index(line.startIndex, offsetBy: 7)..<space]),
        line[line.index(after: space)...]
      )
    }
  }
#endif
