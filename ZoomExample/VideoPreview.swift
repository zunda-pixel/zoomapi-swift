import SwiftUI
import ZoomMedia

struct VideoPreview: View {
  let frame: VideoFrame
  private var image: CGImage? {
    guard frame.width > 0, frame.height > 0, frame.bgra.count == frame.width * frame.height * 4,
      let provider = CGDataProvider(data: Data(frame.bgra) as CFData)
    else { return nil }
    return CGImage(
      width: frame.width, height: frame.height, bitsPerComponent: 8,
      bitsPerPixel: 32, bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(
        .byteOrder32Little),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
  var body: some View {
    if let image {
      Image(decorative: image, scale: 1).resizable().scaledToFit()
    } else {
      Color.black
    }
  }
}
