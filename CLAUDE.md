# macvol — macOS per-app volume mixer

## 1. What

macOS에서 **실행 중인 각 앱의 출력 볼륨을 개별로 조절**하는 메뉴바 앱.
Windows의 "볼륨 믹서"를 macOS에 제공하는 것이 목표.

- 메뉴바 아이콘 클릭 → 현재 소리를 내고 있는 앱 목록 + 앱별 슬라이더(0~100%) + 음소거 토글
- 앱별 볼륨 설정은 재실행/앱 재시작 후에도 유지 (bundle identifier 기준)
- 전체 시스템 출력 볼륨과 기본 출력 장치 전환도 같은 패널에서 처리

비목표 (지금은 하지 않음):
- 입력(마이크) 장치 믹싱, EQ/이펙트, 앱별 출력 장치 라우팅(=앱마다 다른 스피커로 보내기)
- App Store 배포 (sandbox 제약이 커서 초기에는 직접 서명 + 로컬 배포만)

## 2. Why (기술 선택의 이유)

macOS에는 앱별 볼륨 API가 공개되어 있지 않다. 따라서 **오디오를 가로채서 직접 믹싱**해야 한다.
선택지는 세 가지이고, 이 프로젝트는 (A)를 기본으로 한다.

| 방식 | 내용 | 채택 |
|---|---|---|
| **(A) CoreAudio Process Tap** | macOS 14.4+ 공개 API. 프로세스 단위로 오디오를 탭하고, 원본 경로는 음소거한 뒤 gain을 적용해 직접 출력 | **채택** |
| (B) 가상 오디오 드라이버 (BlackHole/BackgroundMusic 류 AudioServerPlugIn) | 모든 macOS 버전 지원하지만 커널/시스템 확장 수준 설치 필요, 서명·배포 부담 큼 | 보류 |
| (C) 사설 API / 해킹 | 깨지기 쉽고 OS 업데이트마다 고장 | 사용 금지 |

(A)의 핵심 흐름:
1. `CATapDescription`으로 대상 프로세스(들)의 탭 생성 → `AudioHardwareCreateProcessTap`
2. 탭의 mute behavior를 "탭될 때 원본 음소거"로 설정해 **원음이 두 번 들리지 않게** 함
3. 탭 + 실제 출력 장치를 묶은 **aggregate device**를 만들고 IOProc 등록
4. IOProc에서 탭 버퍼에 앱별 gain을 곱해 출력 장치 버퍼에 믹스

전제: 이 머신은 macOS 15.7.4 → Process Tap API 사용 가능. 최소 지원 버전은 **macOS 14.4**.

## 3. How (구조와 규칙)

### 3.1 빌드 환경 — 중요
이 머신에는 **full Xcode가 없다** (`/Library/Developer/CommandLineTools`만 존재, Swift 6.2.3).
따라서:
- **Swift Package Manager로 빌드한다.** `.xcodeproj`를 만들지 말 것.
- `.app` 번들은 `scripts/bundle.sh`에서 디렉터리 구조 + `Info.plist` + `codesign --sign -`(ad-hoc)으로 직접 조립한다.
- 빌드: `swift build`  /  실행 가능한 앱: `./scripts/bundle.sh && open ./build/macvol.app`
- **`swift test`는 쓸 수 없다.** CLT에는 XCTest/Testing 프레임워크가 없어 테스트 타깃 자체가 컴파일되지 않는다.
  대신 자체 검증 CLI를 쓴다. Core 로직을 바꿨으면 여기에 검증을 추가한다.
  - `swift run MacVolCheck` — Core 계층 검증 + 현재 오디오 프로세스 덤프
  - `swift run MacVolCheck probe <pid|bundle-id 일부> [mixdown|device] [초]` — **원음을 건드리지 않는 진단.**
    unmuted 탭으로 "이 프로세스의 탭에 오디오가 오는가"와 탭 포맷만 잰다. 통화 중에도 안전하다.
  - `swift run MacVolCheck watch [초]` — 소리 내는 프로세스가 바뀔 때마다 기록.
  - `swift run MacVolCheck calibrate <대상> [배율,배율,...]` — "원음 4초 → 탭 N배 4초"를 반복해
    보정 배율을 귀로 고른다. 소스 음량이 일정하지 않으면 판단이 어려우니 주의.
  - `swift run MacVolCheck tap <pid|bundle-id 일부> [gain] [초] [beep]` — 실제로 탭을 걸고
    (`beep`를 붙이면 믹스 출력에 440Hz를 섞는다. "우리 출력이 귀에 닿는가"를 가르는 데 쓴다.)
    IOProc이 프레임을 믹스하는지, 피크가 `원음 진폭 × gain`과 맞는지 확인한다.
    (검증 예: 진폭 0.05 톤 × gain 0.2 → 피크 0.0100)

### 3.2 디렉터리 구조
```
Package.swift
Sources/
  MacVolCore/                  # CoreAudio 계층 (AppKit/SwiftUI 의존 없음)
    CoreAudioObject.swift      # AudioObject property 읽기 래퍼 + OSStatus 에러
    AudioProcess.swift         # 오디오 프로세스 모델 + 열거
    AudioProcessController.swift # 프로세스 목록/재생 상태 리스너
    VolumeStore.swift          # bundle id → 볼륨/음소거 영속화
    ProcessTap.swift           # 탭 생성/해제 (mutedWhenTapped)
    MixerEngine.swift          # aggregate device + IOProc + gain 적용 + 워치독
  MacVolApp/                   # SwiftUI MenuBarExtra UI, MacVolCore만 호출
    MacVolMenuBarApp.swift / MixerModel.swift / MixerPanelView.swift
  MacVolCheck/                 # 자체 검증 CLI (swift test 대체)
scripts/bundle.sh
Resources/Info.plist, macvol.entitlements
build/macvol.app                # 번들 산출물 (git 추적 대상 아님)
```
**규칙: UI 코드에서 CoreAudio를 직접 호출하지 않는다.** 모든 CoreAudio 호출은 `MacVolCore`에 둔다.

### 3.3 CoreAudio 작업 규칙 (지키지 않으면 오디오가 끊기거나 시스템 소리가 죽는다)
- **IOProc(실시간 스레드) 안에서 금지**: 메모리 할당, 락, Swift 런타임이 무거운 작업(문자열/Array 증가/print), Objective-C 메시지, 로깅, `DispatchQueue` 호출.
  - gain 값은 미리 할당된 버퍼/atomic으로 전달한다.
- `AudioObjectID`, `AudioDeviceIOProcID`, 탭, aggregate device는 **반드시 생성과 해제를 쌍으로** 관리한다. 앱 종료·크래시 경로에서도 해제되도록 할 것.
- **사용자의 기본 출력 장치 설정을 바꾼 채로 끝내지 않는다.** 바꿨다면 종료 시 원복. 이 앱 때문에 사용자가 소리를 잃는 상황이 최악의 실패다.
- 장치 변경(이어폰 연결/해제 등)은 property listener로 감지해 엔진을 재구성한다. 하드코딩된 장치 ID 금지.
- CoreAudio 호출은 전부 `OSStatus`를 확인한다. 무시하지 말 것.

### 3.4 권한 / 서명
- 관측된 사실: 이 머신(macOS 15.7.4)에서는 **SPM이 ad-hoc 서명한 CLI에서도 탭 생성이 성공**했고
  TCC 프롬프트가 뜨지 않았다. 다른 머신/계정에서도 그런지는 **확인되지 않았다.**
  (터미널에 이미 권한이 있었을 가능성 등 원인 미확인 — 배포 전에 깨끗한 환경에서 재확인할 것.)
- `Info.plist`에는 `NSAudioCaptureUsageDescription` / `NSMicrophoneUsageDescription`을 넣어 뒀지만
  **어느 키가 실제로 요구되는지는 미검증이다.** 추측으로 단정하지 말 것.
- 권한이 거부된 경우 UI에서 명확히 안내하고, 조용히 실패하지 않는다.

### 3.5 Swift 스타일
- Swift 6 동시성(strict concurrency) 기준으로 작성. CoreAudio 콜백 래핑 시 `@unchecked Sendable`을 쓸 때는 **왜 안전한지 주석으로 남긴다.**
- 타입/함수 이름은 CoreAudio 용어를 그대로 따른다 (`tap`, `aggregateDevice`, `ioProc`, `gain`).
- 불필요한 추상화 레이어를 만들지 않는다. 지금은 레이어 2개(Core/App)면 충분하다.

## 4. 작업 시 지켜야 할 것

- **변경 전에 기존 코드 구조를 먼저 읽는다.** 수정 범위는 최소화하고, 요청하지 않은 리팩터링은 하지 않는다.
- 오디오 경로를 건드린 변경 뒤에는 **반드시 수동 테스트**한다 (아래 체크리스트).
- 동작하지 않는 것을 "된다"고 보고하지 않는다. 실패하면 실패했다고 적는다.
- API 동작이 불확실하면 추측하지 말고 불확실하다고 명시하거나 문서를 확인한다.

### 수동 테스트 체크리스트 (오디오 변경 시)
1. 두 앱(예: Music + 브라우저)에서 동시에 소리 재생
2. 한쪽 슬라이더만 내렸을 때 **그 앱만** 작아지는가
3. 0%에서 완전 무음인가 / 100%에서 왜곡·클리핑이 없는가
4. 앱 종료 후 시스템 소리가 **정상으로 돌아오는가** (가장 중요)
5. 재생 중 이어폰 연결/해제 → 끊김 후 정상 복구되는가
6. 소리 내는 앱을 새로 켰을 때 목록에 나타나고 저장된 볼륨이 적용되는가

## 5. 알려진 문제 / 결정해야 할 것

- **탭 신호 레벨 문제 (중요).** 어떤 앱은 프로세스가 내보내는 디지털 신호가 **실제로 들리던 음량보다 훨씬 작다.**
  원음을 음소거하고 같은 레벨로 복사본을 내보내면 거의 들리지 않는다.
  - FaceTime 통화에서 실측 확인 (2026-11-20): 믹스 출력에 비프를 주입하는 테스트로
    **출력 경로는 정상**이고 **잡아온 내용의 레벨이 낮다**는 것을 분리해냈다.
    8배를 곱하니 들렸고, 8/16/24배 A/B에서는 모두 원음보다 작게 들렸다. **정확한 배율은 미확정.**
  - 유력한 설명(미검증): macOS가 통화 음량과 미디어 음량을 따로 관리한다. 우리 복사본은 미디어
    스트림이라 미디어 볼륨(측정 당시 0.375)으로 재생된다. **검증 전까지 단정하지 말 것.**
  - 대응: `AppVolumeSetting.calibration` (앱별 보정 배율, UI에서 ×1~×32 선택).
    기본값은 `MixerModel.defaultCalibration`. 증폭을 허용하므로 render 끝에서 [-1,1]로 클리핑한다.
- **슬라이더는 세제곱 커브다** (`AppVolumeSetting.gain`). 진폭에 선형으로 걸면 "90%까지 거의 안 줄다가
  아래에서 뚝 떨어지는" 느낌이 된다. 바꾸지 말 것.
- **FaceTime 통화(`com.apple.avconferenced`) — 과거 무음 사고 기록.**
  - 무음의 원인은 위의 "탭 신호 레벨 문제"였다. 초기에 `0.99`/`0.3`에서 "들린다"는 보고가 있었으나
    이후 같은 조건에서 재현되지 않았다 (음소거가 아직 걸리지 않은 상태를 들었을 가능성 — 미확인).
  - 통화 오디오는 디지털 레벨이 낮다 (말할 때 피크 0.02~0.10).
  - 데몬은 기본적으로 목록에서 제외하되(`activationPolicy == .prohibited`),
    `MixerModel.allowedDaemons` 허용 목록에 있는 것만 보여준다. 현재 avconferenced 하나.
- **워치독**: 탭 후 3초간 피크가 0인데 프로세스가 계속 출력 중이라고 보고하면 탭을 해제하고 사용자에게 알린다.
  **"무음으로 묶인 채 방치"가 이 앱의 최악의 실패**라서 둔 안전장치다. 지우지 말 것.
- 프로세스 → 소유 앱 묶기는 부모 pid를 타고 올라가며 `NSRunningApplication`을 찾는 방식이다
  (`MixerModel.ownerApp`). Chrome 헬퍼 → Google Chrome 으로 묶이는 것까지 확인했다.
  부작용: 번들이 없는 CLI 프로세스(`afplay` 등)는 목록에 뜨지 않는다.
- Process Tap에 필요한 TCC 키/entitlement 조합 미검증 (3.4 참고). Info.plist에 후보 키를 넣어 뒀을 뿐이다.
- **가청 검증은 자동화하지 못했다.** 글로벌 탭(`stereoGlobalTapButExcludeProcesses: []`)으로 시스템 믹스
  피크를 재보려 했으나, 진폭 0.05 톤 재생 중에도 0.003 수준만 읽혀 계측기를 신뢰할 수 없었다(도구는 제거함).
  대신 `tap ... beep`(믹스 출력에 440Hz 주입)으로 "우리 출력이 귀에 닿는가"는 가를 수 있다.
  "두 번 들리는지 / 종료 후 복구되는지"는 여전히 **4절 체크리스트대로 귀로 확인해야 한다.**
  - 2026-11-20 가청 확인됨: afplay(진폭 0.3 톤)를 gain 0.1로 탭 → "작은 톤으로 줄었다".
    통화 중에도 동작했다. 즉 믹스 경로·음소거·gain 모두 정상.
- 재구성(탭 집합 변경)은 200ms 디바운스 후 전체 teardown→rebuild다. 탭이 끊겼다 붙으므로
  슬라이더를 1.0에서 내리는 순간 짧은 끊김이 있을 수 있다. 거슬리면 개선 대상.

## 6. 현재 상태

- 2026-11-19: 믹싱 경로까지 동작. 탭 생성 → private aggregate device → IOProc에서 gain 적용까지
  `MacVolCheck tap`으로 계측 검증 완료 (gain 수치가 정확히 반영됨).
- 2026-11-20: 앱 단위 묶기(Chrome 헬퍼 → Google Chrome) + 데몬 제외 + 무음 워치독 추가.
  이후 실측으로 FaceTime 탭이 정상 동작함을 확인하고, 허용 목록 방식으로 다시 노출.
  이후 FaceTime 무음의 원인이 탭 신호 레벨임을 규명하고, 보정 배율 + 세제곱 커브 도입.
  남은 것: 보정 배율 확정(통화/미디어 음량 분리 가설 검증), 워치독 실동작 검증, 재구성 시 끊김 개선.
