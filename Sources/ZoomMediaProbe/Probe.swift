#if canImport(WebRTC)
  import Foundation
  import Dispatch
  import Darwin
  import ZoomAPI
  import ZoomMedia
  import WebRTC
  import CoreImage

  @main
  struct Probe {
    static func log(_ message: String) {
      FileHandle.standardOutput.write(Data((message + "\n").utf8))
    }
    @MainActor static func main() async {
      let env = ProcessInfo.processInfo.environment
      let requestedHold = Double(env["ZOOM_HOLD_SECONDS"] ?? "0") ?? 0
      guard requestedHold.isFinite else {
        log("ZOOM_HOLD_SECONDS must be finite")
        exit(2)
      }
      let holdSeconds = min(120, max(0, requestedHold))
      guard let id = env["ZOOM_CLIENT_ID"], let secret = env["ZOOM_CLIENT_SECRET"],
        let number = env["ZOOM_MEETING_NUMBER"]
      else {
        log("Missing probe environment")
        exit(2)
      }
      var verified = false
      var sessions: [MeetingSession] = []
      var media: [MediaSession] = []
      do {
        let httpConfiguration = URLSessionConfiguration.ephemeral
        httpConfiguration.timeoutIntervalForRequest = 30
        httpConfiguration.timeoutIntervalForResource = 60
        let client = MeetingClient(httpClient: URLSession(configuration: httpConfiguration))
        let credentials = try MeetingJWT(clientID: id, clientSecret: secret)
        let peerCount = env["ZOOM_MULTI_VIDEO"] == "1" ? 3 : 2
        for index in 0..<peerCount {
          let request = MeetingJoinRequest(
            meetingNumber: number, displayName: "Swift media probe \(index + 1)",
            password: env["ZOOM_MEETING_PASSWORD"] ?? "")
          log("Peer \(index + 1) authorizing")
          let session = try await client.join(request, credentials: credentials, webRTCMedia: true)
          sessions.append(session)
          let ownID = try await session.ownUserID()
          Task {
            for await event in session.events {
              guard case .integer(let code) = event["evt"], case .object(let body) = event["body"]
              else { continue }
              if code != 7937 && code != 0 {
                log("Peer \(index + 1) event \(code) fields=\(body.keys.sorted())")
              }
              if [0, 4098, 7942].contains(code) {
                log(
                  "Peer \(index + 1) lifecycle event \(code), fields=\(body.keys.sorted()), hold=\(body["bHold"] ?? .null), status=\(body["status"] ?? .null)"
                )
              }
              for key in ["add", "update"] {
                if case .array(let entries) = body[key] {
                  for case .object(let entry) in entries where entry["id"] == .integer(ownID) {
                    let flags = entry.filter {
                      ["bHold", "bVideoOn", "bCamera", "muted", "audio", "audioConnectionStatus"]
                        .contains($0.key)
                    }
                    if !flags.isEmpty { log("Peer \(index + 1) roster flags: \(flags)") }
                  }
                }
              }
              if code == 7939 {
                log(
                  "Peer \(index + 1) ended reason: \(body["reason"] ?? .null), subreason: \(body["subReason"] ?? .null), fields: \(body.keys.sorted())"
                )
              }
              guard [12304, 12306, 12308, 12298, 8204].contains(code) else { continue }
              log(
                "Peer \(index + 1) control response \(code): \(body.filter { ["id", "bOn", "res", "result"].contains($0.key) })"
              )
            }
          }
        }
        log("All participants registered; waiting for host admission")
        for index in sessions.indices {
          let session = sessions[index]
          try await session.waitForAdmission(timeout: .seconds(180))
          log(
            "Peer \(index + 1) admitted; state=\(await session.state), fields=\((await session.joinResponse)?.keys.sorted() ?? [])"
          )
          let stream = try await MediaSession(meeting: session)
          media.append(stream)
          try await stream.connect()
          log("Peer \(index + 1) ICE/DTLS connected")
        }
        var participantIDs: [Int64] = []
        for session in sessions { participantIDs.append(try await session.ownUserID()) }
        var receivers = media.map { _ in [Int64: VideoReceiver]() }
        var attachedTracks = media.map { _ in [Int64: RTCVideoTrack]() }
        var previousCounts = media.map { _ in [Int64: Int]() }
        var concurrentWindows = 0
        defer {
          for index in media.indices {
            for (id, track) in attachedTracks[index] {
              if let receiver = receivers[index][id] { track.remove(receiver) }
            }
          }
        }
        // Empty audio senders exercise silent RTP without requesting microphone capture.
        for index in sessions.indices {
          try await sessions[index].setAudioMuted(false)
          try await media[index].setVideoPublished(true)
        }
        try await Task.sleep(for: .seconds(1))
        for index in sessions.indices {
          try await media[index].setVideoSubscriptions(
            Set(participantIDs.enumerated().filter { $0.offset != index }.map(\.element)))
        }
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
          kCVPixelBufferWidthKey as String: 640,
          kCVPixelBufferHeightKey as String: 360,
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
          kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        guard
          CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
          let pool
        else { throw MediaError.unavailable }
        let context = CIContext()
        let frameCount = max(peerCount == 3 ? 450 : 300, Int(holdSeconds * 15))
        for frameNumber in 0..<frameCount {
          for index in media.indices {
            for (id, track) in media[index].remoteVideoTracksByParticipant
            where participantIDs.contains(id) {
              if attachedTracks[index][id] !== track {
                if let old = attachedTracks[index][id], let receiver = receivers[index][id] {
                  old.remove(receiver)
                }
                let receiver = VideoReceiver()
                receivers[index][id] = receiver
                attachedTracks[index][id] = track
                track.add(receiver)
              }
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer
            else { throw MediaError.unavailable }
            let color = CIColor(
              red: index == 0 ? 1 : 0, green: index == 1 ? 1 : 0,
              blue: peerCount == 3 ? (index == 2 ? 1 : 0) : (frameNumber % 30 < 15 ? 1 : 0))
            context.render(
              CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360)),
              to: buffer)
            let frame = RTCVideoFrame(
              buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0,
              timeStampNs: Int64(clamping: DispatchTime.now().uptimeNanoseconds))
            try media[index].sendVideoFrame(frame)
          }
          if frameNumber % 30 == 29 {
            var allAdvancing = true
            for index in media.indices {
              for other in media.indices where other != index {
                let id = participantIDs[other]
                let count = receivers[index][id]?.frames ?? 0
                if count <= (previousCounts[index][id] ?? 0) { allAdvancing = false }
                previousCounts[index][id] = count
              }
            }
            if allAdvancing { concurrentWindows += 1 }
          }
          try await Task.sleep(for: .milliseconds(67))
        }
        for (index, stream) in media.enumerated() {
          let stats = await stream.statistics()
          log(
            "Peer \(index + 1): video sent=\(stats.videoBytesSent), received=\(stats.videoBytesReceived), encoded=\(stats.videoFramesEncoded), decoded=\(stats.videoFramesDecoded), audio sent=\(stats.audioBytesSent), received=\(stats.audioBytesReceived), samples received=\(stats.audioSamplesReceived), played=\(stats.audioSamplesPlayed)"
          )
        }
        verified = concurrentWindows >= 2
        for index in media.indices {
          let stats = await media[index].statistics()
          verified =
            verified && stats.videoFramesDecoded > 0 && stats.audioBytesReceived > 0
            && stats.audioSamplesPlayed > 0
          for other in media.indices where other != index {
            let receiver = receivers[index][participantIDs[other]]
            let frames = receiver?.frames ?? 0
            let matching = receiver?.frames(forSourceIndex: other) ?? 0
            log(
              "Peer \(index + 1) source \(other + 1): frames=\(frames), matching color=\(matching)")
            verified =
              verified && frames >= 30
              && (peerCount == 3 ? matching * 10 >= frames * 9 : (receiver?.coloredFrames ?? 0) > 0)
          }
        }
        log("Concurrent receive windows: \(concurrentWindows)")
        log(
          verified
            ? "Bidirectional video decoded and audio playout verified"
            : "Bidirectional media NOT verified")
      } catch {
        if let failure = error as? MediaError {
          log("Media probe failed: \(failure)")
        } else if let failure = error as? MeetingSessionError {
          log("Meeting probe failed: \(failure)")
        } else if let failure = error as? URLError {
          log("Media probe transport failed with code: \(failure.code.rawValue)")
        } else {
          let diagnostic = error as NSError
          log("Media probe failed: \(diagnostic.domain) code \(diagnostic.code)")
        }
      }
      for stream in media { stream.close() }
      for session in sessions {
        do {
          try await session.leave()
          log("Server-confirmed leave")
        } catch {
          verified = false
          log("Server-confirmed leave failed")
          await session.close()
        }
      }
      exit(verified ? 0 : 1)
    }
  }
#else
  #if canImport(Darwin)
    import Darwin
  #else
    import Glibc
  #endif
  @main struct Probe {
    static func main() {
      print("Media probe requires an Apple platform")
      exit(2)
    }
  }
#endif
