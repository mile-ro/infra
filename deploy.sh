#!/usr/bin/env bash
# usage: ./deploy.sh <backend|frontend> <tag>
# 쉬고 있는 쪽(blue/green)에 새 태그를 띄우고, 헬스 체크를 통과하면 Caddy를 그쪽으로 돌린다.
set -euo pipefail

SERVICE=${1:-}
TAG=${2:-}
HEALTH_RETRIES=${HEALTH_RETRIES:-30}   # 2초 간격
DRAIN_SECONDS=${DRAIN_SECONDS:-5}      # 전환 후 이전 쪽 요청이 끝날 때까지 기다리는 시간

[[ $SERVICE =~ ^(backend|frontend)$ ]] || { echo "usage: $0 <backend|frontend> <tag>"; exit 1; }
[[ $TAG =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid tag: $TAG"; exit 1; }

cd "$(dirname "$0")"
START=$(date +%s)
log() { echo "[deploy $SERVICE:$TAG +$(( $(date +%s) - START ))s] $*"; }

case $SERVICE in
  backend)  PORT=8080; HEALTH_PATH=/actuator/health ;;
  frontend) PORT=3000; HEALTH_PATH=/ ;;
esac

# 1. 최신 infra 설정 받기 (upstream이 있을 때만)
if git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
  git pull --ff-only -q
fi

# 2. 지금 살아 있는 쪽과 반대쪽 정하기
UPSTREAM=upstreams/$SERVICE.caddy
if grep -q "$SERVICE-blue" "$UPSTREAM"; then
  OLD=blue; NEW=green
else
  OLD=green; NEW=blue
fi
log "live=$OLD -> deploy to $NEW"

# 3. 반대쪽 태그를 .env에 쓰고 띄우기
TAG_KEY=$(echo "${SERVICE}_${NEW}_TAG" | tr '[:lower:]' '[:upper:]')
PREV_TAG=$(grep "^$TAG_KEY=" .env | cut -d= -f2 || true)
if grep -q "^$TAG_KEY=" .env; then
  sed -i "s/^$TAG_KEY=.*/$TAG_KEY=$TAG/" .env
else
  echo "$TAG_KEY=$TAG" >> .env
fi

docker compose pull -q "$SERVICE-$NEW"
docker compose up -d --no-deps "$SERVICE-$NEW"

# 4. 헬스 체크 (Caddy 컨테이너 안에서 같은 네트워크로 확인)
log "health check http://$SERVICE-$NEW:$PORT$HEALTH_PATH"
healthy=0
for _ in $(seq 1 "$HEALTH_RETRIES"); do
  if docker compose exec -T caddy wget -q -O /dev/null "http://$SERVICE-$NEW:$PORT$HEALTH_PATH" 2>/dev/null; then
    healthy=1; break
  fi
  sleep 2
done

if [[ $healthy != 1 ]]; then
  log "health check failed, keep $OLD"
  docker compose stop "$SERVICE-$NEW"
  sed -i "s/^$TAG_KEY=.*/$TAG_KEY=${PREV_TAG:-dev}/" .env
  exit 1
fi

# 5. Caddy를 새 쪽으로 전환
sed -i "s/$SERVICE-$OLD/$SERVICE-$NEW/" "$UPSTREAM"
docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile
log "switched to $NEW"

# 6. 처리 중인 요청을 기다렸다가 이전 쪽 종료
sleep "$DRAIN_SECONDS"
docker compose stop "$SERVICE-$OLD"
log "done"
