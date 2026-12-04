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
  arguments: ["session", "leave-ack", "leave-close"])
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
