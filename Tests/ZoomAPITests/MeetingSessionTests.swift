import Foundation
import Testing

@testable import ZoomAPI

private func localMeeting(_ path: String) throws -> AuthorizedMeeting {
  let port = try #require(ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"])
  return AuthorizedMeeting(
    endpoint: try #require(URL(string: "ws://127.0.0.1:\(port)/\(path)")),
    launchParameters: ["sign": .string("synthetic-token")]
  )
}

@Test(
  .enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil),
  arguments: ["session", "leave-ack", "leave-close", "binary-heartbeat"])
func joinAndLeaveRequireServerResponses(path: String) async throws {
  let session = try await MeetingSession.join(localMeeting(path), timeout: .seconds(3))
  #expect(await session.state == .joined)
  #expect(await session.joinResponse?["res"] == .integer(0))
  try await session.leave(timeout: .seconds(3))
  #expect(await session.state == .left)
  try await session.leave()
  await session.close()
  #expect(await session.state == .left)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func joinRejectionDoesNotBecomeJoined() async throws {
  await #expect(throws: MeetingSessionError.rejected(code: 103003)) {
    try await MeetingSession.join(localMeeting("reject"), timeout: .seconds(3))
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func noWelcomeTimesOut() async throws {
  await #expect(throws: MeetingSessionError.timedOut) {
    try await MeetingSession.join(localMeeting("timeout"), timeout: .milliseconds(100))
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func cancellingJoinResumesItsWaiter() async throws {
  let meeting = try localMeeting("timeout")
  let pending = Task { try await MeetingSession.join(meeting, timeout: .seconds(3)) }
  pending.cancel()
  await #expect(throws: CancellationError.self) { try await pending.value }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func removalIsNotSuccessfulLeave() async throws {
  let session = try await MeetingSession.join(localMeeting("kicked"), timeout: .seconds(3))
  await #expect(throws: MeetingSessionError.ended(reason: 7)) { try await session.leave() }
  #expect(await session.state == .failed)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func waitingRoomDoesNotAuthorizeMedia() async throws {
  let session = try await MeetingSession.join(localMeeting("waiting"), timeout: .seconds(3))
  await #expect(throws: MeetingSessionError.timedOut) {
    try await session.waitForAdmission(timeout: .milliseconds(150))
  }
  #expect(await session.admission == .waiting)
  await #expect(throws: MeetingSessionError.waitingForAdmission) {
    try await session.webRTCMediaConfiguration()
  }
  await #expect(throws: MeetingSessionError.waitingForAdmission) {
    try await session.setVideoMuted(false)
  }
  try await session.leave()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func admittedParticipantCanResolveMedia() async throws {
  let session = try await MeetingSession.join(localMeeting("admitted"), timeout: .seconds(3))
  try await session.waitForAdmission(timeout: .seconds(1))
  #expect(await session.admission == .admitted)
  let config = try await session.webRTCMediaConfiguration()
  #expect(config.endpoint.host == "rwg.zoom.us")
  #expect(config.endpoint.path == "/wc/media/123456789")
  #expect(
    URLComponents(url: config.endpoint, resolvingAgainstBaseURL: false)?.queryItems?.contains(
      .init(name: "mode", value: "16")) == true)
  try await session.leave()
}

@Test func zoomQueryPreservesPlusInAuthorizationTokens() throws {
  var components = try #require(URLComponents(string: "wss://rwg.zoom.us/wc/api/123456789"))
  components.queryItems = [.init(name: "rwcAuth", value: "synthetic+token/==")]
  let endpoint = try components.encodedQueryURL()
  #expect(endpoint.absoluteString.contains("synthetic%2Btoken"))
  #expect(
    URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
      == "synthetic+token/==")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func inPlaceAdmissionKeepsTransportAndUpdatesConnectionIdentity() async throws {
  let session = try await MeetingSession.join(
    localMeeting("inplace?clientCapsEx=2"), timeout: .seconds(3))
  try await session.waitForAdmission(timeout: .seconds(1))
  #expect(await session.state == .joined)
  #expect(await session.admission == .admitted)
  #expect(await session.joinResponse?["conID"] == .string("admitted-connection"))
  #expect(try await session.ownUserID() == 2048)
  try await session.leave()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func participantDeltasPreserveNamesAndRemoveDepartedUsers() async throws {
  let session = try await MeetingSession.join(localMeeting("roster"), timeout: .seconds(3))
  try await session.waitForAdmission(timeout: .seconds(1))
  let participants = await session.participants
  #expect(participants.count == 2)
  #expect(participants[2048]?.displayName == "ロボット🧪")
  #expect(participants[2048]?.isVideoOn == false)
  #expect(participants[2048]?.isMuted == true)
  #expect(participants[3072] == nil)
  try await session.subscribeVideo(userID: 2048)
  try await session.subscribeVideos(userIDs: [2048, 4096])
  await #expect(throws: MeetingSessionError.invalidParameters) {
    try await session.subscribeVideos(userIDs: [2048, 2048])
  }
  await #expect(throws: MeetingSessionError.invalidParameters) {
    try await session.subscribeVideos(userIDs: [-1])
  }
  try await session.unsubscribeVideo(userID: 2048)
  try await session.leave()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ZOOM_LOOPBACK_PORT"] != nil))
func disabledWebRTCRouteIsRejectedBeforeMediaNegotiation() async throws {
  let route = try localMeeting("unsupported-media?useWBVideo=1")
  await #expect(throws: MeetingSessionError.webRTCUnavailable) {
    try await MeetingSession.join(route, timeout: .seconds(3))
  }
}
