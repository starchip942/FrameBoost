import SwiftUI

struct QueueView: View {
    @EnvironmentObject var queue: QueueModel
    @State private var shown: QueueItem?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if queue.running {
                        Button(role: .destructive) { queue.stop() } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }
                    } else {
                        Button { queue.start() } label: {
                            Label(queue.waitingCount == 0 ? "Nothing waiting" : "Start (\(queue.waitingCount) waiting)",
                                  systemImage: "play.fill")
                        }
                        .disabled(queue.waitingCount == 0)
                    }
                    Toggle("Keep the screen on while working", isOn: $queue.keepScreenOn)
                    Toggle("Dim the screen while working (runs cooler)", isOn: $queue.dimScreen)
                    Toggle("Save results to Photos automatically", isOn: $queue.autoSaveToPhotos)
                    Toggle("Start as soon as something is added", isOn: $queue.autoStart)
                } footer: {
                    Text("Keep FrameBoost open on screen while it works. iPadOS pauses apps in the background. Finished files are also in Files › On My iPad › FrameBoost.")
                }

                if let importing = queue.importing {
                    Section { ProgressView(importing) }
                }

                Section {
                    if queue.items.isEmpty {
                        Text("The queue is empty. Add videos or pictures from the other tabs.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(queue.items) { item in
                        QueueRow(item: item)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if item.status == .done { shown = item }
                                queue.brightenForNow()
                            }
                            .swipeActions {
                                if item.status == .waiting || item.isFinished {
                                    Button("Remove", role: .destructive) { queue.remove(item) }
                                }
                                if case .failed = item.status {
                                    Button("Try again") { queue.retry(item) }.tint(.blue)
                                } else if item.status == .stopped {
                                    Button("Try again") { queue.retry(item) }.tint(.blue)
                                }
                            }
                    }
                } header: {
                    HStack {
                        Text("Queue")
                        Spacer()
                        if queue.items.contains(where: { $0.isFinished }) {
                            Button("Clear finished") { queue.clearFinished() }.font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("Queue")
            .sheet(item: $shown) { item in ResultSheet(item: item) }
        }
        .simultaneousGesture(TapGesture().onEnded { queue.brightenForNow() })
    }
}

struct QueueRow: View {
    @ObservedObject var item: QueueItem

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                if let img = item.preview ?? item.thumbnail {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: item.kind == .video ? "film" : "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 112, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: item.kind == .video ? "film" : "photo").foregroundStyle(.secondary)
                    Text(item.name).font(.headline).lineLimit(1)
                }
                Text("Target: \(item.target)").font(.subheadline)
                if !item.detail.isEmpty {
                    Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                status
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var status: some View {
        switch item.status {
        case .waiting:
            Label("Waiting", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
        case .preparing(let text):
            HStack { ProgressView().controlSize(.small); Text(text).font(.caption) }
        case .working(let p):
            VStack(alignment: .leading, spacing: 2) {
                ProgressView(value: p)
                HStack {
                    Text("\(Int(p * 100))%").monospacedDigit()
                    Spacer()
                    if let left = item.timeLeft { Text("about \(Fmt.time(left)) left").monospacedDigit() }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        case .done:
            Label(item.savedToPhotos ? "Done · saved to Photos · took \(Fmt.time(item.elapsed))"
                                     : "Done · took \(Fmt.time(item.elapsed)) · tap to view",
                  systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange).lineLimit(3)
        case .stopped:
            Label("Stopped · swipe to try again", systemImage: "stop.circle").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ResultSheet: View {
    @EnvironmentObject var queue: QueueModel
    @ObservedObject var item: QueueItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let url = item.outputURL {
                        if item.kind == .video {
                            ResultPlayer(url: url)
                        } else if let before = item.thumbnail, let after = item.after {
                            CompareSlider(before: before, after: after)
                            Text("Drag the line to compare before and after.").font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(item.detail).foregroundStyle(.secondary)
                        HStack {
                            Button { queue.save(item, url) } label: {
                                Label(item.savedToPhotos ? "Saved" : "Save to Photos",
                                      systemImage: item.savedToPhotos ? "checkmark" : "square.and.arrow.down")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(item.savedToPhotos)
                            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle(item.name)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
