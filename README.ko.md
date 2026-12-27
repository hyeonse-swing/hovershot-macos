# HoverShot

`HoverShot`은 macOS에서 사용하는 메뉴바 유틸리티입니다.

화면 일부나 윈도우를 캡처하고, 결과를 플로팅 상태로 띄워두거나, 간단한 화면 녹화와 정리 작업까지 할 수 있습니다.

[English README](README.md)

## 현재 상태

현재 macOS에서 바로 사용 가능한 수준입니다.

## 이번 소스 빌드에서 쓸 수 있는 기능

- **Find Sensitive Text…**가 이 Mac에서 이메일·전화번호·카드번호로 보이는 영역을 찾습니다. 미리보기를 확인한 후 가림을 적용합니다. 인식이 누락될 수 있습니다. 가림을 적용하면 검색용 OCR 텍스트가 삭제됩니다. 저장된 원본까지 교체하려면 더보기 메뉴의 `Replace Original with Redacted Image…`를 선택합니다.
- 두 샷을 선택해 **Compare Shots…**를 누르면 나란히 볼 수 있습니다. 픽셀 크기가 같으면 차이도 볼 수 있습니다.
- **Storage…**에서 이미지 용량과 정리 대상을 확인합니다. 자동 정리는 기본으로 꺼져 있습니다. 제외 기준과 복원 방법은 [사용 안내](docs/user-guide.ko.md)에 있습니다.
- GIF를 저장할 때 최대 크기와 목표 FPS를 지정하고 예상 용량을 확인합니다. 트림은 선택한 MOV·MP4 형식으로 인코딩에 성공한 뒤 저장합니다.
- 창 이동을 모아 저장합니다. 원본 PNG가 사라진 샷은 **Show Original**에서 원본을 다시 연결할 수 있습니다.

## 0.2.0 사용성 개선

- 검색 결과 수와 필터 초기화, 빈 목록 안내
- 작은 창에서도 스크롤 가능한 상세 화면과 샷 작업 버튼 재배치
- 다른 항목을 선택하거나 검색해도 미저장 제목·노트·태그 유지
- 창 닫기와 앱 종료 시 저장 확인, 주석 저장 실패 시 변경 내용 유지
- 설정 창에서만 단축키 입력을 받고 저장·중복 배정 결과 안내

## 주요 기능

- 영역 캡처
- 윈도우 캡처
- 타이머 캡처
- 플로팅 샷
  - 투명도 조절
  - 표시 범위 전환
  - 클릭 스루
  - 리사이즈
  - 화면 맞춤
  - 기본 크기로 복원
- Shots Browser
  - OCR
  - 메타데이터 편집
  - 다중 선택 삭제
  - 복사 / 내보내기 / Finder 열기
- 주석 도구
  - 하이라이트
  - 가림
  - 화살표
  - 단계 번호
  - 텍스트
- 영역 / 윈도우 녹화
- Recordings Browser
  - 미리보기
  - 트림
  - GIF 내보내기
- `Settings...`에서 전역 단축키 설정

## 빠른 시작

개발 중 바로 실행:

```bash
swift run HoverShotMac
```

앱 번들 빌드:

```bash
./scripts/build-app-bundle.sh debug
open dist/HoverShot.app
```

배포용 패키지 생성:

```bash
./scripts/package-team-build.sh
```

생성 결과:
- `dist/HoverShot.app`
- `dist/HoverShot-macOS.zip`
- `dist/HoverShot-macOS.sha256`
- `dist/HoverShot User Guide.md`
- `dist/HoverShot User Guide (KO).md`

## 배포 방식

권장 흐름은 다음과 같습니다.
1. 소스 코드는 GitHub에 둡니다.
2. `./scripts/package-team-build.sh`로 검증된 앱 패키지를 만듭니다.
3. `dist/HoverShot-macOS.zip`을 GitHub Release에 올립니다.
4. 사용자는 소스 대신 패키지된 앱을 사용하게 합니다.

이 방식이면:
- 코드와 이슈 관리는 GitHub에서 하고
- 실제 테스트된 바이너리는 zip으로 배포하고
- 사용 가이드는 패키지 안에 함께 넣을 수 있습니다.

## 문서

- 영어 사용자 가이드: [docs/user-guide.md](docs/user-guide.md)
- 한국어 사용자 가이드: [docs/user-guide.ko.md](docs/user-guide.ko.md)
- 영어 라이선스 메모: [docs/licensing.md](docs/licensing.md)
- 한국어 라이선스 메모: [docs/licensing.ko.md](docs/licensing.ko.md)

## 참고

- 현재 빌드는 로컬 서명 기준으로 테스트/개발 용도에 맞춰져 있습니다.
- 기본 빌드는 임시 서명을 사용합니다. 공증해서 배포하려면 `HOVERSHOT_CODESIGN_IDENTITY`에 개인 Developer ID Application 인증서를 명시하세요. [Apple 공증 안내](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
- 이 저장소의 소스 코드는 MIT License로 공개합니다.
