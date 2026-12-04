#if os(macOS) || os(iOS)
  import Foundation
  import Testing
  @testable import ZoomMedia

  @Test func serverCompressedSDPIsDecoded() throws {
    #expect(
      try SDPCompression.decode(
        "H4sIAAAAAAAA/yuzNeDlKrYtrswryUgtyUzm5SqxNVAAigEA8KJjoRkAAAA=", encoding: 1)
        == "v=0\r\ns=synthetic\r\nt=0 0\r\n")
  }

  @Test func oversizedPlainSDPIsRejected() {
    #expect(throws: MediaError.negotiationFailed) {
      try SDPCompression.decode(String(repeating: "x", count: 1_048_577), encoding: 0)
    }
  }

  @Test func malformedOrUnknownSDPEncodingIsRejected() {
    #expect(throws: MediaError.negotiationFailed) {
      try SDPCompression.decode("not gzip", encoding: 1)
    }
    #expect(throws: MediaError.negotiationFailed) { try SDPCompression.decode("v=0", encoding: 2) }
  }

  @Test func bundledH264LimitsAreNormalizedWithoutChangingCodecIdentity() throws {
    let sdp =
      "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 profile-level-id=42e01f;max-fs=3600\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 profile-level-id=42e01f;x-google-start-bitrate=500\r\n"
    let result = try SDPCodecNormalization.normalize(sdp)
    let fmtps = result.components(separatedBy: "\r\n").filter { $0.hasPrefix("a=fmtp:") }
    #expect(fmtps.count == 2)
    #expect(fmtps.first == fmtps.last)
    #expect(throws: MediaError.remoteDescriptionRejected) {
      try SDPCodecNormalization.normalize(
        sdp.replacingOccurrences(
          of: "profile-level-id=42e01f;x-", with: "profile-level-id=640c1f;x-"))
    }
  }
#endif
