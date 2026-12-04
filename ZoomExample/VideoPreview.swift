#if canImport(WebRTC)
  import SwiftUI
  import WebRTC

  #if canImport(UIKit)
    struct VideoPreview: UIViewRepresentable {
      let track: RTCVideoTrack
      func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFit
        track.add(view)
        context.coordinator.track = track
        return view
      }
      func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        if context.coordinator.track !== track {
          context.coordinator.track?.remove(view)
          track.add(view)
          context.coordinator.track = track
        }
      }
      static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
      }
      func makeCoordinator() -> Coordinator { Coordinator() }
      final class Coordinator { var track: RTCVideoTrack? }
    }
  #elseif canImport(AppKit)
    struct VideoPreview: NSViewRepresentable {
      let track: RTCVideoTrack
      func makeNSView(context: Context) -> RTCMTLNSVideoView {
        let view = RTCMTLNSVideoView(frame: .zero)
        track.add(view)
        context.coordinator.track = track
        return view
      }
      func updateNSView(_ view: RTCMTLNSVideoView, context: Context) {
        if context.coordinator.track !== track {
          context.coordinator.track?.remove(view)
          track.add(view)
          context.coordinator.track = track
        }
      }
      static func dismantleNSView(_ view: RTCMTLNSVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
      }
      func makeCoordinator() -> Coordinator { Coordinator() }
      final class Coordinator { var track: RTCVideoTrack? }
    }
  #endif
#endif
