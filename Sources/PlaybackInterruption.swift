import AVFoundation
import Foundation
import Network
import UIKit

// MARK: - 外界干扰监听（BUG-21）
//
// 切后台/锁屏/来电中断/耳机拔插/网络切换此前零接线：系统暂停或断流后
// 没人恢复，表现为「干扰后无法续播」。本监听器只负责把干扰事件翻成
// began/resume 两类回调，位置快照与恢复动作由各播放器自己做
// （Native/Remux 共用 NativePlayerCoordinator，Aether 在 AetherKit 内同口径实现）。
//
// 语义：
// - interruption began（来电/Siri/闹钟）：began，播放器快照+暂停（不动用户意图）
// - interruption ended + shouldResume：resume；ended 无 shouldResume 不自动播
//   （系统明确说不要恢复时尊重系统，边界明说）
// - routeChange oldDeviceUnavailable（耳机拔出）：began；newDeviceAvailable
//   且此前因拔耳机暂停：resume
// - willResignActive/didEnterBackground：began（只快照，不强制暂停——
//   PiP/后台音频可能正播，强制暂停会杀小窗；恢复时查真实状态再补播）
// - didBecomeActive：resume（播放器自查：意图在播但实际停了才 seek 回快照+play）
// - NWPathMonitor 断网：networkDown=true 并 began；恢复：resume（播放器退避重建）

enum PlaybackInterruptionReason {
    case audioInterruption
    case routeChange
    case appBackground
    case networkLost
}

// 不标 @MainActor：调用方 NativePlayerCoordinator/Remux 视图均为非隔离上下文
// （run #277 实锤 init/onBegan/start/stop/suppressesWatchdog 全报隔离错误）。
// 线程口径：通知观察者 queue=.main 且处理统一 hop @MainActor，NWPath 回调
// 同样 hop，start/stop 只在主线程 UI 上下文调用；isInterrupted/isNetworkDown
// 另加锁，因为看门狗在非主线程读 suppressesWatchdog。
final class PlaybackInterruptionMonitor: @unchecked Sendable {
    private let flagLock = NSLock()
    private var _isInterrupted = false
    private var _isNetworkDown = false
    private var isInterrupted: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _isInterrupted }
        set { flagLock.lock(); _isInterrupted = newValue; flagLock.unlock() }
    }
    private var isNetworkDown: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _isNetworkDown }
        set { flagLock.lock(); _isNetworkDown = newValue; flagLock.unlock() }
    }
    var onBegan: ((PlaybackInterruptionReason) -> Void)?
    var onResume: ((PlaybackInterruptionReason) -> Void)?

    private var pausedByRouteChange = false
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var started = false

    // 看门狗抑制：干扰/断网期间进度冻结是预期行为，不许误判卡死切内核
    var suppressesWatchdog: Bool { isInterrupted || isNetworkDown }

    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isInterrupted {
                    self.isInterrupted = false
                    self.onResume?(.appBackground)
                }
            }
        })
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let down = path.status != .satisfied
            Task { @MainActor in
                guard let self, down != self.isNetworkDown else { return }
                self.isNetworkDown = down
                if down {
                    self.onBegan?(.networkLost)
                } else {
                    self.onResume?(.networkLost)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "merlin.playback.pathmonitor"))
    }

    func stop() {
        started = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        pathMonitor?.cancel()
        pathMonitor = nil
        isInterrupted = false
        isNetworkDown = false
        pausedByRouteChange = false
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            isInterrupted = true
            onBegan?(.audioInterruption)
        case .ended:
            isInterrupted = false
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if options.contains(.shouldResume) {
                onResume?(.audioInterruption)
            }
            // 无 shouldResume：系统不让自动恢复，保持暂停等用户点播（边界）
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        switch reason {
        case .oldDeviceUnavailable:
            // 耳机拔出：系统会暂停输出，快照+暂停，插回再续
            pausedByRouteChange = true
            isInterrupted = true
            onBegan?(.routeChange)
        case .newDeviceAvailable:
            if pausedByRouteChange {
                pausedByRouteChange = false
                isInterrupted = false
                onResume?(.routeChange)
            }
        default:
            break
        }
    }

    private func handleBackground() {
        // 只快照不强制暂停：PiP/后台音频正播时不能杀；回前台 resume 时
        // 播放器自查真实状态，停了才补播。重复通知（resign+background）只报一次。
        guard !isInterrupted else { return }
        isInterrupted = true
        onBegan?(.appBackground)
    }
}
