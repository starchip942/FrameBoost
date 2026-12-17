import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            Tab("Video", systemImage: "film") { VideoView() }
            Tab("Photo", systemImage: "photo") { PhotoView() }
        }
        .tabViewStyle(.tabBarOnly)
    }
}
