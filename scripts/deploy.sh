#!/usr/bin/env bash
# Deploys $IMAGE as the "app" container, smoke-tests /health, and rolls back on failure.
# Runs on the EC2 instance (invoked by Terraform user-data at boot and by GitHub Actions via SSM).
set -euo pipefail

IMAGE=${IMAGE:?IMAGE env var is required, e.g. ghcr.io/rakibwdev/devops-task:sha-abc1234}
NAME=app
STATE_DIR=/var/lib/app
ENV_FILE=/etc/app/app.env          # APP_ENV, LOG_LEVEL, PORT ... (written by user-data)
DEPLOY_ENV=/etc/app/deploy.env     # AWS_REGION, LOG_GROUP (written by user-data)
HEALTH_URL=http://127.0.0.1:8080/health
mkdir -p "$STATE_DIR"

# shellcheck disable=SC1090
[ -f "$DEPLOY_ENV" ] && . "$DEPLOY_ENV"
: "${AWS_REGION:?missing AWS_REGION}" "${LOG_GROUP:?missing LOG_GROUP}"

log() { echo "[deploy] $(date -u +%FT%TZ) $*"; }

run_container() { # image
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped \
    -p 8080:8080 \
    --env-file "$ENV_FILE" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.5 \
    --log-driver awslogs \
    --log-opt awslogs-region="$AWS_REGION" \
    --log-opt awslogs-group="$LOG_GROUP" \
    --log-opt awslogs-stream="$NAME" \
    "$1" >/dev/null
}

smoke_test() {
  local _
  for _ in $(seq 1 30); do
    if curl -fsS -m 3 "$HEALTH_URL" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Remember what is running now so we can roll back to it.
PREVIOUS=$(docker inspect -f '{{.Config.Image}}' "$NAME" 2>/dev/null || true)
[ -n "$PREVIOUS" ] || PREVIOUS=$(cat "$STATE_DIR/current_image" 2>/dev/null || true)

log "pulling $IMAGE (previous: ${PREVIOUS:-none})"
# Pull first: if this fails, the running container is untouched.
docker pull "$IMAGE" >/dev/null

log "starting $IMAGE"
run_container "$IMAGE"

if smoke_test; then
  echo "$IMAGE" >"$STATE_DIR/current_image"
  [ -z "$PREVIOUS" ] || echo "$PREVIOUS" >"$STATE_DIR/previous_image"
  log "SUCCESS: $IMAGE is healthy"
  exit 0
fi

log "FAILED smoke test for $IMAGE"
docker logs --tail 30 "$NAME" 2>&1 || true
if [ -n "$PREVIOUS" ] && [ "$PREVIOUS" != "$IMAGE" ]; then
  log "ROLLING BACK to $PREVIOUS"
  run_container "$PREVIOUS"
  if smoke_test; then
    log "rollback succeeded, $PREVIOUS is healthy"
  else
    log "ROLLBACK ALSO FAILED - manual intervention required"
  fi
else
  log "no previous image to roll back to"
fi
exit 1
