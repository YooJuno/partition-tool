# 파티션 도구

Windows에서 C: 드라이브를 확장하거나 축소하고 Windows 복구 파티션을 옮기는 도구입니다.

**[Windows용 EXE 다운로드](https://github.com/YooJuno/partition-tool/releases/latest/download/PartitionTool.exe)** · [PowerShell ZIP](https://github.com/YooJuno/partition-tool/releases/latest/download/partition-tool-windows.zip) · [릴리스 및 SHA-256](https://github.com/YooJuno/partition-tool/releases/latest)

## 실행 방법

1. `PartitionTool.exe`를 내려받아 실행하고 Windows 관리자 승인 창에서 승인합니다.
2. **작업** 목록에서 원하는 기능을 선택합니다.
3. 현재 용량과 작업 후 용량을 확인한 뒤 실행 버튼을 누릅니다. 확인 창에서 승인하면 작업이 시작됩니다.

EXE는 코드 서명이 없습니다. Windows 실행 정책에서 EXE가 허용되지 않는 경우, PowerShell ZIP을 내려받아 **모두 압축 풀기**를 선택하고 `Run-PartitionTool.cmd`를 실행할 수 있습니다. 두 배포 파일은 같은 화면과 기능을 제공합니다.

## 작업별 화면

아래 화면은 예시 디스크와 용량으로 만든 미리보기입니다. 실제 용량과 선택 가능한 작업은 PC마다 다릅니다.

### C: 확장

C: 뒤에 사용할 수 있는 미할당 공간을 합칩니다. 지원하는 구성에서는 복구 파티션을 디스크 끝으로 먼저 옮겨 그 뒤의 공간까지 사용할 수 있습니다.

<img src="docs/screenshots/extend.png" alt="C: 확장 미리보기. 예시 용량이 240.0 GB에서 464.0 GB로 늘어납니다." width="620">

### C: 축소

**축소 후 용량**에 원하는 C: 크기를 입력합니다. 화면의 최소 용량은 현재 Windows가 허용하는 값입니다. 줄인 공간은 미할당 공간이 됩니다.

<img src="docs/screenshots/shrink.png" alt="C: 축소 미리보기. 예시 용량이 464.0 GB에서 380.0 GB로 줄어듭니다." width="620">

### 복구 파티션 이동

같은 디스크의 끝에 공간이 있으면 활성 Windows 복구 파티션을 그곳으로 옮깁니다. 복구 파일을 백업하고 이미지 해시를 비교한 뒤, 새 위치에 Windows 복구 환경이 등록된 것을 확인합니다.

<img src="docs/screenshots/move.png" alt="복구 파티션 이동 미리보기. 작업 후 C: 용량은 240.0 GB로 표시됩니다." width="620">

## 지원 범위

- Windows PowerShell 5.1과 GPT 디스크의 NTFS 시스템 드라이브 C:가 필요합니다. 화면은 Windows 기본 WinForms로 표시됩니다. Windows 11에서 미리보기를 확인했습니다.
- BitLocker 또는 장치 암호화가 적용된 C:는 상태 확인만 지원합니다.
- 복구 파티션 이동은 활성 Windows 복구 파티션이 C: 뒤에 있고 같은 디스크 끝에 새 파티션을 만들 수 있는 구성에서 지원합니다.

파티션을 변경하기 전에 중요한 파일을 백업하고, 미리보기의 대상과 용량을 확인하세요.

## 다운로드 확인

파일을 받은 폴더에서 PowerShell을 열고 아래 명령을 실행합니다. 결과를 같은 릴리스의 `SHA256SUMS.txt`와 비교합니다.

```powershell
Get-FileHash -Algorithm SHA256 -LiteralPath .\PartitionTool.exe
Get-FileHash -Algorithm SHA256 -LiteralPath .\partition-tool-windows.zip
```

다운로드 표시 때문에 ZIP 안의 스크립트가 차단되면 릴리스 출처와 해시를 확인하세요. 신뢰할 수 있는 파일임을 확인한 뒤 ZIP 파일을 우클릭하고 **속성 → 차단 해제**가 표시되면 적용한 후 다시 압축을 풉니다. [PowerShell 실행 정책 안내](https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)

## EXE 빌드

저장소 루트에서 `powershell.exe -NoProfile -File .\launcher\Build-Exe.ps1`을 실행하면 현재 폴더에 `PartitionTool.exe`가 생성됩니다.
