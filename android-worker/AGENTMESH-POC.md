# `google/agentmesh` v0.4.0 격리 PoC 결과 보고서

> **검증일**: 2026-12-28  
> **대상**: `https://github.com/google/agentmesh` (`v0.4.0`, 2026-12-11 릴리스)  
> **목적**: Tailscale 대안으로 갤럭시 S23 Ultra(Termux) ↔ MacBook ↔ Oracle Cloud(1GB RAM)를 안전하게 묶을 수 있는지 격리 환경(`/tmp/agentmesh-poc`)에서 실제 바이너리·옵션·Android APK 구조를 확인.

---

## 1. 실제 다운로드 및 확인된 사실 (근거)

`/tmp/agentmesh-poc`에서 `gh release download v0.4.0 -R google/agentmesh`로 공식 Linux 릴리스 아카이브를 받아 압축 해제 및 `--help` 검사 후 임시 폴더를 정리했다.

### 1) 릴리스 아티팩트 및 바이너리 크기
- Linux x86_64 압축본 (`agentmesh_Linux_x86_64.tar.gz`): **75 MB** (압축 해제 시 총 **285 MB**)
- Linux arm64 압축본 (`agentmesh_Linux_arm64.tar.gz`): **~71.5 MB**
- macOS arm64 압축본 (`agentmesh_Darwin_arm64.tar.gz`): **~74.6 MB** (+ `agentmesh-tray_Darwin_arm64.tar.gz` **17.8 MB**)
- Android APK (`agentmesh-connect.apk`): **4.7 MB**

압축 해제된 주요 Go 바이너리:

| 바이너리 | 크기 (x86_64) | 역할 |
|---|---:|---|
| `agentmesh-node` | **79 MB** | 로컬 LLM 게이트웨이(`agy`/`claude`/`codex`/`gemini` 래핑) + 메시 노드 + ACP 원격 조종(`acp`, `pair`) |
| `agentmesh-one` | **43 MB** | 올인원 단독 서버(Control Plane + libp2p Router + SQLite + QR 등록 + `--tunnel cloudflare`) |
| `agentmesh-control-plane` | 39 MB | 정책·인증(OIDC/Bootstrap Token → 단기 Biscuit 토큰) 관리 서버 |
| `agentmesh-router` | 28 MB | libp2p NAT 통과 릴레이 라우터 (`--listen /ip4/0.0.0.0/tcp/5001`) |
| `mcp-client` | 13 MB | 메시 MCP 브리지 클라이언트 |
| `agentmesh-console` | 12 MB | 관리용 웹 콘솔 |

### 2) 핵심 보안·아키텍처 특성
- **기본 비공개(Zero-Trust)**: 아무 서비스도 기본 노출되지 않으며, IP 주소가 아닌 서비스 이름 기준 메시 정책(Grant)으로만 호출 허용.
- **단기 오프라인 검증 자격증명**: OIDC 또는 일회성 Bootstrap Token(QR 코드 포함)으로 등록 → 수명이 짧은 **Biscuit** 토큰 발급.
- **Tailscale 불필요**: libp2p 기반 직접 연결 + NAT 뒤에서는 `agentmesh-router` / `agentmesh-one` 경유 릴레이 지원.

### 3) Android 앱(`agentmesh-connect.apk`) 구조 확인 (`mobile/android/README.md`)
공식 `mobile/android/README.md`에서 확인된 결정적 제약:
> *"A WebView around the web app (`internal/webapp/public`). ... All node logic and all UI stay in the page. **The app publishes nothing.**"*

즉, `agentmesh-connect.apk`는 **클라이언트 전용 WebView 앱**이다. QR(`mesh://enroll?server=...&token=...`)로 메시나 Mac의 `agentmesh-node pair`에 붙어 **원격 조종/조회**는 가능하지만, 안드로이드 폰의 로컬 서비스(YouTube 워커·Ollama 등)를 **메시에 발행(publish)하는 서버 역할은 하지 않는다**.  
S23 Ultra에서 서비스를 직접 발행하려면 `agentmesh-node`(Linux arm64 Go 바이너리)를 Termux 내부(필요 시 `proot-distro`)에서 실행해야 한다.

*(참고: `agentmesh-one`의 실제 유휴 RAM 점유율은 이번 격리 PoC에서 플래그 불일치로 실측하지 못함 — 미검증.)*

---

## 2. 현재 구성(Oracle 루프백 SSH 역터널) vs `google/agentmesh` 비교

| 비교 항목 | 현재 방식 (`connect_oracle_youtube.sh` SSH 역터널) | `google/agentmesh` (`agentmesh-one` + `agentmesh-node`) |
|---|---|---|
| **Tailscale 의존성** | 없음 | 없음 |
| **Oracle 1GB RAM 부담** | 매우 가벼움 (기존 `sshd`만 사용, 추가 데몬 0) | `agentmesh-one`(43MB Go 바이너리 + SQLite + libp2p 라우터) 상시 실행 필요 |
| **S23 Ultra(Termux) 서버 발행** | `openssh` 기본 내장으로 즉시 동작 | APK는 발행 불가(`publishes nothing`), Termux에서 `agentmesh-node` 별도 구동 필요 |
| **외부 포트 노출** | 없음 (`127.0.0.1:8765` 루프백만 바인딩) | `--bind-address` + Caddy HTTPS 또는 `--tunnel cloudflare` 필요 |
| **폰 ↔ 맥북 원격 코딩 에이전트 제어** | 별도 구현 필요 | **`agentmesh-node pair` + `agentmesh-connect.apk`로 QR 원터치 지원** |
| **다중 노드 확장성 (3대 이상)** | 터널 수동 관리 | **강력함** (서비스 디스커버리·Biscuit 권한 제어·`agentmesh-tray` 모델/비용 전환) |

---

## 3. 결론 및 권장 도입 전략

1. **갤럭시 S23 Ultra → Oracle YouTube/24시간 워커 연결**: **기존 SSH 역터널(`connect_oracle_youtube.sh`) 유지 권장.**
   - 1GB RAM Oracle Free Tier에 추가 데몬 부담이 없고, Termux 기본 `openssh`만으로 가장 단순·안정적으로 동작한다.
2. **MacBook ↔ 폰 원격 제어 & 멀티 모델 게이트웨이**: **`google/agentmesh` 선택적 도입 가치 높음.**
   - MacBook(16GB+ RAM)에서 `brew tap google/agentmesh https://github.com/google/agentmesh && brew install agentmesh` 후 `agentmesh-node init --service` 및 `agentmesh-node pair`를 쓰면, AI 비서실과 별도로 **폰에서 `agy`/`claude`/`codex`/`gemini` 사용량·비용·신뢰 구역(`mesh|public|both|offline`)을 원격 제어**할 수 있다.
3. **향후 3대 이상 장비(미니PC·맥북·S23 Ultra·Oracle) 메시 통합 시**: Oracle 메모리를 늘리거나 미니PC에 `agentmesh-one`을 올려 Tailscale 없는 Zero-Trust 에이전트 메시로 확장하는 경로가 가장 깔끔하다.
