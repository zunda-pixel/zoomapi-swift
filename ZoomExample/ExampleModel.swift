import Foundation
import Observation
import ZoomAPI
import ZoomMedia

#if canImport(WebRTC)
  import WebRTC
#endif

@MainActor
@Observable
final class ExampleModel {
  struct Input: Equatable {
    var clientID = ""
    var clientSecret = ""
    var meetingNumber = ""
    var password = ""
    var displayName = "Swift Example"
    var email = ""
    var invitationURL = ""
    var zak = ""
    var onBehalfToken = ""

    var normalizedMeetingNumber: String {
      meetingNumber.filter { !$0.isWhitespace && $0 != "-" }
    }
  }

  enum Operation: String, CaseIterable, Identifiable {
    case jwt, authenticate, resolve, join, leave

    var id: Self { self }
    var title: String {
      switch self {
      case .jwt: "JWTを生成"
      case .authenticate: "認証を確認"
      case .resolve: "接続先を解決"
      case .join: "会議に参加"
      case .leave: "会議から退出"
      }
    }

    var logName: String {
      switch self {
      case .jwt: "JWT生成"
      case .authenticate: "認証確認"
      case .resolve: "接続先の解決"
      case .join: "会議への参加"
      case .leave: "会議からの退出"
      }
    }
  }

  struct Event: Identifiable {
    let id = UUID()
    let date = Date.now
    let message: String
    let isError: Bool
  }

  #if canImport(WebRTC)
    private(set) var waitingCamera: WaitingCamera?
    private(set) var media: MediaSession?
    private(set) var mediaBusy = false
    private(set) var cameraEnabled = false
    private(set) var microphoneEnabled = false
    private(set) var mediaStatus = "未接続"
    private(set) var remoteVideoByParticipant: [Int64: RTCVideoTrack] = [:]
    private(set) var cameraRequested = false
    private(set) var microphoneRequested = false
    private(set) var videoReadyParticipants: Set<Int64> = []
    private var mediaOperationID = UUID()
  #endif

  struct MeetingPresentation: Identifiable { let id = UUID() }
  var meetingPresentation: MeetingPresentation?
  private(set) var isExitingMeeting = false
  var input = Input()
  private(set) var operation: Operation?
  private(set) var participants: [MeetingParticipant] = []
  private(set) var admission: MeetingAdmission = .unknown
  private(set) var sessionState: MeetingSessionState?
  private(set) var jwt = ""
  private(set) var jwtClaims = ""
  private(set) var resultTitle = ""
  private(set) var resultText = ""
  private(set) var errorMessage: String?
  private(set) var events: [Event] = []

  #if canImport(WebRTC)
    @ObservationIgnored private var mediaTask: Task<Void, Never>?
  #endif
  @ObservationIgnored private var info: MeetingInfoResponse?
  @ObservationIgnored private var route: AuthorizedMeeting?
  @ObservationIgnored private var session: MeetingSession?
  @ObservationIgnored private var operationTask: Task<Void, Never>?
  @ObservationIgnored private let client: MeetingClient<URLSession>

  init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 60
    client = MeetingClient(httpClient: URLSession(configuration: configuration))
    #if DEBUG
      // Opt-in launch-time inputs for local UI verification.
      if ProcessInfo.processInfo.arguments.contains("--prefill-from-environment") {
        let environment = ProcessInfo.processInfo.environment
        input.clientID = environment["ZOOM_CLIENT_ID"] ?? ""
        input.clientSecret = environment["ZOOM_CLIENT_SECRET"] ?? ""
        input.meetingNumber = environment["ZOOM_MEETING_NUMBER"] ?? ""
        input.password = environment["ZOOM_MEETING_PASSWORD"] ?? ""
      }
    #endif
  }

  deinit {
    operationTask?.cancel()
    #if canImport(WebRTC)
      mediaTask?.cancel()
    #endif
  }

  var isBusy: Bool { operation != nil }
  var hasActiveSession: Bool {
    switch sessionState {
    case .connecting, .joining, .joined, .leaving: true
    default: false
    }
  }
  var inputsDisabled: Bool { isBusy || hasActiveSession }
  var canSign: Bool {
    let number = input.normalizedMeetingNumber
    return !input.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && input.clientSecret.utf8.count >= 32
      && (9...11).contains(number.count)
      && number.utf8.allSatisfy { (48...57).contains($0) }
  }
  var canConnect: Bool {
    canSign && !input.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var status: String {
    if let operation { return "\(operation.title)中…" }
    switch sessionState {
    case .joining: return "会議へ入室中…"
    case .joined:
      return admission == .waiting ? "待機室（ホストの許可待ち）" : admission == .admitted ? "参加中" : "参加状態を確認中"
    case .left: return "退出済み"
    case .closed: return "接続を閉じました"
    case .failed: return "接続が終了しました"
    default: break
    }
    if route != nil { return "接続準備完了" }
    if info != nil { return "認証済み" }
    return "未接続"
  }

  func invalidatePreparedResults() {
    guard !inputsDisabled else { return }
    info = nil
    route = nil
    jwt = ""
    jwtClaims = ""
    resultTitle = ""
    resultText = ""
    errorMessage = nil
    sessionState = nil
  }

  func importInvitation() {
    guard !inputsDisabled else { return }
    guard
      let url = URLComponents(
        string: input.invitationURL.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.scheme == "https", let host = url.host?.lowercased(),
      host == "zoom.us" || host.hasSuffix(".zoom.us"), url.user == nil, url.password == nil,
      url.path.split(separator: "/").count == 2,
      url.path.split(separator: "/").first == "j",
      let number = url.path.split(separator: "/").last,
      (9...11).contains(number.count), number.utf8.allSatisfy({ (48...57).contains($0) })
    else {
      errorMessage = "https://…zoom.us/j/会議ID の招待URLを入力してください。"
      return
    }
    input.meetingNumber = String(number)
    input.password = url.queryItems?.first { $0.name == "pwd" }?.value ?? ""
    errorMessage = nil
    record("招待URLから会議情報を入力しました。")
  }

  func run(_ selected: Operation) {
    guard !isBusy else { return }
    if selected == .leave {
      guard sessionState == .joined else { return }
    } else {
      guard !hasActiveSession, selected == .jwt ? canSign : canConnect else { return }
    }
    if selected == .join { meetingPresentation = MeetingPresentation() }
    operation = selected
    errorMessage = nil
    resultTitle = ""
    resultText = ""
    record("\(selected.logName)を開始しました。")
    operationTask = Task {
      defer {
        operation = nil
        operationTask = nil
      }
      do {
        try await perform(selected)
        try Task.checkCancellation()
        record("\(selected.logName)が完了しました。")
      } catch {
        await refreshSessionState()
        let cancelled =
          Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
        errorMessage = cancelled ? nil : Self.message(for: error)
        record(cancelled ? "操作をキャンセルしました。" : Self.message(for: error), isError: !cancelled)
      }
    }
  }

  private func perform(_ selected: Operation) async throws {
    if selected == .leave {
      #if canImport(WebRTC)
        stopMedia()
      #endif
      try await session?.leave()
      await refreshSessionState()
      resultTitle = "正常に退出しました"
      resultText = "サーバーの退出応答を確認しました。"
      return
    }
    let credentials = try MeetingJWT(
      clientID: input.clientID.trimmingCharacters(in: .whitespacesAndNewlines),
      clientSecret: input.clientSecret
    )
    let request = MeetingJoinRequest(
      meetingNumber: input.normalizedMeetingNumber,
      displayName: input.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
      password: input.password, email: input.email, language: "ja-JP",
      zak: input.zak.isEmpty ? nil : input.zak,
      onBehalfToken: input.onBehalfToken.isEmpty ? nil : input.onBehalfToken
    )
    if selected == .jwt {
      let token = try await credentials.sign(meetingNumber: request.meetingNumber)
      try Task.checkCancellation()
      jwt = token
      let payload = String(token.split(separator: ".")[1])
      let base64 =
        payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        + String(repeating: "=", count: (4 - payload.count % 4) % 4)
      if let data = Data(base64Encoded: base64),
        let value = try? JSONDecoder().decode(JSONValue.self, from: data)
      {
        jwtClaims = Self.formatted(value)
      }
      resultTitle = "JWTを生成しました"
      resultText = "HS256 / 参加者 / 有効期間2時間。ネットワーク通信は行っていません。"
      return
    }
    if selected == .authenticate || info == nil {
      let response = try await client.authenticate(request, credentials: credentials)
      try Task.checkCancellation()
      info = response
      route = nil
      resultTitle = "会議情報の認証に成功しました"
      resultText = Self.formatted(response.result ?? .null)
    }
    if selected == .authenticate { return }
    if selected == .resolve || route == nil, let info {
      let resolved = try await client.resolveMeeting(info, request: request, webRTCMedia: true)
      try Task.checkCancellation()
      route = resolved
      resultTitle = "接続先を解決しました"
      resultText = "RWCへの問い合わせに成功し、認証付きのシグナリング接続先を取得しました。"
    }
    if selected == .resolve { return }
    guard let route else { return }
    let authorization = info
    // A route may be single-use or expire. Retry through authorization after any join attempt.
    self.route = nil
    info = nil
    await session?.close()
    session = nil
    var candidate = route
    var excluded: Set<String> = []
    var joinedSession: MeetingSession?
    for _ in 0..<8 {
      do {
        joinedSession = try await MeetingSession.join(candidate)
        break
      } catch MeetingSessionError.webRTCUnavailable {
        guard let authorization, let host = candidate.signalingHost else {
          throw MeetingSessionError.webRTCUnavailable
        }
        excluded.insert(host.lowercased())
        record("WebRTC対応の接続先へ切り替えています。")
        candidate = try await client.resolveMeeting(
          authorization, request: request, webRTCMedia: true, excludingRWGHosts: excluded)
      }
    }
    guard let joined = joinedSession else { throw MeetingSessionError.webRTCUnavailable }
    if Task.isCancelled {
      await joined.close()
      throw CancellationError()
    }
    session = joined
    sessionState = await joined.state
    admission = await joined.admission
    resultTitle = "会議に参加しました"
    resultText = Self.formatted(.object(await joined.joinResponse ?? [:]))
  }

  func monitorSession() async {
    while !Task.isCancelled {
      await refreshSessionState()
      #if canImport(WebRTC)
        if let media {
          remoteVideoByParticipant = media.remoteVideoTracksByParticipant
          switch media.state {
          case .connected:
            let stats = await media.statistics()
            #if DEBUG
              if cameraRequested {
                print(
                  "[Camera] captured=\(stats.cameraFramesCaptured) nonBlack=\(stats.cameraNonBlackSamples) running=\(stats.cameraCaptureRunning) interrupted=\(stats.cameraCaptureInterrupted) enabled=\(media.localVideoTrack.isEnabled) encoded=\(stats.videoFramesEncoded) sent=\(stats.videoBytesSent)"
                )
              }
            #endif
            videoReadyParticipants = Set(
              stats.videoFramesReceivedByParticipant.compactMap { id, count in
                count > 0 && participants.contains(where: { $0.id == id && $0.isVideoOn })
                  ? id : nil
              })
            mediaStatus =
              "映像 送信 \(stats.videoBytesSent) / 受信 \(stats.videoBytesReceived) bytes・復号 \(stats.videoFramesDecoded) frames、音声 送信 \(stats.audioBytesSent) / 受信 \(stats.audioBytesReceived) bytes・再生 \(stats.audioSamplesPlayed) samples"
          case .failed: mediaStatus = "メディア接続失敗"
          default: break
          }
        }
      #endif
      #if canImport(WebRTC)
        reconcileMeetingMedia()
      #endif
      do { try await Task.sleep(for: .seconds(1)) } catch { return }
    }
  }

  private func refreshSessionState() async {
    guard let session else { return }
    let current = await session.state
    let ownID = try? await session.ownUserID()
    participants = await session.participants.values.filter {
      $0.id != ownID && !$0.isInWaitingRoom
    }.sorted { $0.id < $1.id }
    #if canImport(WebRTC)
      videoReadyParticipants.formIntersection(participants.filter(\.isVideoOn).map(\.id))
      remoteVideoByParticipant = remoteVideoByParticipant.filter { id, _ in
        participants.contains { $0.id == id }
      }
    #endif
    admission = await session.admission
    #if canImport(WebRTC)
      if admission == .waiting, media != nil { stopMedia(preservePreferences: true) }
    #endif
    guard current != sessionState else { return }
    sessionState = current
    #if canImport(WebRTC)
      if current == .failed || current == .left || current == .closed || current == .joining {
        stopMedia(preservePreferences: current == .joining)
      }
    #endif
    if current == .failed {
      errorMessage = "接続が終了しました。認証または参加をやり直してください。"
      record("サーバーとの接続が終了しました。", isError: true)
    }
  }

  func cancel() { operationTask?.cancel() }

  func closeConnection() {
    cancel()
    #if canImport(WebRTC)
      stopMedia()
    #endif
    guard let current = session else { return }
    Task {
      await current.close()
      await refreshSessionState()
      record("接続を閉じました。正常退出の応答確認とは異なります。")
    }
  }

  #if canImport(WebRTC)
    private var desiredVideoSubscriptions: Set<Int64> {
      Set(participants.filter(\.isVideoOn).map(\.id))
    }

    func toggleCamera() {
      errorMessage = nil
      cameraRequested.toggle()
      if !cameraRequested {
        media?.localVideoTrack.isEnabled = false
        waitingCamera?.track.isEnabled = false
      }
      reconcileMeetingMedia()
    }

    func toggleMicrophone() {
      errorMessage = nil
      microphoneRequested.toggle()
      if !microphoneRequested { media?.localAudioTrack?.isEnabled = false }
      reconcileMeetingMedia()
    }

    func retryMedia() {
      stopMedia(preservePreferences: true)
      errorMessage = nil
      reconcileMeetingMedia()
    }

    private func reconcileMeetingMedia() {
      guard meetingPresentation != nil, !mediaBusy, !isExitingMeeting else { return }
      if admission != .admitted {
        reconcileWaitingCamera()
        return
      }
      guard !isBusy,
        sessionState == .joined, admission == .admitted, let session,
        media == nil || media?.state == .connected
      else { return }
      if let media, cameraRequested == cameraEnabled, microphoneRequested == microphoneEnabled,
        media.videoSubscriptions == desiredVideoSubscriptions
      {
        return
      }
      mediaBusy = true
      let operationID = UUID()
      mediaOperationID = operationID
      mediaTask = Task {
        defer {
          if mediaOperationID == operationID {
            mediaBusy = false
            mediaTask = nil
          }
        }
        do {
          if let preview = waitingCamera {
            await preview.stop()
            try Task.checkCancellation()
            if waitingCamera === preview { waitingCamera = nil }
          }
          try Task.checkCancellation()
          let stream: MediaSession
          if let media {
            stream = media
          } else {
            stream = try await MediaSession(meeting: session)
            media = stream
            mediaStatus = "接続中…"
            try await stream.connect()
          }
          try Task.checkCancellation()
          guard media === stream else { return }
          if cameraRequested != cameraEnabled {
            do {
              if cameraRequested {
                try await stream.startCamera()
                if !cameraRequested { try await stream.stopCamera() }
              } else {
                try await stream.stopCamera()
              }
              try Task.checkCancellation()
              cameraEnabled = stream.localVideoTrack.isEnabled
            } catch {
              guard mediaOperationID == operationID else { return }
              cameraRequested = false
              cameraEnabled = false
              throw error
            }
          }
          if microphoneRequested != microphoneEnabled {
            do {
              try await stream.setMicrophoneEnabled(microphoneRequested)
              try Task.checkCancellation()
              stream.localAudioTrack?.isEnabled = microphoneRequested
              microphoneEnabled = stream.localAudioTrack != nil
            } catch {
              guard mediaOperationID == operationID else { return }
              microphoneRequested = false
              microphoneEnabled = false
              throw error
            }
          }
          if stream.videoSubscriptions != desiredVideoSubscriptions {
            try await stream.setVideoSubscriptions(desiredVideoSubscriptions)
          }
        } catch {
          if !Task.isCancelled {
            let message = Self.message(for: error)
            errorMessage = message
            record(message, isError: true)
          }
        }
      }
    }

    private func reconcileWaitingCamera() {
      guard cameraRequested != (waitingCamera != nil) else { return }
      mediaBusy = true
      let operationID = UUID()
      mediaOperationID = operationID
      mediaTask = Task {
        defer {
          if mediaOperationID == operationID {
            mediaBusy = false
            mediaTask = nil
          }
        }
        do {
          if cameraRequested {
            let preview = WaitingCamera()
            waitingCamera = preview
            try await preview.start()
            guard mediaOperationID == operationID else {
              await preview.stop()
              return
            }
            if !cameraRequested {
              await preview.stop()
              if waitingCamera === preview { waitingCamera = nil }
            }
          } else if let preview = waitingCamera {
            await preview.stop()
            if waitingCamera === preview { waitingCamera = nil }
          }
        } catch {
          guard mediaOperationID == operationID else { return }
          waitingCamera = nil
          cameraRequested = false
          if !Task.isCancelled { errorMessage = Self.message(for: error) }
        }
      }
    }

    func stopMedia(preservePreferences: Bool = false) {
      mediaOperationID = UUID()
      mediaTask?.cancel()
      mediaTask = nil
      mediaBusy = false
      if let preview = waitingCamera {
        preview.track.isEnabled = false
        Task { await preview.stop() }
        waitingCamera = nil
      }
      media?.close()
      media = nil
      remoteVideoByParticipant = [:]
      videoReadyParticipants = []
      if !preservePreferences {
        cameraRequested = false
        microphoneRequested = false
      }
      cameraEnabled = false
      microphoneEnabled = false
      mediaStatus = "停止済み"
    }
  #endif

  func exitMeeting() {
    guard !isExitingMeeting else { return }
    isExitingMeeting = true
    let pending = operationTask
    pending?.cancel()
    Task {
      defer { isExitingMeeting = false }
      await pending?.value
      #if canImport(WebRTC)
        stopMedia()
      #endif
      do {
        if let session {
          if await session.state == .joined {
            try await session.leave()
          } else {
            await session.close()
          }
        }
        await refreshSessionState()
        meetingPresentation = nil
      } catch {
        await refreshSessionState()
        errorMessage = Self.message(for: error)
        record(Self.message(for: error), isError: true)
      }
    }
  }

  func clearEvents() { events.removeAll() }

  private func record(_ message: String, isError: Bool = false) {
    events.insert(Event(message: message, isError: isError), at: 0)
    if events.count > 30 { events.removeLast(events.count - 30) }
  }

  private static func formatted(_ value: JSONValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(redacted(value)),
      let text = String(data: data, encoding: .utf8)
    else { return "" }
    return text.count > 24_000 ? String(text.prefix(24_000)) + "\n…表示を省略しました。" : text
  }

  private static func redacted(_ value: JSONValue) -> JSONValue {
    switch value {
    case .object(let fields):
      return .object(
        fields.mapValues { redacted($0) }.merging(
          fields.filter { key, _ in
            let name = key.lowercased()
            if name == "tokenexp" { return false }
            return name.contains("token") || name.contains("password") || name.contains("secret")
              || name.contains("zak") || name.hasSuffix("pwd")
              || name.hasSuffix("key")
              || [
                "auth", "track_auth", "sign", "signature", "pwd", "zak", "zmk", "tk", "xtoken",
                "encryptedrwc", "encryptedgeorwc",
              ].contains(name)
          }.mapValues { _ in .string("<非表示>") }, uniquingKeysWith: { _, masked in masked }
        ))
    case .array(let values): return .array(values.map(redacted))
    case .string(let text):
      if text.first == "{" || text.first == "[", let data = text.data(using: .utf8),
        let nested = try? JSONDecoder().decode(JSONValue.self, from: data)
      {
        return redacted(nested)
      }
      return value
    default: return value
    }
  }

  private static func message(for error: any Error) -> String {
    switch error {
    case MediaError.permissionDenied: "カメラまたはマイクのアクセスが許可されていません。"
    case MediaError.cameraFramesUnavailable: "カメラの映像を取得できません。端末のカメラ利用状況を確認して、再度オンにしてください。"
    case MediaError.cameraInterrupted: "カメラが中断されています。他のカメラ利用や端末の画面共有を終了して、再度オンにしてください。"
    case MediaError.cameraUnavailable: "利用できるカメラがありません。"
    case MediaError.captureInProgress: "カメラの操作が完了するまでお待ちください。"
    case MediaError.timedOut: "メディア接続がタイムアウトしました。"
    case MediaError.disconnected: "メディア接続が終了しました。"
    case MediaError.invalidConfiguration: "受信する参加者を選択し、接続状態を確認してください。"
    case AuthenticationError.emptyCredentials: "Client IDとClient Secretを入力してください。"
    case AuthenticationError.invalidSecretLength: "Client Secretは32バイト以上が必要です。"
    case AuthenticationError.invalidMeetingNumber: "会議IDは半角数字で入力してください。"
    case AuthenticationError.rejected(let code):
      "認証が拒否されました（コード: \(code.map(String.init) ?? "不明")）。"
    case MeetingSessionError.rejected(let code): "会議への参加が拒否されました（コード: \(code)）。"
    case MeetingSessionError.ended(let reason): "会議接続が終了しました（理由: \(reason)）。"
    case MeetingSessionError.webRTCUnavailable: "現在利用できる接続先ではWebRTCが無効です。時間をおいて参加し直してください。"
    case MeetingSessionError.waitingForAdmission: "待機室でホストの入室許可を待っています。"
    case MeetingSessionError.timedOut: "応答待ちがタイムアウトしました。"
    case MeetingSessionError.invalidParameters: "サーバーが参加パラメーターを拒否しました。"
    case CommunicationError.httpStatus(let status): "HTTPエラー \(status) が返されました。"
    case let urlError as URLError: "通信に失敗しました（コード: \(urlError.code.rawValue)）。"
    default: "処理に失敗しました。入力内容と会議の設定を確認してください。"
    }
  }
}
