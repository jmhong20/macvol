import Foundation
import Observation

public struct AppVolumeSetting: Codable, Hashable, Sendable {
    public var volume: Float   // 0.0 ... 1.0
    public var isMuted: Bool
    /// 앱별 보정 배율. 탭으로 받은 신호가 **실제로 들리던 음량보다 작은 경우**를 메운다.
    /// nil이면 앱별 기본값을 쓴다. 귀로 맞추는 값이라 사용자가 바꿀 수 있어야 한다.
    public var calibration: Float?

    public static let `default` = AppVolumeSetting(volume: 1.0, isMuted: false)

    public init(volume: Float, isMuted: Bool, calibration: Float? = nil) {
        self.volume = min(max(volume, 0), 1)
        self.isMuted = isMuted
        self.calibration = calibration.map { min(max($0, 1), 64) }
    }

    /// 믹서가 실제로 곱할 gain.
    ///
    /// 슬라이더 값을 그대로 진폭에 곱하면 "90%까지는 거의 안 줄다가 아래에서 뚝 떨어지는" 느낌이 된다.
    /// 사람 귀는 진폭이 아니라 대수(dB)로 듣기 때문이다 (50% 진폭 = -6dB로, 체감은 거의 그대로).
    /// 세제곱을 쓰면 체감이 훨씬 고르다: 75% → -10dB, 50% → -18dB, 25% → -36dB.
    public var gain: Float { isMuted ? 0 : volume * volume * volume }
}

/// bundle id 기준으로 앱별 볼륨을 저장한다. 키 규칙은 `AudioProcess.settingsKey`.
/// `pid:` 로 시작하는 임시 키(bundle id 없는 프로세스)는 저장하지 않는다.
@MainActor
@Observable
public final class VolumeStore {
    private static let defaultsKey = "appVolumes"

    private let defaults: UserDefaults
    private var settings: [String: AppVolumeSetting]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: AppVolumeSetting].self, from: data) {
            self.settings = decoded
        } else {
            self.settings = [:]
        }
    }

    public func setting(for key: String) -> AppVolumeSetting {
        settings[key] ?? .default
    }

    public func setVolume(_ volume: Float, for key: String) {
        var setting = setting(for: key)
        setting.volume = min(max(volume, 0), 1)
        update(setting, for: key)
    }

    public func setMuted(_ isMuted: Bool, for key: String) {
        var setting = setting(for: key)
        setting.isMuted = isMuted
        update(setting, for: key)
    }

    public func setCalibration(_ calibration: Float, for key: String) {
        var setting = setting(for: key)
        setting.calibration = min(max(calibration, 1), 64)
        update(setting, for: key)
    }

    public func reset(key: String) {
        settings.removeValue(forKey: key)
        persist()
    }

    private func update(_ setting: AppVolumeSetting, for key: String) {
        settings[key] = setting
        persist()
    }

    private func persist() {
        let persistable = settings.filter { !$0.key.hasPrefix("pid:") }
        guard let data = try? JSONEncoder().encode(persistable) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
