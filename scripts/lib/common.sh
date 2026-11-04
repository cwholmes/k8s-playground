#!/usr/bin/env bash
set -euo pipefail

# Colors for terminal output
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[1;34m"
readonly COLOR_OK="\033[1;32m"
readonly COLOR_WARN="\033[1;33m"
readonly COLOR_ERR="\033[1;31m"

# Supported edge deployment types/profiles (additional types can be added here later)
readonly SUPPORTED_DEPLOYMENT_TYPES=("openyurt")
readonly DEFAULT_DEPLOYMENT_TYPE="openyurt"

log_info() {
  printf "${COLOR_INFO}[INFO]${COLOR_RESET} %s\n" "$*"
}

log_ok() {
  printf "${COLOR_OK}[OK]${COLOR_RESET}   %s\n" "$*"
}

log_warn() {
  printf "${COLOR_WARN}[WARN]${COLOR_RESET} %s\n" "$*" >&2
}

log_err() {
  printf "${COLOR_ERR}[ERR]${COLOR_RESET}  %s\n" "$*" >&2
}

# Validate and resolve the requested edge deployment type / profile
resolve_deployment_type() {
  local requested="${1:-${EDGE_PROFILE:-${DEPLOYMENT_TYPE:-${DEFAULT_DEPLOYMENT_TYPE}}}}"

  for supported in "${SUPPORTED_DEPLOYMENT_TYPES[@]}"; do
    if [[ "${requested}" == "${supported}" ]]; then
      echo "${requested}"
      return 0
    fi
  done

  log_err "Unsupported edge deployment type/profile: '${requested}'."
  log_err "Currently supported deployment types: ${SUPPORTED_DEPLOYMENT_TYPES[*]}"
  return 1
}

# Detect container runtime (docker or podman)
detect_container_runtime() {
  if [[ -n "${CONTAINER_RUNTIME:-}" ]]; then
    echo "${CONTAINER_RUNTIME}"
    return 0
  fi

  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    echo "docker"
    return 0
  fi

  if command -v podman >/dev/null 2>&1; then
    if [[ ! -d "/lib/modules/$(uname -r)" ]]; then
      log_warn "Running kernel ($(uname -r)) modules directory /lib/modules/$(uname -r) is missing (kernel upgraded without reboot)."
    fi
    export KIND_EXPERIMENTAL_PROVIDER=podman
    echo "podman"
    return 0
  fi

  if command -v docker >/dev/null 2>&1; then
    echo "docker"
    return 0
  fi

  log_err "Neither 'docker' nor 'podman' was found in PATH."
  return 1
}

# Ensure required CLI tools are installed
require_tools() {
  local missing=()
  for tool in "$@"; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      missing+=("${tool}")
    fi
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    log_err "Missing required tools: ${missing[*]}"
    log_err "Run 'mise install' to install all project dependencies."
    exit 1
  fi
}

# Return the kubectl context name for the main kind cluster
kube_context() {
  echo "kind-${CLUSTER_NAME:-k8s-main}"
}

# Wrapper for kubectl targeting the main cluster context
kctl() {
  kubectl --context "$(kube_context)" "$@"
}

# Wait until all pods matching selector in a namespace are Ready
wait_for_pods() {
  local namespace="$1"
  local selector="$2"
  local timeout="${3:-180s}"

  log_info "Waiting for pods (${selector}) in namespace '${namespace}' (timeout: ${timeout})..."
  local retries=30
  while [[ ${retries} -gt 0 ]]; do
    if kctl get pods -n "${namespace}" -l "${selector}" --no-headers 2>/dev/null | grep -q .; then
      break
    fi
    sleep 2
    retries=$((retries - 1))
  done

  kctl wait --for=condition=Ready pod \
    -n "${namespace}" \
    -l "${selector}" \
    --timeout="${timeout}"
}
