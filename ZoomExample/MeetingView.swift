import SwiftUI
import ZoomAPI
import ZoomMedia

#if canImport(WebRTC)
  import WebRTC
#endif

struct MeetingView: View {
  @Bindable var model: ExampleModel

  private var isAdmitted: Bool {
    model.sessionState == .joined && model.admission == .admitted
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 16) {
        if let message = model.errorMessage {
          Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(.red)
            .padding(.horizontal)
            .accessibilityIdentifier("meetingError")
        }
        stage.frame(maxWidth: .infinity, maxHeight: .infinity)
        #if canImport(WebRTC)
          if model.cameraEnabled, let media = model.media {
            VideoPreview(track: media.localVideoTrack)
              .frame(width: 128, height: 96)
              .clipShape(.rect(cornerRadius: 12))
              .overlay(alignment: .bottomLeading) {
                Text("自分").font(.caption).padding(6).background(.black.opacity(0.6))
              }
              .accessibilityLabel("自分のカメラ映像")
          }
          if !isAdmitted {
            Text("カメラ・マイクの設定は入室後に適用されます。")
              .font(.footnote).foregroundStyle(.secondary)
              .multilineTextAlignment(.center).padding(.horizontal)
          } else if model.media?.state == .failed {
            Button("メディア接続を再試行", action: model.retryMedia)
              .buttonStyle(.bordered)
          } else if model.media?.state != .connected {
            ProgressView("映像・音声を接続中…").font(.footnote)
          }
        #endif
      }
      .padding(.vertical)
      .background(.black)
      .navigationTitle("会議")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(role: .destructive, action: model.exitMeeting) {
            Label(
              model.isExitingMeeting ? "退出中…" : "退出",
              systemImage: "rectangle.portrait.and.arrow.right")
          }
          .disabled(model.isExitingMeeting)
          .accessibilityIdentifier("leaveMeeting")
        }
        #if os(iOS)
          ToolbarItemGroup(placement: .bottomBar) {
            Spacer()
            mediaControls
            Spacer()
          }
        #endif
      }
      #if !os(iOS)
        .safeAreaInset(edge: .bottom) {
          HStack {
            Spacer()
            mediaControls
            Spacer()
          }
          .padding().background(.bar)
        }
      #endif
    }
    .preferredColorScheme(.dark)
    .interactiveDismissDisabled()
  }

  @ViewBuilder private var stage: some View {
    if model.admission == .waiting {
      ContentUnavailableView {
        Label("待機中", systemImage: "person.crop.circle.badge.clock")
      } description: {
        Text("ホストが入室を許可するまでお待ちください。")
      }
      .accessibilityIdentifier("meetingWaiting")
    } else if isAdmitted {
      #if canImport(WebRTC)
        participantStage
      #else
        ContentUnavailableView("参加中", systemImage: "person.crop.circle")
      #endif
    } else {
      ContentUnavailableView {
        Label(
          model.status,
          systemImage: model.sessionState == .failed ? "wifi.exclamationmark" : "person.crop.circle"
        )
      } description: {
        Text(model.isBusy ? "会議への接続を準備しています。" : "右上の退出ボタンで閉じられます。")
      }
      .accessibilityIdentifier("meetingConnecting")
    }
  }

  @ViewBuilder private var mediaControls: some View {
    #if canImport(WebRTC)
      Button(action: model.toggleCamera) {
        Label(
          model.cameraRequested ? "カメラ オン" : "カメラ オフ",
          systemImage: model.cameraRequested ? "video.fill" : "video.slash.fill"
        )
        .frame(minWidth: 44, minHeight: 44)
      }
      .accessibilityIdentifier("toggleCamera")
      .accessibilityValue(model.cameraRequested ? "オン" : "オフ")
      .disabled(model.isExitingMeeting || model.sessionState == .failed)
      Button(action: model.toggleMicrophone) {
        Label(
          model.microphoneRequested ? "マイク オン" : "マイク オフ",
          systemImage: model.microphoneRequested ? "mic.fill" : "mic.slash.fill"
        )
        .frame(minWidth: 44, minHeight: 44)
      }
      .accessibilityIdentifier("toggleMicrophone")
      .accessibilityValue(model.microphoneRequested ? "オン" : "オフ")
      .disabled(model.isExitingMeeting || model.sessionState == .failed)
    #endif
  }

  #if canImport(WebRTC)
    private var participantStage: some View {
      VStack(spacing: 16) {
        if let participant = model.selectedParticipant {
          ZStack {
            if participant.isVideoOn, model.receivedVideoReady,
              let track = model.receivedVideo.first
            {
              VideoPreview(track: track)
                .background(.black)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(participant.displayName)の映像")
                .accessibilityIdentifier("remoteVideo")
            } else {
              ParticipantAvatar(name: participant.displayName)
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          Label(
            participant.displayName,
            systemImage: participant.isMuted ? "mic.slash.fill" : "person.fill"
          )
          .font(.headline)
          if !participant.isVideoOn {
            Text("カメラはオフです").font(.footnote).foregroundStyle(.secondary)
          } else if !model.receivedVideoReady {
            Text("映像を受信中…").font(.footnote).foregroundStyle(.secondary)
          }
          if model.participants.count > 1 {
            Menu("参加者を選択", systemImage: "person.2") {
              ForEach(model.participants) { participant in
                Button(participant.displayName) { model.selectParticipant(participant.id) }
              }
            }
          }
        } else {
          ContentUnavailableView(
            "参加者を待っています", systemImage: "person.crop.circle",
            description: Text("相手が参加すると映像またはアイコンを表示します。"))
        }
      }
    }
  #endif
}

private struct ParticipantAvatar: View {
  let name: String

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "person.crop.circle.fill")
        .resizable().scaledToFit().frame(maxWidth: 112, maxHeight: 112)
        .foregroundStyle(.secondary)
      Text(name).font(.title2).multilineTextAlignment(.center)
    }
    .padding()
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(name)、映像なし")
    .accessibilityIdentifier("participantAvatar")
  }
}
