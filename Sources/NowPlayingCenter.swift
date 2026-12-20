import Foundation
import MediaPlayer
import UIKit

// 锁屏 Now Playing 全套（照映匣行为）：主 App 统一持有信息中心与远程命令，
// 四内核经 NowPlayingBridge 上报状态、接收命令转发，切集自动更新标题进度。
// 封面由宿主在进播放页时存 UserDefaults nowPlaying.artworkURL，拉到后缓存。
@MainActor
final class NowPlayingCenter {
    static let shared = NowPlayingCenter()
    private var installed = false
    private var artworkURL: String?
    private var artwork: MPMediaItemArtwork?
    private var lastTitle = ""

    func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(
            forName: NowPlayingBridge.updateName, object: nil, queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo else { return }
            Task { @MainActor in self?.apply(info) }
        }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.send("play"); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.send("pause"); return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.send("toggle"); return .success }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in self?.send("forward"); return .success }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.send("backward"); return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.send("next"); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.send("prev"); return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.send("seek", value: e.positionTime)
            return .success
        }
    }

    private func send(_ command: String, value: Double = 0) {
        NotificationCenter.default.post(
            name: NowPlayingBridge.commandName, object: nil,
            userInfo: ["command": command, "value": value])
    }

    private func apply(_ info: [AnyHashable: Any]) {
        let title = info["title"] as? String ?? ""
        let pos = info["pos"] as? Double ?? 0
        let dur = info["dur"] as? Double ?? 0
        let playing = info["playing"] as? Bool ?? false
        let rate = info["rate"] as? Double ?? 1
        var dict: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, pos),
            MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if dur > 0 { dict[MPMediaItemPropertyPlaybackDuration] = dur }
        if let artwork { dict[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = dict
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        if title != lastTitle {
            lastTitle = title
            loadArtworkIfNeeded()
        }
    }

    private func loadArtworkIfNeeded() {
        let urlString = UserDefaults.standard.string(forKey: "nowPlaying.artworkURL") ?? ""
        guard !urlString.isEmpty, urlString != artworkURL,
              let url = URL(string: urlString) else { return }
        artworkURL = urlString
        Task.detached(priority: .utility) {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data) else { return }
            await MainActor.run {
                self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                if var dict = MPNowPlayingInfoCenter.default().nowPlayingInfo {
                    dict[MPMediaItemPropertyArtwork] = self.artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = dict
                }
            }
        }
    }
}
