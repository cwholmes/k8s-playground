#!/usr/bin/env bash
# Drain and remove an OpenYurt edge node from the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl

RUNTIME="$(detect_container_runtime)"
NODE_NAME="${NODE_NAME:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)
      NODE_NAME="$2"
      shift 2
      ;;
    *)
      if [[ -z "${NODE_NAME}" ]]; then
        NODE_NAME="$1"
      fi
      shift
      ;;
  esac
done

if [[ -z "${NODE_NAME}" ]]; then
  log_err "Usage: $0 --name <edge-node-name>"
  exit 1
fi

log_info "Removing OpenYurt edge node '${NODE_NAME}'..."

if kctl get node "${NODE_NAME}" >/dev/null 2>&1; then
  log_info "Draining and deleting Kubernetes node '${NODE_NAME}'..."
  kctl drain "${NODE_NAME}" --ignore-daemonsets --delete-emptydir-data --force --timeout=60s || true
  kctl delete node "${NODE_NAME}" --ignore-not-found=true
fi

if "${RUNTIME}" inspect "${NODE_NAME}" >/dev/null 2>&1; then
  log_info "Removing container '${NODE_NAME}'..."
  "${RUNTIME}" rm -f "${NODE_NAME}" >/dev/null
fi

log_ok "OpenYurt edge node '${NODE_NAME}' removed."
