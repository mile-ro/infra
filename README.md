# infra

## 지표 (Alloy → Grafana Cloud)
- `.env`에 `COMPOSE_PROFILES`에 `metrics`를 넣고 `METRICS_ENV` · `GRAFANA_PROM_URL` · `GRAFANA_PROM_USER` · `GRAFANA_PROM_TOKEN`을 채우면 `alloy` 컨테이너가 뜬다 (`.env.example` 참고). `.env`는 `chmod 600`
- 백엔드 `/actuator/prometheus`(backend#67)가 배포된 뒤에 켠다. 먼저 켜면 백엔드가 꺼진 걸로 잡힌다
- `Caddyfile`은 파일 하나만 마운트돼 있다. `git pull`은 파일을 새로 만들어 바꿔치기해서, 떠 있는 Caddy는 예전 파일을 계속 본다 → Caddyfile이 바뀌면 `docker compose restart caddy` (reload로는 안 됨)
- `alloy/config.alloy`를 고치면 `docker compose restart alloy`
- 대시보드: Grafana Cloud milero 폴더 「마일로 운영」, 알림 규칙도 milero 폴더 (라벨 env · service로 디스코드 채널을 고름)
