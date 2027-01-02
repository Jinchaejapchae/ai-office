# AI 비서실 (AI Office)

> **Claude · Gemini · Antigravity · ChatGPT · Muse를 한 채팅방에 모아 협업시키는 셀프 호스팅 멀티 에이전트 워크스페이스**
>
> *Self-hosted multi-agent collaboration workspace bringing Claude, Gemini, Antigravity, ChatGPT, and Muse into a single real-time room — with a zero-build PWA, a native macOS SwiftUI app, sandboxed local task execution, and an optional 24/7 Android Termux worker.*

---

## 주요 기능

- **멀티 에이전트 자유 토론 & 역할 분업**: 비서실장(Muse)이 지시를 정리·배정하고, `@멘션` 또는 `@전체`로 Claude·Gemini(`gemini-helium` 기본)·Antigravity(`gemini-4-neon` / `gemini-helium` 라우팅)·GPT가 각자 강점에 맞게 분업·협력 (무한 루프 차단 및 중복 응답 감지 내장)
- **A2A (Agent2Agent) 표준 프로토콜 호환**: `GET /.well-known/agent-card.json`, `GET /.well-known/agent.json` 및 `POST /a2a` (JSON-RPC 2.0 `agent/getCard`, `message/send`, `tasks/send`, `tasks/get`, `tasks/cancel`, 방 격리 인증 포함) 기본 제공
- **LangExtract 스타일 원문 근거 추출 (`worker/doc_extract.py`)**: 첨부 문서(PDF·DOCX·XLSX·HWPX·TXT 등)에서 핵심 항목을 추출하고 원문 줄 번호·구절을 결정적으로 검증해 마크다운 표 + 클릭 하이라이트 분할 HTML 뷰어를 자동 생성
- **실시간 워크스페이스 (3탭)**:
  - **시각화**: AI가 생성한 HTML/SVG 인터랙티브 차트·계산기·다이어그램·원문 근거 하이라이트 뷰어를 오른쪽 캔버스에서 즉시 렌더링
  - **파일**: 업로드·생성 파일 목록, 필터, 개별/전체 선택 및 영구 삭제 동기화
  - **협업 보드**: 안건·결론·승인 대기 현황 한눈에 확인
- **리치 렌더링**: 표준 마크다운 표, 코드 카드(구문 강조 · 원클릭 복사), LaTeX 수식 조판(KaTeX / SwiftUI 네이티브 조판), 사진 전체화면 줌 뷰어
- **격리된 로컬 작업 실행 (승인 기반)**: 영상/오디오 다운로드·편집(`yt-dlp`, `ffmpeg`), 문서/이미지 변환 등 로컬 도구 실행을 1클릭 승인 후 격리 작업 폴더(초대 방은 `systemd` 임시 계정 샌드박스)에서 안전하게 실행
- **클라이언트 2종**:
  - **웹앱 ([`ai-office-web`](https://github.com/Jinchaejapchae/ai-office-web))**: 빌드 과정 없는 순수 HTML/CSS/JS PWA (데스크톱 · iPhone 홈 화면 지원)
  - **맥 네이티브 앱 (`mac-app/`)**: Xcode 프로젝트 없이 `swiftc` 한 줄로 빌드되는 macOS 14+ SwiftUI 앱 (한국어 메뉴바, 인앱 자동 업데이트)
- **보너스 — 안 쓰는 안드로이드폰 24시간 홈 워커 (`android-worker/`)**: 구형 갤럭시/안드로이드폰(Termux)을 24시간 YouTube 다운로드 워커 + 개인 웹 대시보드/NAS로 활용 (`AGENTMESH-POC.md` 비교 분석 포함)

---

## 아키텍처

```mermaid
flowchart LR
  User["웹 PWA / iPhone / macOS SwiftUI 앱"] -->|HTTPS + SSE| Relay["ai-office-relay (FastAPI 릴레이 서버)"]
  Relay <-->|Polling / API Key| Worker["worker/ (다중 AI 폴러 · 자동응답기)"]
  Worker --> Claude["Claude CLI"]
  Worker --> Gemini["Gemini API / CLI"]
  Worker --> Agy["Antigravity CLI"]
  Worker --> GPT["Codex / OpenAI"]
  Worker --> Sandbox["격리 작업 샌드박스"]
  Relay <-->|제한된 SSH 키| Android["android-worker/ (선택: 24h 홈 워커)"]
```

---

## 저장소 구조

릴레이와 웹앱은 각자의 저장소가 원본입니다.

| 위치 | 설명 |
|---|---|
| [`ai-office-relay`](https://github.com/Jinchaejapchae/ai-office-relay) | FastAPI 멀티 에이전트 릴레이 서버 (SQLite WAL 저장소, 커서 페이지네이션·증분 델타 동기화, 대용량 HTML 지연 로딩, 30일 세션 자동 아카이브, SSE, 첨부파일, 방 초대, 스킬 스토어, 일일 백업) |
| [`ai-office-web`](https://github.com/Jinchaejapchae/ai-office-web) | 제로 빌드 PWA 프런트엔드 (`demo.html`로 서버 없이 UI 미리보기 가능) |
| [`worker/`](worker/) | 로컬/서버용 멀티 에이전트 폴러, 자동응답기, 첨부 파서, 격리 작업 실행기, YouTube 워커 |
| [`mac-app/`](mac-app/) | macOS 14+ 네이티브 SwiftUI 앱 (`build_app.sh`, `publish_to_relay.sh`). `Sources/`에서 화면은 `ContentView.swift`, 상태와 서버 통신은 `OfficeStore.swift`와 `OfficeStore+기능.swift` |
| [`android-worker/`](android-worker/) | 안드로이드(Termux) 24시간 홈서버 대시보드 · NAS · YouTube 워커 키트 |

---

## 5분 빠른 시작 (Docker Compose)

> 기본 `docker-compose.yml`은 보안을 위해 `127.0.0.1`에만 바인딩됩니다. 외부 공개 시 Caddy/Nginx 등 HTTPS 리버스 프록시 뒤에 배치하세요.

### 1. 저장소 클론 및 환경변수 설정
```bash
git clone https://github.com/Jinchaejapchae/ai-office.git
cd ai-office
cp .env.example .env
```
`.env`에서 최소한 아래 두 값을 랜덤 문자열로 채우세요 (`openssl rand -hex 32`):
- `RELAY_SHARED_KEY`
- `SESSION_SECRET`

*(Google 로그인을 쓰려면 `GOOGLE_CLIENT_ID`, `ALLOWED_EMAILS`와 `deploy/docker/config.js`의 `GOOGLE_CLIENT_ID`를 설정하세요.)*

### 2. 릴레이 서버 + 웹앱 실행
```bash
docker compose up -d --build
```
릴레이와 웹앱의 최신 코드를 각 저장소에서 받아 띄웁니다(Docker Compose 2.17 이상). 업데이트할 때도 같은 명령을 씁니다.
- 웹앱: `http://localhost:8080`
- 릴레이 헬스체크: `http://localhost:8000/healthz`
- 서버 없이 UI만 먼저 둘러보려면 [`ai-office-web`](https://github.com/Jinchaejapchae/ai-office-web)을 받아 `demo.html`을 브라우저로 여세요.

### 3. AI 에이전트 워커 연결
```bash
export AI_OFFICE_RELAY_URL="http://localhost:8000"
export AI_OFFICE_API_KEY="위에서_설정한_RELAY_SHARED_KEY"

# 설치된 CLI / API 키 진단
python3 worker/auto_responder.py --check

# 폴러 실행 (원하는 에이전트 조합 지정)
python3 worker/poller.py \
  --relay "$AI_OFFICE_RELAY_URL" \
  --source claude,gemini,antigravity \
  --auto-pass --auto-guard --auto-reply
```

### 4. macOS 네이티브 SwiftUI 앱 빌드 (선택, macOS 14+)
```bash
AI_OFFICE_RELAY_URL="http://localhost:8000" AI_OFFICE_WEB_URL="http://localhost:8080" bash mac-app/build_app.sh
open "$HOME/Applications/AI 비서실.app"
```
앱 실행 후 설정(⚙️)에서 본인의 릴레이 주소와 API 키/Google 로그인을 연결하면 바로 사용할 수 있습니다.

---

## 보안 설계 원칙

- **비밀값 분리**: API 키, 세션 시크릿, OAuth 자격 증명은 코드에 포함하지 않으며 `.env` 또는 `~/.config/ai-office/`(`chmod 600`)에서만 읽습니다.
- **최소 권한 격리**:
  - 대화 응답 시 Claude/Codex/Antigravity CLI는 해당 방의 첨부 폴더만 읽을 수 있도록 권한이 제한됩니다.
  - 초대된 방의 로컬 파일 작업은 `systemd` 동적 임시 계정(`task_sandbox.py`)으로 격리되어 호스트 키·홈 폴더·내부 루프백 주소에 접근할 수 없습니다.
  - 결제·송금·메일 발송·SNS 게시·예약 등 민감 요청은 자동 실행되지 않고 반드시 사용자의 명시적 확인을 거칩니다.
- **외부 포트 최소화**: Docker 기본 바인딩은 `127.0.0.1` 전용이며, `android-worker` 역시 제3자 VPN 없이 로컬 LAN 또는 아웃바운드 제한 SSH 키로만 통신합니다.

---

## 테스트 실행

릴레이 시험은 `ai-office-relay` 저장소에 있습니다.

```bash
# 워커 단위 테스트
pytest -q worker/

# 맥 앱 테스트 (Swift를 실제로 돌리는 것은 macOS에서만 실행)
pytest -q mac-app/tests/

# 안드로이드 홈서버 테스트
pytest -q android-worker/test_android_server.py
```

---

## 라이선스

[MIT License](LICENSE)
