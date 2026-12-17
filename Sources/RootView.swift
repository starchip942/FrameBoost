import SwiftUI

struct ContentView: View {
    @StateObject private var queue = QueueModel()
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            Tab("Video", systemImage: "film", value: 0) { VideoView(tab: $tab) }
            Tab("Photo", systemImage: "photo", value: 1) { PhotoView(tab: $tab) }
            Tab("Queue", systemImage: "list.bullet", value: 2) { QueueView() }
                .badge(queue.waitingCount + (queue.running ? 1 : 0))
        }
        .tabViewStyle(.tabBarOnly)
        .environmentObject(queue)
    }
}
