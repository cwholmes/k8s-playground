#!/usr/bin/env bash
set -euo pipefail

# Colors for terminal output
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[1;34m"
readonly COLOR_OK="\033[1;32m"
readonly COLOR_WARN="\033[1;33m"
readonly COLOR_ERR="\033[1;31m"

# Supported edge deployment types/profiles (additional types can be added here later)
readonly SUPPORTED_DEPLOYMENT_TYPES=("openyurt" "istio-tunnel" "wireguard" "skupper" "tailscale" "kubevirt-gpu")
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

  # Allow friendly aliases for multi-cluster profiles
  if [[ "${requested}" == "headscale" ]]; then
    requested="tailscale"
  elif [[ "${requested}" == "kubevirt" ]]; then
    requested="kubevirt-gpu"
  fi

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

# Export KIND_EXPERIMENTAL_PROVIDER=podman in the current shell when podman is the active runtime
if ! { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; } && command -v podman >/dev/null 2>&1; then
  export KIND_EXPERIMENTAL_PROVIDER=podman
fi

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

# Return the active cluster provider ('kind' by default, 'lima' for VM-based profiles like kubevirt-gpu)
cluster_provider() {
  if [[ -n "${CLUSTER_PROVIDER:-}" ]]; then
    echo "${CLUSTER_PROVIDER}"
    return 0
  fi
  local profile="${DEPLOYMENT_TYPE:-${EDGE_PROFILE:-}}"
  if [[ "${profile}" == "kubevirt-gpu" || "${profile}" == "kubevirt" ]]; then
    echo "lima"
    return 0
  fi
  echo "kind"
}

# Return the kubectl context name for the main cluster
kube_context() {
  if [[ -n "${KUBE_CONTEXT:-}" ]]; then
    echo "${KUBE_CONTEXT}"
    return 0
  fi
  local cluster="${CLUSTER_NAME:-k8s-main}"
  if [[ "$(cluster_provider)" == "lima" ]]; then
    echo "lima-${cluster}"
  else
    echo "kind-${cluster}"
  fi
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

# Build the conn-tester container image locally
build_conn_tester_image() {
  local runtime
  runtime="$(detect_container_runtime)"
  local repo_root
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  local image="${CONN_TESTER_IMAGE:-conn-tester:latest}"

  log_info "Building connectivity tester image '${image}' from apps/conn-tester..."
  "${runtime}" build -t "${image}" "${repo_root}/apps/conn-tester"
}

# Load a local container image into a specific kind node container's containerd
load_image_to_node() {
  local node_container="$1"
  local image="${2:-${CONN_TESTER_IMAGE:-conn-tester:latest}}"
  local runtime
  runtime="$(detect_container_runtime)"

  log_info "Loading image '${image}' into node container '${node_container}'..."
  "${runtime}" save "${image}" | "${runtime}" exec -i "${node_container}" ctr --namespace=k8s.io images import - >/dev/null
}

# Load a local container image into a Lima VM's containerd (k8s.io namespace)
load_image_to_lima_vm() {
  local vm_name="$1"
  local image="$2"
  local runtime
  runtime="$(detect_container_runtime)"

  log_info "Loading image '${image}' into Lima VM '${vm_name}'..."
  "${runtime}" save "${image}" | limactl shell "${vm_name}" sudo ctr --namespace=k8s.io images import - >/dev/null
}

# Check if a Lima VM exists
lima_vm_exists() {
  local vm_name="$1"
  limactl list -q 2>/dev/null | grep -qx "${vm_name}"
}

# Return the IPv4 address of a Lima VM on the lima:user-v2 inter-VM network (or primary IP)
lima_vm_ip() {
  local vm_name="$1"
  limactl shell "${vm_name}" sh -c '
    ip -4 -o addr show dev lima0 2>/dev/null | awk "{print \$4}" | cut -d/ -f1 | head -n1
  ' | tr -d '\r\n'
}

# Merge a Lima VM's exported kubeconfig into ~/.kube/config under a deterministic context name
merge_lima_kubeconfig() {
  local vm_name="$1"
  local context_name="$2"
  local api_port="${3:-}"
  local host_kubeconfig="${HOME}/.kube/config"
  mkdir -p "${HOME}/.kube"

  local vm_dir
  vm_dir="$(limactl list "${vm_name}" --format '{{.Dir}}')"
  local src_kubeconfig="${vm_dir}/copied-from-guest/kubeconfig.yaml"
  if [[ ! -f "${src_kubeconfig}" ]]; then
    log_err "Expected Lima kubeconfig not found at ${src_kubeconfig}"
    return 1
  fi

  local tmp_cfg
  tmp_cfg="$(mktemp)"
  cp "${src_kubeconfig}" "${tmp_cfg}"

  if [[ -n "${api_port}" ]]; then
    sed -i.bak -E "s|server: https://[^:]+:[0-9]+|server: https://127.0.0.1:${api_port}|g" "${tmp_cfg}"
    rm -f "${tmp_cfg}.bak"
  fi

  # Rename cluster, user, and context so multiple Lima clusters coexist cleanly in ~/.kube/config
  local orig_cluster orig_user orig_ctx
  orig_ctx="$(KUBECONFIG="${tmp_cfg}" kubectl config current-context)"
  orig_cluster="$(KUBECONFIG="${tmp_cfg}" kubectl config view -o jsonpath="{.contexts[?(@.name==\"${orig_ctx}\")].context.cluster}")"
  orig_user="$(KUBECONFIG="${tmp_cfg}" kubectl config view -o jsonpath="{.contexts[?(@.name==\"${orig_ctx}\")].context.user}")"

  sed -i.bak \
    -e "s|name: ${orig_cluster}$|name: ${context_name}|g" \
    -e "s|cluster: ${orig_cluster}$|cluster: ${context_name}|g" \
    -e "s|name: ${orig_user}$|name: ${context_name}-admin|g" \
    -e "s|user: ${orig_user}$|user: ${context_name}-admin|g" \
    -e "s|name: ${orig_ctx}$|name: ${context_name}|g" \
    -e "s|current-context: ${orig_ctx}$|current-context: ${context_name}|g" \
    "${tmp_cfg}"
  rm -f "${tmp_cfg}.bak"

  if [[ -f "${host_kubeconfig}" ]]; then
    local merged_cfg
    merged_cfg="$(mktemp)"
    kubectl config delete-context "${context_name}" >/dev/null 2>&1 || true
    kubectl config delete-cluster "${context_name}" >/dev/null 2>&1 || true
    kubectl config delete-user "${context_name}-admin" >/dev/null 2>&1 || true
    KUBECONFIG="${host_kubeconfig}:${tmp_cfg}" kubectl config view --flatten > "${merged_cfg}"
    mv "${merged_cfg}" "${host_kubeconfig}"
    chmod 600 "${host_kubeconfig}"
  else
    mv "${tmp_cfg}" "${host_kubeconfig}"
    chmod 600 "${host_kubeconfig}"
    return 0
  fi

  rm -f "${tmp_cfg}"
}

# Remove a Lima cluster's entries from ~/.kube/config
remove_lima_kubeconfig() {
  local context_name="$1"
  kubectl config delete-context "${context_name}" >/dev/null 2>&1 || true
  kubectl config delete-cluster "${context_name}" >/dev/null 2>&1 || true
  kubectl config delete-user "${context_name}-admin" >/dev/null 2>&1 || true
}

# Build conn-tester image (if needed) and load it into all running nodes of the main cluster
ensure_conn_tester_image_loaded() {
  local cluster_name="${CLUSTER_NAME:-k8s-main}"
  local image="${CONN_TESTER_IMAGE:-conn-tester:latest}"
  local runtime
  runtime="$(detect_container_runtime)"

  if ! "${runtime}" image inspect "${image}" >/dev/null 2>&1; then
    build_conn_tester_image
  fi

  if [[ "$(cluster_provider)" == "lima" ]]; then
    local vm
    for vm in $(limactl list -q 2>/dev/null | grep -E "^${cluster_name}(-worker-[0-9]+)?$" || true); do
      load_image_to_lima_vm "${vm}" "${image}"
    done
    return 0
  fi

  local node
  for node in $("${runtime}" ps --filter "label=io.x-k8s.kind.cluster=${cluster_name}" --format '{{.Names}}'); do
    load_image_to_node "${node}" "${image}"
  done
}

# Build the mock-gpu-plugin container image locally
build_mock_gpu_plugin_image() {
  local runtime
  runtime="$(detect_container_runtime)"
  local repo_root
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  local image="${MOCK_GPU_PLUGIN_IMAGE:-mock-gpu-plugin:latest}"

  log_info "Building mock-gpu-plugin image '${image}' from apps/mock-gpu-plugin..."
  "${runtime}" build -t "${image}" "${repo_root}/apps/mock-gpu-plugin"
}

# Build mock-gpu-plugin image (if needed) and load it into all nodes of a cluster
ensure_mock_gpu_plugin_image_loaded() {
  local cluster_name="${1:-${CLUSTER_NAME:-k8s-main}}"
  local image="${MOCK_GPU_PLUGIN_IMAGE:-mock-gpu-plugin:latest}"
  local runtime
  runtime="$(detect_container_runtime)"

  if ! "${runtime}" image inspect "${image}" >/dev/null 2>&1; then
    build_mock_gpu_plugin_image
  fi

  if [[ "$(cluster_provider)" == "lima" ]]; then
    local vm
    for vm in $(limactl list -q 2>/dev/null | grep -E "^${cluster_name}(-worker-[0-9]+)?$" || true); do
      load_image_to_lima_vm "${vm}" "${image}"
    done
    return 0
  fi

  local node
  for node in $("${runtime}" ps --filter "label=io.x-k8s.kind.cluster=${cluster_name}" --format '{{.Names}}'); do
    load_image_to_node "${node}" "${image}"
  done
}

# Build the wg-tunnel container image locally (supports WG_TUNNEL_IMPL=go or WG_TUNNEL_IMPL=c)
build_wg_tunnel_image() {
  local runtime
  runtime="$(detect_container_runtime)"
  local repo_root
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  local image="${WG_TUNNEL_IMAGE:-wg-tunnel:latest}"
  local impl="${WG_TUNNEL_IMPL:-go}"
  local app_dir="apps/wg-tunnel"
  if [[ "${impl}" == "c" ]]; then
    app_dir="apps/wg-tunnel-c"
  fi

  log_info "Building WireGuard L3 tunnel image '${image}' (impl=${impl}) from ${app_dir}..."
  "${runtime}" build --label "io.k8s-playground.wg-tunnel-impl=${impl}" -t "${image}" "${repo_root}/${app_dir}"
}

# Build wg-tunnel image (if needed) and load it into all running nodes of a cluster
ensure_wg_tunnel_image_loaded() {
  local cluster_name="${1:-${CLUSTER_NAME:-k8s-main}}"
  local image="${WG_TUNNEL_IMAGE:-wg-tunnel:latest}"
  local impl="${WG_TUNNEL_IMPL:-go}"
  local runtime
  runtime="$(detect_container_runtime)"

  local current_impl=""
  if "${runtime}" image inspect "${image}" >/dev/null 2>&1; then
    current_impl="$("${runtime}" image inspect -f '{{index .Config.Labels "io.k8s-playground.wg-tunnel-impl"}}' "${image}" 2>/dev/null || true)"
  fi

  if [[ "${current_impl}" != "${impl}" ]]; then
    build_wg_tunnel_image
  fi

  if [[ "$(cluster_provider)" == "lima" ]]; then
    local vm
    for vm in $(limactl list -q 2>/dev/null | grep -E "^${cluster_name}(-worker-[0-9]+)?$" || true); do
      load_image_to_lima_vm "${vm}" "${image}"
    done
    return 0
  fi

  local node
  for node in $("${runtime}" ps --filter "label=io.x-k8s.kind.cluster=${cluster_name}" --format '{{.Names}}'); do
    load_image_to_node "${node}" "${image}"
  done
}
