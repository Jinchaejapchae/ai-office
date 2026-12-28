# Galaxy S23 Ultra 24시간 홈서버 (AI 비서실 워커 + 개인 NAS & 대시보드)

안 쓰는 **갤럭시 S23 울트라** (Snapdragon 8 Gen 2 · 12GB RAM · UFS 4.0)를 루팅 없이 **24시간 저전력 홈서버**로 쓰는 구성입니다.

- **AI 비서실 24시간 YouTube 워커**: 가정용 Wi-Fi IP로 봇 차단 없이 동작(맥북이 꺼져 있어도 24시간 유튜브 영상 수신)
- **개인 웹 대시보드 & NAS (`:8080`)**: 배터리 잔량·온도·RAM·디스크·서비스 상태 모니터링 + 브라우저 파일 업로드/다운로드/폴더 관리 (`~/server-files` 격리, 토큰 인증)
- **원격 SSH (`:8022`) + 외부 접속 (제3자 VPN 없음)**: 집 안에서는 내부 Wi-Fi IP(`192.168.x.x`)로 직접 접속, 집 밖에서는 이미 운영 중인 **오라클 서버 경유 SSH 역방향 터널(루프백 전용)** 또는 자체 호스팅 **순수 WireGuard**로 안전하게 접속 *(Tailscale 불필요)*

---

## 1단계: S23 울트라 폰 설정 (최초 1회, 약 3분)

1. **배터리 80% 충전 제한 (필수 — 배터리 부풀어 오름 방지)**
   - `설정 → 배터리 → 배터리 보호 → 최대 (80%)`
2. **백그라운드 강제 종료 방지 (개발자 옵션)**
   - `설정 → 휴대전화 정보 → 소프트웨어 정보 → 빌드번호` 7번 연속 탭 (개발자 옵션 활성화)
   - 설정 맨 위 **돋보기(검색)**로 아래 두 가지를 찾아 설정합니다:
     - **`캐시된 앱의 실행 일시 중지`** → **`사용 안 함`** *(삼성 갤럭시에서 Termux 종료를 막는 가장 중요한 옵션)*
     - **`하위 프로세스 제한`** 또는 **`자식 프로세스 제한`** (`Disable child process restrictions`) → 보이면 **켜기** *(One UI 버전에 따라 메뉴가 없을 수 있습니다. 지금 돌릴 서버는 프로세스 수가 적어 없어도 일단 그대로 진행하셔도 됩니다! 필요 시 추후 USB 연결 후 `adb shell "/system/bin/device_config put activity_manager max_phantom_processes 2147483647"`로 해제 가능)*
3. **필수 앱 설치 (F-Droid 단일 출처)**
   - **F-Droid** (`https://f-droid.org`)에서 설치 *(주의: Google Play Store의 Termux는 구버전이라 금지! Termux와 보조 앱은 반드시 같은 출처에서 받아야 서명이 일치합니다)*:
     1. **Termux** (필수)
     2. **Termux:API** (선택 — 배터리 잔량·온도 표시용)
     3. **Termux:Boot** (선택 — 완전 재부팅 시 자동 실행용; 없어도 서버는 24시간 동일하게 동작)
4. **배터리 절전 해제**
   - 설치한 Termux 앱(들) 모두:
     `앱 아이콘 길게 누르기 → ⓘ(앱 정보) → 배터리 → 제한 없음`

---

## 2단계: Termux에서 서버 원클릭 설치

Termux를 열고 아래 순서대로 실행합니다.

```bash
pkg update -y && pkg install -y openssh
passwd
sshd
whoami
ip -4 addr show wlan0 | awk '/inet / {print $2}'
```
- `whoami`로 나온 사용자 이름(예: `u0_a321`)과 집 Wi-Fi 내부 IP(예: `192.168.0.50`)를 확인해 두세요.
- 이제부터는 같은 집 Wi-Fi의 **맥북 터미널**에서 편하게 복사·붙여넣기로 작업할 수 있습니다! *(공유기 설정에서 S23 울트라 내부 IP를 고정해 두면 더 편합니다.)*

### 맥북에서 폰으로 키 복사 & 설치 파일 전송 + 실행
```bash
PHONE="u0_a321@192.168.0.50"
ssh-copy-id -p 8022 "$PHONE"
scp -P 8022 -r ~/ai-office/android-worker "$PHONE:~/android-server"
ssh -p 8022 "$PHONE" "bash ~/android-server/setup_termux.sh"
```

설치가 끝나면:
- **상태 & 접속 토큰 확인**: `ssh -p 8022 "$PHONE" "~/bin/s23-status && cat ~/.config/android-server/hub_token"`
- **웹 대시보드 & 개인 NAS 열기** (집 Wi-Fi 맥북·아이폰 브라우저): `http://192.168.0.50:8080`

---

## 3단계: AI 비서실 24시간 YouTube 워커 연결 (맥북에서 한 줄 · VPN 불필요)

폰이 오라클로 **나가는 방향(outbound)** 제한된 SSH 연결을 맺으므로 VPN이나 포트포워딩이 전혀 필요 없습니다. 오라클 관리자 키는 폰에 복사하지 않고, 폰이 만든 **제한된 전용 공개키**만 오라클에 등록합니다.

```bash
bash ~/ai-office/android-worker/connect_oracle_youtube.sh "u0_a321@192.168.0.50" ~/.ssh/오라클키.key ubuntu@your-relay.example.com
```

완료되면 `✓ 연결 완료!`가 뜨며, 맥북이 잠들어 있어도 S23 울트라가 24시간 유튜브 영상을 받아 오라클 AI 비서실로 올려줍니다.

---

## (선택) 집 밖에서도 원격 접속하기 — 제3자 VPN 없이 오라클 경유

Tailscale 같은 외부 VPN 업체 없이, 본인 소유의 오라클 서버 루프백(`127.0.0.1`)을 중계점으로 쓰면 외부 포트를 하나도 열지 않고 전 세계 어디서나 접속할 수 있습니다.
- 폰에서 오라클 `127.0.0.1:2222` / `127.0.0.1:18080`으로 역방향 SSH 터널(`autossh -N -R ...`) 유지
- 맥북에서 오라클을 점프 호스트로 접속:
  - SSH: `ssh -J ubuntu@your-relay.example.com -p 2222 u0_a321@127.0.0.1`
  - 대시보드/NAS: `ssh -L 8080:127.0.0.1:18080 ubuntu@your-relay.example.com` 실행 후 `http://127.0.0.1:8080` 열기

---

## 일상 관리 명령어

```bash
# 폰 상태 · 배터리 · 서비스 확인
ssh -p 8022 "$PHONE" "~/bin/s23-status"

# YouTube 워커 로그 실시간 보기
ssh -p 8022 "$PHONE" "tail -f ~/.config/android-server/logs/youtube_worker.log"

# 서버 수동 재시작
ssh -p 8022 "$PHONE" "pkill -f server_hub.py; pkill -f youtube_android_worker.py; sh ~/.termux/boot/start-server.sh"
```
