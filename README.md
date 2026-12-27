# Usage Dock

Claude와 Gemini(Antigravity)의 5시간 한도와 주간 한도 사용률을 보여주는 맥 메뉴 막대 앱. 개인이 만든 비공식 앱이며 Anthropic, Google과 관련 없음.

![메뉴 막대 표시: 정상, 경고, 값 없음, Claude와 Gemini 함께 표시](docs/menubar.png)

- 위 막대는 5시간, 아래 막대는 주간 한도. Claude는 주황색, Gemini는 파란색이며 70%를 넘으면 노란색, 90%를 넘으면 빨간색
- 시계 바늘은 5시간 구간 동안 한 바퀴 돌고, 테두리는 지난 시간만큼 연해짐
- 메뉴 막대에 Claude, Gemini, 둘 다 중 무엇을 띄울지 설정에서 고름
- 누르면 초기화 시각과 마지막 갱신 시각, Claude 앱과 Claude Code 바로가기가 나옴

## 설치

필요한 것: macOS 14 이상, Xcode 또는 Command Line Tools, 그리고 보려는 서비스의 CLI

- Claude: 터미널용 [Claude Code](https://code.claude.com/docs)(`~/.local/bin/claude`)
- Gemini: [Antigravity CLI](https://antigravity.google/docs/cli)(`agy`)

```bash
claude auth login   # Claude를 볼 때
agy login           # Gemini를 볼 때
./build.sh
```

`build.sh`는 앱을 빌드해 `/Applications/Usage Dock.app`에 설치하고 실행함. 처음 켜면 시작 가이드에서 표시할 서비스와 자동 시작 여부를 고름. 창 안의 Claude 로고는 설치된 Claude 앱에서 가져오며 저장소에는 없음.

## 동작 방식

- Claude Code의 `/usage`를 실행해 값을 읽음. 토큰을 쓰지 않으며, 앱이 로그인 토큰이나 쿠키를 직접 다루지 않음
- Claude 앱이나 터미널의 Claude Code가 켜져 있으면 1분, 아니면 30분마다 갱신. 요청이 제한되면 5분 쉼
- 30분 간격이거나 새로고침을 눌렀을 때 `/usage`로 값을 못 받으면 Haiku에 짧은 메시지(약 600토큰)를 보내 받음
- **5시간 한도가 초기화되면 Haiku에 짧은 메시지(약 600토큰)를 보내 새 구간을 바로 시작함. 기본으로 켜져 있고 설정에서 끌 수 있음**
- Gemini도 같은 자동 시작을 켤 수 있음. 한 번에 약 13,000토큰(측정 시 5시간·주간 한도의 약 1%)이 들어 기본으로 꺼져 있음
- Gemini는 `agy usage --json`으로 읽음. 모델을 부르지 않으며, Antigravity를 쓰는 중이면 1분, 아니면 30분마다 갱신. Antigravity의 Gemini 모델 한도이며 Gemini 앱 채팅이 포함되는지는 확인되지 않음
- Claude 사용률 데이터 형식은 공식 문서에 없는 것이라 Claude Code 업데이트로 바뀔 수 있음

## 참고한 프로젝트

막대 모양은 [Stats](https://github.com/exelban/stats), 설정 창 구성은 [RunCat Neo](https://github.com/runcat-dev/RunCatNeo)를 참고함.

## 라이선스

[MIT](LICENSE). Claude 이름과 로고는 Anthropic, Gemini와 Antigravity 이름은 Google의 것이며 이 라이선스에 포함되지 않음.
