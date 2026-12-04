import Foundation
import ZoomAPI

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

@main
struct ZoomProbe {
  static func main() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let clientID = environment["ZOOM_CLIENT_ID"],
      let secret = environment["ZOOM_CLIENT_SECRET"],
      let number = environment["ZOOM_MEETING_NUMBER"]
    else {
      print("Set ZOOM_CLIENT_ID, ZOOM_CLIENT_SECRET and ZOOM_MEETING_NUMBER.")
      exit(2)
    }
    let request = MeetingJoinRequest(
      meetingNumber: number, displayName: "Swift protocol research",
      password: environment["ZOOM_MEETING_PASSWORD"] ?? ""
    )
    let client = MeetingClient(httpClient: URLSession.shared)
    do {
      let credentials = try MeetingJWT(clientID: clientID, clientSecret: secret)
      let response = try await client.authenticate(request, credentials: credentials)
      print("Meeting information authorized.")
      let meeting = try await client.resolveMeeting(response, request: request)
      print("Signaling server resolved.")
      let session = try await MeetingSession.join(meeting)
      print("Meeting join acknowledged by server.")
      do {
        let holdSeconds = environment["ZOOM_HOLD_SECONDS"].flatMap(Int.init) ?? 2
        try await Task.sleep(for: .seconds(max(0, min(holdSeconds, 300))))
        try await session.leave()
        print("Meeting leave acknowledged by server.")
      } catch {
        await session.close()
        throw error
      }
    } catch let error as AuthenticationError {
      print("Authentication failed: \(error)")
      exit(1)
    } catch let error as MeetingSessionError {
      print("Meeting session failed: \(error)")
      exit(1)
    } catch {
      print("Transport or decoding failed: \(type(of: error))")
      exit(1)
    }
  }
}
