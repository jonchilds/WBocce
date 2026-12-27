import SwiftUI

/// Shows the splash, then the live view.
struct ContentView: View {
    @State private var showsSplash = true

    var body: some View {
        ZStack {
            if showsSplash {
                SplashView {
                    withAnimation(.easeOut(duration: 0.4)) { showsSplash = false }
                }
                .transition(.opacity)
            } else {
                CourtView()
            }
        }
    }
}

#Preview {
    ContentView()
}
