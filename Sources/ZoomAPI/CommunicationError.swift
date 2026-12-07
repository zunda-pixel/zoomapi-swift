import Foundation

public enum CommunicationError: Error, Sendable, Equatable {
  case invalidEndpoint
  case httpStatus(Int)
  case closed
  case concurrentReceive
  case unsupportedWebSocketMessage
}

func validateEndpoint(_ url: URL, schemes: Set<String>) throws {
  let loopback = ["localhost", "127.0.0.1", "[::1]"].contains(url.host?.lowercased() ?? "")
  let scheme = url.scheme?.lowercased() ?? ""
  let permitted =
    schemes.contains(scheme)
    || (loopback
      && ((scheme == "http" && schemes.contains("https"))
        || (scheme == "ws" && schemes.contains("wss"))))
  guard permitted, url.host != nil, url.user == nil, url.password == nil,
    url.fragment == nil
  else { throw CommunicationError.invalidEndpoint }
}
