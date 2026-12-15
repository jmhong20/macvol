# macvol

macOS에서 **실행 중인 앱마다 출력 볼륨을 따로** 조절하는 메뉴바 앱.
Windows의 "볼륨 믹서"를 macOS에 옮긴 것.

메뉴바 아이콘을 누르면 지금 소리를 내고 있는 앱 목록이 뜨고, 앱마다 슬라이더(0~100%)와
음소거 토글이 붙는다. 설정은 bundle identifier 기준으로 저장되어 앱·시스템을 재시작해도 유지된다.

## 왜 필요한가

macOS에는 **앱별 볼륨 API가 공개되어 있지 않다.** 시스템 볼륨 하나로 전부를 같이 올리고 내릴 뿐이다.
그래서 오디오를 가로채 직접 믹싱하는 수밖에 없고, 선택지는 셋이었다.

| 방식 | 내용 | 채택 |
|---|---|---|
| **CoreAudio Process Tap** | macOS 14.4+ 공개 API. 프로세스 단위로 오디오를 탭하고 원본 경로는 음소거한 뒤 gain을 곱해 직접 출력 | **채택** |
| 가상 오디오 드라이버 (BlackHole 류) | 모든 macOS 버전을 지원하지만 시스템 확장 수준의 설치와 서명·배포 부담이 크다 | 보류 |
| 사설 API | OS 업데이트마다 고장난다 | 사용 안 함 |

동작 흐름은 네 단계다. 대상 프로세스의 탭을 만들고 → 탭될 때 원본을 음소거해 같은 소리가 두 번
들리지 않게 하고 → 탭과 실제 출력 장치를 묶은 aggregate device에 IOProc을 걸고 → IOProc에서
탭 버퍼에 앱별 gain을 곱해 출력에 섞는다.

**최소 지원: macOS 14.4** (Process Tap API 도입 버전).

## 빌드

이 머신에는 full Xcode가 없다 (Command Line Tools만). SwiftPM으로 빌드하고 `.app` 번들은
스크립트가 직접 조립한다.

```bash
swift build
./scripts/bundle.sh && open ./build/macvol.app
```

## 검증

CLT 환경에는 XCTest가 없어 `swift test`를 쓸 수 없다. 대신 자체 검증 CLI를 둔다.

```bash
swift run MacVolCheck                      # Core 계층 검증 + 오디오 프로세스 덤프
swift run MacVolCheck probe <pid|bundle-id> # 원음을 건드리지 않는 진단. 통화 중에도 안전
swift run MacVolCheck watch [초]            # 소리 내는 프로세스 변화 기록
swift run MacVolCheck tap <대상> [gain] [초] [beep]  # 실제 탭 + gain 계측
swift run MacVolCheck calibrate <대상> [배율,...]    # 보정 배율을 귀로 고른다
```

가청 여부는 **자동화하지 못했다.** 시스템 믹스 피크를 재려는 시도는 계측값을 신뢰할 수 없어
접었다. "두 번 들리는지 / 종료 후 소리가 돌아오는지"는 여전히 귀로 확인해야 한다.

## 현재 상태

믹싱 경로는 동작한다 (2026-11-19 계측 검증, gain 수치가 출력 피크에 정확히 반영됨).
앱 단위 묶기(Chrome 헬퍼 → Google Chrome), 데몬 제외, 무음 워치독까지 올라가 있다.

**미해결:** 어떤 앱은 프로세스가 내보내는 디지털 신호가 실제로 들리던 음량보다 훨씬 작다.
FaceTime에서 8배를 곱해야 들렸고 정확한 보정 배율은 아직 확정하지 못했다. macOS가 통화 음량과
미디어 음량을 따로 관리한다는 설명이 유력하지만 **검증되지 않았다.** 당장은 앱별 보정 배율
(×1~×32)을 UI에서 고르게 해 두었다.

Process Tap에 실제로 필요한 TCC 키·entitlement 조합도 미검증이다. 이 머신에서는 ad-hoc 서명으로
탭 생성이 성공했고 권한 프롬프트가 뜨지 않았는데, 원인을 특정하지 못했다.

구조·규칙·작업 시 지킬 것은 [`CLAUDE.md`](CLAUDE.md)에 있다.
