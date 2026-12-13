import CoreAudio
import Foundation
import MacVolCore

// MacVolCore 자체 검증 CLI. `swift run MacVolCheck`
// full Xcode(XCTest/Testing)가 없는 환경이라 테스트 타깃 대신 사용한다.


// MARK: - 탭 모드
// 사용법: swift run MacVolCheck tap <bundle-id 일부> [gain] [seconds]
// 실제로 탭을 걸고 IOProc이 프레임을 믹스하는지 확인한다. 귀 없이 검증하는 유일한 방법.
@MainActor
func runTapMode(match: String, gain: Float, seconds: Double, beep: Bool = false) {
    let engine = MixerEngine()
    engine.start()

    // 숫자면 pid, 아니면 bundle id 부분 일치.
    let matchedPID = pid_t(match)
    guard let target = (try? AudioProcess.all())?.first(where: { process in
        guard process.isRunningOutput else { return false }
        if let matchedPID { return process.pid == matchedPID }
        return process.bundleID?.localizedCaseInsensitiveContains(match) ?? false
    }) else {
        print("'\(match)'와 일치하면서 소리를 내고 있는 프로세스를 찾지 못했습니다.")
        print("현재 출력 중인 프로세스:")
        for process in (try? AudioProcess.all())?.filter(\.isRunningOutput) ?? [] {
            print("  - pid \(process.pid)  \(process.bundleID ?? "(no bundle id)")")
        }
        exit(1)
    }

    print("대상: pid \(target.pid)  \(target.bundleID ?? "-")  gain \(gain)\(beep ? "  +진단 비프" : "")")
    engine.debugTone = beep
    engine.apply(gains: [target.objectID: gain])

    var elapsed = 0.0
    let tick = 1.0
    while elapsed < seconds {
        RunLoop.main.run(until: Date().addingTimeInterval(tick))
        elapsed += tick
        let error = engine.lastError.map { "  오류: \($0)" } ?? ""
        let device = AudioDeviceInfo.defaultOutput().map { AudioDeviceInfo.describe($0) } ?? "없음"
        print(String(
            format: "  %.0fs  탭 %d개  프레임 %llu  피크 %.4f  기본출력 %@%@",
            elapsed, engine.tappedCount, engine.renderedFrames, engine.lastPeak, device, error
        ))
    }

    let frames = engine.renderedFrames
    let peak = engine.lastPeak
    engine.stop()
    print("")
    if let error = engine.lastError {
        print("FAIL  엔진 오류: \(error)")
        exit(1)
    }
    if frames == 0 {
        print("FAIL  IOProc이 프레임을 전혀 믹스하지 않았습니다 (탭에서 오디오가 오지 않음)")
        exit(1)
    }
    if peak == 0 {
        print("WARN  프레임은 흘렀지만 피크가 0입니다 (대상 앱이 무음이었을 수 있음)")
        exit(0)
    }
    print("PASS  프레임 \(frames), 피크 \(peak) — 탭 오디오가 믹스되고 있습니다")
    exit(0)
}



// MARK: - 진단 모드 (원음을 건드리지 않음)
// 사용법: swift run MacVolCheck probe <pid|bundle-id 일부> [mixdown|device] [초]
@MainActor
func runProbeMode(match: String, mode: TapProbe.Mode, seconds: Double) {
    let matchedPID = pid_t(match)
    guard let target = (try? AudioProcess.all())?.first(where: { process in
        if let matchedPID { return process.pid == matchedPID }
        return process.bundleID?.localizedCaseInsensitiveContains(match) ?? false
    }) else {
        print("'\(match)'와 일치하는 오디오 프로세스를 찾지 못했습니다.")
        exit(1)
    }

    let running = target.isRunningOutput ? "출력 중" : "출력 안 함"
    print("대상: pid \(target.pid)  \(target.bundleID ?? "-")  (\(running))  모드 \(mode.rawValue)")

    let probe = TapProbe()
    do {
        print(try probe.start(processObjectID: target.objectID, mode: mode))
    } catch {
        print("FAIL  \(error)")
        exit(1)
    }

    var elapsed = 0.0
    while elapsed < seconds {
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        elapsed += 1
        let peaks = (0..<6).map { String(format: "%.4f", probe.peak(buffer: $0)) }.joined(separator: " ")
        print(String(format: "  %.0fs  프레임 %.0f  버퍼별 최대피크: %@", elapsed, probe.frames, peaks))
    }
    probe.stop()
}


// MARK: - 감시 모드
// 사용법: swift run MacVolCheck watch [초]
// 지금 소리를 내는 프로세스가 바뀔 때마다 찍는다. "어떤 기능이 어느 프로세스로 나가는지" 찾을 때 쓴다.
@MainActor
func runWatchMode(seconds: Double) {
    print("소리 내는 앱을 감시합니다 (\(Int(seconds))초). 테스트할 기능을 지금 켜 보세요.")
    if let defaultOutput = AudioDeviceInfo.defaultOutput() {
        print("기본 출력 장치: \(AudioDeviceInfo.describe(defaultOutput))")
    }
    print("")

    var previous: Set<String> = []
    var elapsed = 0.0
    while elapsed < seconds {
        let output = (try? AudioProcess.all())?.filter(\.isRunningOutput) ?? []
        let current = Set(output.map { "\($0.bundleID ?? "(no bundle id)")  pid \($0.pid)" })

        for entry in current.subtracting(previous).sorted() {
            print(String(format: "  [%5.1fs] + %@", elapsed, entry))
        }
        for entry in previous.subtracting(current).sorted() {
            print(String(format: "  [%5.1fs] - %@", elapsed, entry))
        }
        previous = current

        RunLoop.main.run(until: Date().addingTimeInterval(1))
        elapsed += 1
    }
    print("\n감시 종료.")
}


// MARK: - 보정 모드
// 사용법: swift run MacVolCheck calibrate <pid|bundle-id 일부> [배율,배율,...]
// "원음 4초 → 탭 N배 4초"를 배율마다 반복한다. 어느 배율이 원음과 같은 크기인지 귀로 고른다.
@MainActor
func runCalibrateMode(match: String, factors: [Float]) {
    let matchedPID = pid_t(match)
    guard let target = (try? AudioProcess.all())?.first(where: { process in
        if let matchedPID { return process.pid == matchedPID }
        return process.bundleID?.localizedCaseInsensitiveContains(match) ?? false
    }) else {
        print("'\(match)'와 일치하는 오디오 프로세스를 찾지 못했습니다.")
        exit(1)
    }

    let engine = MixerEngine()
    engine.start()
    print("대상: pid \(target.pid)  \(target.bundleID ?? "-")")
    print("각 구간 4초입니다. '탭 N배' 구간이 '원음' 구간과 같은 크기로 들리는 N을 고르세요.\n")

    for factor in factors {
        print("  ── 원음 (탭 없음) 4초 ──")
        engine.apply(gains: [:])
        RunLoop.main.run(until: Date().addingTimeInterval(4))

        print("  ── 탭 \(factor)배 4초 ──")
        engine.apply(gains: [target.objectID: factor])
        RunLoop.main.run(until: Date().addingTimeInterval(4))
        print("     (피크 \(engine.peakSinceBuild))")
    }

    engine.apply(gains: [:])
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    engine.stop()
    print("\n끝. 원음과 같게 들린 배율을 알려주세요.")
}

let arguments = CommandLine.arguments
if arguments.count > 1, arguments[1] == "calibrate" {
    let match = arguments.count > 2 ? arguments[2] : ""
    let factors = (arguments.count > 3 ? arguments[3] : "8,16,24")
        .split(separator: ",").compactMap { Float($0) }
    runCalibrateMode(match: match, factors: factors)
    exit(0)
}

if arguments.count > 1, arguments[1] == "watch" {
    runWatchMode(seconds: arguments.count > 2 ? Double(arguments[2]) ?? 60 : 60)
    exit(0)
}

if arguments.count > 1, arguments[1] == "probe" {
    let match = arguments.count > 2 ? arguments[2] : ""
    let mode = TapProbe.Mode(rawValue: arguments.count > 3 ? arguments[3] : "mixdown") ?? .mixdown
    let seconds = arguments.count > 4 ? Double(arguments[4]) ?? 6 : 6
    runProbeMode(match: match, mode: mode, seconds: seconds)
    exit(0)
}

if arguments.count > 1, arguments[1] == "tap" {
    let match = arguments.count > 2 ? arguments[2] : ""
    let gain = arguments.count > 3 ? Float(arguments[3]) ?? 0.2 : 0.2
    let seconds = arguments.count > 4 ? Double(arguments[4]) ?? 8 : 8
    runTapMode(match: match, gain: gain, seconds: seconds, beep: arguments.count > 5 && arguments[5] == "beep")
}

var failures = 0

@MainActor
func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("  PASS  \(name)")
    } else {
        print("  FAIL  \(name)")
        failures += 1
    }
}

print("[1] AudioProcess 열거")
do {
    let processes = try AudioProcess.all()
    check("프로세스 목록이 비어 있지 않다", !processes.isEmpty)
    check("모든 pid가 유효하다", processes.allSatisfy { $0.pid > 0 })

    let output = processes.filter(\.isRunningOutput)
    print("      전체 \(processes.count)개 / 출력 중 \(output.count)개")
    if let defaultOutput = AudioDeviceInfo.defaultOutput() {
        print("      기본 출력 장치: \(AudioDeviceInfo.describe(defaultOutput))")
    }
    for process in output {
        print("      - pid \(process.pid)  \(process.bundleID ?? "(no bundle id)")")
        for deviceID in process.deviceIDs() {
            print("          장치: \(AudioDeviceInfo.describe(deviceID))")
        }
    }
} catch {
    print("  FAIL  AudioProcess.all() 실패: \(error)")
    failures += 1
}

print("[2] settingsKey 규칙")
do {
    let processes = try AudioProcess.all()
    check(
        "bundle id가 있으면 그대로 키가 된다",
        processes.allSatisfy { process in
            if let bundleID = process.bundleID { return process.settingsKey == bundleID }
            return process.settingsKey == "pid:\(process.pid)"
        }
    )
}

print("[3] AppVolumeSetting gain (체감 보정: 세제곱)")
check("볼륨 0.5 → gain 0.125", AppVolumeSetting(volume: 0.5, isMuted: false).gain == 0.125)
check("볼륨 1.0 → gain 1.0", AppVolumeSetting(volume: 1.0, isMuted: false).gain == 1.0)
check("음소거 → gain 0", AppVolumeSetting(volume: 0.5, isMuted: true).gain == 0)
check("1 초과는 클램프", AppVolumeSetting(volume: 2.0, isMuted: false).gain == 1.0)
check("0 미만은 클램프", AppVolumeSetting(volume: -1.0, isMuted: false).gain == 0.0)

print("[4] VolumeStore 저장/복원")
let suiteName = "macvol.check.\(UUID().uuidString)"
if let defaults = UserDefaults(suiteName: suiteName) {
    let store = VolumeStore(defaults: defaults)
    check("초기값은 기본값", store.setting(for: "com.example.app") == .default)

    store.setVolume(0.3, for: "com.example.app")
    store.setMuted(true, for: "com.example.app")
    check(
        "설정이 보관된다",
        store.setting(for: "com.example.app") == AppVolumeSetting(volume: 0.3, isMuted: true)
    )
    check("새 인스턴스에서 복원된다", VolumeStore(defaults: defaults).setting(for: "com.example.app").volume == 0.3)

    store.setVolume(0.1, for: "pid:999")
    check("pid 임시 키는 저장하지 않는다", VolumeStore(defaults: defaults).setting(for: "pid:999") == .default)

    defaults.removePersistentDomain(forName: suiteName)
} else {
    print("  FAIL  UserDefaults suite 생성 실패")
    failures += 1
}

print("")
if failures == 0 {
    print("모두 통과")
    exit(0)
} else {
    print("\(failures)개 실패")
    exit(1)
}
