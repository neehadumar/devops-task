#!/usr/bin/env bash
#
# deploy-app.sh - deploy a given image tag on this EC2 host, with an automatic
# local health gate and rollback. Installed by Terraform user data and invoked
# by CI through SSM Run Command (no SSH).
#
#   deploy-app.sh <tag>        deploy <tag>; roll back automatically if unhealthy
#   deploy-app.sh --rollback   redeploy the previously running tag
#   deploy-app.sh --current    print the running tag
#
# Exit: 0 deployed and healthy | 1 failed (previous version restored) | 2 usage

set -euo pipefail
shopt -s inherit_errexit

# shellcheck source=/dev/null
source /etc/devops-task/deploy.env

readonly NAME="devops-task"
readonly STATE_DIR="/var/lib/devops-task"
readonly CURRENT_FILE="${STATE_DIR}/current_tag"
readonly PREVIOUS_FILE="${STATE_DIR}/previous_tag"
readonly HEALTH_URL="http://127.0.0.1:${HOST_PORT}/health"
readonly HEALTH_TIMEOUT_S=40

log() { printf '[deploy %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

read_tag() { if [[ -f "$1" ]]; then cat "$1"; fi; }

ecr_login() {
  aws ecr get-login-password --region "${AWS_REGION}" \
    | docker login --username AWS --password-stdin "${REGISTRY}" >/dev/null
}

run_container() {
  local tag="$1"
  docker run -d \
    --name "${NAME}" \
    --restart unless-stopped \
    --publish "${HOST_PORT}:8080" \
    --read-only \
    --cap-drop ALL \
    --security-opt no-new-privileges:true \
    --memory "${CONTAINER_MEMORY}" \
    --cpus 1 \
    --pids-limit 256 \
    --stop-timeout 15 \
    --env APP_ENV="${APP_ENV}" \
    --env LOG_LEVEL="${LOG_LEVEL}" \
    --env SHUTDOWN_TIMEOUT=10s \
    --log-driver awslogs \
    --log-opt awslogs-region="${AWS_REGION}" \
    --log-opt awslogs-group="${LOG_GROUP}" \
    --log-opt tag="{{.Name}}/${tag}/{{.ID}}" \
    --label "org.opencontainers.image.version=${tag}" \
    "${IMAGE_REPO}:${tag}" >/dev/null
}

wait_healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT_S))
  while ((SECONDS < deadline)); do
    if curl -fsS -m 2 "${HEALTH_URL}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

deploy() {
  local new_tag="$1" old_tag
  old_tag="$(read_tag "${CURRENT_FILE}")"
  log "deploying ${IMAGE_REPO}:${new_tag} (currently: ${old_tag:-none})"

  ecr_login
  docker pull --quiet "${IMAGE_REPO}:${new_tag}" >/dev/null

  # Keep the old container (stopped, renamed) until the new one proves healthy.
  if docker container inspect "${NAME}" >/dev/null 2>&1; then
    docker rm -f "${NAME}-previous" >/dev/null 2>&1 || true
    docker stop --time 15 "${NAME}" >/dev/null   # SIGTERM -> graceful drain
    docker rename "${NAME}" "${NAME}-previous"
  fi

  if run_container "${new_tag}" && wait_healthy; then
    docker rm -f "${NAME}-previous" >/dev/null 2>&1 || true
    if [[ -n "${old_tag}" && "${old_tag}" != "${new_tag}" ]]; then
      echo "${old_tag}" >"${PREVIOUS_FILE}"
    fi
    echo "${new_tag}" >"${CURRENT_FILE}"
    docker image prune -f >/dev/null 2>&1 || true
    log "OK: ${new_tag} is healthy"
    return 0
  fi

  log "FAILED: ${new_tag} did not become healthy within ${HEALTH_TIMEOUT_S}s - rolling back"
  docker logs --tail 50 "${NAME}" 2>&1 || true
  docker rm -f "${NAME}" >/dev/null 2>&1 || true
  if docker container inspect "${NAME}-previous" >/dev/null 2>&1; then
    docker rename "${NAME}-previous" "${NAME}"
    docker start "${NAME}" >/dev/null
    if wait_healthy; then
      log "restored ${old_tag}"
    else
      log "WARNING: restored ${old_tag} but it is not healthy either"
    fi
  fi
  return 1
}

case "${1:-}" in
  "" | -h | --help)
    sed -n '3,12p' "$0"
    exit 2
    ;;
  --current)
    read_tag "${CURRENT_FILE}"
    ;;
  --rollback)
    prev="$(read_tag "${PREVIOUS_FILE}")"
    [[ -n "${prev}" ]] || { log "no previous tag recorded"; exit 1; }
    deploy "${prev}"
    ;;
  -*)
    echo "unknown option: $1" >&2
    exit 2
    ;;
  *)
    [[ "$1" =~ ^[A-Za-z0-9_.-]{1,128}$ ]] || { echo "invalid tag: $1" >&2; exit 2; }
    deploy "$1"
    ;;
esac
