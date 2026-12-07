import Foundation

public struct MeetingJoinRequest: Sendable {
  public var meetingNumber: String
  public var displayName: String
  public var password: String
  public var email: String
  public var language: String
  public var zak: String?
  public var onBehalfToken: String?

  public init(
    meetingNumber: String,
    displayName: String,
    password: String = "",
    email: String = "",
    language: String = "en-US",
    zak: String? = nil,
    onBehalfToken: String? = nil
  ) {
    self.meetingNumber = meetingNumber
    self.displayName = displayName
    self.password = password
    self.email = email
    self.language = language
    self.zak = zak
    self.onBehalfToken = onBehalfToken
  }
}

extension Client {
  /// Signs a participant JWT and asks Zoom to authorize this meeting request.
  public func authenticate(
    _ request: MeetingJoinRequest, credentials: MeetingJWT
  ) async throws -> MeetingInfoResponse {
    let signature = try await credentials.sign(meetingNumber: request.meetingNumber)
    let response = try await fetchMeetingInfo(fields: [
      "meetingNumber": request.meetingNumber,
      "userName": request.displayName,
      "passWord": encodeURIComponent(request.password),
      "signature": signature,
      "signatureType": "sdk",
      "apiKey": credentials.clientID,
      "lang": request.language,
      "userEmail": request.email,
      "cv": "6.10.5",
      "proxy": "1",
      "sdkOrigin": "https://zoom.us",
      "sdkUrl": "https://zoom.us",
      "tk": "",
      "ztk": request.zak ?? "",
      "zsk": "",
      "ulsm": "0",
      "captcha": "",
      "captchaName": "",
      "suid": "",
      "customerKey": "",
      "obfToken": encodeURIComponent(request.onBehalfToken ?? ""),
    ])
    guard response.status else { throw AuthenticationError.rejected(code: response.errorCode) }
    return response
  }
}

func encodeURIComponent(_ value: String) -> String {
  let allowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
  return value.addingPercentEncoding(withAllowedCharacters: allowed)!
}
