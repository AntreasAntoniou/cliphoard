import SwiftUI
import AVKit

struct MediaSearchSettingsView: View {
    @ObservedObject var controller: MediaSearchController
    @ObservedObject var store: ClipStore
    var showPro: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find a scene, a sound or a spoken passage. Videos are searched through both their picture and audio tracks. Files and transcripts stay on this Mac.")
            if !store.entitlement.isPro {
                Button("Get Pro for media search", action: showPro)
            } else {
                modelCard(title: "Pictures, video & sounds", subtitle: "EmbeddingGemma 2 · 485 MB", ready: controller.prepared) {
                    if !controller.prepared {
                        Button(controller.mediaDownloaded ? "Prepare downloaded model" : "Download & prepare · 485 MB") {
                            controller.prepare(download: true)
                        }.disabled(controller.busy || !controller.allowed)
                    }
                }
                Text("Models download from Hugging Face only when you choose. They are checked and prepared on this Mac, then work offline. Your clips are never uploaded.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Sampling", selection: $controller.preset) {
                    Text("Lightweight").tag(MediaSamplingPreset.lightweight)
                    Text("Balanced (recommended)").tag(MediaSamplingPreset.balanced)
                    Text("Detailed").tag(MediaSamplingPreset.detailed)
                }.disabled(controller.busy)
                Text(samplingExplanation).font(.caption).foregroundStyle(.secondary)
                Picker("Audio search", selection: $controller.speechCoverage) {
                    ForEach(MediaSpeechCoverage.allCases, id: \.self) { Text($0.title).tag($0) }
                }.disabled(controller.busy)
                if controller.speechCoverage != .off {
                    Picker("Speech model", selection: $controller.speechModel) {
                        Text("Whisper Large v3 Turbo · 1.64 GB").tag(MediaSpeechModel.turbo)
                        Text("Whisper Small · 489 MB").tag(MediaSpeechModel.small)
                        Text("Whisper Large v3 · 3.09 GB").tag(MediaSpeechModel.largeV3)
                    }.disabled(controller.busy)
                    modelCard(title: "Spoken words", subtitle: "\(controller.speechModel.label) · \(ByteCountFormatter.string(fromByteCount: controller.speechModel.downloadBytes, countStyle: .file))", ready: controller.preparedSpeechModel == controller.speechModel) {
                        if controller.preparedSpeechModel != controller.speechModel {
                            Button(controller.speechDownloaded ? "Prepare downloaded speech model" : "Download & prepare speech model") { controller.prepareSpeech() }
                                .disabled(controller.busy || !controller.allowed)
                        }
                    }
                    Text("Speech models are separate, optional downloads. Every spoken passage covers continuous audio up to 60 minutes; sampled speech can miss sentences. Re-index files after changing these choices.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let title = controller.preparationTitle {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(title).font(.caption)
                            Spacer()
                            if let progress = controller.preparationProgress, progress < 1 {
                                Text(progress, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
                            }
                            Button("Cancel") { controller.cancel() }.controlSize(.small)
                        }
                        if let progress = controller.preparationProgress, progress < 1 {
                            ProgressView(value: progress)
                        } else { ProgressView().controlSize(.small) }
                    }.padding(10).background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }
                HStack {
                    Button("Choose pictures, video or audio…") { controller.chooseFiles() }
                        .disabled(!controller.prepared || controller.busy || !controller.allowed)
                    if controller.busy && controller.preparationTitle == nil { Button("Stop indexing") { controller.cancel() } }
                    Button("Forget media indexes") { controller.forget() }
                        .disabled(controller.busy || !controller.allowed ||
                            (controller.indexedCount == 0 && controller.clipboardPictureCount == 0 && !controller.clipboardPictureIndexingEnabled))
                }
                if controller.prepared && controller.clipboardPictureSearchSelected {
                    let counts = controller.clipboardPictureIndexCounts
                    GemmaClipboardPictureIndexRow(controller: controller, indexed: counts.indexed, eligible: counts.eligible)
                }
                Text("Enable clipboard indexing to process existing and new clipboard pictures on this Mac while Gemma picture search is selected. Choose external files separately.").font(.caption).foregroundStyle(.secondary)
                Text(controller.status).font(.caption)
                Text("\(controller.indexedCount) indexed files. Original files remain where they are. Up to 10 files per batch, 100 indexed files, 2 GB per video/audio file, 6 hours and 4K; pictures up to 8 MB. Long media is sampled across its full duration, with at most 120 windows per track. Sampling can miss brief events. Results rank the closest moments; they are not guaranteed matches.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func modelCard<Actions: View>(title: String, subtitle: String, ready: Bool, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: ready ? "checkmark.circle.fill" : "arrow.down.circle")
                .foregroundStyle(ready ? Color.green : Color.accentColor).font(.title2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                Text(ready ? "Ready on this Mac · works offline" : "Optional download from Hugging Face")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            actions().controlSize(.small)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
    private var samplingExplanation: String {
        switch controller.preset {
        case .lightweight: return "Video: 2 frames around 2 seconds each minute. Audio: 3 seconds each minute."
        case .balanced: return "Video: 3 frames across 3 seconds every 30 seconds. Audio: 10 seconds every 30 seconds."
        case .detailed: return "Video: 3 frames across 3 seconds every 10 seconds. Audio: 30-second windows."
        }
    }
}

struct GemmaClipboardPictureIndexRow: View {
    @ObservedObject var controller: MediaSearchController
    let indexed: Int
    let eligible: Int

    var body: some View {
        HStack {
            if controller.indexingClipboardPictures {
                ProgressView().controlSize(.small)
            }
            Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            if controller.clipboardPictureIndexingEnabled {
                Button("Pause indexing", action: controller.pauseClipboardPictureIndexing)
            } else {
                Button("Index clipboard pictures", action: controller.indexClipboardPictures)
                    .help("Index existing and new clipboard pictures on this Mac while Gemma picture search is selected.")
            }
        }
    }

    private var message: String {
        if controller.indexingClipboardPictures { return "Indexing clipboard pictures · \(indexed) of \(eligible) ready" }
        if eligible == 0 { return "Gemma is ready for clipboard pictures." }
        return "Gemma · \(indexed) of \(eligible) clipboard pictures indexed"
    }
}

struct MediaSearchResultsView: View {
    @ObservedObject var controller: MediaSearchController
    @ObservedObject var model: PanelViewModel
    @ObservedObject private var sensitiveReveal = SensitiveClipReveal.shared
    @State private var playback: MediaPlayback?
    @State private var message: String?
    @State private var openTask: Task<Void, Never>?
    @State private var openTicket = UUID()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(controller.busy ? controller.status : "Media · matching moments").font(.caption)
                Spacer()
                Button("Media options") {
                    model.requestedSettingsSection = "cliphoard-media"
                    model.settingsFocusRequest = UUID()
                    model.showSettings = true
                }
            }
            if !controller.prepared {
                Text("Prepare the media model and choose files in Settings → Video, audio & pictures.")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(model.results) { item in
                            if controller.visibleClip(item.id) != nil,
                               let match = controller.matches.first(where: { $0.clipID == item.id }) {
                                HStack(alignment: .top) {
                                    Image(systemName: "play.rectangle")
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.text).lineLimit(1)
                                        Text("\(match.source) · \(Self.timestamp(match.start))").font(.caption).foregroundStyle(.secondary)
                                        Text(controller.coverageDescription(item.id)).font(.caption2).foregroundStyle(.secondary)
                                        if let passage = match.passage { Text(passage).font(.caption).lineLimit(2) }
                                    }
                                    Spacer()
                                    Button("Open moment") { model.onOpenMediaMatch?(match) }
                                }
                            }
                        }
                    }
                }
                if controller.matches.isEmpty && !controller.busy {
                    Text("Choose files to index, then describe what you want to find.").foregroundStyle(.secondary)
                }
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 18)
        .sheet(item: $playback) { item in MediaPlaybackView(playback: item) }
        .onDisappear { close() }
        .onChange(of: controller.accessRevision) { _ in close() }
        .onChange(of: sensitiveReveal.revision) { _ in close() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in close() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in close() }
    }
    private func open(_ match: MediaSearchController.Match) {
        close(); let ticket = openTicket
        openTask = Task {
            do {
                let (url, scoped, image) = try await controller.playback(match)
                guard !Task.isCancelled, ticket == openTicket else { if scoped { url.stopAccessingSecurityScopedResource() }; return }
                playback?.close()
                playback = MediaPlayback(url: url, scoped: scoped, image: image, start: match.start)
            } catch { message = "This file changed or is unavailable. Choose it again to refresh its index." }
        }
    }
    private func close() { openTicket = UUID(); openTask?.cancel(); openTask = nil; playback?.close(); playback = nil }
    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1_000_000 else { return "—" }
        let value = Int(seconds)
        return String(format: "%d:%02d:%02d", value / 3600, (value / 60) % 60, value % 60)
    }
}

struct MediaPlaybackHost: View {
    @ObservedObject var controller: MediaSearchController
    @ObservedObject var model: PanelViewModel
    @ObservedObject private var sensitiveReveal = SensitiveClipReveal.shared
    @State private var playback: MediaPlayback?
    @State private var message: String?
    @State private var openTask: Task<Void, Never>?
    @State private var openTicket = UUID()
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { model.onOpenMediaMatch = open }
            .onDisappear { model.onOpenMediaMatch = nil; close() }
            .sheet(item: $playback) { MediaPlaybackView(playback: $0) }
            .onChange(of: controller.accessRevision) { _ in close() }
            .onChange(of: sensitiveReveal.revision) { _ in close() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in close() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in close() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in close() }
    }
    private func open(_ match: MediaSearchController.Match) {
        close(); let ticket = openTicket
        openTask = Task {
            do {
                let (url, scoped, image) = try await controller.playback(match)
                guard !Task.isCancelled, ticket == openTicket else { if scoped { url.stopAccessingSecurityScopedResource() }; return }
                playback?.close()
                playback = MediaPlayback(url: url, scoped: scoped, image: image, start: match.start)
            } catch { message = "This file changed or is unavailable. Choose it again to refresh its index." }
        }
    }
    private func close() { openTicket = UUID(); openTask?.cancel(); openTask = nil; playback?.close(); playback = nil }
    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1_000_000 else { return "—" }
        let value = Int(seconds)
        return String(format: "%d:%02d:%02d", value / 3600, (value / 60) % 60, value % 60)
    }
}

@MainActor
final class MediaPlayback: Identifiable {
    let id = UUID()
    let url: URL
    let image: Data?
    let player: AVPlayer?
    private var scoped: Bool
    init(url: URL, scoped: Bool, image: Data?, start: Double) {
        self.url = url; self.scoped = scoped; self.image = image
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue), AVURLAssetShouldSupportAliasDataReferencesKey: false])
        player = image != nil ? nil : AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player?.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func close() { player?.pause(); player?.replaceCurrentItem(with: nil); if scoped { url.stopAccessingSecurityScopedResource(); scoped = false } }
}

struct MediaPlaybackView: View {
    let playback: MediaPlayback
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack {
            if let bytes = playback.image, let image = NSImage(data: bytes) {
                Image(nsImage: image).resizable().scaledToFit()
            } else if let player = playback.player { VideoPlayer(player: player) }
            Button("Close") { playback.close(); dismiss() }
        }.padding().frame(minWidth: 600, minHeight: 360)
            .onDisappear { playback.close() }
    }
}
