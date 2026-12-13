import Accelerate
import CoreAudio
import Foundation
import Observation
import os

/// 실시간 스레드 밖에서만 쓴다. IOProc 안에서는 절대 로그를 찍지 않는다 (CLAUDE.md 3.3).
let mixerLog = Logger(subsystem: "com.jaeminhong.macvol", category: "mixer")

/// 실시간 스레드가 읽는 채널 매핑. POD만 담는다 (IOProc 안에서 ARC/할당 금지 — CLAUDE.md 3.3).
struct RTChannel {
    var srcBuffer: Int32
    var srcOffset: Int32
    var srcStride: Int32
    var dstBuffer: Int32
    var dstOffset: Int32
    var dstStride: Int32
}

/// 실시간 스레드가 기록하는 진단 값. 귀 없이 "소리가 실제로 흐르는지" 확인하는 유일한 수단.
struct RTStats {
    var frames: UInt64 = 0
    var peak: Float = 0
    /// 구성 이후의 최대 피크. "탭을 걸었는데 소리가 전혀 안 온다"를 판별하는 데 쓴다.
    var peakMax: Float = 0
    /// 디버그용 비프. 0이 아니면 믹스 결과에 440Hz 톤을 더한다.
    var toneEnabled: UInt32 = 0
    var tonePhase: UInt32 = 0
}

/// 탭 하나 분량의 실시간 상태. `gain`만 UI 스레드에서 갱신된다.
struct RTTap {
    var gain: Float
    var firstChannel: Int32
    var channelCount: Int32
}

/// 탭들을 모아 하나의 aggregate device에서 gain을 적용해 출력 장치로 믹스한다.
///
/// 구조:
///   [앱 A 탭] [앱 B 탭] ─┐
///                        ├─ aggregate device (private) ─ IOProc ─> 기본 출력 장치
///   기본 출력 장치 ──────┘
///
/// **gain이 1.0인 앱은 탭하지 않는다.** 사용자가 건드리지 않은 앱은 원래 경로 그대로 둬서
/// 이 앱의 오류가 영향을 줄 수 있는 범위를 최소화한다.
@MainActor
@Observable
public final class MixerEngine {
    public private(set) var lastError: String?
    /// 현재 실제로 탭이 걸려 있는 프로세스 수.
    public private(set) var tappedCount: Int = 0

    private var taps: [ProcessTap] = []
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isDeviceRunning = false

    private var rtTaps = UnsafeMutableBufferPointer<RTTap>(start: nil, count: 0)
    private var rtChannels = UnsafeMutableBufferPointer<RTChannel>(start: nil, count: 0)
    private var rtStats: UnsafeMutablePointer<RTStats>?

    /// IOProc이 지금까지 믹스한 프레임 수. 0에서 안 늘면 오디오가 흐르지 않는 것이다.
    public var renderedFrames: UInt64 { rtStats?.pointee.frames ?? 0 }
    /// 직전 렌더 블록의 출력 피크 (0...1 근처).
    public var lastPeak: Float { rtStats?.pointee.peak ?? 0 }
    /// 현재 구성이 시작된 이후의 최대 피크.
    public var peakSinceBuild: Float { rtStats?.pointee.peakMax ?? 0 }

    /// **진단 전용.** 믹스 출력에 440Hz 톤을 더한다.
    /// "우리 출력이 귀에 닿는가"와 "캡처한 내용이 맞는가"를 가르기 위한 스위치.
    /// 제품 기본값은 false이고 UI에서 켜지 않는다.
    public var debugTone = false {
        didSet { rtStats?.pointee.toneEnabled = debugTone ? 1 : 0 }
    }

    /// 현재 구성의 기준이 되는 프로세스 목록 (정렬됨).
    private var currentProcesses: [AudioObjectID] = []
    private var pendingGains: [AudioObjectID: Float] = [:]
    private var rebuildTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var isStarted = false

    /// 탭은 걸렸지만 오디오가 오지 않는 프로세스. 다시 탭하지 않는다.
    /// (FaceTime 통화처럼 시스템이 보호하는 오디오로 추정되는 경우 — 원인 미확인)
    private var unsupported: Set<AudioObjectID> = []

    public init() {}

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        // 기본 출력 장치가 바뀌면 (이어폰 연결 등) 구성을 다시 만든다.
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor [weak self] in self?.rebuildNow() }
        }
        var address = AudioObjectID.address(kAudioHardwarePropertyDefaultOutputDevice)
        if AudioObjectAddPropertyListenerBlock(.system, &address, DispatchQueue.main, block) == noErr {
            deviceListener = block
        }
    }

    /// 탭/aggregate device/IOProc을 모두 해제한다. 종료 경로에서 반드시 호출 (CLAUDE.md 3.3).
    public func stop() {
        rebuildTask?.cancel()
        rebuildTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil

        if let block = deviceListener {
            var address = AudioObjectID.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(.system, &address, DispatchQueue.main, block)
            deviceListener = nil
        }
        teardown()
        isStarted = false
    }

    /// 프로세스별 gain(0...1)을 적용한다. 1.0인 항목은 "관리하지 않음"으로 본다.
    public func apply(gains: [AudioObjectID: Float]) {
        // 무엇을 탭할지는 호출자가 정한다. 보정 계수 때문에 최종 gain이 1.0이 될 수도 있어서
        // 여기서 값으로 거르면 안 된다 (거르면 그 앱만 조용히 원음으로 돌아간다).
        unsupported.formIntersection(gains.keys)
        let managed = gains.filter { !unsupported.contains($0.key) }
        pendingGains = managed
        mixerLog.info("apply 요청=\(gains.count, privacy: .public) 관리대상=\(managed.count, privacy: .public) 제외=\(self.unsupported.count, privacy: .public)")

        let processes = managed.keys.sorted()
        if processes == currentProcesses {
            updateGainsInPlace()          // 구성 그대로, 숫자만 교체 (재구성 없음)
        } else {
            scheduleRebuild()             // 탭 집합이 바뀜 → 재구성
        }
    }

    // MARK: - 재구성

    /// 슬라이더를 끌 때 탭 생성/해제가 연달아 일어나지 않도록 잠깐 모은다.
    private func scheduleRebuild() {
        rebuildTask?.cancel()
        rebuildTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.rebuildNow()
        }
    }

    private func rebuildNow() {
        rebuildTask?.cancel()
        rebuildTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        teardown()

        let processes = pendingGains.keys.sorted()
        guard !processes.isEmpty else {
            lastError = nil
            return
        }

        do {
            try build(processes: processes)
            currentProcesses = processes
            tappedCount = taps.count
            lastError = nil
            mixerLog.info("build 성공: 탭 \(self.taps.count, privacy: .public)개, gain \(self.pendingGains.map { String(format: "%.2f", $0.value) }.joined(separator: ","), privacy: .public)")
            startWatchdog()
        } catch {
            // 실패하면 아무것도 남기지 않는다. 탭만 살아남으면 그 앱이 음소거된 채로 묶인다.
            teardown()
            lastError = String(describing: error)
            mixerLog.error("build 실패: \(String(describing: error))")
        }
    }

    private func build(processes: [AudioObjectID]) throws {
        let outputDeviceID = try AudioObjectID.system.read(
            kAudioHardwarePropertyDefaultOutputDevice,
            initial: AudioObjectID(kAudioObjectUnknown)
        )
        guard outputDeviceID != kAudioObjectUnknown,
              let outputUID = try outputDeviceID.readString(kAudioDevicePropertyDeviceUID)
        else {
            throw MixerEngineError.noOutputDevice
        }
        mixerLog.info("build 시작: 출력장치 \(outputUID, privacy: .public) id=\(outputDeviceID, privacy: .public) 프로세스 \(processes.map(String.init).joined(separator: ","), privacy: .public)")

        // 1) 프로세스별 탭 생성
        for processID in processes {
            taps.append(try ProcessTap(processObjectID: processID))
        }

        // 2) 탭 + 출력 장치를 묶은 private aggregate device
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "macvol mixer",
            kAudioAggregateDeviceUIDKey: "com.jaeminhong.macvol.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: taps.map { tap in
                [
                    kAudioSubTapUIDKey: tap.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            },
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let createStatus = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard createStatus == noErr, aggregateID != kAudioObjectUnknown else {
            throw CoreAudioError.osStatus(createStatus, selector: kAudioAggregateDeviceTapListKey.fourCharSelector)
        }
        self.aggregateID = aggregateID

        // 3) 입력(=탭) / 출력(=실제 장치) 채널 배치 확인
        let inputSlots = try aggregateID.channelSlots(scope: kAudioObjectPropertyScopeInput)
        let outputSlots = try aggregateID.channelSlots(scope: kAudioObjectPropertyScopeOutput)
        let deviceInputCount = (try? outputDeviceID.channelSlots(scope: kAudioObjectPropertyScopeInput).count) ?? 0
        let tapChannelTotal = taps.reduce(0) { $0 + $1.channelCount }

        // 입력 채널 배치가 예상과 다르면 엉뚱한 채널을 섞게 되므로 그냥 포기한다.
        guard inputSlots.count == deviceInputCount + tapChannelTotal else {
            throw MixerEngineError.unexpectedChannelLayout(
                expected: deviceInputCount + tapChannelTotal,
                actual: inputSlots.count
            )
        }
        guard !outputSlots.isEmpty else { throw MixerEngineError.noOutputChannels }
        mixerLog.info("채널: 입력 \(inputSlots.count, privacy: .public) (장치입력 \(deviceInputCount, privacy: .public) + 탭 \(tapChannelTotal, privacy: .public)), 출력 \(outputSlots.count, privacy: .public)")
        for tap in self.taps {
            mixerLog.info("탭 포맷: \(tap.format.mSampleRate, format: .fixed(precision: 0), privacy: .public)Hz \(tap.format.mChannelsPerFrame, privacy: .public)ch flags 0x\(String(tap.format.mFormatFlags, radix: 16), privacy: .public) bytesPerFrame \(tap.format.mBytesPerFrame, privacy: .public)")
        }

        // 4) 실시간 테이블 구성 (여기서만 할당한다)
        var channelMaps: [RTChannel] = []
        var tapEntries: [RTTap] = []
        var inputCursor = deviceInputCount

        for tap in taps {
            let first = channelMaps.count
            for channel in 0..<tap.channelCount {
                let src = inputSlots[inputCursor + channel]
                let dst = outputSlots[channel % outputSlots.count]
                channelMaps.append(
                    RTChannel(
                        srcBuffer: Int32(src.bufferIndex),
                        srcOffset: Int32(src.channelInBuffer),
                        srcStride: Int32(src.channelsInBuffer),
                        dstBuffer: Int32(dst.bufferIndex),
                        dstOffset: Int32(dst.channelInBuffer),
                        dstStride: Int32(dst.channelsInBuffer)
                    )
                )
            }
            inputCursor += tap.channelCount
            tapEntries.append(
                RTTap(
                    gain: pendingGains[tap.processObjectID] ?? 1.0,
                    firstChannel: Int32(first),
                    channelCount: Int32(tap.channelCount)
                )
            )
        }

        rtChannels = UnsafeMutableBufferPointer<RTChannel>.allocate(capacity: channelMaps.count)
        _ = rtChannels.initialize(fromContentsOf: channelMaps)
        rtTaps = UnsafeMutableBufferPointer<RTTap>.allocate(capacity: tapEntries.count)
        _ = rtTaps.initialize(fromContentsOf: tapEntries)
        let stats = UnsafeMutablePointer<RTStats>.allocate(capacity: 1)
        stats.initialize(to: RTStats(toneEnabled: debugTone ? 1 : 0))
        rtStats = stats

        // 5) IOProc. 블록은 POD 포인터만 캡처한다 (ARC 객체 캡처 금지).
        let tapTable = rtTaps
        let channelTable = rtChannels
        let statsPointer = stats
        let block: AudioDeviceIOBlock = { _, inInputData, _, outOutputData, _ in
            Self.render(
                input: inInputData,
                output: outOutputData,
                taps: tapTable,
                channels: channelTable,
                stats: statsPointer
            )
        }

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil, block)
        guard procStatus == noErr, let procID else {
            throw CoreAudioError.osStatus(procStatus, selector: kAudioAggregateDeviceUIDKey.fourCharSelector)
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else {
            throw CoreAudioError.osStatus(startStatus, selector: kAudioAggregateDeviceNameKey.fourCharSelector)
        }
        isDeviceRunning = true
        logDeviceState(aggregateID, label: "aggregate")
        logDeviceState(outputDeviceID, label: "출력장치")
    }

    /// 탭을 걸면 원음은 음소거된다. 그런데 탭에서 오디오가 오지 않으면 그 앱은 **완전 무음**이 된다.
    /// 그 상태로 두는 것이 이 앱의 최악의 실패이므로, 일정 시간 소리가 전혀 없으면 탭을 포기한다.
    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            // 처음 10초는 1초마다 상태를 남긴다. 사용자가 "안 들린다"고 할 때 근거가 된다.
            for second in 1...10 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                mixerLog.info(
                    "모니터 \(second, privacy: .public)s: 프레임 \(self.renderedFrames, privacy: .public) 직전피크 \(self.lastPeak, privacy: .public) 최대피크 \(self.peakSinceBuild, privacy: .public)"
                )
                if second == 3 { self.checkSilence() }
            }
        }
    }

    private func checkSilence() {
        mixerLog.info("워치독: 탭 \(self.taps.count)개, 프레임 \(self.renderedFrames), 최대피크 \(self.peakSinceBuild)")
        guard !taps.isEmpty, peakSinceBuild == 0 else { return }

        // 여전히 출력 중이라고 보고하는 프로세스만 "오디오가 와야 하는데 안 온 것"으로 본다.
        // (재생이 멈춘 앱은 원래 무음이므로 탭을 유지해도 문제없다.)
        let silent = taps.map(\.processObjectID).filter { processID in
            let running = (try? processID.read(kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0
            return running != 0
        }
        guard !silent.isEmpty else { return }

        mixerLog.error("워치독 발동: \(silent.count)개 프로세스에서 오디오 없음 → 탭 해제")
        unsupported.formUnion(silent)
        for processID in silent { pendingGains.removeValue(forKey: processID) }
        rebuildNow()
        // rebuildNow()가 lastError를 지우므로 메시지는 그 뒤에 쓴다.
        lastError = "\(silent.count)개 앱에서 오디오를 받지 못해 볼륨 조절을 해제했습니다 (원음으로 재생됩니다)"
    }

    /// 집계 장치가 스스로 음소거/0볼륨 상태면 믹스는 돌아도 아무 소리도 나지 않는다. 그 경우를 보려고 기록한다.
    private func logDeviceState(_ deviceID: AudioObjectID, label: String) {
        let scope = kAudioObjectPropertyScopeOutput
        let volume = (try? deviceID.read(kAudioDevicePropertyVolumeScalar, scope: scope, initial: Float(-1))) ?? -1
        let mute = (try? deviceID.read(kAudioDevicePropertyMute, scope: scope, initial: UInt32(9))) ?? 9
        let running = (try? deviceID.read(kAudioDevicePropertyDeviceIsRunning, initial: UInt32(9))) ?? 9
        let hasVolume = deviceID.hasProperty(kAudioDevicePropertyVolumeScalar, scope: scope)
        let hasMute = deviceID.hasProperty(kAudioDevicePropertyMute, scope: scope)
        mixerLog.info(
            "\(label, privacy: .public) id=\(deviceID, privacy: .public) 볼륨=\(volume, privacy: .public)(지원 \(hasVolume, privacy: .public)) 음소거=\(mute, privacy: .public)(지원 \(hasMute, privacy: .public)) 실행중=\(running, privacy: .public)"
        )
    }

    private func updateGainsInPlace() {
        for index in rtTaps.indices {
            let processID = taps.indices.contains(index) ? taps[index].processObjectID : nil
            guard let processID else { continue }
            // Float 단일 저장이라 실시간 스레드와의 경쟁은 "직전/직후 값 중 하나"로만 보인다.
            rtTaps[index].gain = pendingGains[processID] ?? 1.0
        }
    }

    private func teardown() {
        if !taps.isEmpty {
            mixerLog.info("teardown: 탭 \(self.taps.count)개 해제, 프레임 \(self.renderedFrames), 최대피크 \(self.peakSinceBuild)")
        }
        if let procID = ioProcID {
            if isDeviceRunning { AudioDeviceStop(aggregateID, procID) }
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        ioProcID = nil
        isDeviceRunning = false

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }

        // IOProc이 멈춘 뒤에 해제해야 한다. 순서 중요.
        if rtTaps.baseAddress != nil {
            rtTaps.deallocate()
            rtTaps = UnsafeMutableBufferPointer<RTTap>(start: nil, count: 0)
        }
        if rtChannels.baseAddress != nil {
            rtChannels.deallocate()
            rtChannels = UnsafeMutableBufferPointer<RTChannel>(start: nil, count: 0)
        }
        if let stats = rtStats {
            stats.deinitialize(count: 1)
            stats.deallocate()
            rtStats = nil
        }

        for tap in taps { tap.invalidate() }
        taps = []
        currentProcesses = []
        tappedCount = 0
    }

    // MARK: - 실시간 렌더 (할당/락/로그 금지)

    /// 진단용 비프. 믹스 결과 위에 440Hz를 더해 "우리 출력이 귀에 닿는가"를 확인한다.
    /// 할당 없이 위상만 증가시키므로 실시간 스레드에서 호출해도 된다.
    private static func addDebugTone(
        output: UnsafeMutablePointer<AudioBufferList>,
        stats: UnsafeMutablePointer<RTStats>
    ) {
        guard stats.pointee.toneEnabled != 0 else { return }
        let outList = UnsafeMutableAudioBufferListPointer(output)
        guard outList.count > 0, let data = outList[0].mData else { return }
        let count = Int(outList[0].mDataByteSize) / MemoryLayout<Float>.size
        let samples = data.assumingMemoryBound(to: Float.self)
        var phase = stats.pointee.tonePhase
        for index in 0..<count {
            samples[index] += 0.05 * sinf(2 * .pi * 440 * Float(phase) / 48000)
            phase &+= 1
        }
        stats.pointee.tonePhase = phase
    }

    private static func render(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>,
        taps: UnsafeMutableBufferPointer<RTTap>,
        channels: UnsafeMutableBufferPointer<RTChannel>,
        stats: UnsafeMutablePointer<RTStats>
    ) {

        let outList = UnsafeMutableAudioBufferListPointer(output)
        for index in 0..<outList.count {
            guard let data = outList[index].mData else { continue }
            vDSP_vclr(
                data.assumingMemoryBound(to: Float.self),
                1,
                vDSP_Length(Int(outList[index].mDataByteSize) / MemoryLayout<Float>.size)
            )
        }

        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))

        for tapIndex in 0..<taps.count {
            let tap = taps[tapIndex]
            var gain = tap.gain
            if gain <= 0 { continue }   // 음소거면 아무것도 더하지 않는다

            for offset in 0..<Int(tap.channelCount) {
                let map = channels[Int(tap.firstChannel) + offset]
                let srcIndex = Int(map.srcBuffer)
                let dstIndex = Int(map.dstBuffer)
                guard srcIndex < inList.count, dstIndex < outList.count,
                      let srcData = inList[srcIndex].mData,
                      let dstData = outList[dstIndex].mData
                else { continue }

                let srcFrames = Int(inList[srcIndex].mDataByteSize) / MemoryLayout<Float>.size / Int(map.srcStride)
                let dstFrames = Int(outList[dstIndex].mDataByteSize) / MemoryLayout<Float>.size / Int(map.dstStride)
                let frames = min(srcFrames, dstFrames)
                if frames <= 0 { continue }

                let src = srcData.assumingMemoryBound(to: Float.self) + Int(map.srcOffset)
                let dst = dstData.assumingMemoryBound(to: Float.self) + Int(map.dstOffset)
                vDSP_vsma(
                    src, vDSP_Stride(map.srcStride),
                    &gain,
                    dst, vDSP_Stride(map.dstStride),
                    dst, vDSP_Stride(map.dstStride),
                    vDSP_Length(frames)
                )

                if offset == 0 {
                    stats.pointee.frames &+= UInt64(frames)
                    var peak: Float = 0
                    vDSP_maxmgv(dst, vDSP_Stride(map.dstStride), &peak, vDSP_Length(frames))
                    stats.pointee.peak = peak
                    if peak > stats.pointee.peakMax { stats.pointee.peakMax = peak }
                }
            }
        }

        addDebugTone(output: output, stats: stats)

        // 증폭을 허용하므로 마지막에 반드시 [-1, 1]로 자른다. 안 그러면 심하게 깨진다.
        var low: Float = -1
        var high: Float = 1
        for index in 0..<outList.count {
            guard let data = outList[index].mData else { continue }
            let count = Int(outList[index].mDataByteSize) / MemoryLayout<Float>.size
            let samples = data.assumingMemoryBound(to: Float.self)
            vDSP_vclip(samples, 1, &low, &high, samples, 1, vDSP_Length(count))
        }
    }
}

public enum MixerEngineError: Error, CustomStringConvertible {
    case noOutputDevice
    case noOutputChannels
    case unexpectedChannelLayout(expected: Int, actual: Int)

    public var description: String {
        switch self {
        case .noOutputDevice:
            return "기본 출력 장치를 찾지 못했습니다"
        case .noOutputChannels:
            return "출력 장치에 출력 채널이 없습니다"
        case let .unexpectedChannelLayout(expected, actual):
            return "입력 채널 배치가 예상과 다릅니다 (예상 \(expected), 실제 \(actual))"
        }
    }
}

private extension String {
    /// aggregate device 키는 문자열이라 CoreAudioError의 selector 자리에 넣을 값이 없다. 로그용 근사값.
    var fourCharSelector: AudioObjectPropertySelector {
        var value: AudioObjectPropertySelector = 0
        for byte in utf8.prefix(4) { value = (value << 8) | AudioObjectPropertySelector(byte) }
        return value
    }
}
