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
  @State private var showAdvanced = false
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    #if DEBUG && canImport(WebRTC)
      if ProcessInfo.processInfo.arguments.contains("--participant-carousel-preview") {
        ParticipantCarouselPreview()
      } else {
        content
      }
    #else
      content
    #endif
  }

  private var content: some View {
    NavigationStack {
      Form {
        statusSection
        credentialsSection
        meetingSection
        actionsSection
      }
      .formStyle(.grouped)
      .scrollDismissesKeyboard(.immediately)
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
        #if DEBUG && canImport(WebRTC)
          if ProcessInfo.processInfo.arguments.contains("--camera-probe") {
            model.run(.join)
            model.toggleCamera()
          }
        #endif
        await model.monitorSession()
      }
      .onChange(of: model.input.clientID) { storedClientID = model.input.clientID }
      .onChange(of: model.input.clientSecret) { storedClientSecret = model.input.clientSecret }
      .onChange(of: model.input) {
        model.invalidatePreparedResults()
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .background { model.closeConnection() }
      }
    }
    #if os(iOS)
      .fullScreenCover(item: $model.meetingPresentation) { _ in
        MeetingView(model: model)
      }
    #else
      .sheet(item: $model.meetingPresentation) { _ in
        MeetingView(model: model).frame(minWidth: 480, minHeight: 640)
      }
    #endif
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
      if model.hasActiveSession {
        Button("会議画面を表示", systemImage: "video") {
          model.meetingPresentation = ExampleModel.MeetingPresentation()
        }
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
