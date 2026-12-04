import SwiftUI

@main struct MyApp: App {
  var body: some Scene {
    WindowGroup {
      ContentView()
        #if os(macOS)
          .frame(minWidth: 420, minHeight: 560)
        #endif
    }
    #if os(macOS)
      .defaultSize(width: 560, height: 800)
    #endif
  }
}
