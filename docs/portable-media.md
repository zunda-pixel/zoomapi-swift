# Portable Zoom media

The media transport uses 1amageek/swift-webrtc plus swift-nio-udp on Linux,
iOS and macOS. It no longer links stasel/WebRTC. Video and audio cross the
public boundary as owned BGRA pixels and 48 kHz signed Int16 PCM samples.

## Dependencies

- Swift 6.4.
- `swift-webrtc` upstream `f35ac95`, with the focused media-only patch pinned
  to `zunda-pixel/swift-webrtc` commit `8b647b8e7aed9d0b997d41fb7e2a20c21cf890ba`.
  This adds authenticated RTX receive support and disables SCTP when the negotiated SDP contains only RTP media. The
  default DataChannel behavior remains unchanged. Upstream prerequisite tests
  cover SRTP/SRTCP round trips and the absence of SCTP INIT traffic.
- DTLS RSA server interoperability uses pinned forks: `swift-tls`
  `38added82d58ed9e467501ce78007855a474b85e` and `swift-ssl`
  `86d5ce7b65180bccb1c84cc51c8d496bbe6e47e6`. They offer
  ECDHE_RSA/AES-128-GCM with scheme-bound RSA signature verification;
  certificate fingerprints remain mandatory.
- Linux WebSocketKit uses the pinned `zunda-pixel/websocket-kit` fork at
  `561dec0` to fail unfinished upgrades when the TCP peer closes.
- `1amageek/swift-nio-udp` 1.1.5 provides the actual UDP sockets. A bounded
  synchronous admission queue bridges its asynchronous writer to WebRTC.
- Linux: libavcodec, libavutil, libswscale, libopus and zlib. The distribution's
  FFmpeg must include the libx264 encoder. Apple uses VideoToolbox and
  AVAudioConverter, without FFmpeg or an Opus binary dependency.

On Ubuntu:

```sh
sudo apt-get update
sudo apt-get install -y libavcodec-dev libavutil-dev libswscale-dev libopus-dev zlib1g-dev pkg-config
swift test
swift run MediaTransportProbe
```

`MediaTransportProbe` creates two independent peers on real localhost UDP
sockets, performs authenticated ICE checks and mutual DTLS fingerprint
verification, then sends H.264 and Opus in both directions over SRTP. It verifies
decoded red/green pixels and distinct 440/660 Hz PCM waveforms. It never joins a
Zoom meeting or requests camera/microphone access.

## SDK boundary

`MediaSession` is isolated to MainActor on every platform. After meeting
admission, construct it using `try await MediaSession(meeting: meeting)` and call
`try await media.connect()`.

- `setVideoPublished(true)` enables video publication; `sendVideoFrame(_:)`
  accepts `VideoFrame(width:height:bgra:timestamp90k:)`. BGRA contains exactly
  width × height × 4 bytes and timestamps use a monotonic 90 kHz clock.
- `setAudioPublished(true)` enables caller-provided PCM publication without
  opening a microphone. `sendAudioFrame(_:)` accepts 960 samples per channel
  (20 ms) at 48 kHz, with one or two interleaved channels.
- `incomingVideo` yields `ParticipantVideoFrame` with participant ID and owned
  pixels. `remoteVideoFramesByParticipant` retains the latest decoded frame for
  each subscribed participant. `incomingAudio` yields decoded PCM; consumers
  perform their own playback or processing on Linux.
- `setVideoSubscriptions(_:)` subscribes to all requested participant IDs at
  once. Scrolling the Example UI does not change subscriptions.
- `close()` cancels signaling/readers and begins transport/capture shutdown.

On Apple, `startCamera()` and `setMicrophoneEnabled(true)` use AVFoundation;
received audio is played through AVAudioEngine. The waiting-room camera uses
the same local capture implementation with no network publication. Linux
applications provide frames/PCM from their own device or file integrations;
Linux device capture/playback is not bundled with this SDK.

## Wire behavior

The Zoom media SDP and dynamic stream requests remain in this repository.
The upstream SDP facade is DataChannel-only and is not used for Zoom RTP SDP.
The integration negotiates H.264 High (640c1f), packetization-mode 1, RTX receive and Opus/RED, binds SSRCs to
participant IDs, requests keyframes through RTCP PLI, and uses a bounded audio
reorder window. Selected BUNDLE transport security attributes must be unambiguous; certificate fingerprint
verification and authenticated SRTP are mandatory.

UDP candidate routing currently requires a reachable direct UDP candidate.
TURN relay selection and ICE restarts are not implemented. Generic NACK and RTX retransmission,
congestion adaptation and screen sharing are also not implemented.

## Verification record — 2026-12-05

- Linux aarch64, Ubuntu 24.04, Swift 6.4.3: real UDP encrypted two-peer probe
  decoded 50/50 matching-color video frames and 144,000 PCM samples per peer,
  with each peer receiving the other source's waveform.
- macOS: the same probe decoded 50/50 matching-color frames and 143,880 PCM
  samples per peer. AudioConverter's priming delay accounts for the difference.
- Media stream/SDP and audio reorder tests run on Linux without platform skips.
- A real Zoom meeting with three independent Linux clients passed using the
  production SDP and transport. Each client concurrently decoded the other
  two participants: 453, 448 and 447 total video frames respectively.
  All six source/destination pairs decoded at least 30 correctly colored
  frames, with 15 windows where every receive counter advanced.
- Received PCM totals were 1,367,040 / 1,393,920 / 1,395,840 samples.
  Each receiver's waveform matched remote tones rather than its own source.
- OpenSSL interoperability passed for ECDSA and RSA server certificates,
  including full 60-byte SRTP exporter equality and wrong-fingerprint rejection.
- iOS device build passed. Camera/microphone hardware behavior on the new
  backend still requires device verification. An additional macOS live join
  was rejected at authentication (code 200); it is not a media acceptance result.

See [sanitized live results](live-portable-media-trace.json). Earlier native
WebRTC traces are historical and do not validate this backend.
