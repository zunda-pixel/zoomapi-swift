#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

public enum LocalIPAddress {
  public static func ipv4() throws -> String {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { throw MediaTransportError.invalidPeer }
    defer { freeifaddrs(list) }
    var current = list
    while let interface = current {
      defer { current = interface.pointee.ifa_next }
      guard let address = interface.pointee.ifa_addr,
        address.pointee.sa_family == sa_family_t(AF_INET),
        interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
        interface.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0
      else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(
        address, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0,
        NI_NUMERICHOST) == 0
      {
        return String(cString: host)
      }
    }
    throw MediaTransportError.invalidPeer
  }
  static func wireAddress(host: String, port: Int) throws -> [UInt8] {
    guard (1...65535).contains(port) else { throw MediaTransportError.invalidPeer }
    var ipv4 = in_addr()
    var ipv6 = in6_addr()
    var bytes: [UInt8]
    if inet_pton(AF_INET, host, &ipv4) == 1 {
      bytes = withUnsafeBytes(of: ipv4) { Array($0) }
    } else if inet_pton(AF_INET6, host, &ipv6) == 1 {
      bytes = withUnsafeBytes(of: ipv6) { Array($0) }
    } else {
      throw MediaTransportError.invalidPeer
    }
    bytes += [UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)]
    return bytes
  }

}
