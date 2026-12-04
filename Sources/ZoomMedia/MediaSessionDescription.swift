#if canImport(WebRTC)
  import Foundation
  import ZoomAPI

  /// SDP is credential-bearing. Never log this value or its sections.
  struct MediaSessionDescription {
    struct Section {
      var lines: [String]
      var mid: String? { lines.first { $0.hasPrefix("a=mid:") }.map { String($0.dropFirst(6)) } }
      var kind: String { String(lines.first?.dropFirst(2).split(separator: " ").first ?? "") }
      var sends: Bool { lines.contains("a=sendonly") || lines.contains("a=sendrecv") }
      var rejected: Bool { lines.first?.split(separator: " ").dropFirst().first == "0" }

      func assigning(mid: String, fields: [String: JSONValue]) throws -> (
        Section, [String: JSONValue]
      ) {
        var section = self
        var response = fields
        let streamID = fields["msid"]?.streamString ?? UUID().uuidString
        guard !streamID.contains(where: { $0.isWhitespace }),
          !mid.contains(where: { $0.isWhitespace })
        else {
          throw MediaError.negotiationFailed
        }
        let trackID = UUID().uuidString
        var ssrcs: [String: JSONValue]
        if case .object(let value) = fields["ssrcs"] { ssrcs = value } else { ssrcs = [:] }
        for key in kind == "video" ? ["rtp", "rtx", "flexfec"] : ["rtp"] {
          if let number = ssrcs[key]?.streamInteger {
            guard (1...Int64(UInt32.max)).contains(number) else {
              throw MediaError.negotiationFailed
            }
          } else {
            ssrcs[key] = .integer(Int64(UInt32.random(in: 1...UInt32.max)))
          }
        }
        section.lines.removeAll {
          $0.hasPrefix("a=mid:") || $0.hasPrefix("a=msid:") || $0.hasPrefix("a=ssrc:")
            || $0.hasPrefix("a=ssrc-group:")
        }
        section.lines += ["a=mid:\(mid)", "a=msid:\(streamID) \(trackID)"]
        for key in kind == "video" ? ["rtp", "rtx", "flexfec"] : ["rtp"] {
          guard let number = ssrcs[key]?.streamInteger else { throw MediaError.negotiationFailed }
          section.lines += [
            "a=ssrc:\(number) cname:\(streamID)", "a=ssrc:\(number) msid:\(streamID) \(trackID)",
          ]
        }
        if kind == "video", let rtp = ssrcs["rtp"]?.streamInteger,
          let rtx = ssrcs["rtx"]?.streamInteger, let fec = ssrcs["flexfec"]?.streamInteger
        {
          section.lines += ["a=ssrc-group:FID \(rtp) \(rtx)", "a=ssrc-group:FEC-FR \(rtp) \(fec)"]
        }
        response["mid"] = .string(mid)
        response["msid"] = .string(streamID)
        response["ssrcs"] = .object(ssrcs)
        return (section, response)
      }

      func rejecting() -> Section {
        var section = self
        var media = section.lines[0].split(separator: " ").map(String.init)
        if media.count >= 2 {
          media[1] = "0"
          section.lines[0] = media.joined(separator: " ")
        }
        section.lines.removeAll {
          ["a=sendonly", "a=recvonly", "a=sendrecv", "a=inactive"].contains($0)
        }
        section.lines.append("a=inactive")
        return section
      }
    }
    var session: [String] = []
    var sections: [Section] = []

    init(_ sdp: String) throws {
      guard sdp.utf8.count <= 1_048_576 else { throw MediaError.negotiationFailed }
      for line in sdp.components(separatedBy: .newlines) where !line.isEmpty {
        if line.hasPrefix("m=") {
          sections.append(Section(lines: [line]))
        } else if sections.isEmpty {
          session.append(line)
        } else {
          sections[sections.count - 1].lines.append(line)
        }
      }
      let mids = sections.compactMap(\.mid)
      guard session.contains("v=0"), !sections.isEmpty, sections.count <= 256,
        mids.count == sections.count, Set(mids).count == mids.count
      else { throw MediaError.negotiationFailed }
    }

    var string: String { (session + sections.flatMap(\.lines)).joined(separator: "\r\n") + "\r\n" }

    mutating func synchronize(
      with offer: MediaSessionDescription, additions: [String: Section], deleted: Set<String>
    ) throws {
      let old = Dictionary(
        uniqueKeysWithValues: sections.compactMap { section in section.mid.map { ($0, section) } })
      sections = try offer.sections.map { offered in
        guard let mid = offered.mid, let answer = additions[mid] ?? old[mid],
          answer.kind == offered.kind
        else {
          throw MediaError.negotiationFailed
        }
        return deleted.contains(mid) || offered.rejected ? answer.rejecting() : answer
      }
      let group = "a=group:BUNDLE " + offer.sections.compactMap(\.mid).joined(separator: " ")
      session.removeAll { $0.hasPrefix("a=group:BUNDLE ") }
      session.append(group)
      if let index = session.firstIndex(where: { $0.hasPrefix("o=") }) {
        var origin = session[index].split(separator: " ").map(String.init)
        guard origin.count == 6, let version = UInt64(origin[2]), version < UInt64.max else {
          throw MediaError.negotiationFailed
        }
        origin[2] = String(version + 1)
        session[index] = origin.joined(separator: " ")
      }
    }
  }
#endif
