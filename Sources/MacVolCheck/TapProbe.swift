import Accelerate
import CoreAudio
import Foundation

/// 개발용 진단 도구. **음소거하지 않는(unmuted) 탭**을 걸어 "이 프로세스의 탭으로 오디오가 실제로 오는가"만 잰다.
/// 원음 경로를 건드리지 않으므로 통화 중에도 안전하다. 출력 버퍼는 0으로 채워 아무 소리도 내보내지 않는다.
@MainActor
final class TapProbe {
    enum Mode: String {
        case mixdown   // CATapDescription(stereoMixdownOfProcesses:)
        case device    // 특정 출력 장치 스트림에 묶인 탭
    }

    enum ProbeError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self { case let .message(text): return text }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    /// [0] = 프레임 수, [1...] = 입력 버퍼별 최대 피크
    private let stats = UnsafeMutableBufferPointer<Float>.allocate(capacity: 16)

    init() {
        stats.initialize(repeating: 0)
    }

    var frames: Float { stats[0] }
    func peak(buffer index: Int) -> Float { stats[1 + index] }

    func start(processObjectID: AudioObjectID, mode: Mode) throws -> String {
        let uuid = UUID()

        let outputDeviceID = try defaultOutputDevice()
        let outputUID = try deviceUID(outputDeviceID)

        let description: CATapDescription
        switch mode {
        case .mixdown:
            description = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
        case .device:
            description = CATapDescription(
                processes: [processObjectID],
                deviceUID: outputUID,
                stream: 0
            )
        }
        description.uuid = uuid
        description.name = "macvol-probe"
        description.isPrivate = true
        description.muteBehavior = .unmuted      // 원음을 건드리지 않는다

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard tapStatus == noErr else { throw ProbeError.message("탭 생성 실패 (\(tapStatus))") }
        self.tapID = tapID

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let formatStatus = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        let formatText = formatStatus == noErr
            ? String(
                format: "%.0f Hz, %u ch, %u bit, flags 0x%x, bytesPerFrame %u",
                format.mSampleRate, format.mChannelsPerFrame, format.mBitsPerChannel,
                format.mFormatFlags, format.mBytesPerFrame
            )
            : "포맷 조회 실패 (\(formatStatus))"

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "macvol probe",
            kAudioAggregateDeviceUIDKey: "com.jaeminhong.macvol.probe.\(uuid.uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &aggregateID
        )
        guard aggregateStatus == noErr else {
            throw ProbeError.message("aggregate device 생성 실패 (\(aggregateStatus))")
        }
        self.aggregateID = aggregateID

        let table = stats
        let block: AudioDeviceIOBlock = { _, inInputData, _, outOutputData, _ in
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
            for index in 0..<outList.count {
                guard let data = outList[index].mData else { continue }
                vDSP_vclr(
                    data.assumingMemoryBound(to: Float.self),
                    1,
                    vDSP_Length(Int(outList[index].mDataByteSize) / MemoryLayout<Float>.size)
                )
            }

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            for index in 0..<min(inList.count, 15) {
                guard let data = inList[index].mData else { continue }
                let count = Int(inList[index].mDataByteSize) / MemoryLayout<Float>.size
                if index == 0 { table[0] += Float(count) }
                var value: Float = 0
                vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &value, vDSP_Length(count))
                if value > table[1 + index] { table[1 + index] = value }
            }
        }

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil, block)
        guard procStatus == noErr, let procID else {
            throw ProbeError.message("IOProc 생성 실패 (\(procStatus))")
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else { throw ProbeError.message("IOProc 시작 실패 (\(startStatus))") }
        isRunning = true

        let inputCount = channelCount(aggregateID, scope: kAudioObjectPropertyScopeInput)
        let deviceInputCount = channelCount(outputDeviceID, scope: kAudioObjectPropertyScopeInput)
        return """
        탭 포맷: \(formatText)
        aggregate 입력 채널 \(inputCount)개 (출력 장치 자체 입력 \(deviceInputCount)개 + 탭)
        """
    }

    func stop() {
        if let procID = ioProcID {
            if isRunning { AudioDeviceStop(aggregateID, procID) }
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            ioProcID = nil
        }
        isRunning = false
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - 보조

    private func defaultOutputDevice() throws -> AudioObjectID {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr else { throw ProbeError.message("기본 출력 장치 조회 실패 (\(status))") }
        return deviceID
    }

    private func deviceUID(_ deviceID: AudioObjectID) throws -> String {
        var uid: CFString?
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let text = uid as String? else {
            throw ProbeError.message("장치 UID 조회 실패 (\(status))")
        }
        return text
    }

    private func channelCount(_ objectID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
