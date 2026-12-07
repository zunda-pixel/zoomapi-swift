import Foundation
import Testing
import ZoomAPI

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LIVE_TEST"] == "1"))
func liveMeetingJoinAndLeave() async throws {
  let environment = ProcessInfo.processInfo.environment
  let clientID = try #require(environment["ZOOM_CLIENT_ID"])
  let secret = try #require(environment["ZOOM_CLIENT_SECRET"])
  let number = try #require(environment["ZOOM_MEETING_NUMBER"])
  let request = MeetingJoinRequest(
    meetingNumber: number, displayName: "Swift protocol test",
    password: environment["ZOOM_MEETING_PASSWORD"] ?? "")
  do {
    let credentials = try MeetingJWT(clientID: clientID, clientSecret: secret)
    let client = MeetingClient(httpClient: URLSession.shared)
    let session = try await client.join(request, credentials: credentials)
    do {
      let holdSeconds = environment["ZOOM_HOLD_SECONDS"].flatMap(Int.init) ?? 2
      try await Task.sleep(for: .seconds(max(0, min(holdSeconds, 300))))
      try await session.leave()
    } catch {
      await session.close()
      throw error
    }
  } catch {
    // Transport errors may contain authorized URLs. Report only their type.
    Issue.record("Live meeting failed (\(type(of: error))).")
  }
}
