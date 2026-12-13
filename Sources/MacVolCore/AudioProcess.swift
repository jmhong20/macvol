import CoreAudio
import Foundation

/// CoreAudio가 보는 "오디오를 다루는 프로세스" 하나.
/// 표시용 이름/아이콘은 App 계층(AppKit)에서 pid로 해석한다 (CLAUDE.md 3.2).
public struct AudioProcess: Identifiable, Hashable, Sendable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    public let isRunningOutput: Bool

    public var id: AudioObjectID { objectID }

    /// 볼륨 설정을 저장할 키. bundle id가 없으면 프로세스 수명 동안만 유효한 키를 쓴다.
    public var settingsKey: String { bundleID ?? "pid:\(pid)" }

    init(objectID: AudioObjectID, pid: pid_t, bundleID: String?, isRunningOutput: Bool) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.isRunningOutput = isRunningOutput
    }

    /// 프로세스 AudioObject에서 현재 상태를 읽는다. 읽기 실패 시 nil.
    static func load(objectID: AudioObjectID) -> AudioProcess? {
        guard let pid = try? objectID.read(kAudioProcessPropertyPID, initial: pid_t(-1)), pid > 0 else {
            return nil
        }
        let bundleID = try? objectID.readString(kAudioProcessPropertyBundleID)
        let isRunningOutput = (try? objectID.read(kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0
        return AudioProcess(
            objectID: objectID,
            pid: pid,
            bundleID: bundleID?.isEmpty == false ? bundleID : nil,
            isRunningOutput: isRunningOutput != 0
        )
    }

    /// 시스템에 등록된 모든 오디오 프로세스. 권한 없이도 읽을 수 있다.
    public static func all() throws -> [AudioProcess] {
        let objectIDs = try AudioObjectID.system.readArray(
            kAudioHardwarePropertyProcessObjectList,
            of: AudioObjectID.self
        )
        return objectIDs.compactMap(AudioProcess.load(objectID:))
    }
}

extension AudioProcess {
    /// 이 프로세스가 현재 사용 중인 오디오 장치들.
    /// 믹서는 기본 출력 장치로 내보내므로, 프로세스가 다른 장치를 쓰면 소리가 엉뚱한 곳으로 간다.
    public func deviceIDs() -> [AudioObjectID] {
        (try? objectID.readArray(kAudioProcessPropertyDevices, of: AudioObjectID.self)) ?? []
    }
}

public enum AudioDeviceInfo {
    public static func defaultOutput() -> AudioObjectID? {
        let deviceID = try? AudioObjectID.system.read(
            kAudioHardwarePropertyDefaultOutputDevice,
            initial: AudioObjectID(kAudioObjectUnknown)
        )
        guard let deviceID, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    public static func describe(_ deviceID: AudioObjectID) -> String {
        let name = (try? deviceID.readString(kAudioObjectPropertyName)) ?? nil
        let uid = (try? deviceID.readString(kAudioDevicePropertyDeviceUID)) ?? nil
        return "\(name ?? "?") [\(uid ?? "?")] id=\(deviceID)"
    }
}
