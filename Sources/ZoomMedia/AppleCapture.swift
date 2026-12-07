#if canImport(AVFoundation)
  import AVFoundation
  import Foundation
  import Synchronization
  import NativeMediaCodecs

  private final class CaptureRunner: Sendable {
    private let session = Mutex(AVCaptureSession())
    private let queue = DispatchQueue(label: "zoom.camera.lifecycle")
    var isRunning: Bool { session.withLock { $0.isRunning } }
    var isInterrupted: Bool {
      #if os(iOS)
        session.withLock { $0.isInterrupted }
      #else
        false
      #endif
    }
    func configure(relay: FrameRelay, frameQueue: DispatchQueue) throws {
      try session.withLock { session in
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .vga640x480
        #if os(iOS)
          let device = AVCaptureDevice.default(
            .builtInWideAngleCamera, for: .video, position: .front)
        #else
          let device = AVCaptureDevice.default(for: .video)
        #endif
        guard let device else { throw MediaError.cameraUnavailable }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw MediaError.cameraUnavailable }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(relay, queue: frameQueue)
        guard session.canAddOutput(output) else { throw MediaError.cameraUnavailable }
        session.addOutput(output)
        #if os(iOS)
          if let connection = output.connection(with: .video),
            connection.isVideoRotationAngleSupported(90)
          {
            connection.videoRotationAngle = 90
          }
        #endif
      }
    }
    func start() async {
      await withCheckedContinuation { continuation in
        queue.async { [self] in
          session.withLock { $0.startRunning() }
          continuation.resume()
        }
      }
    }
    func stop() async {
      await withCheckedContinuation { continuation in
        queue.async { [self] in
          session.withLock { $0.stopRunning() }
          continuation.resume()
        }
      }
    }
  }

  private final class FrameRelay: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    Sendable
  {
    let continuation: AsyncStream<VideoFrame>.Continuation
    let count = Mutex((total: 0, nonBlack: 0))
    init(_ continuation: AsyncStream<VideoFrame>.Continuation) { self.continuation = continuation }
    func captureOutput(
      _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
      from connection: AVCaptureConnection
    ) {
      guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
      let width = CVPixelBufferGetWidth(image)
      let height = CVPixelBufferGetHeight(image)
      guard (1...4096).contains(width), (1...4096).contains(height) else { return }
      CVPixelBufferLockBaseAddress(image, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(image) else { return }
      let stride = CVPixelBufferGetBytesPerRow(image)
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      bytes.withUnsafeMutableBytes { destination in
        for row in 0..<height {
          destination.baseAddress!.advanced(by: row * width * 4).copyMemory(
            from: base.advanced(by: row * stride), byteCount: width * 4)
        }
      }
      let time = CMTimeConvertScale(
        CMSampleBufferGetPresentationTimeStamp(sampleBuffer), timescale: 90000, method: .default)
      continuation.yield(
        VideoFrame(width: width, height: height, bgra: bytes, timestamp90k: time.value))
      count.withLock { metrics in
        metrics.total += 1
        if metrics.total % 15 == 1 {
          for y in 1...3 {
            for x in 1...3 {
              let offset = (height * y / 4 * width + width * x / 4) * 4
              if bytes[offset] > 24 || bytes[offset + 1] > 24 || bytes[offset + 2] > 24 {
                metrics.nonBlack += 1
                return
              }
            }
          }
        }
      }
    }
  }

  @MainActor
  public final class CameraCapture {
    public let frames: AsyncStream<VideoFrame>
    private let runner = CaptureRunner()
    private let relay: FrameRelay
    private let queue = DispatchQueue(label: "zoom.camera.frames")
    private var configured = false
    private var starting = false
    private var generation = UUID()
    public var frameCount: Int { relay.count.withLock { $0.total } }
    public var nonBlackSampleCount: Int { relay.count.withLock { $0.nonBlack } }
    public var isInterrupted: Bool {
      #if os(iOS)
        runner.isInterrupted
      #else
        false
      #endif
    }
    public var isRunning: Bool { runner.isRunning }
    public init() {
      let pair = AsyncStream<VideoFrame>.makeStream(bufferingPolicy: .bufferingNewest(3))
      frames = pair.stream
      relay = FrameRelay(pair.continuation)
    }
    isolated deinit {
      relay.continuation.finish()
      let runner = runner
      Task { await runner.stop() }
    }
    public func start() async throws {
      guard !starting else { throw MediaError.captureInProgress }
      starting = true
      defer { starting = false }
      let token = UUID()
      generation = token
      guard await AVCaptureDevice.requestAccess(for: .video) else {
        throw MediaError.permissionDenied
      }
      try Task.checkCancellation()
      guard generation == token else { throw CancellationError() }
      if !configured {
        try runner.configure(relay: relay, frameQueue: queue)
        configured = true
      }
      await runner.start()
      do {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while frameCount == 0 {
          try Task.checkCancellation()
          guard generation == token else { throw CancellationError() }
          guard !isInterrupted else { throw MediaError.cameraInterrupted }
          guard ContinuousClock.now < deadline else { throw MediaError.cameraFramesUnavailable }
          try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
      } catch {
        await runner.stop()
        throw error
      }
    }
    public func stop() async {
      generation = UUID()
      await runner.stop()
    }
  }

  private final class AudioRelay: Sendable {
    let continuation: AsyncStream<AudioFrame>.Continuation
    private struct State {
      let converter: AVAudioConverter
      var samples: [Int16] = []
    }
    private let state: Mutex<State>
    init(continuation: AsyncStream<AudioFrame>.Continuation, converter: AVAudioConverter) {
      self.continuation = continuation
      state = Mutex(State(converter: converter))
    }
    func receive(_ input: AVAudioPCMBuffer) {
      let ready: [[Int16]] = state.withLock { state in
        let converter = state.converter
        guard
          let output = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: AVAudioFrameCount(
              ceil(Double(input.frameLength) * 48000 / input.format.sampleRate)) + 32)
        else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, result in
          if supplied {
            result.pointee = .noDataNow
            return nil
          }
          supplied = true
          result.pointee = .haveData
          return input
        }
        guard status != .error, error == nil, let data = output.int16ChannelData?.pointee else {
          return []
        }
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
        state.samples += samples
        var ready: [[Int16]] = []
        while state.samples.count >= 960 {
          ready.append(Array(state.samples.prefix(960)))
          state.samples.removeFirst(960)
        }
        return ready
      }
      for samples in ready { continuation.yield(AudioFrame(channels: 1, pcm48k: samples)) }
    }
  }

  @MainActor
  final class MicrophoneCapture {
    let frames: AsyncStream<AudioFrame>
    private let continuation: AsyncStream<AudioFrame>.Continuation
    private var engine: AVAudioEngine?
    private var relay: AudioRelay?
    private var generation = UUID()
    init() {
      (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(25))
    }
    func start() async throws {
      let token = UUID()
      generation = token
      guard await AVCaptureDevice.requestAccess(for: .audio) else {
        throw MediaError.permissionDenied
      }
      try Task.checkCancellation()
      guard generation == token else { throw CancellationError() }
      #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(
          .playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try AVAudioSession.sharedInstance().setActive(true)
      #endif
      let engine = AVAudioEngine()
      let input = engine.inputNode
      let source = input.outputFormat(forBus: 0)
      guard source.sampleRate > 0, source.channelCount > 0,
        let target = AVAudioFormat(
          commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: false),
        let converter = AVAudioConverter(from: source, to: target)
      else { throw MediaError.unavailable }
      let relay = AudioRelay(continuation: continuation, converter: converter)
      input.installTap(onBus: 0, bufferSize: 960, format: source) { buffer, _ in
        relay.receive(buffer)
      }
      self.engine = engine
      self.relay = relay
      do { try engine.start() } catch {
        stop()
        throw error
      }
    }
    func stop() {
      generation = UUID()
      engine?.inputNode.removeTap(onBus: 0)
      engine?.stop()
      engine = nil
      relay = nil
      continuation.finish()
    }
    isolated deinit {
      engine?.inputNode.removeTap(onBus: 0)
      engine?.stop()
      continuation.finish()
    }
  }

  private final class PlaybackQueue: Sendable {
    let counts = Mutex([UInt32: Int]())
    let played = Mutex(UInt64(0))
  }

  @MainActor
  final class AudioPlayback {
    private let engine = AVAudioEngine()
    private var players: [UInt32: AVAudioPlayerNode] = [:]
    private let queued = PlaybackQueue()
    private let format: AVAudioFormat
    var playedSampleCount: UInt64 { queued.played.withLock { $0 } }
    init() throws {
      #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(
          .playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try AVAudioSession.sharedInstance().setActive(true)
      #endif
      guard
        let format = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)
      else { throw MediaError.unavailable }
      self.format = format
      try engine.start()
    }
    func play(_ frame: AudioFrame, source: UInt32) throws {
      guard queued.counts.withLock({ $0[source, default: 0] < 25 }) else { return }
      let player: AVAudioPlayerNode
      if let existing = players[source] {
        player = existing
      } else {
        guard players.count < 128 else { return }
        player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        players[source] = player
        player.play()
      }
      let count = frame.pcm48k.count / frame.channels
      guard
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
        let samples = buffer.floatChannelData?.pointee
      else { throw MediaError.unavailable }
      buffer.frameLength = AVAudioFrameCount(count)
      for i in 0..<count { samples[i] = Float(frame.pcm48k[i * frame.channels]) / 32768 }
      queued.counts.withLock { $0[source, default: 0] += 1 }
      player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [queued] _ in
        queued.played.withLock { $0 += UInt64(count) }
        queued.counts.withLock { $0[source] = max(0, $0[source, default: 0] - 1) }
      }
    }
    func stop() {
      for player in players.values { player.stop() }
      engine.stop()
      players = [:]
    }
    isolated deinit {
      for player in players.values { player.stop() }
      engine.stop()
    }
  }
#endif
