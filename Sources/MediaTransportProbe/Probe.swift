import Foundation
import NativeMediaCodecs
import ZoomMediaTransport

#if canImport(Glibc)
  import Glibc
#else
  import Darwin
#endif

@MainActor
private final class Receiver {
  let codec: H264Codec
  let opus: OpusCodec
  var video: VideoDepacketizer?
  var frames = 0
  var matching = 0
  var reports = 0
  var audio: [Int16] = []
  let red: Bool
  init(red: Bool) throws {
    self.red = red
    codec = try H264Codec(width: 160, height: 96)
    opus = try OpusCodec()
  }
  func receive(_ packet: AuthenticatedRTP) throws {
    if packet.payloadType == 96 {
      if video == nil { video = try VideoDepacketizer(payloadType: 96, ssrc: packet.ssrc) }
      for unit in try video!.receive(
        packet, arrivalTimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
      {
        for frame in try codec.decode(
          VideoAccessUnit(annexB: unit.bytes, timestamp90k: Int64(unit.timestamp)))
        {
          frames += 1
          let center = (frame.width * (frame.height / 2) + frame.width / 2) * 4
          let r = frame.bgra[center + 2]
          let g = frame.bgra[center + 1]
          if red ? (r > 140 && g < 70) : (g > 140 && r < 70) { matching += 1 }
        }
      }
    } else if packet.payloadType == 111 {
      audio += try opus.decode(packet.payload).pcm48k
    }
  }
  func verifies(frequency: Double) -> Bool {
    guard frames >= 20, matching == frames, reports >= 2, audio.count > 20_000 else { return false }
    func power(_ frequency: Double) -> Double {
      var x = 0.0
      var y = 0.0
      for (i, sample) in audio.enumerated() {
        let phase = 2 * Double.pi * frequency * Double(i) / 48000
        x += Double(sample) * cos(phase)
        y += Double(sample) * sin(phase)
      }
      return x * x + y * y
    }
    return power(frequency) > 100 * power(frequency == 440 ? 660 : 440)
  }
}

@main
struct Probe {
  @MainActor static func main() async {
    var transports: [SecureMediaTransport] = []
    var readers: [Task<Void, any Error>] = []
    do {
      let left = try await SecureMediaTransport(bindHost: "127.0.0.1")
      transports.append(left)
      let right = try await SecureMediaTransport(bindHost: "127.0.0.1")
      transports.append(right)
      async let a: Void = left.connect(
        to: RemoteMediaPeer(
          host: "127.0.0.1", port: right.localPort,
          fingerprint: right.localFingerprint, ice: right.localICE, isDTLSClient: false),
        payloadTypes: [96, 111])
      async let b: Void = right.connect(
        to: RemoteMediaPeer(
          host: "127.0.0.1", port: left.localPort,
          fingerprint: left.localFingerprint, ice: left.localICE, isDTLSClient: true),
        payloadTypes: [96, 111], controllingICE: false)
      try await a
      try await b
      let receivers = try [Receiver(red: false), Receiver(red: true)]
      for index in transports.indices {
        let transport = transports[index]
        let receiver = receivers[index]
        readers.append(
          Task {
            for await packet in transport.incomingRTP { try receiver.receive(packet) }
          })
        readers.append(
          Task {
            for await packet in transport.incomingRTCP {
              if packet.count >= 28, packet[1] == 200 { receiver.reports += 1 }
            }
          })
      }
      let codecs = try [H264Codec(width: 160, height: 96), H264Codec(width: 160, height: 96)]
      let opus = try [OpusCodec(), OpusCodec()]
      let video = try [
        VideoPacketizer(payloadType: 96, ssrc: 100), VideoPacketizer(payloadType: 96, ssrc: 200),
      ]
      let audio = try [
        AudioPacketizer(payloadType: 111, ssrc: 101), AudioPacketizer(payloadType: 111, ssrc: 201),
      ]
      let colorFrames: [[UInt8]] = (0..<2).map { index in
        let pixel: [UInt8] = index == 0 ? [0, 0, 255, 255] : [0, 255, 0, 255]
        return Array(repeating: pixel, count: 160 * 96).flatMap { $0 }
      }
      for tick in 0..<150 {
        for index in 0..<2 {
          if tick % 3 == 0 {
            let frame = VideoFrame(
              width: 160, height: 96, bgra: colorFrames[index], timestamp90k: Int64(tick * 1800))
            for unit in try codecs[index].encode(frame, forceKeyframe: tick == 0) {
              try video[index].send(
                annexB: unit.annexB, captureTimeNanoseconds: UInt64(tick) * 20_000_000,
                through: transports[index])
            }
          }
          let frequency = index == 0 ? 440.0 : 660.0
          let samples = (0..<960).map { offset in
            Int16(10_000 * sin(2 * Double.pi * frequency * Double(tick * 960 + offset) / 48000))
          }
          let packet = try opus[index].encode(AudioFrame(channels: 1, pcm48k: samples))
          try audio[index].send(opus: packet, sampleCount: 960, through: transports[index])
          if tick % 50 == 0 {
            if let report = video[index].senderReport() { try transports[index].sendRTCP(report) }
            if let report = audio[index].senderReport() { try transports[index].sendRTCP(report) }
          }
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      try await Task.sleep(for: .milliseconds(500))
      for transport in transports { try await transport.close() }
      for reader in readers { try await reader.value }
      for (index, receiver) in receivers.enumerated() {
        print(
          "Peer \(index): decodedVideo=\(receiver.frames) matchingColor=\(receiver.matching) decodedAudioSamples=\(receiver.audio.count) authenticatedReports=\(receiver.reports)"
        )
        guard receiver.verifies(frequency: index == 0 ? 660 : 440) else {
          throw RTPMediaError.invalidPacket
        }
      }
      print("PASS: real UDP, ICE, DTLS/SRTP, bidirectional H264 pixels and distinct Opus waveforms")
    } catch {
      for transport in transports { try? await transport.close() }
      for reader in readers { reader.cancel() }
      print("FAIL: \(error)")
      exit(1)
    }
  }
}
