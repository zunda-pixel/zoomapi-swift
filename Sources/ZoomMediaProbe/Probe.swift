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
        for index in 0..<2 {
          let request = MeetingJoinRequest(
            meetingNumber: number, displayName: "Swift media probe \(index + 1)",
            password: env["ZOOM_MEETING_PASSWORD"] ?? "")
          log("Peer \(index + 1) authorizing")
          let info = try await client.authenticate(request, credentials: credentials)
          log("Peer \(index + 1) authorized")
          let route = try await client.resolveMeeting(info, request: request, webRTCMedia: true)
          log("Peer \(index + 1) route resolved")
          let session = try await MeetingSession.join(route)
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
        log("Both participants registered; waiting for host admission")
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
        let receivers = media.map { _ in VideoReceiver() }
        for index in media.indices {
          for track in media[index].remoteVideoTracks { track.add(receivers[index]) }
        }
        defer {
          for index in media.indices {
            for track in media[index].remoteVideoTracks { track.remove(receivers[index]) }
          }
        }
        // Empty audio senders exercise silent RTP without requesting microphone capture.
        for index in sessions.indices {
          try await sessions[index].setAudioMuted(false)
          try await media[index].setVideoPublished(true)
        }
        try await Task.sleep(for: .seconds(1))
        try await sessions[1].subscribeVideo(userID: sessions[0].ownUserID())
        try await sessions[0].subscribeVideo(userID: sessions[1].ownUserID())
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
        for frameNumber in 0..<300 {
          for index in media.indices {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer
            else { throw MediaError.unavailable }
            let color = CIColor(
              red: index == 0 ? 1 : 0, green: index == 1 ? 1 : 0,
              blue: frameNumber % 30 < 15 ? 1 : 0)
            context.render(
              CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360)),
              to: buffer)
            let frame = RTCVideoFrame(
              buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0,
              timeStampNs: Int64(clamping: DispatchTime.now().uptimeNanoseconds))
            try media[index].sendVideoFrame(frame)
          }
          try await Task.sleep(for: .milliseconds(67))
        }
        for (index, stream) in media.enumerated() {
          let stats = await stream.statistics()
          log(
            "Peer \(index + 1): video sent=\(stats.videoBytesSent), received=\(stats.videoBytesReceived), encoded=\(stats.videoFramesEncoded), decoded=\(stats.videoFramesDecoded), audio sent=\(stats.audioBytesSent), received=\(stats.audioBytesReceived), samples received=\(stats.audioSamplesReceived), played=\(stats.audioSamplesPlayed)"
          )
        }
        let first = await media[0].statistics()
        let second = await media[1].statistics()
        for (index, receiver) in receivers.enumerated() {
          log("Peer \(index + 1): colored video frames=\(receiver.coloredFrames)")
        }
        verified =
          [first, second].allSatisfy {
            $0.videoFramesDecoded > 0 && $0.audioBytesReceived > 0 && $0.audioSamplesPlayed > 0
          } && receivers.allSatisfy { $0.coloredFrames > 0 }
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
