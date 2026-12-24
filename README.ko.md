# Herdway

**파일을 수정한 세션을 찾고, 남은 할당량을 확인하고, 다른 에이전트에서 작업을 이어가세요.**

Herdway는 **Claude Code, Codex, Antigravity, Cursor, OpenCode 및 Copilot CLI**를 위한 네이티브 macOS 앱입니다. 각 도구가 Mac에 이미 보관 중인 로컬 기록을 직접 읽어오므로, Herdway 계정을 만들지 않고도 여러 프로젝트에 걸쳐 검색하고, 마무리되지 않은 변경 사항을 검토하며, 설정 문제를 진단할 수 있습니다.

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![최신 릴리스](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![MIT 라이선스](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 이상](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · 한국어 · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

[다운로드](#다운로드) · [Mac에서 빌드하기](#mac에서-빌드하기) · [인계 흐름 살펴보기](#인계-흐름-살펴보기) · [앱 둘러보기](#앱-둘러보기) · [개인정보 보호 및 권한](#개인정보-보호-및-권한) · [명령줄 도구](#명령줄-도구)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="최근 코딩 세션, 남은 할당량 및 설정 문제를 보여주는 Herdway 개요 화면" width="100%">
</picture>

*합성 데이터로 구성한 개요 화면입니다. 이 예시에서는 Claude Code의 한 구간 할당량이 12% 남은 반면, Codex는 주간 할당량이 59% 남아 있습니다.*

## 인계 흐름 살펴보기

Claude Code가 수정 작업 도중 사용 한도에 도달했다고 가정해 보세요. 다음 담당자나 에이전트는 어떤 파일이 바뀌었고 어떤 테스트가 아직 남아 있는지 파악해야 합니다.

1. **Sessions(세션)**을 열고 **Ended on a limit(한도 도달로 종료)**을 선택합니다. 해당 대화를 골라 마지막 응답, 기록된 편집 내역 및 현재 Git 상태를 확인합니다.
2. **Projects → Memory & notes(프로젝트 → 메모리 및 노트)**에서 해당 폴더의 **What the next agent gets…(다음 에이전트가 받을 내용…)**를 확인합니다. 필요하면 작업 노트를 활성화하고 이어받을 에이전트를 연결합니다.
3. 종료된 세션에서 **Continue in Codex(Codex에서 계속)**를 선택합니다. 제안된 프롬프트를 검토하고 남아 있는 점검 항목을 추가한 뒤, **Copy(복사)** 또는 **Open in Terminal(터미널에서 열기)**을 선택합니다.
4. 터미널에서 열기를 선택하면 같은 폴더에서 새 세션이 시작됩니다. 코드를 편집하기 전에 작업 노트 내용을 현재 워킹 트리와 대조해 검증하도록 에이전트에게 요청하세요.

계속하기 기능은 Claude Code, Codex 또는 Antigravity 클라이언트가 설치된 지원 세션에서 사용할 수 있습니다. 원래 대화를 그대로 이어가고 싶다면 지원되는 세션에서 **Resume in Terminal(터미널에서 재개)**을 사용하세요.

## 다운로드

[GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest)에서 유니버설 macOS 디스크 이미지(**Apple Silicon 및 Intel**, **macOS 14.5 이상**)를 바로 다운로드할 수 있습니다.

1. [최신 릴리스](https://github.com/Kilbex/Herdway/releases/latest)에서 **`Herdway-2.3.1.dmg`**와 **`SHA256SUMS.txt`**를 다운로드하고 필요 시 체크섬을 확인합니다.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. DMG를 열고 **Herdway**를 **Applications** 폴더로 드래그합니다.
3. 디스크 이미지를 추출한 뒤 **Applications**에서 **Herdway**를 실행합니다.

**처음 실행 시(ad-hoc 서명, Apple 미공증):** SHA-256 체크섬은 다운로드한 파일의 무결성을 확인할 뿐 Apple 공증을 대신하지 않습니다. 처음 열 때 macOS가 실행을 차단하면 **완료(Done)**를 누른 뒤 **시스템 설정 → 개인정보 보호 및 보안(System Settings → Privacy & Security)**으로 이동해 **보안(Security)** 항목에서 **확인 없이 열기(Open Anyway)**를 클릭하세요(macOS 15 Sequoia부터는 `Control-click → 열기`로 Gatekeeper를 우회할 수 없습니다). 또는 설치 후 터미널에서 격리 속성을 제거할 수 있습니다.

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

ad-hoc 서명은 빌드마다 달라지므로 업데이트 후 macOS가 데스크탑, 문서 및 다운로드 폴더 접근 권한을 다시 물을 수 있습니다. 권한을 유지하려면 아래 안내에 따라 로컬에서 직접 빌드하고 서명하세요. GitHub Release 빌드에는 내장 업데이트 피드가 없으므로 새 버전 알림은 **Watch → Custom → Releases**를 이용하세요.

## Mac에서 빌드하기

Herdway는 **macOS 14.5 이상**에서 실행됩니다. 소스에서 빌드하려면 **Xcode 27.1**, Git, 그리고 `python3`로 실행 가능한 Python 3.11 이상이 필요합니다. Xcode 프로젝트는 저장소에 포함되어 있습니다.

Xcode 26.6에서 arm64 Release 타깃을 빌드할 때 Swift 컴파일러가 충돌하면 Xcode 27.1로 전환하세요. 터미널이 사용 중인 버전은 `xcodebuild -version`으로 확인할 수 있습니다.

소스를 보관할 디렉터리에서 네 개의 저장소를 **나란히 클론**하세요. Xcode는 나머지 세 라이브러리를 상대 경로로 참조합니다.

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

이 명령은 체크아웃 내부에 ad-hoc 서명된 앱을 생성합니다. `/Applications`에 아무것도 설치하지 않고 바로 시험해 볼 수 있습니다. 첫 스캔을 시작하기 전에 환영 화면에서 로컬 접근 범위를 안내합니다.

<details>
<summary>직접 빌드한 앱 설치, 서명 또는 패키징하기</summary>

- `tools/install.sh --restart`를 실행하면 빌드 후 `/Applications`에 설치하고 Herdway를 다시 엽니다. 기존 복사본이 있더라도 덮어쓸 수 있습니다.
- `tools/signing.sh`로 사용 가능한 서명 인증서를 확인하세요. 로컬 개발 인증서가 있다면 `tools/signing.sh pin`으로 선택 사항을 Git 무시 파일인 `Config/Signing.local.xcconfig`에 기록할 수 있습니다. 일관된 서명 ID를 사용하면 다시 빌드해도 macOS가 폴더 권한을 유지하는 데 도움이 됩니다.
- `python3 -B tools/memory_release.py check`를 실행해 MemoPier가 [고정된 입력 버전](Config/MemoPier.lock.json)과 일치하는지 확인하세요. 차이가 있다면 패키징 전에 기록된 MemoPier 리비전을 체크아웃해야 합니다.
- `tools/make_dmg.sh`는 `dist/` 아래에 디스크 이미지를 생성합니다. 로컬 ad-hoc 빌드에는 Apple 공증(notarization)이 포함되지 않습니다.

</details>

## 앱 둘러보기

**⌘K**를 눌러 세션, 프로젝트, 스킬 또는 명령으로 바로 이동하세요. **⌘?**를 누르면 앱 내 가이드가 열립니다.

| 화면 | 단축키 | 처음 확인하면 유용한 항목 |
| --- | --- | --- |
| Overview(개요) | `⌘1` | **Quotas(할당량)**에서 초기화 시각과 갱신 상태를 확인하거나, **Usage(사용량)**에서 일별 합계와 API 요율 기준 추정치를 살펴보세요. |
| Doctor(진단) | `⌘2` | 누락된 실행 파일, 느린 훅, 에이전트가 인식하지 못하는 스킬을 찾아냅니다. 적용하기 전에 제안된 변경 내용을 미리 검토할 수 있습니다. |
| Projects(프로젝트) | `⌘3` | 각 에이전트가 기록한 시작 컨텍스트를 지침, 스킬 및 MCP 도구 추정치와 나란히 비교합니다. |
| Sessions(세션) | `⌘4` | 입력하여 제목이나 프로젝트로 필터링하고, Return 키로 대화 본문을 검색하세요. **Edits uncommitted(커밋되지 않은 편집)** 필터로 미완료 작업을 다시 찾아볼 수 있습니다. |
| Live Runtime(실시간 런타임) | `⌘5` | 입력을 기다리는 실행 중인 에이전트나, 에이전트가 종료된 뒤에도 남아 있는 MCP 프로세스를 찾습니다. |
| Inventory(인벤토리) | `⌘6` | 스킬, 규칙, 훅, 플러그인 또는 MCP 서버가 어느 설정 파일에서 정의되었는지 추적합니다. |
| Agents(에이전트) | `⌘7` | 설치된 버전과 설정 값을 실제 세션에 기록된 값과 비교합니다. |

<details>
<summary>샘플 프로젝트의 Sessions 및 Doctor 화면 보기</summary>

**Sessions(세션)**는 여러 에이전트의 대화를 한곳에 모아 보여줍니다. 아래 필터를 사용해 한도 도달, 오류 및 아직 반영되지 않은 파일 변경을 구분할 수 있습니다.

![오류, 한도 도달 및 커밋되지 않은 편집 필터가 적용된 6개 에이전트 통합 세션 기록 화면](docs/assets/sessions-dark.png)

**Doctor(진단)**는 구체적인 설정 문제를 짚어줍니다. 이 예시에서는 누락된 서버 명령과 느린 훅이 모두 같은 프로젝트에 영향을 미치고 있습니다.

![스킬 예산 경고, 누락된 MCP 명령 및 훅 소요 시간을 표시하는 Doctor 화면](docs/assets/doctor-light.png)

</details>

지원 범위는 에이전트와 버전에 따라 다릅니다. 예를 들어 Cursor 데스크톱 기록은 대화 검색을 지원하지만 할당량 조회와 터미널 재개 명령은 지원하지 않습니다. Git은 파일의 현재 상태를 보고하므로 세션 종료 이후에 이뤄진 변경 사항이 포함될 수 있습니다. 부분적으로만 읽은 데이터는 별도로 표시되며, 추정치에는 `≈` 기호가 붙습니다.

## 개인정보 보호 및 권한

- **모든 데이터는 Mac 안에 머뭅니다.** Herdway는 인덱스, 작업 노트, 선택적 프로젝트 메모리 및 편집 백업을 모두 로컬에 저장하며 분석 텔레메트리를 수집하지 않습니다. 코딩 에이전트가 컨텍스트를 제공업체로 전송할 수 있으므로, 노트를 공유하기 전에 내용을 먼저 검토하세요.
- **안전한 파일 변경.** 지원되는 설정 편집은 적용 전에 diff를 보여주고, 로컬 백업을 저장하며, 그사이에 다른 변경이 있었는지 확인합니다. 지원되는 편집은 **⌘Z**로 되돌리거나 **Settings → Backups(설정 → 백업)**에서 저장된 버전을 검토할 수 있습니다. Git 점검은 원격 저장소에서 fetch를 수행하지 않습니다.
- **능동적 점검 안내.** MCP 테스트는 설정된 프로세스를 실행하거나 엔드포인트에 연결할 수 있습니다. 신뢰할 수 없는 프로젝트의 정의는 승인하기 전에 반드시 검토하세요. Antigravity 사용량 새로고침은 `agy`를 통해 제공업체에 연결할 수 있습니다. 자동 점검 설정은 **Settings → General → Scans(설정 → 일반 → 스캔)**에서 검토하세요.

자세한 내용은 [보안 및 로컬 접근 정책](SECURITY.md)을 참고하세요. 스크린샷이나 진단 보고서를 공유하기 전에는 **⇧⌘P**로 개인정보 보호 모드를 켜고 모든 내용을 직접 확인하세요.

## 명령줄 도구

각 패키지는 앱과 별개로 독립 실행할 수 있으며 오프라인 데모를 포함하고 있습니다.

| 프로젝트 | 설치 후 바로 써보기 | Swift 라이브러리 |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo`는 하나의 결정과 인계 내역이 세 에이전트 사이로 이어지는 과정을 보여줍니다. | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo`는 도구 개수, 시작 시간 및 추정 스키마 토큰 수를 비교합니다. | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact`는 터미널용 한 줄 할당량 표시를 미리 보여줍니다. | `QuotaPierKit` |

## Vigla 통합 계획

Herdway는 향후 업데이트에서 기능이 강화된 [Vigla](https://github.com/Kilbex/Vigla)를 통합할 예정입니다. Vigla는 여러 코딩 에이전트를 각각 독립된 Git 작업 트리에서 병렬로 실행하고 병합 전에 변경 사항을 검토합니다.

## 현지화

Herdway는 **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`), Deutsch (`de`)**를 지원합니다. 기본적으로 Herdway는 macOS 언어 설정(또는 `HERDWAY_LANG`)을 따릅니다. **Settings → General → Workspace → Language(설정 → 일반 → 작업 공간 → 언어)**에서 언제든 언어를 전환할 수 있으며, 이 설정은 `MCPTareKit`, `QuotaPierKit`, `MemoPierKit`의 표시 레이블도 함께 동기화합니다. 번역은 표준 Apple String Catalog인 [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings)와 [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings)에 관리되며, `python3 tools/sync-l10n.py --check`로 검증할 수 있습니다.

## 기여하기

먼저 [빌드 및 테스트 가이드](CONTRIBUTING.md)를 읽어주세요. 핵심적인 기여를 하려면 누락된 에이전트 기록이나 설정 경계 사례를 합성 파일로 재현해 제출하는 것이 좋습니다. 실제 에이전트나 실시간 MCP 점검 없이 픽스처 테스트 스위트를 실행하려면 아래 명령을 사용하세요.

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[변경 내역](CHANGELOG.md) · [이슈 제보](https://github.com/Kilbex/Herdway/issues) · [보안](SECURITY.md) · [MIT 라이선스](LICENSE) · [서드파티 고지](NOTICE)
