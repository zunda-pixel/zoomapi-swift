import SwiftUI
import ZoomAPI
import ZoomMedia

#if canImport(WebRTC)
  import WebRTC
#endif

struct ContentView: View {
  @AppStorage("zoom.clientID") private var storedClientID = ""
  @AppStorage("zoom.clientSecret") private var storedClientSecret = ""
  @State private var model = ExampleModel()
  @State private var showJWT = false
  @State private var showAdvanced = false
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack {
      Form {
        statusSection
        credentialsSection
        meetingSection
        actionsSection
        #if canImport(WebRTC)
          mediaSection
        #endif
        resultSection
        eventsSection
      }
      .formStyle(.grouped)
      .navigationTitle("Zoom Example")
      .task {
        if model.input.clientID.isEmpty {
          model.input.clientID = storedClientID
        } else {
          storedClientID = model.input.clientID
        }
        if model.input.clientSecret.isEmpty {
          model.input.clientSecret = storedClientSecret
        } else {
          storedClientSecret = model.input.clientSecret
        }
        await model.monitorSession()
      }
      .onChange(of: model.input.clientID) { storedClientID = model.input.clientID }
      .onChange(of: model.input.clientSecret) { storedClientSecret = model.input.clientSecret }
      .onChange(of: model.input) {
        showJWT = false
        model.invalidatePreparedResults()
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .background { model.closeConnection() }
      }
    }
  }

  private var statusSection: some View {
    Section {
      HStack(spacing: 12) {
        Image(systemName: model.sessionState == .joined ? "checkmark.circle.fill" : "network")
          .foregroundStyle(model.sessionState == .joined ? Color.green : Color.accentColor)
          .font(.title2)
        VStack(alignment: .leading, spacing: 4) {
          Text(model.status).font(.headline)
          Text("会議API・映像・音声を検証")
            .font(.subheadline).foregroundStyle(.secondary)
        }
        Spacer()
        if model.isBusy { ProgressView().accessibilityLabel("処理中") }
      }
      if let error = model.errorMessage {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.subheadline).foregroundStyle(.red)
      }
    }
  }

  private var credentialsSection: some View {
    Section {
      TextField("Client ID", text: $model.input.clientID)
        .accessibilityIdentifier("clientID")
      SecureField("Client Secret", text: $model.input.clientSecret)
        .accessibilityIdentifier("clientSecret")
        .privacySensitive()
      Button("保存した認証情報を消去", role: .destructive) {
        storedClientID = ""
        storedClientSecret = ""
        model.input.clientID = ""
        model.input.clientSecret = ""
      }
      .disabled(model.inputsDisabled || (storedClientID.isEmpty && storedClientSecret.isEmpty))
    } header: {
      Text("SDK認証情報")
    } footer: {
      Text("Client IDとSecretは端末に保存し、次回起動時に復元します。会議情報とJWTは起動中のみ保持し、認証情報をログへ出力しません。")
    }
    .disabled(model.inputsDisabled)
    .modifier(VerbatimInput())
  }

  private var meetingSection: some View {
    Section("会議情報") {
      TextField("会議ID", text: $model.input.meetingNumber)
        .accessibilityIdentifier("meetingNumber")
        #if os(iOS)
          .keyboardType(.numberPad)
        #endif
      SecureField("会議パスコード", text: $model.input.password)
        .privacySensitive().accessibilityIdentifier("meetingPassword")
      TextField("表示名", text: $model.input.displayName)
        .accessibilityIdentifier("displayName")
      DisclosureGroup("招待URLから入力") {
        TextField("https://…zoom.us/j/…", text: $model.input.invitationURL)
          .modifier(VerbatimInput()).privacySensitive()
          .accessibilityIdentifier("invitationURL")
        Button("会議IDとパスコードを入力", systemImage: "arrow.down.doc", action: model.importInvitation)
          .disabled(model.input.invitationURL.isEmpty)
      }
      DisclosureGroup("追加パラメーター", isExpanded: $showAdvanced) {
        TextField("メールアドレス（任意）", text: $model.input.email)
          .modifier(VerbatimInput())
        SecureField("ZAK（任意）", text: $model.input.zak).privacySensitive()
        SecureField("On Behalf Token（任意）", text: $model.input.onBehalfToken).privacySensitive()
      }
    }
    .disabled(model.inputsDisabled)
  }

  private var actionsSection: some View {
    Section {
      Button("会議に参加", systemImage: "video.badge.waveform") { model.run(.join) }
        .disabled(model.isBusy || model.hasActiveSession || !model.canConnect)
        .accessibilityIdentifier("joinMeeting")
      Button("会議から退出", systemImage: "rectangle.portrait.and.arrow.right") { model.run(.leave) }
        .disabled(model.isBusy || model.sessionState != .joined)
        .accessibilityIdentifier("leaveMeeting")
      DisclosureGroup("APIを個別に実行") {
        Button("JWTを生成", systemImage: "key") { model.run(.jwt) }
          .disabled(model.isBusy || model.hasActiveSession || !model.canSign)
          .accessibilityIdentifier("generateJWT")
        Button("認証を確認", systemImage: "checkmark.shield") { model.run(.authenticate) }
          .disabled(model.isBusy || model.hasActiveSession || !model.canConnect)
          .accessibilityIdentifier("authenticate")
        Button("接続先を解決", systemImage: "point.3.connected.trianglepath.dotted") {
          model.run(.resolve)
        }
        .disabled(model.isBusy || model.hasActiveSession || !model.canConnect)
        .accessibilityIdentifier("resolveMeeting")
      }
      if model.isBusy {
        Button("操作をキャンセル", systemImage: "xmark.circle", action: model.cancel)
      }
      if model.sessionState == .failed || model.sessionState == .joined {
        Button("接続を閉じる", systemImage: "network.slash", action: model.closeConnection)
          .disabled(model.isBusy)
      }
    } header: {
      Text("操作")
    } footer: {
      Text("参加には表示名、Client ID、32バイト以上のSecret、9〜11桁の会議IDが必要です。参加時に認証と接続先の解決も実行します。")
    }
  }

  @ViewBuilder private var resultSection: some View {
    if !model.resultTitle.isEmpty {
      Section("実行結果") {
        Text(model.resultTitle).font(.headline)
        DisclosureGroup("レスポンスを表示") {
          Text(model.resultText)
            .font(.caption.monospaced()).textSelection(.enabled)
        }
        if !model.jwt.isEmpty {
          DisclosureGroup("JWTのペイロード") {
            Text(model.jwtClaims).font(.caption.monospaced()).textSelection(.enabled)
          }
          Toggle("生成したJWTを表示", isOn: $showJWT)
          if showJWT {
            Text(model.jwt).font(.caption.monospaced()).textSelection(.enabled).privacySensitive()
          }
        }
      }
    }
  }

  private var eventsSection: some View {
    Section {
      if model.events.isEmpty {
        Text("実行した操作と結果がここに表示されます。")
          .foregroundStyle(.secondary)
      }
      ForEach(model.events) { event in
        VStack(alignment: .leading, spacing: 4) {
          Label(
            event.message,
            systemImage: event.isError ? "exclamationmark.circle" : "checkmark.circle"
          )
          .foregroundStyle(event.isError ? Color.red : Color.primary)
          Text(event.date, format: .dateTime.hour().minute().second())
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if !model.events.isEmpty { Button("ログを消去", action: model.clearEvents) }
    } header: {
      Text("操作ログ")
    } footer: {
      Text("レスポンス内のトークンやパスコードは非表示にしています。")
    }
  }
}

private struct VerbatimInput: ViewModifier {
  func body(content: Content) -> some View {
    content
      .autocorrectionDisabled()
      #if os(iOS)
        .textInputAutocapitalization(.never)
      #endif
  }
}

#Preview {
  ContentView()
}

#if canImport(WebRTC)
  extension ContentView {
    private var mediaSection: some View {
      Section("映像・音声（実験中）") {
        Text(model.mediaStatus).font(.caption).foregroundStyle(.secondary)
        Button("メディアを接続") { model.mediaAction(.connect) }
          .disabled(
            model.sessionState != .joined || model.admission != .admitted || model.media != nil
              || model.mediaBusy)
        Button(model.cameraEnabled ? "カメラを停止" : "カメラを開始") { model.mediaAction(.camera) }
          .disabled(model.media?.state != .connected || model.mediaBusy)
        Button(model.microphoneEnabled ? "マイクをミュート" : "マイクを開始") { model.mediaAction(.microphone) }
          .disabled(model.media?.state != .connected || model.mediaBusy)
        if model.cameraEnabled, let media = model.media {
          VideoPreview(track: media.localVideoTrack).frame(height: 180)
            .accessibilityLabel("送信するカメラ映像")
        }
        Button("メディアを停止") { model.stopMedia() }
          .disabled(model.media == nil)
        Picker("受信する参加者", selection: $model.subscribeUserID) {
          Text("選択してください").tag("")
          ForEach(model.participants) { participant in
            Text("\(participant.displayName) (\(participant.id))").tag(String(participant.id))
          }
        }
        Button("相手の映像を購読") { model.mediaAction(.subscribe) }
          .disabled(
            model.media?.state != .connected || model.mediaBusy || model.subscribeUserID.isEmpty)
        ForEach(Array(model.receivedVideo.enumerated()), id: \.offset) { _, track in
          VideoPreview(track: track).frame(height: 180).accessibilityLabel("受信映像")
        }
        Text("参加者を選んで映像を購読できます。接続成立と実際の受信は、受信量・復号数で別に確認してください。")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }
#endif
