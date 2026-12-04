import Foundation
import ZoomAPI
import ZoomMedia

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
#if canImport(Glibc)
  import Glibc
#else
  import Darwin
#endif

@main
struct Probe {
  static func log(_ value: String) { FileHandle.standardOutput.write(Data((value + "\n").utf8)) }
  @MainActor static func main() async {
    let env = ProcessInfo.processInfo.environment
    let hold = Double(env["ZOOM_HOLD_SECONDS"] ?? "15") ?? 15
    guard hold.isFinite else {
      log("ZOOM_HOLD_SECONDS must be finite")
      exit(2)
    }
    guard let id = env["ZOOM_CLIENT_ID"], let secret = env["ZOOM_CLIENT_SECRET"],
      let number = env["ZOOM_MEETING_NUMBER"]
    else {
      log("Missing probe environment")
      exit(2)
    }
    let count = env["ZOOM_MULTI_VIDEO"] == "1" ? 3 : 2
    var sessions: [MeetingSession] = []
    var media: [MediaSession] = []
    var verified = false
    do {
      let client = MeetingClient(httpClient: URLSession(configuration: .ephemeral))
      let credentials = try MeetingJWT(clientID: id, clientSecret: secret)
      for index in 0..<count {
        let request = MeetingJoinRequest(
          meetingNumber: number, displayName: "Swift portable media probe \(index + 1)",
          password: env["ZOOM_MEETING_PASSWORD"] ?? "")
        log("Peer \(index + 1) joining")
        sessions.append(try await client.join(request, credentials: credentials, webRTCMedia: true))
      }
      log("Waiting for host admission")
      for session in sessions {
        try await session.waitForAdmission(timeout: .seconds(180))
        let stream = try await MediaSession(meeting: session)
        media.append(stream)
        try await stream.connect()
        log("Peer \(media.count) secure media connected")
      }
      var ids: [Int64] = []
      for session in sessions { ids.append(try await session.ownUserID()) }
      for index in 0..<count {
        try await media[index].setVideoPublished(true)
        try await media[index].setAudioPublished(true)
      }
      try await Task.sleep(for: .seconds(1))
      for index in 0..<count {
        try await media[index].setVideoSubscriptions(
          Set(ids.enumerated().filter { $0.offset != index }.map(\.element)))
      }
      var audioSamples = [Int](repeating: 0, count: count)
      var audioEnergy = [Double](repeating: 0, count: count)
      var tonePower = [[Double]](repeating: [Double](repeating: 0, count: count), count: count)
      var audioTasks: [Task<Void, Never>] = []
      for index in 0..<count {
        let stream = media[index]
        audioTasks.append(
          Task {
            for await frame in stream.incomingAudio {
              audioSamples[index] += frame.pcm48k.count / frame.channels
              audioEnergy[index] += frame.pcm48k.reduce(0) { $0 + Double($1) * Double($1) }
              for source in 0..<count {
                var x = 0.0
                var y = 0.0
                for (sampleIndex, sample) in frame.pcm48k.enumerated() {
                  let phase =
                    2 * Double.pi * Double(440 + source * 220)
                    * Double(sampleIndex / frame.channels) / 48000
                  x += Double(sample) * cos(phase)
                  y += Double(sample) * sin(phase)
                }
                tonePower[index][source] += x * x + y * y
              }
            }
          })
      }
      defer { for task in audioTasks { task.cancel() } }
      let colorFrames: [[UInt8]] = (0..<count).map { index in
        let pixel: [UInt8] =
          index == 0 ? [0, 0, 255, 255] : index == 1 ? [0, 255, 0, 255] : [255, 0, 0, 255]
        return Array(repeating: pixel, count: 640 * 360).flatMap { $0 }
      }
      var previousCounts = [[Int64: UInt64]](repeating: [:], count: count)
      var concurrentWindows = 0
      let ticks = Int(min(120, max(10, hold)) * 50)
      for tick in 0..<ticks {
        for index in 0..<count {
          if tick % 3 == 0 {
            try media[index].sendVideoFrame(
              VideoFrame(
                width: 640, height: 360, bgra: colorFrames[index], timestamp90k: Int64(tick * 1800))
            )
          }
          let samples = (0..<960).map { offset in
            Int16(
              2000
                * sin(
                  2 * Double.pi * Double(440 + index * 220) * Double(tick * 960 + offset) / 48000))
          }
          try media[index].sendAudioFrame(AudioFrame(channels: 1, pcm48k: samples))
        }
        if tick % 50 == 49 {
          var advancing = true
          for index in 0..<count {
            let stats = await media[index].statistics()
            for other in 0..<count where other != index {
              let frames = stats.videoFramesReceivedByParticipant[ids[other]] ?? 0
              if frames <= previousCounts[index][ids[other], default: 0] { advancing = false }
              previousCounts[index][ids[other]] = frames
            }
          }
          if advancing { concurrentWindows += 1 }
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      verified = concurrentWindows >= 2
      log("Concurrent receive windows: \(concurrentWindows)")
      for index in 0..<count {
        let stats = await media[index].statistics()
        log(
          "Peer \(index + 1): video encoded=\(stats.videoFramesEncoded) decoded=\(stats.videoFramesDecoded) audio samples=\(audioSamples[index])"
        )
        let rms = sqrt(audioEnergy[index] / Double(max(1, audioSamples[index])))
        let remotePower =
          tonePower[index].enumerated().filter { $0.offset != index }.map(\.element).max() ?? 0
        let toneMatches = remotePower > tonePower[index][index] * 4
        log("Peer \(index+1): PCM RMS=\(Int(rms)) remoteToneMatches=\(toneMatches)")
        if audioSamples[index] < 9600 || rms < 100 || !toneMatches { verified = false }
        for other in 0..<count where other != index {
          guard let frame = media[index].remoteVideoFramesByParticipant[ids[other]],
            (stats.videoFramesReceivedByParticipant[ids[other]] ?? 0) >= 30
          else {
            verified = false
            continue
          }
          let offset = (frame.width * (frame.height / 2) + frame.width / 2) * 4
          let channel = other == 0 ? 2 : other == 1 ? 1 : 0
          if frame.bgra[offset + channel] < 140
            || (0..<3).filter({ $0 != channel }).contains(where: { frame.bgra[offset + $0] > 80 })
          {
            verified = false
          }
        }
      }
    } catch { log("Media probe failed: \(error)") }
    for stream in media { stream.close() }
    for session in sessions {
      do { try await session.leave() } catch {
        await session.close()
        verified = false
      }
    }
    log(
      verified
        ? "PASS: Zoom bidirectional video pixels and audio PCM"
        : "FAIL: media verification incomplete")
    exit(verified ? 0 : 1)
  }
}
