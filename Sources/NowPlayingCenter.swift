import Foundation
import MediaPlayer
import UIKit

// 远程命令中心：四内核经 NowPlayingBridge 接收命令转发（耳机/车机控制保留）。
// 用户定版关灵动岛播放显示：不发布 MPNowPlayingInfo（封面+波形即由此来，
// 系统无单独关岛开关）；代价是锁屏 Now Playing 卡片一并消失——锁屏卡与
// 灵动岛同源、不可拆，这是最小改动。后台音频/PiP 不受影响。
@MainActor
final class NowPlayingCenter {
    static let shared = NowPlayingCenter()
    private var installed = false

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
        // 不发布 Now Playing 信息：灵动岛不显封面/波形。清一次残留，
        // 之后内核每秒上报直接忽略（远程命令注册与转发不受影响）。
        if MPNowPlayingInfoCenter.default().nowPlayingInfo != nil {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }
    }

}
