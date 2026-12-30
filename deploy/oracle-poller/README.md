# 오라클 폴러 자동 배포

`main`에 `worker/*.py` 변경이 병합되면 GitHub Actions(`.github/workflows/deploy-poller.yml`)가
테스트를 돌린 뒤, 배포 전용 키로 오라클 VM에 접속해 폴러를 새 코드로 바꿉니다.

서버 쪽 `/usr/local/bin/ai-office-poller-deploy`가 하는 일:

1. 받은 묶음 검사: `worker` 최상위 `*.py`만, `test_*`·`conftest.py`·하위 폴더·링크는 거절, 문법 검사
2. `~/ai-office-tools`를 `~/ai-office-tools.bak-deploy-날짜-커밋`으로 백업 (최근 5개만 남김)
3. 파일 복사 → `sudo -n systemctl restart ai-office-poller`
4. 3초·15초 뒤 두 번 확인해 `active`이고 PID가 그대로면 성공
5. 아니면 바뀐 파일만 백업본으로 되돌리고 다시 시작한 뒤 실패로 끝남 (Actions가 빨갛게 표시)

배포 키는 `authorized_keys`의 `restrict,command=`로 묶여 있어서 이 스크립트의 `deploy <커밋>`과
`status` 말고는 아무것도 못 합니다 (셸·포워딩 없음). 릴레이(`ai-office-relay`)는 건드리지 않습니다.

## 한 번만 하는 설정

### 1. 맥에서 배포 전용 키 만들기

```sh
ssh-keygen -t ed25519 -N '' -C ai-office-deploy -f ~/.ssh/ai_office_deploy
```

### 2. 서버에 배포 스크립트·sudo 권한 넣기

```sh
ssh -i ~/.ssh/oracle.key ubuntu@ai-office-relay.duckdns.org
```

접속한 뒤 서버에서:

```sh
command -v systemctl   # /usr/bin/systemctl 이어야 함
curl -fsSL https://raw.githubusercontent.com/Jinchaejapchae/ai-office/main/deploy/oracle-poller/ai-office-poller-deploy -o /tmp/ai-office-poller-deploy
sudo install -o root -g root -m 0755 /tmp/ai-office-poller-deploy /usr/local/bin/ai-office-poller-deploy
echo 'ubuntu ALL=(root) NOPASSWD: /usr/bin/systemctl restart ai-office-poller' | sudo tee /etc/sudoers.d/ai-office-poller-deploy
sudo chmod 440 /etc/sudoers.d/ai-office-poller-deploy
sudo visudo -cf /etc/sudoers.d/ai-office-poller-deploy
sudo -n /usr/bin/systemctl restart ai-office-poller && systemctl is-active ai-office-poller
exit
```

### 3. 맥에서 공개 키를 제한 걸어 등록하고 확인

```sh
printf 'restrict,command="/usr/local/bin/ai-office-poller-deploy" %s ai-office-deploy\n' "$(cut -d' ' -f1,2 ~/.ssh/ai_office_deploy.pub)" \
  | ssh -i ~/.ssh/oracle.key ubuntu@ai-office-relay.duckdns.org 'cat >> ~/.ssh/authorized_keys'
ssh -i ~/.ssh/ai_office_deploy -o IdentitiesOnly=yes ubuntu@ai-office-relay.duckdns.org status
```

마지막 줄이 `ai-office-poller: active (...)`를 보여 주면 됩니다.

### 4. GitHub 비밀값 등록 (맥, `gh` 로그인 상태)

```sh
gh secret set ORACLE_DEPLOY_KEY -R Jinchaejapchae/ai-office < ~/.ssh/ai_office_deploy
ssh-keygen -F ai-office-relay.duckdns.org | grep -v '^#' | gh secret set ORACLE_KNOWN_HOSTS -R Jinchaejapchae/ai-office
```

개인 키는 채팅이나 다른 곳에 붙여 넣지 마세요. `ORACLE_KNOWN_HOSTS`는 맥이 이미 믿고 있는 서버 호스트 키라서
Actions가 다른 서버에 접속하는 일을 막아 줍니다.

### 5. 손으로 한 번 돌려 보기

```sh
gh workflow run deploy-poller.yml -R Jinchaejapchae/ai-office --ref main
gh run watch -R Jinchaejapchae/ai-office
```

## 키를 끊고 싶을 때

```sh
ssh -i ~/.ssh/oracle.key ubuntu@ai-office-relay.duckdns.org "sed -i '/ ai-office-deploy\$/d' ~/.ssh/authorized_keys"
gh secret delete ORACLE_DEPLOY_KEY -R Jinchaejapchae/ai-office
```

배포 기록은 서버의 `~/.local/state/ai-office-deploy/deploy.log`에 남습니다.
