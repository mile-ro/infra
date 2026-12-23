# infra

마일로(milero)의 서버 구성 레포입니다. EC2 한 대에서 Docker Compose로 Caddy, backend, frontend, PostgreSQL, 지표 수집기(Alloy)를 띄우고, `deploy.sh`로 컨테이너를 하나씩 교체해 배포합니다.

> English: Docker Compose setup for milero on a single EC2 host — Caddy (HTTPS, reverse proxy), Spring Boot backend ×2, Next.js frontend ×2, PostgreSQL 18, Grafana Alloy. `deploy.sh` does rolling deploys one container at a time. See [Quick start](#빠른-시작) to run it locally.

## 관련 레포

| 레포 | 역할 |
| --- | --- |
| [frontend](https://github.com/mile-ro/frontend) | 웹 화면 (Next.js) |
| [backend](https://github.com/mile-ro/backend) | API 서버 (Spring Boot) |
| **infra** | 이 레포. 서버 구성, 배포, 모니터링 |
| [common](https://github.com/mile-ro/common) | 협업 규칙(브랜치·커밋·PR) |

전체 아키텍처(요청 흐름, 데이터, 보안)는 [.github 레포의 docs/architecture.md](https://github.com/mile-ro/.github/blob/main/docs/architecture.md)에 있습니다. 이 README는 이 레포로 서버를 띄우고 배포하는 방법만 다룹니다.

## 구성

```
사용자 ──HTTPS──▶ Caddy (:443, 인증서 자동 발급)
                   ├─ /api/*  ──▶ backend-1, backend-2 (:8080) ──▶ postgres (:5432, 밖에 안 엶)
                   └─ 그 밖   ──▶ frontend-1, frontend-2 (:3000)

alloy ──(1분마다 읽음)──▶ Caddy :2020 지표 · backend /actuator/prometheus · postgres 연결 수 · 서버 CPU/메모리/디스크
      ──remote_write──▶ Grafana Cloud
```

- 서비스마다 컨테이너 2개를 띄워서, 배포할 때 하나씩 바꿔도 요청을 계속 받습니다. 개발 서버는 메모리 때문에 1개씩입니다.
- DB가 같은 EC2 안에 있어서 EC2를 늘리는 대신 EC2 안의 컨테이너를 교체 단위로 씁니다.
- 로드 밸런서(ALB) 대신 Caddy를 씁니다 (비용). 이미지는 각 레포의 GitHub Actions가 빌드해 ECR에 올리고, 서버는 받기만 합니다.

| 서비스 | 이미지 | 메모리 제한 | 비고 |
| --- | --- | --- | --- |
| `caddy` | `caddy:2` | - | 80·443만 엶. HTTPS, 요청 본문 10MB 상한 |
| `backend-1` · `backend-2` | ECR `hanmadi-backend` | 700m | `backend-2`는 `replica2` 프로필에서만 |
| `frontend-1` · `frontend-2` | ECR `hanmadi-frontend` | 300m | `frontend-2`는 `replica2` 프로필에서만 |
| `postgres` | `postgres:18` | - | 포트를 밖에 안 엶 |
| `alloy` | `grafana/alloy:v1.22.0` | 200m | `metrics` 프로필에서만 |

## 요구 사항

| 도구 | 버전 | 용도 |
| --- | --- | --- |
| Docker (Compose v2) | 최신 | 모든 컨테이너 |
| bash | 4 이상 | `deploy.sh` (윈도는 Git Bash) |
| AWS CLI | 2 | 서버에서 ECR 로그인. 로컬은 필요 없음 |

## 빠른 시작

로컬에서는 ECR 대신 내 PC에서 만든 backend 이미지를 쓰고, frontend는 가짜 컨테이너(`traefik/whoami`)로 대신합니다 (`docker-compose.local.yml`).

```bash
# 1. backend 이미지 만들기 (backend 레포에서)
cd ../backend && docker build -t milero-backend:local . && cd ../infra

# 2. 환경변수 (.env.example에 로컬 값이 들어 있음)
cp .env.example .env

# 3. 배포 = 처음 띄우기. Caddy·DB가 없으면 먼저 띄우고 backend-1, frontend-1을 올린다
./deploy.sh backend local
./deploy.sh frontend dev
```

확인:

```bash
curl -k https://localhost/api/me           # 401 (세션 없음)이면 backend까지 정상
curl -k https://localhost/                  # whoami 응답이면 frontend 자리까지 정상
docker compose ps                           # caddy, postgres, backend-1, frontend-1
```

- `DOMAIN=localhost`라서 Caddy가 자체 인증서를 씁니다. 그래서 `curl -k`를 붙입니다.
- 여기서 frontend는 자리만 채우는 가짜입니다. 화면까지 보려면 frontend 레포 README대로 따로 띄웁니다.
- 운영처럼 2개씩 띄우기: `.env`에 `COMPOSE_PROFILES=replica2`를 넣고 다시 `./deploy.sh backend local`. backend-2를 먼저 올리고, backend-1을 Caddy에서 뺀 뒤 교체합니다 (로그로 순서를 볼 수 있습니다).
- 새 버전으로 롤링 연습: backend 코드를 바꿔 `docker build -t milero-backend:local2 .` 후 `./deploy.sh backend local2`를 실행합니다.
- 로컬(Git Bash)에는 `flock`이 없어서 `WARN: no flock`이 뜹니다. 동시 배포 막기는 서버에서만 하므로 괜찮습니다.
- 정리: `docker compose down` (DB까지 지우려면 `-v`)

## 환경변수

`.env`에 둡니다 (git에 안 올림). 서버의 `.env`는 `chmod 600`.

| 이름 | 필수 | 예시 / 기본값 | 설명 |
| --- | --- | --- | --- |
| `DOMAIN` | O | `localhost` | Caddy가 받는 도메인. 실제 도메인이면 인증서를 자동으로 받음 |
| `POSTGRES_USER` · `POSTGRES_PASSWORD` · `POSTGRES_DB` | O | - | DB 계정. backend에는 `SPRING_DATASOURCE_*`로 넘어감 |
| `ECR_REGISTRY` | 서버만 | `<계정>.dkr.ecr.ap-northeast-2.amazonaws.com` | 비우면 로컬 이미지를 씀 |
| `BACKEND_TAG` · `FRONTEND_TAG` | | `dev` | 지금 떠 있는 버전. `deploy.sh`가 고치므로 손대지 않음 |
| `S3_BUCKET` · `KMS_KEY_ID` | O | - | backend 설정. 없으면 backend가 안 뜸 (로컬은 아무 값) |
| `MANAGE_LINK_URL_PREFIX` · `SHARE_LINK_URL_PREFIX` | | `https://milero.kr/m/`, `/c/` | 바꿀 때만 줄을 추가. 빈 값으로 두면 안 됨 |
| `ADMIN_PASSWORD` | 운영 O | (없음) | backend 관리자 화면 `/api/admin` 비밀번호(아이디 `admin`). 없으면 화면이 꺼짐(404). `openssl rand -base64 24` 같은 긴 값 |
| `COMPOSE_PROFILES` | | (없음) | `replica2` = 서비스마다 2개, `metrics` = Alloy. 운영은 `replica2,metrics` |
| `METRICS_ENV` | metrics면 O | `prod` / `dev` | 지표의 `env` 라벨. 알림 채널을 이걸로 고름 |
| `GRAFANA_PROM_URL` · `GRAFANA_PROM_USER` · `GRAFANA_PROM_TOKEN` | metrics면 O | - | Grafana Cloud Hosted Prometheus. 토큰은 `metrics:write` 권한만 |
| `COMPOSE_FILE` · `COMPOSE_PATH_SEPARATOR` | 로컬만 | `.env.example` 값 | 로컬 이미지용 `docker-compose.local.yml`을 겹침. 서버에서는 지움 |

backend 앱 설정(세션 쿠키, 요청 제한 등)은 [backend README](https://github.com/mile-ro/backend#환경변수)를 봅니다. `.env`의 값이 backend 컨테이너에 그대로 들어갑니다.

## 배포

`dev`에 머지되면 backend·frontend 레포의 GitHub Actions가 이미지를 커밋 해시 7자리 태그로 ECR에 올리고, SSM으로 개발 서버에서 `deploy.sh`를 실행합니다. 손으로 할 때도 같습니다.

```bash
./deploy.sh <backend|frontend> <태그>
```

`deploy.sh`가 하는 일:

1. 같은 서버에서 배포는 한 번에 하나만 합니다 (`flock`. backend·frontend가 동시에 머지돼도 `.env`가 꼬이지 않게).
2. Caddy · DB · Alloy 중 안 떠 있는 것만 먼저 띄웁니다.
3. ECR에 로그인해 새 이미지를 받습니다. 실패하면 아무것도 바꾸지 않고 끝냅니다.
4. 자리마다 하나씩: Caddy에서 빼기 → 5초 대기(하던 요청 마무리) → 새 태그로 교체 → 헬스 체크(최대 90초) → Caddy에 다시 넣기.
5. 헬스 체크가 실패하면 그 자리만 옛 태그로 되돌리고 멈춥니다. 이미 바뀐 자리는 그대로 두고, 전체 롤백은 사람이 판단해 `./deploy.sh <서비스> <옛 태그>`로 합니다.

- 헬스 체크 주소: backend `/actuator/health`, frontend `/`
- 교체되는 컨테이너는 SIGTERM을 받고 하던 요청을 끝낸 뒤 꺼집니다 (backend 최대 20초, compose `stop_grace_period` 30초).
- Caddy가 요청을 보낼 자리는 `upstreams/*.caddy`에 적고 `caddy reload`로 바꿉니다. 이 파일은 서버마다 달라서 git에 올리지 않습니다.
- 운영 서버는 이 레포를 `dev`가 아닌 고정 브랜치로 두고 infra 변경을 손으로 반영합니다 (배포할 때 infra가 같이 바뀌지 않게)

## 지표 (Alloy → Grafana Cloud)

- `.env`의 `COMPOSE_PROFILES`에 `metrics`를 넣고 `METRICS_ENV` · `GRAFANA_PROM_URL` · `GRAFANA_PROM_USER` · `GRAFANA_PROM_TOKEN`을 채우면 `alloy` 컨테이너가 뜹니다. 토큰이 들어 있으니 `.env`는 `chmod 600`
- backend `/actuator/prometheus`가 배포된 뒤에 켭니다. 먼저 켜면 backend가 꺼진 걸로 잡힙니다
- 모으는 것: Caddy(상태 코드 · 응답 시간), backend(API별 응답 시간 · DB 풀 · JVM), Postgres(연결 수), 서버(CPU · 메모리 · 디스크). 1분 간격
- 페이지별 응답 시간은 Caddy 접근 로그(`caddy_logs` 볼륨, 10MiB × 3개)를 Alloy가 읽어 만듭니다. 이 볼륨이 처음 생기는 배포에서는 restart가 아니라 `docker compose up -d caddy alloy`로 띄웁니다 (Caddy가 다시 만들어지며 몇 초 끊김 → 사람 적은 시간에)
- Alloy는 이미지 안의 `alloy` 사용자로 뜨고 docker.sock을 받지 않습니다. 서버 `/proc` · `/sys` · `/`는 읽기 전용으로만
- 대시보드: Grafana Cloud `milero` 폴더 「마일로 서버」(API · DB · EC2) · 「마일로 웹」(페이지 · 외부 체크). 알림 규칙도 `milero` 폴더에 있고, 라벨 `env` · `service=milero`로 디스코드 채널을 고릅니다

## 설정을 바꿀 때

| 바꾼 것 | 반영 |
| --- | --- |
| `Caddyfile` | `docker compose restart caddy`. 파일 하나만 마운트돼 있어서 `git pull`로 바뀐 파일은 `reload`로 안 보임 |
| `alloy/config.alloy` | `docker compose restart alloy` |
| `docker-compose.yml`의 볼륨 · 포트 · 이미지 | `docker compose up -d <서비스>` (컨테이너를 다시 만듦. Caddy는 몇 초 끊김) |
| backend · frontend 버전 | `./deploy.sh` |

Caddy를 다시 띄우면 연결이 잠깐 끊길 수 있어서, 사람이 몰리는 시간(12/24 밤)에는 infra를 바꾸지 않습니다.

## 파일 구조

```
.
├─ docker-compose.yml         서비스 정의 (서버 · 로컬 공통)
├─ docker-compose.local.yml   로컬 전용: ECR 대신 내 PC 이미지 · 가짜 frontend
├─ Caddyfile                  HTTPS · 요청 본문 상한 · 지표(:2020)
├─ upstreams/                 deploy.sh가 쓰는 Caddy 라우팅 (git 제외)
├─ deploy.sh                  롤링 배포
├─ alloy/config.alloy         지표 수집 설정
├─ .env.example               환경변수 예시
└─ .github/workflows/         PR 리뷰 요청 디스코드 알림
```

## 기여

브랜치, 커밋, 이슈, PR 규칙은 [common의 CONTRIBUTING.md](https://github.com/mile-ro/common/blob/main/CONTRIBUTING.md)를 따릅니다. 작업 브랜치는 `dev`에서 분기하고 `dev`로 PR을 보냅니다.
