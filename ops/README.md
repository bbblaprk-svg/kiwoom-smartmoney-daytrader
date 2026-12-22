# 키움 Relay 상태 점검 V20

Ubuntu systemd 전용. Python 3.9 이상과 기존 Relay 데이터 경로가 필요하다. 별도 포트를 열지 않는다. 설치 명령은 고정된 GitHub 커밋을 받고 해시가 맞을 때만 실행한다. 설치 시 기존 V20 경로가 있으면 중단된다.

```sh
(
set -eu
f=$(mktemp)
trap 'rm -f "$f"' EXIT
curl -fsS --max-time 30 https://raw.githubusercontent.com/bbblaprk-svg/kiwoom-smartmoney-daytrader/2080b8f7b37ab549fb7adcb66245e96680486561/ops/install.py -o "$f"
echo "10780f236736306af1d4a33b38249af34df3c83556c7b8d39a37dd586cf7a799  $f" | sha256sum -c -
sudo /usr/bin/python3 -I -B "$f" install
)
```

## 작동 범위
- kiwoom-health20.timer가 1분 간격으로 서버 메모리와 디스크, 한국 날짜 기준 0B·프로그램·투자자별 파일의 마지막 완성 행 rt 값을 검사한다. 읽기 서비스는 네트워크를 분리한다.
- 각 파일에서 최대 256 KiB를 확인한다. 가장 최근 행이 더 크거나 해석할 수 없으면 unreadable로 센다. 파일별 최근 수신 여부다. 0B는 한 파일에 여러 종목이 섞이며 거래소 시각과 종목별 최신성은 별도다. REVIEW는 장외·값 미변경·누락도 포함한다. 자원 경보는 resource_warning으로 구분한다.
- kiwoom-rules20.timer가 10분 간격으로 공개 브랜치 kiwoom-ops-v20의 ops/rules.json만 읽는다. 변경할 때 version 정수를 높인다. 스키마와 범위를 통과한 신규 규칙만 로컬 파일로 교체한다. 다운로드 실패나 거부 시 기존 규칙을 유지한다. 이전 규칙으로 돌리려면 직전 값을 더 높은 버전으로 다시 게시한다. 캐시로 반영이 늦어질 수 있다.
- 코드, 수집기, 주문, 인증 파일은 자동 배포 대상에서 제외했다. 점검 기록은 로컬에만 보관한다. 원격 제어, 외부 알림, ChatGPT와의 자동 공유는 제공하지 않는다.

## 조회와 중지
```sh
sudo /usr/bin/python3 -I -B /usr/local/lib/kiwoom-ops-v20/agent.py status
systemctl is-active kiwoom-health20.timer kiwoom-rules20.timer
```

두 타이머 자동 실행 중지
```sh
sudo systemctl disable --now kiwoom-health20.timer kiwoom-rules20.timer
```

이미 실행 중인 일회성 점검은 완료될 수 있다. 기존 Relay에는 영향을 주지 않는다. 설치본의 파일과 기록은 보존한다.

## 검증
ops 디렉터리에서 python3 -m unittest -v 실행. 테스트는 서버 설치와 네트워크 접속을 수행하지 않는다.
