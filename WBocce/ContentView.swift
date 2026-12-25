import SwiftUI
import Playgrounds

struct ContentView: View {
    var body: some View {
        ZStack {
            // Use your asset as the background; no file extension in the name
            if UIImage(named: "FOLES_RUNNING") != nil {
                Image("FOLES_RUNNING")
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
            } else {
                // Fallback to make it obvious if the asset isn't found at runtime
                Color.yellow
                    .ignoresSafeArea()
            }

            // Existing content
            Text("Hello, WB!")
                .padding()
        }
    }
}

#Preview {
    ContentView()
}

#Playground {
    _ = 1 + 2
}
