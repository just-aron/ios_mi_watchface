# RedmiFaceUploader v2 (iOS BLE + MiCloud + Store + Liquid Glass)

레드미워치 6(HyperOS / Vela 계열)와 **BLE(`CoreBluetooth`)**로 직접 통신해 **MiCloud 자동 로그인**, **워치페이스 스토어 다운로드**, **커스텀 워치페이스(`.bin`/`.face`/`.rpk`) 전송**을 지원하는 독립형 SwiftUI iOS 앱입니다.

---

## 주요 기능

1. **iOS 26/27 순정 Liquid Glass UI**
   * `TabView` 4탭 플로팅 글래스 내비게이션 (`워치` / `스토어` / `계정` / `로그`)
   * `#if compiler(>=6.2)` + `if #available(iOS 26.0, *)`로 Apple 네이티브 `.glassEffect(.regular, in:)`, `.buttonStyle(.glass)`, `.buttonStyle(.glassProminent)` 적용
   * 하위 Xcode / iOS 16–18 환경에서도 컴파일·실행되도록 `.ultraThinMaterial` 기반 리퀴드 글래스 폴백 포함
2. **샤오미 계정(MiCloud) 자동 로그인 & AuthKey 조회**
   * 공식 `account.xiaomi.com` 웹 로그인 시트(2단계 인증/보안문자 기본 지원)
   * 로그인 세션을 **iOS Keychain**에 저장하고, 앱 실행 시 `passToken`으로 자동 갱신/로그인
   * 연동 기기 목록 조회 및 `AuthKey` 원클릭 적용 (수동 입력도 가능)
3. **워치페이스 스토어 다운로드 & 로컬 보관함**
   * 내장 스토어 웹뷰(`https://mi-facedown.pages.dev`) 및 주소 변경 지원
   * `mifacedown.local/?url=...` 다운로드 링크와 `.bin`/`.face`/`.rpk` 직접 다운로드를 자동 가로채어 보관함에 저장
   * 파일 앱에서 직접 가져오기 지원
4. **BLE 연결 & 커스텀 워치페이스 전송**
   * `FE95` 서비스 기기 스캔, 시스템 연결 기기 탐색, 전체 GATT 구조 확인
   * 16바이트 `AuthKey` 기반 Nonce/HKDF/HMAC 인증 및 Protobuf 청크 분할 전송
   * TX/RX 전체 로그 복사 기능

---

## 레드미워치 6 외부 앱 BLE 연결 허용 여부

* **연결 자체**: 레드미워치 6는 BLE를 지원하므로 외부 앱이 `CoreBluetooth`로 기기를 검색·연결하고 GATT 서비스를 읽는 것 자체는 가능합니다.
* **인증/명령 통신**: 다만 **아무 앱이나 자유롭게 명령을 보낼 수 있는 개방형은 아니며**, 공식 Mi Fitness 앱으로 페어링할 때 발급되는 **16바이트 `AuthKey` 암호화 세션**을 통과해야 합니다.
* **공식 앱과의 공존**: Mi Fitness가 백그라운드에서 BLE 세션을 점유하면 충돌할 수 있어, 전송 시에는 Mi Fitness를 잠시 종료하는 것이 안정적입니다.

---

## GitHub Actions로 `.ipa` 빌드 및 설치

1. 이 폴더(`redmi-watch-ble-uploader`)의 내용을 GitHub 저장소에 push합니다.
2. **Actions → Build iOS IPA** 실행 후 Artifacts에서 `RedmiFaceUploader.ipa`를 다운로드합니다.
3. **Feather / ESign / Sideloadly** 등으로 인증서 서명 후 아이폰에 설치합니다.
