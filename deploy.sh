#!/usr/bin/env bash
# usage: ./deploy.sh <backend|frontend> <tag>
#
# 롤링 배포 (12/1 결정)
#   떠 있는 개수(개발 1개, 운영 2개)만큼 한 개씩:
#   Caddy에서 빼기 → 새 태그로 교체 → 헬스 체크 → Caddy에 다시 넣기
#   실패하면 그 자리만 옛 태그로 되돌리고 멈춘다. 이미 바뀐 자리는 그대로 두고, 롤백은 사람이 정한다.
#   1개(개발)일 때는 빼 둘 곳이 없어서 교체하는 동안 잠깐 끊긴다.
#   안 떠 있는 자리(새 서버, 꺼진 자리)는 요청을 안 받고 있으니 먼저 바로 올린다.
set -euo pipefail
export MSYS_NO_PATHCONV=1   # 윈도 Git Bash에서 /etc/... 경로가 바뀌지 않게 (리눅스에선 영향 없음)

HEALTH_RETRIES=${HEALTH_RETRIES:-45}   # 2초 간격 → 최대 90초 (로컬 측정: 기동 약 16초)
DRAIN_SECONDS=${DRAIN_SECONDS:-5}      # Caddy에서 뺀 뒤, 그 자리로 가던 요청이 끝날 때까지 기다리는 시간

LOCK_WAIT_SECONDS=${LOCK_WAIT_SECONDS:-600}  # 앞 배포를 기다리는 최대 시간 (2개 롤링 최악 약 4분)

cd "$(dirname "$0")"

SERVICE=${1:-}
TAG=${2:-}
[[ $SERVICE =~ ^(backend|frontend)$ ]] || { echo "usage: $0 <backend|frontend> <tag>"; exit 1; }
[[ $TAG =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid tag: $TAG"; exit 1; }

START=$(date +%s)
log() { echo "[deploy $SERVICE:$TAG +$(( $(date +%s) - START ))s] $*"; }

# 0. 한 서버에서 배포는 한 번에 하나만 (backend·frontend가 동시에 머지되면 둘 다 .env를 고치다 한쪽 태그가 사라진다)
#    GitHub Actions의 concurrency는 레포 안에서만 막아서, 레포가 다른 둘은 여기서 막는다
#    - 잠금 대상은 파일이 아니라 이 폴더: 잠금 파일이 없으니 누가 root로 한 번 돌려도 소유자 때문에 막히지 않는다
#    - flock이 잠금을 쥐고 이 스크립트를 자식으로 다시 실행한다. -o로 자식에게 잠금을 넘기지 않아서,
#      docker 같은 자식 프로세스가 남아도 이 스크립트가 끝나면 바로 풀린다
#    윈도 Git Bash에는 flock이 없어서 로컬에서만 건너뛴다
if [[ -z ${DEPLOY_LOCK_HELD:-} ]]; then
  if command -v flock >/dev/null 2>&1; then
    HERE=$(pwd)
    flock -n "$HERE" true || log "another deploy is running, waiting up to ${LOCK_WAIT_SECONDS}s"
    rc=0
    DEPLOY_LOCK_HELD=1 flock -o -w "$LOCK_WAIT_SECONDS" -E 75 "$HERE" "$HERE/deploy.sh" "$@" || rc=$?
    [[ $rc -ne 75 ]] || log "lock timeout, nothing changed"
    exit "$rc"
  fi
  log "WARN: no flock (local only), deploys are not serialized"
fi

case $SERVICE in
  backend)  PORT=8080; HEALTH_PATH=/actuator/health; ROUTE='/api/*' ;;
  frontend) PORT=3000; HEALTH_PATH=/;               ROUTE='' ;;
esac
TAG_KEY=$(echo "${SERVICE}_TAG" | tr '[:lower:]' '[:upper:]')

# .env 값 읽기 (없으면 빈 값)
env_get() { grep -E "^$1=" .env | tail -1 | cut -d= -f2- || true; }

# 1. 최신 infra 설정 받기 (upstream이 있을 때만)
if git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
  git pull --ff-only -q
fi

# 2. 이 서버에 떠 있어야 하는 자리 (COMPOSE_PROFILES에 replica2가 있으면 2개)
mapfile -t REPLICAS < <(docker compose config --services | grep -E "^$SERVICE-[0-9]+$" | sort)
[[ ${#REPLICAS[@]} -gt 0 ]] || { log "no $SERVICE service in compose"; exit 1; }
log "replicas: ${REPLICAS[*]}"

# Caddy가 요청을 보낼 자리를 파일로 쓰고 다시 읽게 한다
# upstreams/*.caddy는 서버마다 상태가 달라서 git에 안 올린다
write_upstream() { # $@ = 요청을 받을 자리들
  mkdir -p upstreams
  local targets="" t
  for t in "$@"; do targets+=" $t:$PORT"; done
  {
    if [[ -n $ROUTE ]]; then printf 'handle %s {\n' "$ROUTE"; else printf 'handle {\n'; fi
    printf '\treverse_proxy%s {\n' "$targets"
    printf '\t\tlb_try_duration 5s\n'   # 한 자리가 실패하면 5초 동안 다른 자리로 다시 시도
    printf '\t}\n}\n'
  } > "upstreams/$SERVICE.caddy"
}
reload_caddy() { docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null; }

healthy() { # $1 = 자리. Caddy 컨테이너 안에서 같은 네트워크로 확인
  for _ in $(seq 1 "$HEALTH_RETRIES"); do
    if docker compose exec -T caddy wget -q -O /dev/null "http://$1:$PORT$HEALTH_PATH" 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

set_tag() { # $1 = 태그
  if grep -q "^$TAG_KEY=" .env; then
    sed -i "s/^$TAG_KEY=.*/$TAG_KEY=$1/" .env
  else
    echo "$TAG_KEY=$1" >> .env
  fi
}

# 헬스 체크와 요청 전달을 Caddy가 하므로, Caddy·DB 중 안 떠 있는 것만 먼저 띄운다
# 떠 있는 것은 건드리지 않는다 (같이 up 하면 설정이 바뀐 DB가 다시 만들어질 수 있다)
# 지표 수집기(alloy)는 COMPOSE_PROFILES에 metrics가 있는 서버에서만 같이 띄운다
for s in postgres caddy $(docker compose config --services | grep -x alloy || true); do
  if ! docker compose ps --status running --services | grep -qx "$s"; then
    log "$s is not running, start $s first"
    docker compose up -d "$s"
  fi
done

# 3. 이미지 받기 (ECR이면 로그인부터. 로그인 토큰은 12시간짜리라 배포마다 받는다)
PREV_TAG=$(env_get "$TAG_KEY")   # 되돌릴 때 쓸 지금 버전
set_tag "$TAG"
ECR_REGISTRY=$(env_get ECR_REGISTRY)
if [[ $ECR_REGISTRY == *.amazonaws.com ]]; then
  REGION=$(echo "$ECR_REGISTRY" | sed -E 's/^[0-9]+\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com$/\1/')
  aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$ECR_REGISTRY" >/dev/null
fi
if [[ -n $ECR_REGISTRY ]] && ! docker compose pull -q "${REPLICAS[@]}"; then
  log "pull failed, nothing changed"
  set_tag "${PREV_TAG:-dev}"
  exit 1
fi

# 4. 지금 떠 있는 자리 (새 서버, 꺼졌거나 죽은 자리는 빠진다)
#    안 떠 있는 자리는 요청을 받고 있지 않으니 Caddy에서 뺄 필요 없이 바로 올린다. 그래서 먼저 처리한다.
#    새 서버(12/7 운영 첫 배포)는 전부 안 떠 있어서, "남는 자리가 건강한가" 확인에 걸려 멈추던 문제가 이걸로 풀린다
#    떠 있어도 지금 쓰는 자리(REPLICAS)가 아니면 뺀다. 2개 → 1개로 줄였는데 backend-2가 남아 있으면
#    compose ps에는 계속 나와서, 빼지 않으면 Caddy가 옛 버전 backend-2로도 요청을 보낸다
mapfile -t RUNNING_ALL < <(docker compose ps --status running --services | grep -E "^$SERVICE-[0-9]+$" | sort || true)
in_replicas() { local x; for x in "${REPLICAS[@]}"; do [[ $x == "$1" ]] && return 0; done; return 1; }
RUNNING=()
for r in "${RUNNING_ALL[@]}"; do
  if in_replicas "$r"; then RUNNING+=("$r"); else log "WARN: $r is running but not in COMPOSE_PROFILES, keep it out of Caddy (stop it by hand)"; fi
done
running() { local x; for x in "${RUNNING[@]}"; do [[ $x == "$1" ]] && return 0; done; return 1; }
ORDER=()
for r in "${REPLICAS[@]}"; do running "$r" || ORDER+=("$r"); done
for r in "${REPLICAS[@]}"; do running "$r" && ORDER+=("$r"); done
LIVE=("${RUNNING[@]}")   # Caddy가 요청을 보내도 되는 자리
add_live() { local x; for x in "${LIVE[@]}"; do [[ $x == "$1" ]] && return 0; done; LIVE+=("$1"); }
point_caddy() { # LIVE로 요청을 보낸다. 받을 자리가 하나도 없으면 파일을 그대로 둔다
  [[ ${#LIVE[@]} -gt 0 ]] || return 0
  write_upstream "${LIVE[@]}"
  reload_caddy
}
[[ ${#RUNNING[@]} -gt 0 ]] || log "no $SERVICE running yet (first deploy), start all"

# 5. 한 자리씩 교체
UPDATED=()
for r in "${ORDER[@]}"; do
  others=()
  for o in "${LIVE[@]}"; do [[ $o == "$r" ]] || others+=("$o"); done

  if running "$r" && [[ ${#others[@]} -gt 0 ]]; then
    # 남는 자리가 아직 켜지는 중이면 빼는 순간 받을 곳이 없다 (12/6 리허설에서 502 2번)
    for o in "${others[@]}"; do
      if ! HEALTH_RETRIES=1 healthy "$o"; then
        log "$o is not healthy, keep $r in Caddy and stop (updated: ${UPDATED[*]:-none})"
        set_tag "${PREV_TAG:-dev}"
        exit 1
      fi
    done
    write_upstream "${others[@]}"
    reload_caddy
    log "$r out of Caddy, wait ${DRAIN_SECONDS}s"
    sleep "$DRAIN_SECONDS"
  fi

  # 태그가 바뀌었으니 compose가 이 자리만 새 이미지로 다시 만든다 (옛 컨테이너는 SIGTERM으로 정상 종료)
  docker compose up -d --no-deps "$r"
  log "$r recreated, health check http://$r:$PORT$HEALTH_PATH"

  if ! healthy "$r"; then
    set_tag "${PREV_TAG:-dev}"
    if running "$r"; then
      log "$r health check failed -> $r back to ${PREV_TAG:-dev}, stop here"
      docker compose up -d --no-deps "$r"
      healthy "$r" || log "WARN: $r is not healthy on ${PREV_TAG:-dev} either"
    else
      # 원래 안 떠 있던 자리: 되돌릴 옛 컨테이너가 없으니 멈춰 두고, 요청은 떠 있던 자리로만 보낸다
      log "$r health check failed -> stop $r (it was not running before), stop here"
      docker compose stop "$r" >/dev/null 2>&1 || true
    fi
    point_caddy
    if [[ ${#UPDATED[@]} -gt 0 ]]; then
      log "WARN: ${UPDATED[*]} still on $TAG. to roll back all: ./deploy.sh $SERVICE ${PREV_TAG:-dev}"
    else
      log "all replicas still on ${PREV_TAG:-dev}"
    fi
    exit 1
  fi

  add_live "$r"
  point_caddy
  UPDATED+=("$r")
  log "$r ok, back in Caddy"
done

log "done (${PREV_TAG:-none} -> $TAG)"
