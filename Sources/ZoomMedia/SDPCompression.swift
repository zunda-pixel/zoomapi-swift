#if canImport(WebRTC)
  import Foundation
  import zlib

  /// Zoom may return gzip/base64 SDP even when the offer was uncompressed.
  enum SDPCompression {
    static func decode(_ value: String, encoding: Int64) throws -> String {
      if encoding == 0 {
        guard value.utf8.count <= 1_048_576 else { throw MediaError.negotiationFailed }
        return value
      }
      guard encoding == 1, let compressed = Data(base64Encoded: value), compressed.count < 1_048_576
      else {
        throw MediaError.negotiationFailed
      }
      var stream = z_stream()
      guard
        inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
      else {
        throw MediaError.negotiationFailed
      }
      defer { inflateEnd(&stream) }
      let output = try compressed.withUnsafeBytes { input -> Data in
        stream.next_in = UnsafeMutablePointer(
          mutating: input.bindMemory(to: Bytef.self).baseAddress)
        stream.avail_in = uInt(input.count)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
          let status = buffer.withUnsafeMutableBufferPointer { bytes -> Int32 in
            stream.next_out = bytes.baseAddress
            stream.avail_out = uInt(bytes.count)
            return inflate(&stream, Z_NO_FLUSH)
          }
          guard status == Z_OK || status == Z_STREAM_END else { throw MediaError.negotiationFailed }
          result.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
          guard result.count <= 1_048_576 else { throw MediaError.negotiationFailed }
          if status == Z_STREAM_END {
            guard stream.avail_in == 0 else { throw MediaError.negotiationFailed }
            return result
          }
        }
      }
      guard let text = String(data: output, encoding: .utf8) else {
        throw MediaError.negotiationFailed
      }
      return text
    }
  }
#endif
