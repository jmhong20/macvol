import AppKit
import CoreAudio
import Darwin
import MacVolCore
import Observation
import SwiftUI

/// UI가 보는 한 줄 = 앱 하나.
/// Chrome처럼 헬퍼 프로세스가 소리를 내는 경우가 있어, 프로세스가 아니라 **소유 앱 단위**로 묶는다.
struct MixerRow: Identifiable {
    let key: String                  // bundle id = 설정 저장 키
    let name: String
    let icon: NSImage?
    let processes: [AudioProcess]
    let setting: AppVolumeSetting

    var id: String { key }
}

@MainActor
@Observable
final class MixerModel {
    private let controller = AudioProcessController()
    private let store = VolumeStore()
    private let engine = MixerEngine()
    private var ownerCache: [pid_t: NSRunningApplication?] = [:]
    private var daemonIconCache: [String: NSImage?] = [:]

    var statusMessage: String? { engine.lastError ?? controller.lastError }

    var tappedCount: Int { engine.tappedCount }

    /// 소유 앱이 없는 시스템 데몬 중 **사용자가 실제로 조절하고 싶어 하는 것만** 허용한다.
    /// 데몬을 전부 보여주면 목록이 잡음투성이가 되고, 전부 숨기면 FaceTime 통화를 못 줄인다.
    /// avconferenced는 gain 0.3/0.99 실측으로 정상 동작을 확인했다 (CLAUDE.md 5절).
    private static let allowedDaemons: [String: (name: String, iconAppBundleID: String?)] = [
        "com.apple.avconferenced": ("통화 (FaceTime)", "com.apple.FaceTime"),
    ]

    var rows: [MixerRow] {
        var grouped: [String: (name: String, icon: NSImage?, processes: [AudioProcess])] = [:]

        for process in controller.outputProcesses
        where process.pid != ProcessInfo.processInfo.processIdentifier {
            if let app = ownerApp(for: process.pid), let key = app.bundleIdentifier {
                grouped[key, default: (app.localizedName ?? key, app.icon, [])].processes.append(process)
            } else if let bundleID = process.bundleID, let daemon = Self.allowedDaemons[bundleID] {
                grouped[bundleID, default: (daemon.name, daemonIcon(daemon.iconAppBundleID), [])]
                    .processes.append(process)
            }
        }

        return grouped.map { key, value in
            MixerRow(
                key: key,
                name: value.name,
                icon: value.icon,
                processes: value.processes,
                setting: store.setting(for: key)
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func start() {
        controller.onChange = { [weak self] in self?.syncEngine() }
        engine.start()
        controller.start()
    }

    func stop() {
        controller.onChange = nil
        controller.stop()
        engine.stop()
    }

    func setVolume(_ volume: Float, for row: MixerRow) {
        store.setVolume(volume, for: row.key)
        syncEngine()
    }

    func setMuted(_ isMuted: Bool, for row: MixerRow) {
        store.setMuted(isMuted, for: row.key)
        syncEngine()
    }

    /// 앱별 보정 계수. **탭으로 받은 신호가 실제로 들리던 음량보다 작은 경우**를 메운다.
    ///
    /// FaceTime 통화(`avconferenced`)는 프로세스가 내보내는 신호가 매우 작고(피크 0.007~0.15),
    /// 실제로 들리는 음량은 그 뒤 시스템 음성처리 경로에서 증폭된 결과다.
    /// 그래서 원음을 끄고 같은 레벨로 복사본을 내보내면 거의 들리지 않는다.
    /// 2026-11-20 실측: 8/16/24배 A/B에서 모두 원음보다 작게 들렸다. **정확한 값은 미확정**이라
    /// 아래는 기본값일 뿐이고, 사용자가 UI에서 직접 바꿀 수 있다 (CLAUDE.md 5절).
    private static let defaultCalibration: [String: Float] = [
        "com.apple.avconferenced": 16.0,
    ]

    /// 선택 가능한 보정 배율.
    static let calibrationChoices: [Float] = [1, 2, 4, 8, 16, 32]

    func calibration(for row: MixerRow) -> Float {
        row.setting.calibration ?? Self.defaultCalibration[row.key] ?? 1.0
    }

    func setCalibration(_ value: Float, for row: MixerRow) {
        store.setCalibration(value, for: row.key)
        syncEngine()
    }

    /// gain이 1.0 미만인 앱의 **모든** 오디오 프로세스에 (사용자 gain × 보정 계수)를 건다.
    /// 100%인 앱은 탭하지 않고 원래 경로 그대로 둔다.
    private func syncEngine() {
        var gains: [AudioObjectID: Float] = [:]
        for row in rows where row.setting.gain < 1.0 {
            let gain = row.setting.gain * calibration(for: row)
            for process in row.processes { gains[process.objectID] = gain }
        }
        engine.apply(gains: gains)
    }

    // MARK: - 소유 앱 찾기 (AppKit/libproc 의존은 App 계층에만 — CLAUDE.md 3.2)

    /// 부모 pid를 타고 올라가며 사용자에게 보이는 앱을 찾는다.
    /// - Chrome 헬퍼(pid) → Google Chrome 으로 묶인다.
    /// - avconferenced 같은 데몬은 `.prohibited`라 걸러지고, 부모가 launchd라 끝내 nil이 된다.
    ///   (FaceTime 통화 오디오는 이 데몬이 내보내므로 목록에 보이지 않는다 — 알려진 한계)
    private func ownerApp(for pid: pid_t) -> NSRunningApplication? {
        if let cached = ownerCache[pid] { return cached }

        var current = pid
        var found: NSRunningApplication?
        for _ in 0..<6 {   // 부모 체인이 꼬여도 무한 루프에 빠지지 않게 횟수 제한
            if let app = NSRunningApplication(processIdentifier: current),
               app.bundleIdentifier != nil,
               app.activationPolicy != .prohibited {
                found = app
                break
            }
            guard let parent = parentPID(of: current), parent > 1 else { break }
            current = parent
        }
        ownerCache[pid] = found
        return found
    }

    /// 데몬은 자기 아이콘이 없으므로 대표 앱(FaceTime 등)의 아이콘을 빌려 쓴다.
    private func daemonIcon(_ bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let cached = daemonIconCache[bundleID] { return cached }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        daemonIconCache[bundleID] = icon
        return icon
    }

    private func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
