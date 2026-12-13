import CoreAudio
import Foundation

/// 프로세스 하나의 출력을 가로채는 탭.
/// `mutedWhenTapped`이므로 **탭이 살아 있는 동안 원래 재생 경로는 음소거된다.**
/// 즉 이 탭을 만들어 놓고 믹싱하지 않으면 그 앱은 들리지 않는다. 반드시 엔진과 수명을 함께 관리할 것.
final class ProcessTap {
    let processObjectID: AudioObjectID
    let tapID: AudioObjectID
    let uuid: UUID
    /// 탭이 내보내는 오디오 포맷. 채널 수 계산에 쓴다.
    let format: AudioStreamBasicDescription

    private var isValid = true

    init(processObjectID: AudioObjectID) throws {
        let uuid = UUID()
        let description = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
        description.uuid = uuid
        description.name = "macvol-\(processObjectID)"
        description.isPrivate = true           // 다른 앱의 장치 목록에 보이지 않게
        description.isExclusive = false
        description.muteBehavior = .mutedWhenTapped

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            throw CoreAudioError.osStatus(status, selector: kAudioTapPropertyUID)
        }

        self.processObjectID = processObjectID
        self.tapID = tapID
        self.uuid = uuid
        self.format = (try? tapID.read(kAudioTapPropertyFormat, initial: AudioStreamBasicDescription()))
            ?? AudioStreamBasicDescription()
    }

    /// 탭이 차지하는 채널 수. 0이면 포맷을 못 읽은 것이므로 stereo로 가정한다.
    var channelCount: Int {
        let channels = Int(format.mChannelsPerFrame)
        return channels > 0 ? channels : 2
    }

    /// 반드시 호출해야 한다. 호출하지 않으면 대상 앱이 음소거된 채로 남는다.
    func invalidate() {
        guard isValid else { return }
        isValid = false
        AudioHardwareDestroyProcessTap(tapID)
    }

    deinit {
        // 해제 누락 시 사용자 오디오가 죽으므로 마지막 방어선으로 여기서도 해제한다.
        if isValid { AudioHardwareDestroyProcessTap(tapID) }
    }
}
