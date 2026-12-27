# Usage Dock

Claude 플랜의 5시간 한도와 주간 한도 사용률을 보여주는 맥 메뉴 막대 앱. 개인이 만든 비공식 앱이며 Anthropic과 관련 없음.

![메뉴 막대 표시: 정상, 경고, 값 없음](docs/menubar.png)

- 위 막대는 5시간, 아래 막대는 주간 한도. 70%를 넘으면 노란색, 90%를 넘으면 빨간색
- 시계 바늘은 5시간 구간 동안 한 바퀴 돌고, 테두리는 지난 시간만큼 연해짐
- 누르면 초기화 시각과 마지막 갱신 시각, Claude 앱과 Claude Code 바로가기가 나옴

## 설치

필요한 것: macOS 14 이상, Xcode 또는 Command Line Tools, [Claude 데스크톱 앱](https://claude.ai/download), 터미널용 [Claude Code](https://code.claude.com/docs)(`~/.local/bin/claude`)

```bash
claude auth login
./build.sh
```

`build.sh`는 앱을 빌드해 `/Applications/Usage Dock.app`에 설치하고 실행함. 창 안의 Claude 로고는 설치된 Claude 앱에서 가져오며 저장소에는 없음.

## 동작 방식

- Claude Code의 `/usage`를 실행해 값을 읽음. 토큰을 쓰지 않으며, 앱이 로그인 토큰이나 쿠키를 직접 다루지 않음
- Claude 앱이나 터미널의 Claude Code가 켜져 있으면 1분, 아니면 30분마다 갱신. 요청이 제한되면 5분 쉼
- 30분 간격이거나 새로고침을 눌렀을 때 `/usage`로 값을 못 받으면 Haiku에 짧은 메시지(약 600토큰)를 보내 받음
- **5시간 한도가 초기화되면 Haiku에 짧은 메시지(약 600토큰)를 보내 새 구간을 바로 시작함. 기본으로 켜져 있고 설정에서 끌 수 있음**
- 사용률 데이터 형식은 공식 문서에 없는 것이라 Claude Code 업데이트로 바뀔 수 있음

## 참고한 프로젝트

막대 모양은 [Stats](https://github.com/exelban/stats), 설정 창 구성은 [RunCat Neo](https://github.com/runcat-dev/RunCatNeo)를 참고함.

## 라이선스

[MIT](LICENSE). Claude 이름과 로고는 Anthropic의 것이며 이 라이선스에 포함되지 않음.
