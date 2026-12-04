import Foundation
import NIOUDPTransport

public struct MediaNegotiation: Sendable {
  public let videoSSRC: UInt32
  public let videoRTXSSRC: UInt32
  public let audioSSRC: UInt32
  public let shareAudioSSRC: UInt32
  public let sdp: String

  public init(transport: SecureMediaTransport, advertisedHost: String) throws {
    _ = try SocketAddress(ipAddress: advertisedHost, port: transport.localPort)
    var sources: [UInt32] = []
    while sources.count < 4 {
      let value = UInt32.random(in: 1 ... .max)
      if !sources.contains(value) { sources.append(value) }
    }
    videoRTXSSRC = sources[3]
    videoSSRC = sources[0]
    audioSSRC = sources[1]
    shareAudioSSRC = sources[2]
    let fingerprint = transport.localFingerprint.map { String(format: "%02X", $0) }.joined(
      separator: ":")
    var lines = [
      "v=0", "o=- \(UInt64.random(in: 1 ... Int64.max.magnitude)) 2 IN IP4 127.0.0.1", "s=-",
      "t=0 0", "a=group:BUNDLE 0 1 2 3 4 5 6", "a=extmap-allow-mixed",
      "a=msid-semantic: WMS swift-media",
    ]
    for mid in 0..<7 {
      let audio = mid < 5
      let sends = [0, 1, 5].contains(mid)
      lines += [
        "m=\(audio ? "audio" : "video") 9 UDP/TLS/RTP/SAVPF \(audio ? "111 63" : "96 97")",
        "c=IN IP4 0.0.0.0", "a=rtcp:9 IN IP4 0.0.0.0", "a=mid:\(mid)",
        "a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid", "a=\(sends ? "sendonly" : "recvonly")",
        "a=ice-ufrag:\(transport.localICE.usernameFragment)",
        "a=ice-pwd:\(transport.localICE.password)", "a=fingerprint:sha-256 \(fingerprint)",
        "a=setup:actpass", "a=rtcp-mux", "a=rtcp-rsize",
        "a=candidate:1 1 udp 2130706431 \(advertisedHost) \(transport.localPort) typ host",
        "a=end-of-candidates",
      ]
      if audio {
        lines += [
          "a=rtpmap:111 opus/48000/2", "a=fmtp:111 minptime=10;useinbandfec=1",
          "a=rtpmap:63 red/48000/2", "a=fmtp:63 111/111",
        ]
      } else {
        lines += [
          "a=rtpmap:96 H264/90000",
          "a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c1f",
          "a=rtcp-fb:96 nack pli", "a=rtpmap:97 rtx/90000", "a=fmtp:97 apt=96",
        ]
      }
      if sends {
        let ssrc = mid == 0 ? audioSSRC : mid == 1 ? shareAudioSSRC : videoSSRC
        lines += [
          "a=msid:swift-media track-\(mid)", "a=ssrc:\(ssrc) cname:swift-media",
          "a=ssrc:\(ssrc) msid:swift-media track-\(mid)",
        ]

        if !audio {
          lines += [
            "a=ssrc-group:FID \(videoSSRC) \(videoRTXSSRC)",
            "a=ssrc:\(videoRTXSSRC) cname:swift-media",
            "a=ssrc:\(videoRTXSSRC) msid:swift-media track-\(mid)",
          ]
        }

      }
    }
    sdp = lines.joined(separator: "\r\n") + "\r\n"
  }

  public static func remotePeer(from answer: String) throws -> RemoteMediaPeer {
    guard answer.utf8.count <= 1_048_576, answer.hasPrefix("v=0"), !answer.contains("\0") else {
      throw MediaTransportError.invalidPeer
    }
    let lines = answer.utf8.split(whereSeparator: { $0 == 13 || $0 == 10 }).map {
      String(decoding: $0, as: UTF8.self)
    }
    let firstMedia = lines.firstIndex(where: { $0.hasPrefix("m=") }) ?? lines.endIndex
    let session = Array(lines[..<firstMedia])
    var sections: [[String]] = []
    for line in lines.dropFirst(firstMedia) {
      if line.hasPrefix("m=") {
        sections.append([line])
      } else if !sections.isEmpty {
        sections[sections.count - 1].append(line)
      }
    }
    let groups = session.filter { $0.hasPrefix("a=group:BUNDLE ") }
    guard groups.count == 1, let tag = groups.first?.split(separator: " ").dropFirst().first,
      let bundled = sections.first(where: { $0.contains("a=mid:\(tag)") })
    else { throw MediaTransportError.invalidPeer }
    let securityPrefixes = ["a=fingerprint:", "a=ice-ufrag:", "a=ice-pwd:", "a=setup:"]
    let inherited = session.filter { line in
      securityPrefixes.contains { prefix in
        line.hasPrefix(prefix) && !bundled.contains(where: { $0.hasPrefix(prefix) })
      }
    }
    let transportLines = inherited + bundled
    var fingerprints: Set<String> = []
    var usernames: Set<String> = []
    var passwords: Set<String> = []
    var roles: Set<String> = []
    var candidates: [(priority: UInt32, host: String, port: Int)] = []
    var hasH264 = false
    var hasOpus = false
    hasH264 = lines.contains("a=rtpmap:96 H264/90000")
    hasOpus = lines.contains("a=rtpmap:111 opus/48000/2")
    for line in transportLines {
      if line.hasPrefix("a=fingerprint:") { fingerprints.insert(String(line.dropFirst(14))) }
      if line.hasPrefix("a=ice-ufrag:") { usernames.insert(String(line.dropFirst(12))) }
      if line.hasPrefix("a=ice-pwd:") { passwords.insert(String(line.dropFirst(10))) }
      if line.hasPrefix("a=setup:") { roles.insert(String(line.dropFirst(8))) }
      if line == "a=rtpmap:96 H264/90000" { hasH264 = true }
      if line == "a=rtpmap:111 opus/48000/2" { hasOpus = true }
      if line.hasPrefix("a=candidate:") {
        let fields = line.split(separator: " ")
        if fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp",
          let priority = UInt32(fields[3]), let port = Int(fields[5]), (1...65535).contains(port),
          (try? SocketAddress(ipAddress: String(fields[4]), port: port)) != nil
        {
          candidates.append((priority, String(fields[4]), port))
        }
      }
    }
    guard hasH264, hasOpus else { throw MediaTransportError.unsupportedCodecs }
    guard fingerprints.count == 1, usernames.count == 1, passwords.count == 1, roles.count == 1,
      let fingerprintText = fingerprints.first, let username = usernames.first, username.count >= 4,
      let password = passwords.first, password.count >= 22, let role = roles.first,
      ["active", "passive"].contains(role)
    else { throw MediaTransportError.invalidICE }
    guard let candidate = candidates.max(by: { $0.priority < $1.priority }) else {
      throw MediaTransportError.noCandidates
    }
    let fields = fingerprintText.split(separator: " ")
    guard fields.count == 2, fields[0].lowercased() == "sha-256" else {
      throw MediaTransportError.invalidFingerprint
    }
    let components = fields[1].split(separator: ":", omittingEmptySubsequences: false)
    guard components.count == 32 else { throw MediaTransportError.invalidPeer }
    let bytes = try components.map { component -> UInt8 in
      guard component.count == 2, let byte = UInt8(component, radix: 16) else {
        throw MediaTransportError.invalidPeer
      }
      return byte
    }
    return RemoteMediaPeer(
      host: candidate.host, port: candidate.port, fingerprint: bytes,
      ice: MediaICEParameters(usernameFragment: username, password: password),
      isDTLSClient: role == "active")
  }
}
