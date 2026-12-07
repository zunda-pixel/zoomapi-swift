public import Foundation
public import HTTPClient
import HTTPTypes
import HTTPTypesFoundation

public typealias MeetingClient = Client

/// Swift wire client for meeting authorization and signaling.
public struct Client<HTTPClient: HTTPClientProtocol>: Sendable {
  public var httpClient: HTTPClient
  public var baseURL: URL

  public init(
    httpClient: HTTPClient,
    baseURL: URL = URL(string: "https://zoom.us")!
  ) {
    self.httpClient = httpClient
    self.baseURL = baseURL
  }
}
