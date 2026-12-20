#!/usr/bin/env bash
#
# Demonstrates a zero-downtime rolling update and a rollback on the local k3d
# cluster, while a background loop hammers the Ingress and counts failures.
#
#   ./scripts/k8s-rollout-demo.sh            # 0.1.0 -> 0.2.0 -> rollout undo
#
# Prerequisites: the cluster exists and `make k8s-up` has deployed 0.1.0.
# Paste the output into README "Rolling update and rollback".

set -euo pipefail
# This script runs on the developer's machine, and macOS still ships Bash 3.2,
# which has no inherit_errexit (Bash 4.4+). Enable it where available; nothing
# here depends on it, since every $(...) either cannot fail or ends in || true.
shopt -s inherit_errexit 2>/dev/null || true

readonly NS="devops-task"
readonly DEPLOY="deployment/devops-task"
readonly URL="${URL:-http://devops-task.localtest.me:8081/}"
readonly NEW_TAG="${NEW_TAG:-0.2.0}"

log() { printf '\n\033[1m>>> %s\033[0m\n' "$*"; }

ok_file="$(mktemp)"
fail_file="$(mktemp)"
trap 'rm -f "${ok_file}" "${fail_file}"; kill "${loader_pid:-}" 2>/dev/null || true' EXIT

# Background traffic: one request every 50ms; record status codes.
load() {
  while true; do
    code="$(curl -s -o /dev/null -m 2 -w '%{http_code}' "${URL}" || true)"
    if [[ "${code}" == "200" ]]; then echo . >>"${ok_file}"; else echo "${code}" >>"${fail_file}"; fi
    sleep 0.05
  done
}

report() {
  local ok fail
  ok="$(wc -l <"${ok_file}" | tr -d ' ')"
  fail="$(wc -l <"${fail_file}" | tr -d ' ')"
  printf 'Requests during %s: %s OK, %s failed\n' "$1" "${ok}" "${fail}"
  : >"${ok_file}"
  : >"${fail_file}"
}

log "Current state"
kubectl -n "${NS}" get deploy,pods,hpa -o wide
curl -s "${URL}"; echo

load &
loader_pid=$!

log "Rolling update to devops-task:${NEW_TAG}"
kubectl -n "${NS}" set image "${DEPLOY}" app="devops-task:${NEW_TAG}"
kubectl -n "${NS}" annotate "${DEPLOY}" kubernetes.io/change-cause="upgrade to ${NEW_TAG}" --overwrite
kubectl -n "${NS}" rollout status "${DEPLOY}" --timeout=180s
sleep 3
report "rolling update"
curl -s "${URL}"; echo

log "Rollout history"
kubectl -n "${NS}" rollout history "${DEPLOY}"

log "Rolling back with kubectl rollout undo"
kubectl -n "${NS}" rollout undo "${DEPLOY}"
kubectl -n "${NS}" rollout status "${DEPLOY}" --timeout=180s
sleep 3
report "rollback"
curl -s "${URL}"; echo

log "Final state"
kubectl -n "${NS}" get pods -o wide
