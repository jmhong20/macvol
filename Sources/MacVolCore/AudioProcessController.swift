import CoreAudio
import Foundation
import Observation

/// 오디오 프로세스 목록을 관찰한다.
/// - 프로세스 목록 변화: 시스템 객체의 `kAudioHardwarePropertyProcessObjectList` 리스너
/// - 재생 시작/중지: 프로세스별 `kAudioProcessPropertyIsRunningOutput` 리스너
/// - 위 두 리스너를 보완하는 저빈도 폴링
///
/// 폴링을 넣은 이유: FaceTime 통화를 시작해도 목록에 새 항목이 안 뜨는 문제가 있었다.
/// `avconferenced`는 부팅 때부터 떠 있어 **목록은 그대로고 IsRunningOutput 플래그만 바뀌는데**,
/// 그 플래그 리스너만으로는 갱신되지 않았다 (리스너가 왜 안 오는지는 미규명 — CLAUDE.md 5절).
/// 값이 실제로 바뀐 경우에만 반영하므로 평소에는 아무 일도 일어나지 않는다.
@MainActor
@Observable
public final class AudioProcessController {
    public private(set) var processes: [AudioProcess] = []
    public private(set) var lastError: String?

    /// 목록이 갱신될 때마다 호출된다. 믹서 구성을 따라가게 하려고 둔 훅.
    public var onChange: (() -> Void)?

    /// 지금 실제로 소리를 내고 있는 프로세스만.
    public var outputProcesses: [AudioProcess] {
        processes.filter(\.isRunningOutput)
    }

    /// 리스너를 못 믿는 구간을 메우는 폴링 간격.
    private static let pollInterval = Duration.seconds(2)

    private var isRunning = false
    private var listListener: AudioObjectPropertyListenerBlock?
    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var pollTask: Task<Void, Never>?

    public init() {}

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        var address = AudioObjectID.address(kAudioHardwarePropertyProcessObjectList)
        let status = AudioObjectAddPropertyListenerBlock(.system, &address, DispatchQueue.main, block)
        if status == noErr {
            listListener = block
        } else {
            lastError = CoreAudioError.osStatus(status, selector: kAudioHardwarePropertyProcessObjectList).description
        }

        refresh()

        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    /// 등록한 리스너를 모두 해제한다. 생성/해제는 쌍으로 (CLAUDE.md 3.3).
    public func stop() {
        guard isRunning else { return }
        isRunning = false

        pollTask?.cancel()
        pollTask = nil

        if let block = listListener {
            var address = AudioObjectID.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(.system, &address, DispatchQueue.main, block)
            listListener = nil
        }
        for objectID in processListeners.keys {
            removeProcessListener(for: objectID)
        }
        processes = []
    }

    public func refresh() {
        do {
            let latest = try AudioProcess.all()
            syncProcessListeners(with: latest)
            let sorted = latest.sorted { lhs, rhs in
                // 소리 내는 쪽을 위로, 그다음은 안정적인 순서 유지를 위해 pid 순.
                if lhs.isRunningOutput != rhs.isRunningOutput { return lhs.isRunningOutput }
                return lhs.pid < rhs.pid
            }
            lastError = nil

            // 폴링이 매번 UI/믹서를 건드리지 않도록, 실제로 바뀐 경우에만 반영한다.
            guard sorted != processes else { return }
            processes = sorted
        } catch {
            lastError = String(describing: error)
        }
        onChange?()
    }

    // MARK: - 프로세스별 리스너

    private func syncProcessListeners(with latest: [AudioProcess]) {
        let latestIDs = Set(latest.map(\.objectID))

        for objectID in processListeners.keys where !latestIDs.contains(objectID) {
            removeProcessListener(for: objectID)
        }
        for process in latest where processListeners[process.objectID] == nil {
            addProcessListener(for: process.objectID)
        }
    }

    private func addProcessListener(for objectID: AudioObjectID) {
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        var address = AudioObjectID.address(kAudioProcessPropertyIsRunningOutput)
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, DispatchQueue.main, block)
        guard status == noErr else { return }
        processListeners[objectID] = block
    }

    private func removeProcessListener(for objectID: AudioObjectID) {
        guard let block = processListeners.removeValue(forKey: objectID) else { return }
        var address = AudioObjectID.address(kAudioProcessPropertyIsRunningOutput)
        AudioObjectRemovePropertyListenerBlock(objectID, &address, DispatchQueue.main, block)
    }
}
