import SwiftUI
import ZoomAPI
import ZoomMedia

#if canImport(WebRTC)
  import WebRTC
#endif

struct MeetingView: View {
  @Bindable var model: ExampleModel
  @State private var visibleParticipantID: Int64?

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
          if model.admission != .waiting, let track = localPreviewTrack {
            VideoPreview(track: track)
              .frame(width: 128, height: 96)
              .clipShape(.rect(cornerRadius: 12))
              .overlay(alignment: .bottomLeading) {
                Text("自分").font(.caption).padding(6).background(.black.opacity(0.6))
              }
              .accessibilityLabel("自分のカメラ映像")
          }
          if !isAdmitted {
            Text("カメラは自分だけに表示されます。映像・音声の送信は入室後に開始します。")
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

  #if canImport(WebRTC)
    private var localPreviewTrack: RTCVideoTrack? {
      guard model.cameraRequested else { return nil }
      if model.cameraEnabled { return model.media?.localVideoTrack }
      guard model.waitingCamera?.track.isEnabled == true else { return nil }
      return model.waitingCamera?.track
    }
  #endif

  @ViewBuilder private var stage: some View {
    if model.admission == .waiting {
      ZStack(alignment: .bottom) {
        #if canImport(WebRTC)
          if let track = localPreviewTrack {
            VideoPreview(track: track)
              .accessibilityLabel("自分のカメラ映像")
              .accessibilityIdentifier("waitingCameraPreview")
          }
        #endif
        VStack(spacing: 8) {
          Label("待機中", systemImage: "person.crop.circle.badge.clock")
            .font(.title2.bold())
          Text("ホストが入室を許可するまでお待ちください。")
            .font(.callout)
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity)
        .background(.black.opacity(0.7))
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
    @ViewBuilder private var participantStage: some View {
      if model.participants.isEmpty {
        ContentUnavailableView(
          "参加者を待っています", systemImage: "person.crop.circle",
          description: Text("相手が参加すると映像またはアイコンを表示します。"))
      } else {
        ParticipantCarousel(
          participantIDs: model.participants.map(\.id),
          visibleID: $visibleParticipantID
        ) {
          ForEach(model.participants) { participant in
            ParticipantTile(
              name: participant.displayName,
              isMuted: participant.isMuted,
              isVideoOn: participant.isVideoOn,
              track: model.videoReadyParticipants.contains(participant.id)
                ? model.remoteVideoByParticipant[participant.id] : nil
            )
            .containerRelativeFrame(.horizontal)
            .frame(maxHeight: .infinity)
            .id(participant.id)
          }
        }
        .onChange(of: model.participants.map(\.id), initial: true) { _, ids in
          if visibleParticipantID.map({ ids.contains($0) }) != true {
            visibleParticipantID = ids.first
          }
        }
      }
    }

  #endif
}

#if canImport(WebRTC)
  private struct ParticipantCarousel<Content: View>: View {
    let participantIDs: [Int64]
    @Binding var visibleID: Int64?
    @ViewBuilder let content: Content

    var body: some View {
      ScrollView(.horizontal) {
        LazyHStack(spacing: 12) { content }
          .scrollTargetLayout()
      }
      .contentMargins(.horizontal, 16, for: .scrollContent)
      .scrollTargetBehavior(.viewAligned)
      .scrollPosition(id: $visibleID)
      .accessibilityElement(children: .contain)
      .accessibilityLabel("参加者")
      .accessibilityScrollAction { edge in
        guard let id = visibleID, let current = participantIDs.firstIndex(of: id) else { return }
        let next: Int
        switch edge {
        case .leading: next = current - 1
        case .trailing: next = current + 1
        default: return
        }
        guard participantIDs.indices.contains(next) else { return }
        visibleID = participantIDs[next]
      }
      .accessibilityIdentifier("participantCarousel")
    }
  }

  private struct ParticipantTile: View {
    let name: String
    let isMuted: Bool
    let isVideoOn: Bool
    let track: RTCVideoTrack?

    var body: some View {
      ZStack {
        Color(white: 0.1)
        if isVideoOn, let track {
          VideoPreview(track: track)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name)の映像")
            .accessibilityIdentifier("remoteVideo")
        } else {
          VStack(spacing: 16) {
            Image(systemName: "person.crop.circle.fill")
              .resizable().scaledToFit().frame(maxWidth: 112, maxHeight: 112)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text(isVideoOn ? "映像を受信中…" : "カメラはオフです")
              .font(.footnote).foregroundStyle(.secondary)
          }
          .padding()
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("\(name)、映像なし")
          .accessibilityIdentifier("participantAvatar")
        }
      }
      .overlay(alignment: .bottomLeading) {
        Label(name, systemImage: isMuted ? "mic.slash.fill" : "person.fill")
          .font(.callout.weight(.medium))
          .lineLimit(1)
          .foregroundStyle(.white)
          .padding(10)
          .background(.black.opacity(0.7), in: .rect(cornerRadius: 8))
          .padding(12)
          .accessibilityLabel("\(name)、\(isMuted ? "マイクオフ" : "マイクオン")")
          .accessibilityIdentifier("participantName")
      }
      .clipShape(.rect(cornerRadius: 16))
    }
  }

  #if DEBUG
    struct ParticipantCarouselPreview: View {
      @State private var visibleID: Int64? = 1

      var body: some View {
        ParticipantCarousel(participantIDs: [1, 2, 3], visibleID: $visibleID) {
          ForEach([Int64(1), 2, 3], id: \.self) { id in
            ParticipantTile(name: "参加者 \(id)", isMuted: id != 2, isVideoOn: false, track: nil)
              .containerRelativeFrame(.horizontal)
              .id(id)
          }
        }
        .preferredColorScheme(.dark)
      }
    }

    #Preview("参加者の横スクロール") {
      ParticipantCarouselPreview()
    }
  #endif
#endif
