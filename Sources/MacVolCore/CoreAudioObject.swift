import CoreAudio
import Foundation

public enum CoreAudioError: Error, CustomStringConvertible {
    case osStatus(OSStatus, selector: AudioObjectPropertySelector)

    public var description: String {
        switch self {
        case let .osStatus(status, selector):
            return "CoreAudio error \(status) for property '\(selector.fourCharString)'"
        }
    }
}

extension AudioObjectPropertySelector {
    /// OSStatus/selector는 four-char code라 숫자로 보면 읽을 수 없다. 로그용 변환.
    var fourCharString: String {
        let bytes = [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "\(self)"
    }
}

/// CoreAudio property 읽기 래퍼. 모든 호출의 OSStatus를 확인한다 (CLAUDE.md 3.3).
extension AudioObjectID {
    public static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// 고정 크기 값 읽기. `initial`은 버퍼 초기값일 뿐 결과에 영향을 주지 않는다.
    func read<Value>(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        initial: Value
    ) throws -> Value {
        var address = Self.address(selector, scope: scope, element: element)
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { throw CoreAudioError.osStatus(status, selector: selector) }
        return value
    }

    func readString(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) throws -> String? {
        var address = Self.address(selector, scope: scope, element: element)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { throw CoreAudioError.osStatus(status, selector: selector) }
        return value as String?
    }

    /// 가변 길이 배열 읽기 (process list, device list 등).
    func readArray<Element>(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        of type: Element.Type = Element.self
    ) throws -> [Element] {
        var address = Self.address(selector, scope: scope, element: element)
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &dataSize)
        guard status == noErr else { throw CoreAudioError.osStatus(status, selector: selector) }

        let count = Int(dataSize) / MemoryLayout<Element>.size
        guard count > 0 else { return [] }

        let buffer = UnsafeMutableBufferPointer<Element>.allocate(capacity: count)
        defer { buffer.deallocate() }
        status = AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, buffer.baseAddress!)
        guard status == noErr else { throw CoreAudioError.osStatus(status, selector: selector) }

        // 재조회 사이에 개수가 줄어들 수 있으므로 실제로 채워진 만큼만 읽는다.
        let returned = Swift.min(Int(dataSize) / MemoryLayout<Element>.size, count)
        return Array(UnsafeBufferPointer(start: buffer.baseAddress!, count: returned))
    }

    func hasProperty(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Bool {
        var address = Self.address(selector, scope: scope, element: element)
        return AudioObjectHasProperty(self, &address)
    }
}

/// IOProc 버퍼 리스트 안에서 채널 하나가 있는 위치.
/// 인터리브/논인터리브를 같은 방식으로 다루기 위해 (버퍼 index, 버퍼 내 채널, 버퍼의 채널 수)로 평탄화한다.
struct ChannelSlot: Equatable {
    let bufferIndex: Int
    let channelInBuffer: Int
    let channelsInBuffer: Int
}

extension AudioObjectID {
    /// 장치의 스트림 구성을 채널 단위로 평탄화해서 돌려준다.
    func channelSlots(scope: AudioObjectPropertyScope) throws -> [ChannelSlot] {
        let selector = kAudioDevicePropertyStreamConfiguration
        var address = Self.address(selector, scope: scope)

        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size)
        guard status == noErr else { throw CoreAudioError.osStatus(status, selector: selector) }
        guard size > 0 else { return [] }

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }

        status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, raw)
        guard status == noErr else { throw CoreAudioError.osStatus(status, selector: selector) }

        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var slots: [ChannelSlot] = []
        for (bufferIndex, buffer) in list.enumerated() {
            let channels = Int(buffer.mNumberChannels)
            for channel in 0..<channels {
                slots.append(
                    ChannelSlot(bufferIndex: bufferIndex, channelInBuffer: channel, channelsInBuffer: channels)
                )
            }
        }
        return slots
    }
}
