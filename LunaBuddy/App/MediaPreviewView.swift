import AVKit
import SwiftUI

struct MediaThumbnailView: View {
    let kind: MediaKind
    let source: MediaPreviewSource?
    let loader: MediaPreviewLoader
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5).fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: kind == .photo ? "photo" : "film").foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 35)
        .clipShape(.rect(cornerRadius: 5))
        .accessibilityHidden(true)
        .task(id: source) {
            image = nil
            guard let source else { return }
            guard let thumbnail = try? await MediaThumbnailQueue.shared.image(for: source, using: loader),
                  !Task.isCancelled else { return }
            image = thumbnail
        }
        .onDisappear { image = nil }
    }
}

/// The parent gives each source its own view identity so quick switches never reuse a player or image.
struct MediaPreviewView: View {
    let source: MediaPreviewSource
    let loader: MediaPreviewLoader
    let attachPlayer: (AVPlayer) -> Bool
    let onVolumeUnavailable: () -> Void

    private enum Phase {
        case loading, photo(CGImage), video(AVPlayer), unavailable(String)
    }
    @State private var phase = Phase.loading

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(source.item.source.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("设备原件").foregroundStyle(.secondary)
            }
            .font(.caption)
            Group {
                switch phase {
                case .loading:
                    ProgressView("正在读取原件…").controlSize(.small)
                case .photo(let image):
                    Image(image, scale: 1, label: Text(source.item.source.name))
                        .resizable().interpolation(.high).scaledToFit()
                case .video(let player):
                    NativeVideoPreview(player: player)
                case .unavailable(let hint):
                    ContentUnavailableView("无法预览", systemImage: "exclamationmark.triangle", description: Text(hint))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await loadAndMonitor() }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification).receive(on: RunLoop.main)) { note in
            if case .video(let player) = phase, let item = note.object as? AVPlayerItem, player.currentItem === item {
                showFailure(PreviewError.unplayableVideo)
            }
        }
        .onDisappear { stopVideo() }
    }

    private func loadAndMonitor() async {
        phase = .loading
        do {
            switch source.item.kind {
            case .photo:
                let image = try await loader.photo(source, maxPixelSize: 2_048)
                try Task.checkCancellation()
                phase = .photo(image)
            case .video:
                let asset = try await loader.video(source)
                try Task.checkCancellation()
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                guard attachPlayer(player) else {
                    player.releasePreviewItem()
                    return
                }
                phase = .video(player)
            }
        } catch {
            guard !Task.isCancelled else { return }
            showFailure(error)
        }

        // Monitor only the focused item. After a file or player error, still notice loss of the volume.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            let checkVolumeOnly = if case .unavailable = phase { true } else { false }
            do {
                if checkVolumeOnly {
                    try await loader.validateVolume(source.volume)
                } else {
                    try await loader.validate(source)
                    try Task.checkCancellation()
                    if case .video(let player) = phase, player.status == .failed || player.currentItem?.status == .failed {
                        showFailure(PreviewError.unplayableVideo)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                if checkVolumeOnly {
                    onVolumeUnavailable()
                    return
                }
                showFailure(error)
            }
        }
    }

    private func showFailure(_ error: any Error) {
        stopVideo()
        let hint = (error as? PreviewError)?.localizedDescription ?? "请检查相机连接，或重新扫描设备。"
        phase = .unavailable(hint)
        if let deviceError = error as? DeviceError, case .volumeChanged = deviceError {
            onVolumeUnavailable()
        }
    }

    private func stopVideo() {
        if case .video(let player) = phase { player.releasePreviewItem() }
    }
}

extension AVPlayer {
    @MainActor func releasePreviewItem() {
        pause()
        let asset = currentItem?.asset
        replaceCurrentItem(with: nil)
        asset?.cancelLoading()
    }
}

/// Use AppKit directly: the AVKit SwiftUI overlay can abort while mounting VideoPlayer.
private struct NativeVideoPreview: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
