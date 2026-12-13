#!/usr/bin/env bash
# Shared helpers for the DPF installer. Source this file; do not execute it.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "ERROR: scripts/lib.sh is a library" >&2
  exit 1
fi

if [[ -n "${DPF_LIB_LOADED:-}" ]]; then
  return 0
fi
DPF_LIB_LOADED=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFESTS_DIR="${ROOT}/manifests"
GENERATED_DIR="${ROOT}/generated/manifests"

ENV_VARS=(
  HOST_CLUSTER_API
  BASE_DOMAIN
  NODES_MTU
  OVN_MTU
  TARGETCLUSTER_API_SERVER_PORT
  FLANNEL_POD_CIDR
  NUM_VFS
  BFB_URL
  BFB_ATF
  BFB_BSP
  BFB_DOCA
  BFB_UEFI
  BFB_NIC_FW
  BFB_BMC_FW
  OVN_MTU
  OVN_POD_NETWORK
  OVN_SERVICE_NETWORK
  VTEP_CIDR
  DPU_HOST_CIDR
  HOSTED_CLUSTER_NAME
  CLUSTERS_NAMESPACE
  ETCD_STORAGE_CLASS
  OCP_RELEASE_IMAGE
  HOSTED_CONTROL_PLANE_AVAILABILITY
  PULL_SECRET_NAME
  SSH_KEY_SECRET_NAME
  HOSTED_CLUSTER_VIP
  WORKER_NAME
  BMC_USER
  BMC_PASSWORD
  BOOT_MAC
  ROOT_DEVICE
  BMC_IP
  GITOPS_OPERATOR_CHANNEL
  GITOPS_OPERATOR_CSV
  CERT_MANAGER_OPERATOR_CSV
  METALLB_OPERATOR_CSV
  ZT_DPU_DISCOVERY_NAME
  ZT_DPU_BMC_IP_RANGE_START
  ZT_DPU_BMC_IP_RANGE_END
  ZT_DPU_BMC_ROOT_PASSWORD
  ZT_HBN_POOL1_CIDR
  ZT_HBN_POOL2_CIDR
  ZT_HBN_LOOPBACK_CIDR
  ZT_CONTROL_PLANE_MTU
  HBN_HELM_REPO_URL
  HBN_HELM_CHART_VERSION
  HBN_IMAGE_REPO
  HBN_IMAGE_TAG
  SKIP_DPU_NODE_DISCOVERY
  DPU_SERIAL
  DPU_SERIAL_NUMBER
  DPU_BMC_IP
  DPU_VALUES
  DPU_AGENT_CREDENTIAL_BLOCK
  KATA_RUNTIME_CLASS
  KATA_WORKER_ROLE
  KATA_RHCOS_LAYER_IMAGE
  KATA_TEST_REPLICAS
  SRIOV_PF0_REGULAR_START
  SRIOV_PF0_END
  SRIOV_PF1_END
  KATA_SRIOV_POOL
)

log() {
  printf '==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

# Mirrors all script output (stdout and stderr) to a per-run log file under
# generated/logs/ while leaving the console output unchanged. The first
# caller in a process tree wins: install.sh starts one log for the whole
# install and exports DPF_LOG_FILE, so every phase script it invokes sees the
# variable and skips starting its own; a phase run on its own (`make
# preflight`, ...) writes its own file. Best effort: without tee, or when
# generated/logs cannot be created, output is simply not mirrored.
start_logging() {
  local name="${1:-phase}"
  [[ -n "${DPF_LOG_FILE:-}" ]] && return 0
  command -v tee >/dev/null 2>&1 || return 0
  local dir="${ROOT}/generated/logs"
  mkdir -p "$dir" 2>/dev/null || return 0
  chmod 700 "$dir" 2>/dev/null || true
  export DPF_LOG_FILE="${dir}/${name}-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee -a -- "$DPF_LOG_FILE") 2>&1
  log "Mirroring output to ${DPF_LOG_FILE}"
}

strip_quotes() {
  local value="$1"
  if [[ "$value" == \"*\" ]]; then
    value="${value:1:${#value}-2}"
  elif [[ "$value" == \'*\' ]]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s' "$value"
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Drop ambient values so a shell KUBECONFIG or CLUSTER_NAME cannot retarget the install.
MANAGED_VARS=(
  "${ENV_VARS[@]}"
  KUBECONFIG OPENSHIFT_PULL_SECRET SSH_KEY
  CLUSTER_NAME HOSTED_OPENSHIFT_VERSION WORKER_COUNT
  DPU_WORKER_CONFIG_CHART DPU_WORKER_CONFIG_VERSION
  MAINTENANCE_OPERATOR_CHART MAINTENANCE_OPERATOR_VERSION
  DPF_HELM_REPO DPF_VERSION
  OVN_TEMPLATE_CHART_URL OVN_CHART_VERSION
  KATA_ENABLED KATA_NAD_NAME KATA_INJECTOR_RESOURCE_NAME
  KATA_NUM_VFS KATA_SRIOV_POOL_NAME KATA_SKIP_RHCOS_LAYER
  DPF_HCP_PROVISIONER_CHART DPF_HCP_PROVISIONER_VERSION \
  DPF_HCP_PROVISIONER_IMAGE_REPO DPF_HCP_PROVISIONER_IMAGE_TAG
  GRAFANA_OPERATOR_CHART GRAFANA_OPERATOR_VERSION
  HELM_TIMEOUT WAIT_SHORT WAIT_MEDIUM WAIT_CONDITIONS WAIT_HOSTED
  WORKER_JOIN_TIMEOUT DPU_READY_TIMEOUT APPLY_RETRIES
  DPF_DEPLOYMENT_MODE ZT_DPU_DISCOVERY_MODE
  HT_AUTO_POWER_CYCLE
  PREFLIGHT_STRICT_ARTIFACTS
  DPU_AGENT_BOOTSTRAP_CREDENTIAL
)

load_env() {
  local env_file="${ROOT}/.env"
  local line key value v
  [[ -f "$env_file" ]] || die "Missing ${env_file}. Copy .env.example to .env and edit it."

  for v in "${MANAGED_VARS[@]}"; do
    unset "$v"
  done
  for v in $(compgen -e); do
    if [[ "$v" =~ ^WORKER_[0-9]+_ ]]; then
      unset "$v"
    fi
    if [[ "$v" =~ ^DPU[1-9][0-9]*_(SERIAL|BMC_IP|HOST|OOB_IP)$ ]]; then
      unset "$v"
    fi
  done

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="$(trim "${line%$'\r'}")"
    [[ "$line" =~ ^# ]] && continue
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || die "Invalid .env line: ${line}"
    key="${line%%=*}"
    value="$(trim "$(strip_quotes "$(trim "${line#*=}")")")"
    export "$key=$value"
  done <"$env_file"

  normalize_dpu_serials
}

apply_derived() {
  if [[ -n "${CLUSTER_NAME:-}" && -n "${BASE_DOMAIN:-}" ]]; then
    : "${HOST_CLUSTER_API:=api.${CLUSTER_NAME}.${BASE_DOMAIN}}"
  fi
  if [[ -n "${HOSTED_OPENSHIFT_VERSION:-}" ]]; then
    : "${OCP_RELEASE_IMAGE:=quay.io/openshift-release-dev/ocp-release:${HOSTED_OPENSHIFT_VERSION}-multi}"
  fi
  : "${KATA_ENABLED:=false}"
  export HOST_CLUSTER_API OCP_RELEASE_IMAGE KATA_ENABLED

  case "$KATA_ENABLED" in
    true | false) ;;
    *) die "KATA_ENABLED must be 'true' or 'false' (got '${KATA_ENABLED}')" ;;
  esac

  # Whether preflight fails the install when it cannot validate an
  # in-cluster-verifiable artifact pin (OLM operator CSVs through
  # PackageManifests). An unreadable catalog also means subscriptions
  # cannot resolve into InstallPlans, so continuing guarantees a
  # platform-phase timeout; strict is the safe default.
  : "${PREFLIGHT_STRICT_ARTIFACTS:=true}"
  export PREFLIGHT_STRICT_ARTIFACTS
  case "$PREFLIGHT_STRICT_ARTIFACTS" in
    true | false) ;;
    *) die "PREFLIGHT_STRICT_ARTIFACTS must be 'true' or 'false' (got '${PREFLIGHT_STRICT_ARTIFACTS}')" ;;
  esac

  require_vars \
    TARGETCLUSTER_API_SERVER_PORT CLUSTERS_NAMESPACE \
    PULL_SECRET_NAME SSH_KEY_SECRET_NAME WORKER_COUNT \
    DPU_WORKER_CONFIG_CHART DPU_WORKER_CONFIG_VERSION \
    MAINTENANCE_OPERATOR_CHART MAINTENANCE_OPERATOR_VERSION \
    DPF_HELM_REPO DPF_VERSION DPF_DEPLOYMENT_MODE \
    OVN_TEMPLATE_CHART_URL OVN_CHART_VERSION OVN_POD_NETWORK OVN_SERVICE_NETWORK \
    DPF_HCP_PROVISIONER_CHART DPF_HCP_PROVISIONER_VERSION \
    GRAFANA_OPERATOR_CHART GRAFANA_OPERATOR_VERSION \
    GITOPS_OPERATOR_CHANNEL GITOPS_OPERATOR_CSV \
    CERT_MANAGER_OPERATOR_CSV METALLB_OPERATOR_CSV \
    BFB_ATF BFB_BSP BFB_DOCA BFB_UEFI \
    HELM_TIMEOUT WAIT_SHORT WAIT_MEDIUM WAIT_CONDITIONS WAIT_HOSTED \
    WORKER_JOIN_TIMEOUT DPU_READY_TIMEOUT APPLY_RETRIES

  case "$DPF_DEPLOYMENT_MODE" in
    host-trusted | zero-trust) ;;
    *) die "DPF_DEPLOYMENT_MODE must be 'host-trusted' or 'zero-trust' (got '${DPF_DEPLOYMENT_MODE}')" ;;
  esac
  require_hosted_openshift_version_format

  # DPU agents request their first client certificate either with a
  # kube-apiserver bootstrap token (BootstrapToken, the DPF default; needs the
  # kube-apiserver bootstrap-token-auth patch dpf.sh applies) or with a
  # short-lived token for a per-DPU ServiceAccount (ServiceAccountToken, newer
  # DPF builds such as the openshift-dpf ocp-workarounds stacks; no patch
  # needed). Only stacks whose DPFOperatorConfig CRD has
  # provisioningController.dpuAgentBootstrapCredential support the latter;
  # the field is absent from GA v30.0.0, where the API server would prune it.
  case "${DPU_AGENT_BOOTSTRAP_CREDENTIAL:-BootstrapToken}" in
    BootstrapToken)
      DPU_AGENT_CREDENTIAL_BLOCK=""
      ;;
    ServiceAccountToken)
      DPU_AGENT_CREDENTIAL_BLOCK="    dpuAgentBootstrapCredential: ServiceAccountToken
"
      ;;
    *)
      die "DPU_AGENT_BOOTSTRAP_CREDENTIAL must be 'BootstrapToken' or 'ServiceAccountToken' (got '${DPU_AGENT_BOOTSTRAP_CREDENTIAL}')"
      ;;
  esac
  export DPU_AGENT_BOOTSTRAP_CREDENTIAL DPU_AGENT_CREDENTIAL_BLOCK

  resolve_path_var KUBECONFIG
  resolve_path_var OPENSHIFT_PULL_SECRET
  resolve_path_var SSH_KEY
}

resolve_path_var() {
  local name="$1"
  local value="${!name:-}"
  [[ -n "$value" ]] || return 0
  if [[ "$value" != /* ]]; then
    value="${ROOT}/${value}"
  fi
  export "$name=$value"
}

build_envsubst_format() {
  local v fmt=""
  for v in "${ENV_VARS[@]}"; do
    fmt+=" \${${v}}"
  done
  ENVSUBST_FORMAT="${fmt# }"
}

require_cmds() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "Required command not found: ${c}"
  done
}

require_vars() {
  local v missing=()
  for v in "$@"; do
    if [[ -z "${!v:-}" ]]; then
      missing+=("$v")
    fi
  done
  if ((${#missing[@]} > 0)); then
    die "Missing or empty in .env: ${missing[*]}"
  fi
}

require_file() {
  local path="$1"
  local label="$2"
  [[ -f "$path" ]] || die "${label} not found: ${path}"
}

require_cluster() {
  require_vars KUBECONFIG
  require_file "$KUBECONFIG" "KUBECONFIG"
  export KUBECONFIG
}

require_seconds() {
  local name="$1"
  [[ "${!name}" =~ ^[0-9]+$ ]] || die "${name} must be a number of seconds (got '${!name}')"
}

require_common() {
  require_vars \
    KUBECONFIG OPENSHIFT_PULL_SECRET SSH_KEY \
    CLUSTER_NAME BASE_DOMAIN HOST_CLUSTER_API \
    HOSTED_OPENSHIFT_VERSION OCP_RELEASE_IMAGE \
    VTEP_CIDR NUM_VFS NODES_MTU OVN_MTU \
    DPU_HOST_CIDR FLANNEL_POD_CIDR BFB_URL \
    HOSTED_CLUSTER_NAME CLUSTERS_NAMESPACE ETCD_STORAGE_CLASS HOSTED_CLUSTER_VIP \
    PULL_SECRET_NAME SSH_KEY_SECRET_NAME \
    DPU_WORKER_CONFIG_VERSION MAINTENANCE_OPERATOR_VERSION \
    DPF_HELM_REPO DPF_VERSION OVN_CHART_VERSION DPF_HCP_PROVISIONER_VERSION \
    GITOPS_OPERATOR_CHANNEL GITOPS_OPERATOR_CSV \
    CERT_MANAGER_OPERATOR_CSV METALLB_OPERATOR_CSV \
    TARGETCLUSTER_API_SERVER_PORT
  require_seconds WAIT_SHORT
  require_seconds WAIT_MEDIUM
  require_seconds WAIT_CONDITIONS
  require_seconds WAIT_HOSTED
  require_seconds WORKER_JOIN_TIMEOUT
  require_seconds DPU_READY_TIMEOUT
  require_cluster
  require_file "$OPENSHIFT_PULL_SECRET" "OPENSHIFT_PULL_SECRET"
  require_file "$SSH_KEY" "SSH_KEY"
  grep -q '"auths"' "$OPENSHIFT_PULL_SECRET" \
    || die "OPENSHIFT_PULL_SECRET does not look like a docker config JSON: ${OPENSHIFT_PULL_SECRET}"
  grep -Eq '^(ssh-|ecdsa-)' "$SSH_KEY" \
    || die "SSH_KEY does not look like a public key: ${SSH_KEY}"
  [[ "$WORKER_COUNT" =~ ^[0-9]+$ ]] || die "WORKER_COUNT must be a number"
  require_nodes_mtu
}

# Tested OpenShift version-skew combinations. HyperShift supports running a
# hosted cluster on a different OCP version than the management cluster, but
# this installer's bundle (DPF version, BFB/DOCA, the OVN injector chart) has
# only been validated against the pairs below. Key is the management
# cluster's major.minor; value is a space-separated list of hosted
# major.minor versions tested against that management version. Add a row
# only after NVIDIA/QE validate the combination against this bundle. See the
# "Hosted and management OpenShift versions" section in README.md.
declare -A VERSION_SKEW_MATRIX=(
  ["4.22"]="4.22"
)

# Reduces a full x.y.z OpenShift version to its major.minor.
minor_version() {
  local v="$1" maj min patch
  IFS='.' read -r maj min patch <<<"$v"
  printf '%s.%s' "$maj" "$min"
}

require_hosted_openshift_version_format() {
  [[ "${HOSTED_OPENSHIFT_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "HOSTED_OPENSHIFT_VERSION must be a full OpenShift version x.y.z (got '${HOSTED_OPENSHIFT_VERSION:-}')"
}

# Confirms the configured hosted cluster version is a tested pairing with the
# management cluster's running version. Requires oc to already be
# authenticated against the management cluster (preflight runs this after
# `oc whoami`).
require_version_skew() {
  local mgmt_version mgmt_minor hosted_minor allowed
  require_hosted_openshift_version_format
  mgmt_version="$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null)" \
    || die "Could not read the management cluster's OpenShift version (oc get clusterversion version)"
  [[ -n "$mgmt_version" ]] || die "Management cluster OpenShift version is empty"
  mgmt_minor="$(minor_version "$mgmt_version")"
  hosted_minor="$(minor_version "$HOSTED_OPENSHIFT_VERSION")"
  allowed="${VERSION_SKEW_MATRIX[$mgmt_minor]:-}"
  [[ -n "$allowed" ]] \
    || die "Management cluster is running OpenShift ${mgmt_version} (${mgmt_minor}), which has no tested hosted-cluster versions in VERSION_SKEW_MATRIX (scripts/lib.sh). See README.md 'Hosted and management OpenShift versions'."
  [[ " ${allowed} " == *" ${hosted_minor} "* ]] \
    || die "HOSTED_OPENSHIFT_VERSION=${HOSTED_OPENSHIFT_VERSION} (${hosted_minor}) is not a tested pairing with management cluster OpenShift ${mgmt_version} (${mgmt_minor}). Tested hosted versions for management ${mgmt_minor}: ${allowed}. See README.md 'Hosted and management OpenShift versions'."
  log "Version skew ok: management OpenShift ${mgmt_version}, hosted OpenShift ${HOSTED_OPENSHIFT_VERSION}"
}

# NODES_MTU selects which DPUFlavor to apply.
require_nodes_mtu() {
  case "${NODES_MTU:-}" in
    9000|1500) ;;
    *) die "NODES_MTU must be 9000 or 1500 (got '${NODES_MTU:-}')" ;;
  esac
}

dpuflavor_manifest() {
  if is_zero_trust; then
    printf '%s\n' "dpu-services/zero-trust/dpuflavor.yaml"
    return 0
  fi
  require_nodes_mtu
  printf '%s\n' "dpu-services/dpuflavor-${NODES_MTU}.yaml"
}

dpfoperatorconfig_manifest() {
  if is_zero_trust; then
    printf '%s\n' "dpf/zero-trust/dpfoperatorconfig.yaml"
  else
    printf '%s\n' "dpf/dpfoperatorconfig.yaml"
  fi
}

require_workers() {
  local i field name
  # Zero Trust never provisions a BareMetalHost; WORKER_* variables are unused.
  if is_zero_trust; then
    return 0
  fi
  if [[ "$WORKER_COUNT" == "0" ]]; then
    return 0
  fi
  require_vars WORKER_NAME BMC_IP BMC_USER BMC_PASSWORD BOOT_MAC ROOT_DEVICE
  for ((i = 2; i <= WORKER_COUNT; i++)); do
    for field in NAME BMC_IP BMC_USER BMC_PASSWORD BOOT_MAC ROOT_DEVICE; do
      name="WORKER_${i}_${field}"
      [[ -n "${!name:-}" ]] || die "Missing ${name} in .env (WORKER_COUNT=${WORKER_COUNT})"
    done
  done
}

require_install_vars() {
  require_common
  require_workers
}

####################################################################
# Kata helpers
#
# Kata support spans three phases: injector (runtime-class mapping on the
# OVN resource injector webhook), dpu-services (a dedicated SR-IOV VF pool),
# and kata (OSC operator, KataConfig, MachineConfigs, RuntimeClass). All are
# host-trusted only. See README.md "Kata support".
####################################################################

require_kata_vars() {
  require_vars KATA_RUNTIME_CLASS KATA_NAD_NAME KATA_INJECTOR_RESOURCE_NAME \
    KATA_NUM_VFS KATA_SRIOV_POOL_NAME KATA_RHCOS_LAYER_IMAGE KATA_TEST_REPLICAS
  : "${KATA_SKIP_RHCOS_LAYER:=false}"
  export KATA_SKIP_RHCOS_LAYER
  case "$KATA_SKIP_RHCOS_LAYER" in
    true | false) ;;
    *) die "KATA_SKIP_RHCOS_LAYER must be 'true' or 'false' (got '${KATA_SKIP_RHCOS_LAYER}')" ;;
  esac
  [[ "$KATA_NUM_VFS" =~ ^[1-9][0-9]*$ ]] || die "KATA_NUM_VFS must be a positive integer (got '${KATA_NUM_VFS}')"
  [[ "$KATA_TEST_REPLICAS" =~ ^[0-9]+$ ]] || die "KATA_TEST_REPLICAS must be a non-negative integer (got '${KATA_TEST_REPLICAS}')"
}

# DPU hosts are in MCP worker-dpu even when the management cluster is SNO.
kata_worker_role() {
  if oc get mcp worker-dpu >/dev/null 2>&1; then
    printf 'worker-dpu\n'
  else
    printf 'worker\n'
  fi
}

# Fails when the discovered DPU hardware is outside the envelope the NVIDIA
# DPF Operator documentation supports: exactly one dual-port BlueField-3 DPU
# (B3240, B3220, or B3210) per worker node. Multi-DPU hosts are documented
# as not supported, and single-port SKUs (e.g. B3140L) are not in the
# supported model list. No-op when nothing is discovered yet: fresh installs
# have no DPUDevices at preflight or render time, so the workers phase runs
# this continuously, where discovery first appears.
#
# The port count comes from the dpudevice-num-of-pfs label the dpu-detector
# sets in host-trusted mode. Zero Trust disables the dpu-detector, so there
# the count is read through the DPU's own BMC (Redfish Ports collection,
# counting the eth* network ports and ignoring the BMC's oob0 port); only
# positive evidence of a non-dual-port DPU fails, and an unreachable BMC is
# a warning, like check_dpu_hardware_bmc.
validate_dpu_hardware() {
  local out line name node ports bmc_ip
  local -A per_node=()
  command -v oc >/dev/null 2>&1 || return 0
  out="$(oc get dpudevices -n dpf-operator-system \
    -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.provisioning\.dpu\.nvidia\.com/dpunode-name}={.metadata.labels.provisioning\.dpu\.nvidia\.com/dpudevice-num-of-pfs}={.metadata.labels.provisioning\.dpu\.nvidia\.com/dpudevice-bmc-ip}{"\n"}{end}' 2>/dev/null)" || return 0
  [[ -n "$out" ]] || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    name="${line%%=*}"
    line="${line#*=}"
    node="${line%%=*}"
    line="${line#*=}"
    ports="${line%%=*}"
    bmc_ip="${line##*=}"
    per_node["$node"]=$(( ${per_node["$node"]:-0} + 1 ))
    if [[ "$ports" == "2" ]]; then
      continue
    fi
    if ! is_zero_trust; then
      die "DPU ${name} on node ${node} reports ${ports:-an unknown} port count (dpudevice-num-of-pfs). Only dual-port BlueField-3 DPUs are supported (B3240, B3220, or B3210); single-port SKUs such as B3140L are outside the supported model list. Replace the DPU with a supported model."
    fi
    if [[ -z "$bmc_ip" || -z "${ZT_DPU_BMC_ROOT_PASSWORD:-}" ]]; then
      log "WARNING: DPU ${name} on node ${node} has no port count yet (no dpudevice-num-of-pfs label); skipping its port check"
      continue
    fi
    ports="$(dpu_bmc_network_port_count "$bmc_ip" || true)"
    if [[ -z "$ports" ]]; then
      log "WARNING: the network port count of DPU ${name} (BMC ${bmc_ip}) could not be read; skipping its port check"
      continue
    fi
    if [[ "$ports" != "2" ]]; then
      die "DPU ${name} on node ${node} reports ${ports} network port(s) through its BMC (Redfish Ports collection). Only dual-port BlueField-3 DPUs are supported (B3240, B3220, or B3210); single-port SKUs such as B3140L are outside the supported model list. Replace the DPU with a supported model."
    fi
    log "DPU ${name} on node ${node} has ${ports} network ports through its BMC"
  done <<<"$out"
  for node in "${!per_node[@]}"; do
    if (( per_node["$node"] > 1 )); then
      die "Node ${node} has ${per_node["$node"]} discovered DPUs. The DPF documentation requires exactly one DPU per worker node (multi-DPU hosts are not supported). Remove the extra DPUs from this host."
    fi
  done
  return 0
}

# Pre-install DPU hardware check through a worker's BMC (Redfish). The DPF
# documentation supports exactly one dual-port BlueField-3 DPU (B3240, B3220,
# or B3210) per worker node, so this fails before anything is installed when
# the BMC's PCIe inventory lists more than one BlueField-3 (it counts
# physically present DPUs, including faulty ones) or the network adapter
# inventory reports a port count other than two. Best effort: skipped with
# a warning when curl is unavailable, the BMC is unreachable, or it does not
# expose these Redfish inventories; the workers phase enforces the same
# rules against DPF discovery as the backstop. Read failures of any kind
# (BMC unreachable, rejected credentials, missing or partially unreadable
# inventories) never abort the install: they log a warning and skip. Only
# positive evidence of unsupported hardware fails preflight.
check_dpu_hardware_bmc() {
  local bmc_ip="$1" bmc_user="$2" bmc_password="$3"
  command -v curl >/dev/null 2>&1 || { log "WARNING: curl not found; skipping the BMC DPU hardware check"; return 0; }
  local rf=(-s -k -f -u "${bmc_user}:${bmc_password}" --connect-timeout 5 --max-time 15)
  local out chassis_list candidate detail ch="" pcie_col dev id bus buses="" count=0
  local adapters adapter ports serial fw dev_failed=0 adapter_failed=0
  out="$(curl "${rf[@]}" "https://${bmc_ip}/redfish/v1/Chassis" 2>/dev/null)" || true
  if [[ -z "$out" ]]; then
    log "WARNING: BMC ${bmc_ip} did not answer Redfish (unreachable, or the credentials were rejected); skipping the BMC DPU hardware check"
    return 0
  fi
  chassis_list="$(grep -o '"/redfish/v1/Chassis/[^"?]*"' <<<"$out" | tr -d '"')"
  while IFS= read -r candidate; do
    [[ -n "$candidate" ]] || continue
    if pcie_col="$(curl "${rf[@]}" "https://${bmc_ip}${candidate}/PCIeDevices" 2>/dev/null)" \
      && grep -q '/PCIeDevices/' <<<"$pcie_col"; then
      ch="$candidate"
      break
    fi
  done <<<"$chassis_list"
  if [[ -z "$ch" ]]; then
    log "WARNING: BMC ${bmc_ip} does not expose a Redfish PCIe inventory; skipping the BMC DPU hardware check"
    return 0
  fi
  # One BlueField-3 per PCIe function group (bus prefix of the device id).
  while IFS= read -r dev; do
    [[ -n "$dev" ]] || continue
    if ! detail="$(curl "${rf[@]}" "https://${bmc_ip}${dev}" 2>/dev/null)"; then
      dev_failed=1
      continue
    fi
    grep -qi 'bluefield' <<<"$detail" || continue
    id="${dev##*/}"
    bus="${id%-*}"
    if [[ " $buses " != *" $bus "* ]]; then
      buses+=" $bus"
      count=$((count + 1))
    fi
  done < <(grep -o '"/redfish/v1/Chassis/[^"]*/PCIeDevices/[^"]*"' <<<"$pcie_col" | tr -d '"')
  if (( dev_failed )); then
    log "WARNING: the PCIe inventory of BMC ${bmc_ip} could not be read completely; the DPU count may be understated and the workers phase re-verifies it"
    (( count > 0 )) || return 0
  fi
  if (( count == 0 )); then
    die "The PCIe inventory of BMC ${bmc_ip} lists no BlueField DPU. This install expects exactly one dual-port BlueField-3 per worker node."
  fi
  if (( count > 1 )); then
    die "The PCIe inventory of BMC ${bmc_ip} lists ${count} BlueField DPUs. The DPF documentation requires exactly one DPU per worker node (multi-DPU hosts are not supported). Remove the extra DPUs."
  fi
  adapters="$(curl "${rf[@]}" "https://${bmc_ip}${ch}/NetworkAdapters" 2>/dev/null)" || true
  if [[ -z "$adapters" ]] || ! grep -q '/NetworkAdapters/' <<<"$adapters"; then
    log "WARNING: BMC ${bmc_ip} does not expose a Redfish network adapter inventory; the workers phase verifies the port count"
    return 0
  fi
  while IFS= read -r adapter; do
    [[ -n "$adapter" ]] || continue
    if ! detail="$(curl "${rf[@]}" "https://${bmc_ip}${adapter}" 2>/dev/null)"; then
      adapter_failed=1
      continue
    fi
    grep -qi 'bluefield' <<<"$detail" || continue
    # The port count comes from the adapter's NetworkPorts collection: the
    # adapter document itself is unreliable for this (its count fields move
    # between firmware releases and can appear more than once — nested Links
    # sections carry their own NetworkPorts@odata.count — while the
    # collection's member list is stable).
    ports=""
    if port_col="$(curl "${rf[@]}" "https://${bmc_ip}${adapter}/NetworkPorts" 2>/dev/null)" \
      && grep -q '/NetworkPorts/' <<<"$port_col"; then
      ports="$(grep -o '"/redfish/v1/Chassis/[^"]*/NetworkPorts/[^?"]*"' <<<"$port_col" | sort -u | grep -c . || true)"
    fi
    if [[ -z "$ports" || "$ports" == "0" ]]; then
      ports="$(python3 -c 'import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
c = d.get("NetworkPorts@odata.count")
if isinstance(c, int):
    print(c)' <<<"$detail" 2>/dev/null || true)"
    fi
    # The adapter document (one JSON line) carries the DPU serial number
    # and its firmware package version (the ConnectX firmware the DPU
    # currently runs), when the BMC reports them.
    serial="$(grep -o '"SerialNumber": *"[^"]*"' <<<"$detail" | head -1 | cut -d'"' -f4 | tr -d ' ')"
    fw="$(grep -o '"FirmwarePackageVersion": *"[^"]*"' <<<"$detail" | head -1 | cut -d'"' -f4 | tr -d ' ')"
    if [[ ! "$ports" =~ ^[0-9]+$ ]]; then
      log "WARNING: BMC ${bmc_ip} reports no unambiguous port count for its BlueField-3; the workers phase verifies it"
      return 0
    fi
    if [[ "$ports" != "2" ]]; then
      die "The BlueField-3 in the inventory of BMC ${bmc_ip} reports ${ports} network port(s). Only dual-port BlueField-3 DPUs (B3240, B3220, or B3210) are supported; single-port SKUs such as B3140L are outside the supported model list."
    fi
    log "BMC ${bmc_ip}: one dual-port BlueField-3 DPU confirmed${serial:+ (serial ${serial})}"
    check_dpu_nic_firmware "the BlueField-3 at BMC ${bmc_ip}${serial:+ (serial ${serial})}" "$fw"
    return 0
  done < <(grep -o '"/redfish/v1/Chassis/[^"]*/NetworkAdapters/[^"]*"' <<<"$adapters" | tr -d '"')
  if (( adapter_failed )); then
    log "WARNING: the network adapter inventory of BMC ${bmc_ip} could not be read completely; the workers phase verifies the port count"
    return 0
  fi
  die "The BlueField-3 in BMC ${bmc_ip} is present in the PCIe inventory but does not report as a functional network adapter; it is likely faulty. Check or replace the DPU."
}

# Returns 0 when at least one DPU exists in dpf-operator-system and every one
# of them is Ready.
dpus_all_ready() {
  local phases p
  phases="$(oc get dpu -n dpf-operator-system -o jsonpath='{.items[*].status.phase}' 2>/dev/null || true)"
  [[ -n "$phases" ]] || return 1
  for p in $phases; do
    [[ "$p" == "Ready" ]] || return 1
  done
  return 0
}

# Chassis indexes that the workers wait loop already recovered once in this
# run (SSH un-restrict + power cycle, see ensure_dpus_host_unrestricted). A
# DPU that still reads RESTRICTED after its chassis is in here needs a
# human; cycling again would loop forever. restore_host_trusted_dpus does
# NOT prime this: its power cycle applies the BMC layer only, and its SSH
# un-restrict (the step the loop's recovery centers on) may legitimately
# have been skipped there because the DPU OS was still booting.
DPU_TRUST_RECOVERED_CHASSIS=""

# Prints every DMS pod with its node, one "node pod" pair per line, or
# nothing when DPF has not created a DMS pod yet. The DMS pod is named
# <node>-dms and runs the hostdriver image, whose tools expose the DPU's
# enforced host trust state.
dms_pods() {
  command -v oc >/dev/null 2>&1 || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  oc get pods -n dpf-operator-system -o json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for item in data.get("items", []):
    if item["metadata"]["name"].endswith("-dms"):
        print(item["spec"].get("nodeName", "") + " " + item["metadata"]["name"])
' 2>/dev/null || true
}

# Prints the enforced BlueField host trust level ("PRIVILEGED" or
# "RESTRICTED") of the DPU served by the given DMS pod, or nothing when the
# query cannot run: the pod is not up yet, the node's DPU PCI address is not
# labeled (NFD labels it feature.node.kubernetes.io/dpu-0-pci-address), or
# mlxprivhost fails for any other reason. Always returns 0 — the level is
# the signal, an empty answer means "unknown yet" — because callers run
# under set -e and must not die on a not-yet-observable DPU. The BMC
# documents only show what was requested; this — mlxprivhost inside the DMS
# pod DPF runs on the worker — is the only place the enforced level is
# observable, and it is what DPF's Initialize Interface phase depends on: a
# RESTRICTED DPU fails its capacity check with flint "MFE_NO_FLASH_DETECTED"
# and stalls there.
dms_host_trust_level() {
  local node="$1" pod="$2" pci out level
  [[ -n "$node" && -n "$pod" ]] || return 0
  command -v oc >/dev/null 2>&1 || return 0
  pci="$(oc get node "$node" \
    -o jsonpath='{.metadata.labels.feature\.node\.kubernetes\.io/dpu-0-pci-address}' 2>/dev/null || true)"
  if [[ -z "$pci" ]]; then
    # NFD prunes its labels while a node is down, so right after a (re)boot
    # the DPU CR's dpudevice-pciAddress label — set at the same time DPF
    # creates the DMS pod — is the more dependable source.
    pci="$(oc get dpu -n dpf-operator-system -o json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for item in data.get("items", []):
    labels = item["metadata"].get("labels") or {}
    if labels.get("provisioning.dpu.nvidia.com/dpunode-name") == sys.argv[1]:
        print(labels.get("provisioning.dpu.nvidia.com/dpudevice-pciAddress", ""))
        break
' "$node" 2>/dev/null || true)"
  fi
  [[ -n "$pci" ]] || return 0
  pci="${pci//-/:}.0"
  out="$(oc exec -n dpf-operator-system "$pod" -c dms -- mlxprivhost -d "$pci" q 2>/dev/null || true)"
  level="$(sed -n 's/^level[[:space:]]*:[[:space:]]*//p' <<<"$out")"
  case "$level" in
    PRIVILEGED | RESTRICTED) printf '%s' "$level" ;;
  esac
  return 0
}

# Safety net for a DPU that still enforces the Zero Trust host restriction.
# The restriction is latched by the DPU's embedded ARM with mlxprivhost
# during Zero Trust provisioning and lives in the NIC's persistent
# configuration: no DPU BMC privilege setting clears it, and it survives
# chassis power cycles, MCU resets, and AC removal. Only 'mlxprivhost ... p'
# run on the DPU OS itself (the trusted side) clears it, followed by a
# chassis power cycle. restore_host_trusted_dpus does exactly that
# automatically whenever a DPU<n>_OOB_IP is configured; this loop is the
# safety net for a DPU that reads RESTRICTED anyway mid-provisioning, where
# the enforcement is observable from the host (mlxprivhost in the DMS pod).
# Called every iteration of the workers wait loop with the chassis index of
# the worker being waited on. Returns 0 while every DPU with a DMS pod
# reads PRIVILEGED (or its level is not observable yet). On a RESTRICTED
# DPU it tries the SSH un-restrict and, when that clears it, power-cycles
# the chassis (gated by HT_AUTO_POWER_CYCLE) and returns 0 so the loop
# keeps waiting. When the chassis was already cycled for this, automatic
# recovery is disabled, or SSH fails, it dies with the manual procedure —
# the deployment would otherwise stall in Initialize Interface until
# DPU_READY_TIMEOUT.
ensure_dpus_host_unrestricted() {
  local chassis_index="$1"
  local node pod level restricted_node="" unrestricted=0 unknown=0 result
  command -v oc >/dev/null 2>&1 || return 0
  while read -r node pod; do
    [[ -n "$node" ]] || continue
    level="$(dms_host_trust_level "$node" "$pod" || true)"
    if [[ -z "$level" ]]; then
      unknown=$((unknown + 1))
    elif [[ "$level" == "RESTRICTED" ]]; then
      restricted_node="$node"
    else
      unrestricted=$((unrestricted + 1))
    fi
  done < <(dms_pods)
  [[ -n "$restricted_node" ]] || return 0
  log "DPU on node ${restricted_node} enforces the Zero Trust host restriction (mlxprivhost level RESTRICTED):"
  log "flash access from the host is blocked, so DPF will stall in the Initialize Interface phase."
  if [[ "$DPU_TRUST_RECOVERED_CHASSIS" == *" $chassis_index "* ]]; then
    die "The DPU on node ${restricted_node} is still restricted after the automated recovery ran. $(dpu_unrestrict_instructions)"
  fi
  if [[ "${HT_AUTO_POWER_CYCLE:-true}" != "true" ]]; then
    die "HT_AUTO_POWER_CYCLE=false. $(dpu_unrestrict_instructions)"
  fi
  result="$(dpu_try_unrestrict "$restricted_node" || true)"
  case "$result" in
    cleared)
      log "Power-cycling server chassis $(host_bmc_label "$chassis_index") so the cleared restriction takes effect"
      ;;
    privileged)
      # The ARM side already reads PRIVILEGED while the host read
      # RESTRICTED, so the host view has not converged yet; a cycle makes
      # it (and is required anyway when the restriction used --disable_*
      # flags).
      log "The DPU OS already reads PRIVILEGED; power-cycling server chassis $(host_bmc_label "$chassis_index") so the host-side view converges"
      ;;
    *)
      die "Could not clear the Zero Trust host restriction on the DPU of node ${restricted_node} over SSH (see the warnings above). $(dpu_unrestrict_instructions)"
      ;;
  esac
  chassis_graceful_power_cycle "$chassis_index"
  DPU_TRUST_RECOVERED_CHASSIS+=" $chassis_index "
  log "Recovery complete; the node boots back up, DPF retries provisioning, and the wait loop keeps watching"
  return 0
}

# Prints the manual procedure for clearing the Zero Trust host restriction.
# Embedded in die messages so every failure path explains the same,
# complete steps.
dpu_unrestrict_instructions() {
  printf 'Clear it manually: set DPU<n>_OOB_IP in .env for that DPU and re-run make workers so the installer does this itself, or on the DPU OS run: sudo mlxprivhost -d /dev/mst/<pciconf device> p — then power-cycle the chassis (graceful shutdown, brief pause, power on) and re-run make workers.'
}

# Prints the DPU serial (DPUDevice name) DPF associates with the given
# worker node, or nothing when no DPUDevice has been discovered for it yet.
dpu_serial_for_node() {
  local node="$1"
  command -v oc >/dev/null 2>&1 || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  oc get dpudevices -n dpf-operator-system -o json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for item in data.get("items", []):
    labels = item["metadata"].get("labels") or {}
    if labels.get("provisioning.dpu.nvidia.com/dpunode-name") == sys.argv[1]:
        print(item["metadata"]["name"])
        break
' "$node" 2>/dev/null || true
}

# Prints the DMS pod name DPF runs on the given node, or nothing.
dms_pod_for_node() {
  local node="$1" pair
  while read -r pair; do
    if [[ "${pair%% *}" == "$node" ]]; then
      printf '%s' "${pair#* }"
      return 0
    fi
  done < <(dms_pods)
  return 0
}

# Prints every IPv4 address the DPU OS announces on its RShim console login
# banner (one per line, e.g. "oob_net0: 10.6.136.222" or an uplink address),
# by failing logins on the console until getty recycles and reprints its
# banner (the addresses are not echoed before that). Best effort: prints
# nothing when the DMS pod, its rshim container, or the console is
# unavailable.
dpu_console_ips() {
  local node="$1" pod
  pod="$(dms_pod_for_node "$node")"
  [[ -n "$pod" ]] || return 0
  oc exec -n dpf-operator-system "$pod" -c rshim -- sh -c '
exec 3<>/dev/rshim0/console 2>/dev/null || exit 0
( sleep 1; i=0; while [ $i -lt 8 ]; do printf "zz\n" >&3; sleep 2; i=$((i+1)); done ) &
timeout 18 cat <&3
' 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u || true
}

# Waits until the DPU OS's sshd answers SSH at the given address, up to
# timeout_s seconds. The DPU OS boots minutes after the chassis (and its
# BMC) power on, so callers that need to reach it right after a power-on
# must wait for it instead of treating it as unreachable.
dpu_wait_dpu_os_ssh() {
  local oob_ip="$1" timeout_s="$2" key="${SSH_KEY:-}" start=$SECONDS
  [[ "$key" == *.pub ]] && key="${key%.pub}"
  [[ -n "$key" && -f "$key" ]] || return 1
  while true; do
    if ssh -i "$key" -o BatchMode=yes -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "core@${oob_ip}" true >/dev/null 2>&1; then
      return 0
    fi
    ((SECONDS - start >= timeout_s)) && return 1
    sleep 15
  done
}

# Runs the documented Zero Trust host-restriction removal on the DPU OS over
# SSH (as the RHCOS 'core' user with the cluster SSH_KEY, which the
# provisioner bakes into the DPU OS ignition, so this works without extra
# credentials). Prints "cleared" when the DPU was RESTRICTED and now reads
# PRIVILEGED, "privileged" when it already read PRIVILEGED, and nothing
# when SSH failed or the installed DPU OS has no MFT tools. Never trusts
# the command's success blindly: the resulting level is re-read and
# verified.
dpu_unrestrict_via_ssh() {
  local oob_ip="$1" out before after key="${SSH_KEY:-}"
  [[ -n "$oob_ip" ]] || return 0
  # SSH_KEY points at the public key (it feeds the ssh-key secret); ssh
  # needs the private half sitting next to it.
  [[ "$key" == *.pub ]] && key="${key%.pub}"
  [[ -n "$key" && -f "$key" ]] || return 0
  out="$(ssh -i "$key" \
    -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
    "core@${oob_ip}" '
dev=$(ls /dev/mst/*pciconf* 2>/dev/null | head -n1)
if [ -z "$dev" ]; then
  command -v mst >/dev/null 2>&1 && sudo mst start >/dev/null 2>&1
  dev=$(ls /dev/mst/*pciconf* 2>/dev/null | head -n1)
fi
[ -n "$dev" ] || { echo NO_MST; exit 1; }
sudo mlxprivhost -d "$dev" q 2>/dev/null | sed -n "s/^level[[:space:]]*:[[:space:]]*//p"
sudo mlxprivhost -d "$dev" p >/dev/null 2>&1 || { echo UNRESTRICT_FAILED; exit 1; }
sudo mlxprivhost -d "$dev" q 2>/dev/null | sed -n "s/^level[[:space:]]*:[[:space:]]*//p"
' 2>/dev/null || true)"
  before="$(sed -n '1p' <<<"$out")"
  after="$(sed -n '2p' <<<"$out")"
  case "$out" in
    *NO_MST* | *UNRESTRICT_FAILED*)
      log "WARNING: the DPU OS at ${oob_ip} could not clear the restriction (no MFT tools on the installed image, or mlxprivhost failed)"
      return 0
      ;;
  esac
  if [[ "$before" == "RESTRICTED" && "$after" == "PRIVILEGED" ]]; then
    printf 'cleared'
    return 0
  fi
  if [[ "$before" == "PRIVILEGED" ]]; then
    printf 'privileged'
    return 0
  fi
  return 0
}

# Tries the SSH un-restrict for the DPU of the given worker node: first the
# explicitly configured DPU<n>_OOB_IP, then every address the DPU OS
# announces on its console banner. Prints the first "cleared"/"privileged"
# result, or nothing when every attempt failed (each attempt logs why).
dpu_try_unrestrict() {
  local node="$1" serial oob_ip ip result
  serial="$(dpu_serial_for_node "$node")"
  if [[ -n "$serial" ]]; then
    oob_ip="$(dpu_oob_ip_for_serial "$serial")"
    if [[ -n "$oob_ip" ]]; then
      result="$(dpu_unrestrict_via_ssh "$oob_ip" || true)"
      if [[ -n "$result" ]]; then
        printf '%s' "$result"
        return 0
      fi
    fi
  fi
  while IFS= read -r ip; do
    [[ -n "$ip" ]] || continue
    result="$(dpu_unrestrict_via_ssh "$ip" || true)"
    if [[ -n "$result" ]]; then
      printf '%s' "$result"
      return 0
    fi
  done < <(dpu_console_ips "$node")
  return 0
}

# Splits the regular PF0 VF range to carve out a dedicated Kata pool when
# KATA_ENABLED=true. Exports SRIOV_PF0_REGULAR_START, SRIOV_PF0_END,
# SRIOV_PF1_END, and KATA_SRIOV_POOL (a YAML devicePluginResources list item,
# or empty) for nodesriovdevicepluginconfig.yaml.
compute_sriov_vf_ranges() {
  local vf_range_end=$((NUM_VFS - 1))
  local pf0_regular_start=2
  KATA_SRIOV_POOL=""
  if [[ "${KATA_ENABLED:-false}" == "true" ]]; then
    require_vars KATA_NUM_VFS KATA_SRIOV_POOL_NAME
    [[ "$KATA_NUM_VFS" =~ ^[1-9][0-9]*$ ]] || die "KATA_NUM_VFS must be a positive integer (got '${KATA_NUM_VFS}')"
    ((pf0_regular_start + KATA_NUM_VFS < NUM_VFS)) || die "KATA_NUM_VFS (${KATA_NUM_VFS}) must be less than NUM_VFS - ${pf0_regular_start} ($((NUM_VFS - pf0_regular_start)))"
    local kata_vf_start=$pf0_regular_start
    local kata_vf_end=$((pf0_regular_start + KATA_NUM_VFS - 1))
    pf0_regular_start=$((kata_vf_end + 1))
    log "KATA_ENABLED=true: kata SR-IOV pool ${KATA_SRIOV_POOL_NAME} takes PF0 VFs ${kata_vf_start}-${kata_vf_end}; regular pool PF0 VFs ${pf0_regular_start}-${vf_range_end}"
    KATA_SRIOV_POOL="- name: ${KATA_SRIOV_POOL_NAME}
      type: vf
      ranges:
        - pfIndex: 0
          start: ${kata_vf_start}
          end: ${kata_vf_end}"
  fi
  export SRIOV_PF0_REGULAR_START="$pf0_regular_start"
  export SRIOV_PF0_END="$vf_range_end"
  export SRIOV_PF1_END="$vf_range_end"
  export KATA_SRIOV_POOL
}

is_template() {
  case "$(basename "$1")" in
    cert-manager-operator.yaml | metallb-operator.yaml | gitops-operator.yaml | nfd-instance.yaml | dpfoperatorconfig.yaml | dpuflavor-9000.yaml | dpuflavor-1500.yaml | bfb.yaml | ovn-k.yaml | dpuservice-nad.yaml | dpuservice-ipam.yaml | dpucluster.yaml | dpfhcpprovisioner.yaml | bmc-secret.yaml | baremetalhost.yaml | bmc-shared-password.yaml | dpudiscovery.yaml | dpudevice.yaml | dpunode.yaml | dpuflavor.yaml | dpuservicetemplate.yaml | hbn-configuration.yaml | nodesriovdevicepluginconfig.yaml | 03-iommu.yaml | 03-rhcos-layer.yaml | 04-kata-coldplug.yaml | 05-runtimeclass.yaml | 06-test-deployment.yaml)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

render() {
  envsubst "$ENVSUBST_FORMAT" <"$1"
}

stage_manifest() {
  local src="$1"
  local rel="${src#"${MANIFESTS_DIR}/"}"
  local dest="${GENERATED_DIR}/${rel}"
  mkdir -p "$(dirname "$dest")"
  if is_template "$src"; then
    render "$src" >"$dest"
  else
    cp "$src" "$dest"
  fi
  if [[ "$(basename "$dest")" == "bmc-secret.yaml" ]]; then
    chmod 600 "$dest"
  fi
  printf '%s\n' "$dest"
}

render_all() {
  local f
  rm -rf "$GENERATED_DIR"
  mkdir -p "$GENERATED_DIR"
  chmod 700 "${ROOT}/generated"
  while IFS= read -r -d '' f; do
    stage_manifest "$f" >/dev/null
  done < <(find "$MANIFESTS_DIR" -type f -name '*.yaml' -print0)
}

apply_manifest() {
  local src="$1"
  local tries="${2:-$APPLY_RETRIES}"
  local dest i err
  dest="$(stage_manifest "$src")"
  log "Applying ${src#"${ROOT}/"}"
  for ((i = 1; i <= tries; i++)); do
    if err="$(oc apply -f "$dest" 2>&1)"; then
      printf '%s\n' "$err"
      return 0
    fi
    printf '%s\n' "$err" >&2
    if ((i == tries)); then
      die "oc apply failed for ${src#"${ROOT}/"}"
    fi
    if ! grep -Eq 'no matches for kind|webhook|connection refused|the server could not find the requested resource|failed calling webhook|etcdserver|i/o timeout|TLS handshake timeout|the server is currently unable|no such host|Temporary failure in name resolution|connection reset|context deadline exceeded|Client\.Timeout' <<<"$err"; then
      die "oc apply failed for ${src#"${ROOT}/"}"
    fi
    log "Retrying ${src#"${ROOT}/"} (${i}/${tries})"
    sleep 10
  done
}

manifest() {
  printf '%s\n' "${MANIFESTS_DIR}/$1"
}

wait_pods_match() {
  local ns="$1"
  local pattern="$2"
  local timeout_s="$3"
  local start=$SECONDS lines notready
  log "Waiting up to ${timeout_s}s for pods matching '${pattern}' in ${ns}"
  while true; do
    lines="$(oc get pods -n "$ns" --no-headers 2>/dev/null | grep "$pattern" || true)"
    if [[ -n "$lines" ]]; then
      notready="$(awk '{
        split($2, a, "/")
        if (a[1] != a[2] || ($3 != "Running" && $3 != "Completed" && $3 != "Succeeded")) print
      }' <<<"$lines")"
      if [[ -z "$notready" ]]; then
        log "Pods matching '${pattern}' in ${ns} are ready"
        return 0
      fi
    fi
    if ((SECONDS - start >= timeout_s)); then
      oc get pods -n "$ns" || true
      die "Timed out waiting for pods matching '${pattern}' in ${ns}"
    fi
    sleep 10
  done
}

# Approves the InstallPlan that installs the pinned CSV for a subscription
# created with installPlanApproval: Manual. Only that plan is approved:
# a plan OLM later resolves for a newer CSV in the channel stays
# RequiresApproval, so a channel publishing a new version mid-install (or
# overnight, between installs) can never swap the pinned version out from
# under the run. Returns as soon as the pinned CSV reports phase Succeeded,
# so re-runs over an already-installed CSV are a no-op.
approve_installplan_for_csv() {
  local ns="$1"
  local csv="$2"
  local start=$SECONDS ip phase names
  while true; do
    phase="$(oc get csv "$csv" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [[ "$phase" == "Succeeded" ]]; then
      log "CSV ${csv} is installed in ${ns}"
      return 0
    fi
    while IFS= read -r ip; do
      [[ -n "$ip" ]] || continue
      phase="$(oc get "$ip" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      [[ "$phase" == "RequiresApproval" ]] || continue
      names="$(oc get "$ip" -n "$ns" -o jsonpath='{.spec.clusterServiceVersionNames[*]}' 2>/dev/null || true)"
      [[ " $names " == *" $csv "* ]] || continue
      log "Approving InstallPlan ${ip#installplan.operators.coreos.com/} for ${csv}"
      oc patch "$ip" -n "$ns" --type merge -p '{"spec":{"approved":true}}' >/dev/null
    done < <(oc get installplans.operators.coreos.com -n "$ns" -o name 2>/dev/null)
    if ((SECONDS - start >= WAIT_MEDIUM)); then
      oc get installplans.operators.coreos.com -n "$ns" || true
      oc get csv -n "$ns" || true
      die "Timed out waiting for the ${csv} InstallPlan in ${ns} to install"
    fi
    sleep 5
  done
}

wait_rollout() {
  local ns="$1"
  local deploy="$2"
  local timeout_s="$3"
  local start=$SECONDS remaining
  log "Waiting up to ${timeout_s}s for deployment/${deploy} in ${ns}"
  while true; do
    if oc get "deployment/${deploy}" -n "$ns" >/dev/null 2>&1; then
      remaining=$((timeout_s - (SECONDS - start)))
      if ((remaining <= 0)); then
        die "Timed out waiting for deployment/${deploy} in ${ns}"
      fi
      oc rollout status "deployment/${deploy}" -n "$ns" --timeout="${remaining}s"
      return 0
    fi
    if ((SECONDS - start >= timeout_s)); then
      die "Timed out waiting for deployment/${deploy} to appear in ${ns}"
    fi
    sleep 5
  done
}

# Fails preflight unless every control-plane node reports Ready, waiting
# up to WAIT_SHORT first (a control plane recovering from a reboot can take
# a minute or two). The platform phase installs operators through OLM,
# which cannot generate InstallPlans with a control-plane node down, so an
# install started in that state fails ~12 minutes later in the platform
# phase instead of here. Non-control-plane nodes are deliberately not
# gated: a DPU worker node can legitimately be NotReady during installer-
# driven scenarios (chassis powered off, mid-provisioning), and its
# lifecycle is the workers phase's business.
check_control_plane_nodes_ready() {
  local start=$SECONDS out not_ready cp_count
  while true; do
    # One query prints "not_ready_list" and "control-plane node count".
    out="$(oc get nodes -o json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
bad = []
cp = 0
for n in d.get("items") or []:
    labels = n["metadata"].get("labels") or {}
    is_cp = "node-role.kubernetes.io/control-plane" in labels or "node-role.kubernetes.io/master" in labels
    if not is_cp:
        continue
    cp += 1
    conds = {c["type"]: c["status"] for c in (n.get("status") or {}).get("conditions") or []}
    if conds.get("Ready") != "True":
        bad.append(n["metadata"]["name"])
print(",".join(bad))
print(cp)
' 2>/dev/null || true)"
    not_ready="$(sed -n '1p' <<<"$out")"
    cp_count="$(sed -n '2p' <<<"$out")"
    if [[ "${cp_count:-0}" -eq 0 ]]; then
      die "No control-plane nodes were found in the node list. The node labels (node-role.kubernetes.io/control-plane) are missing, or the nodes API returned no items; the install cannot validate management cluster health."
    fi
    if [[ -z "$not_ready" ]]; then
      log "Every control-plane node is Ready (${cp_count} control-plane nodes)"
      return 0
    fi
    if ((SECONDS - start >= WAIT_SHORT)); then
      die "Control-plane nodes not Ready: ${not_ready}. The platform phase installs operators through OLM, which cannot generate InstallPlans while a control-plane node is down, so the install would fail mid-platform. Fix the failing node(s), then re-run."
    fi
    log "Control-plane nodes not Ready: ${not_ready}; waiting up to ${WAIT_SHORT}s before failing (an OLM install cannot proceed while one is down)"
    sleep 15
  done
}

check_hypershift() {
  local enabled
  if ! oc get multiclusterengine mce >/dev/null 2>&1; then
    die "multiclusterengine/mce not found. This install expects Hypershift on the management cluster."
  fi
  enabled=$(oc get multiclusterengine mce -o jsonpath='{.spec.overrides.components[?(@.name=="hypershift")].enabled}')
  if [[ "$enabled" == "false" ]]; then
    die "Hypershift is disabled on multiclusterengine/mce. Enable spec.overrides.components[name=hypershift] before continuing."
  fi
  if [[ -z "$enabled" ]]; then
    log "multiclusterengine/mce has no hypershift override; assuming the platform default is enabled."
  else
    log "Hypershift component enabled: ${enabled}"
  fi
}

# Transport-level oc failure texts (Go's net/http wrapped by oc): the
# management API VIP can blip under provisioning network load or a VPN
# reconnect, and a single failed poll must not kill an install that has
# been waiting half an hour for its worker to join. Polling call sites
# retry through oc_poll; permanent errors (RBAC, not found) fail as
# before.
OC_TRANSIENT_RE='Unable to connect to the server|i/o timeout|connection refused|connection reset|no route to host|network is unreachable|context deadline exceeded|Client\.Timeout|dial tcp|TLS handshake timeout|no such host|name resolution|unexpected EOF'

# oc for polling loops: retries transport-level failures for up to
# WAIT_SHORT, then gives up. stdout carries only the command output
# (retry notices go to stderr), so the function is safe inside command
# substitution.
oc_poll() {
  local out rc start=$SECONDS
  while true; do
    if out="$(oc "$@" 2>&1)"; then
      printf '%s\n' "$out"
      return 0
    fi
    rc=$?
    if ! grep -Eq "$OC_TRANSIENT_RE" <<<"$out"; then
      printf '%s\n' "$out" >&2
      return "$rc"
    fi
    if ((SECONDS - start >= WAIT_SHORT)); then
      printf 'oc %s keeps failing with a network error after %ss: %s\n' "$*" "$((SECONDS - start))" "$(head -n1 <<<"$out")" >&2
      return "$rc"
    fi
    printf 'oc %s failed with a network error, retrying (%ss left of the budget): %s\n' "$*" "$((WAIT_SHORT - (SECONDS - start)))" "$(head -n1 <<<"$out")" >&2
    sleep 5
  done
}

approve_pending_csrs() {
  local pending
  pending="$(oc_poll get csr -o go-template='{{range .items}}{{if not .status}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')"
  if [[ -z "${pending//[[:space:]]/}" ]]; then
    return 0
  fi
  log "Approving pending certificate signing requests"
  printf '%s\n' "$pending" | xargs -r oc adm certificate approve >/dev/null 2>&1 \
    || log "WARNING: a certificate approval failed (API unreachable?); the poll retries it automatically"
}

use_worker() {
  local i="$1"
  local name
  if ((i == 1)); then
    require_vars WORKER_NAME BMC_IP BMC_USER BMC_PASSWORD BOOT_MAC ROOT_DEVICE
    export WORKER_NAME BMC_IP BMC_USER BMC_PASSWORD BOOT_MAC ROOT_DEVICE
    return 0
  fi
  name="WORKER_${i}_NAME"
  export WORKER_NAME="${!name}"
  name="WORKER_${i}_BMC_IP"
  export BMC_IP="${!name}"
  name="WORKER_${i}_BMC_USER"
  export BMC_USER="${!name}"
  name="WORKER_${i}_BMC_PASSWORD"
  export BMC_PASSWORD="${!name}"
  name="WORKER_${i}_BOOT_MAC"
  export BOOT_MAC="${!name}"
  name="WORKER_${i}_ROOT_DEVICE"
  export ROOT_DEVICE="${!name}"
}

node_is_ready() {
  local node="$1"
  local ready
  oc get node "$node" >/dev/null 2>&1 || return 1
  ready="$(oc_poll get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
  [[ "$ready" == "True" ]]
}

# Prints the worker node name when the Node object exists. Ready is not required.
# The name is the BMH name, the Redfish hostname, or that hostname's short form.
find_worker_node() {
  local bmh_name="$1"
  local hw="" short="" candidate="" node=""
  hw="$(oc get bmh "$bmh_name" -n openshift-machine-api -o jsonpath='{.status.hardware.hostname}' 2>/dev/null || true)"
  short="${hw%%.*}"
  for candidate in "$bmh_name" "$hw" "$short"; do
    [[ -n "$candidate" ]] || continue
    if oc get node "$candidate" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
    node="$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk -v n="$candidate" '$0 == n || index($0, n ".") == 1 { print; exit }' || true)"
    if [[ -n "$node" ]]; then
      printf '%s\n' "$node"
      return 0
    fi
  done
  return 1
}

# Sets WORKER_READY_NODE when the BareMetalHost's node is Ready.
worker_node_ready() {
  local bmh_name="$1"
  local node=""
  WORKER_READY_NODE=""
  node="$(find_worker_node "$bmh_name" || true)"
  [[ -n "$node" ]] || return 1
  if node_is_ready "$node"; then
    WORKER_READY_NODE="$node"
    return 0
  fi
  return 1
}

# First Ready node whose name is not in the space-separated baseline.
new_ready_node() {
  local baseline=" $1 "
  local name="" ready=""
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    [[ "$baseline" == *" $name "* ]] && continue
    ready="$(oc_poll get node "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
    if [[ "$ready" == "True" ]]; then
      printf '%s\n' "$name"
      return 0
    fi
  done < <(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  return 1
}

apply_secret() {
  local ns="$1"
  shift
  oc create secret "$@" -n "$ns" --dry-run=client -o yaml | oc apply -f -
}

# Writes the hosted cluster's admin kubeconfig (from the
# <HOSTED_CLUSTER_NAME>-admin-kubeconfig secret) into generated/ and prints
# its path — only the path: this function is called in command substitution,
# so it must not log to stdout. The secret is looked up in
# CLUSTERS_NAMESPACE first, then in dpf-operator-system.
ensure_hosted_kubeconfig() {
  local hosted_kubeconfig secret_ns ns
  hosted_kubeconfig="${ROOT}/generated/${HOSTED_CLUSTER_NAME}.kubeconfig"
  mkdir -p "${ROOT}/generated"
  chmod 700 "${ROOT}/generated"
  secret_ns=""
  for ns in "$CLUSTERS_NAMESPACE" dpf-operator-system; do
    if oc get secret "${HOSTED_CLUSTER_NAME}-admin-kubeconfig" -n "$ns" >/dev/null 2>&1; then
      secret_ns="$ns"
      break
    fi
  done
  [[ -n "$secret_ns" ]] || die "Secret ${HOSTED_CLUSTER_NAME}-admin-kubeconfig was not found in ${CLUSTERS_NAMESPACE} or dpf-operator-system"
  oc get secret "${HOSTED_CLUSTER_NAME}-admin-kubeconfig" -n "$secret_ns" \
    -o jsonpath='{.data.kubeconfig}' | base64 -d >"$hosted_kubeconfig"
  chmod 600 "$hosted_kubeconfig"
  [[ -s "$hosted_kubeconfig" ]] || die "Secret ${HOSTED_CLUSTER_NAME}-admin-kubeconfig in ${secret_ns} has no kubeconfig data"
  grep -q 'apiVersion:' "$hosted_kubeconfig" || die "Secret ${HOSTED_CLUSTER_NAME}-admin-kubeconfig in ${secret_ns} did not contain a kubeconfig"
  printf '%s\n' "$hosted_kubeconfig"
}

# Helm 4 server-side apply conflicts with another field manager, for example
# worker-dpu spec.paused. --force-conflicts keeps the chart's value on re-run.
helm_upgrade() {
  local args=(upgrade --install)
  if helm upgrade --help 2>/dev/null | grep -q -- '--force-conflicts'; then
    args+=(--force-conflicts)
  fi
  helm "${args[@]}" "$@"
}

####################################################################
# Zero Trust helpers
#
# Zero Trust mode never trusts the host OS: DPF provisions each DPU
# directly over its own BMC/Redfish instead of through a BareMetalHost.
# See the "Zero Trust mode" section in README.md.
####################################################################

is_zero_trust() {
  [[ "$DPF_DEPLOYMENT_MODE" == "zero-trust" ]]
}

# Prints DPU1_SERIAL, DPU2_SERIAL, DPU3_SERIAL, ... in numeric order.
# Additional numbered variables can be added to .env without changing scripts.
list_dpu_serial_variables() {
  compgen -A variable | grep -E '^DPU[1-9][0-9]*_SERIAL$' | sort -V || true
}

# Zero Trust DPU serials name DPUDevice/DPUNode objects (dpu-node-<serial>),
# and DPF derives those names from the lower-cased serial. Normalize every
# DPU<n>_SERIAL to lowercase so either case works in .env; the upper-case
# form for DPUDevice.spec.serialNumber is derived in use_dpu.
normalize_dpu_serials() {
  local serial_var
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var:-}" ]] || continue
    export "$serial_var=${!serial_var,,}"
  done < <(list_dpu_serial_variables)
}

# Exports DPU_SERIAL, DPU_SERIAL_NUMBER, and DPU_BMC_IP for the DPU named by
# the given DPU<n>_SERIAL variable, for use by manifest() + apply_manifest().
# The serial is lower-cased (object names use the lower-case form) and
# upper-cased for DPUDevice.spec.serialNumber.
use_dpu() {
  local serial_var="$1"
  local bmc_ip_var="${serial_var%_SERIAL}_BMC_IP"
  export DPU_SERIAL="${!serial_var,,}"
  export DPU_SERIAL_NUMBER="${DPU_SERIAL^^}"
  export DPU_BMC_IP="${!bmc_ip_var:-}"
}

ipv4_to_int() {
  local ip="$1" a b c d
  IFS=. read -r a b c d <<<"$ip" 2>/dev/null || return 1
  [[ "$a" =~ ^[0-9]{1,3}$ && "$b" =~ ^[0-9]{1,3}$ && "$c" =~ ^[0-9]{1,3}$ && "$d" =~ ^[0-9]{1,3}$ ]] || return 1
  ((a <= 255 && b <= 255 && c <= 255 && d <= 255)) || return 1
  printf '%d\n' "$(((a << 24) + (b << 16) + (c << 8) + d))"
}

valid_ipv4() {
  ipv4_to_int "$1" >/dev/null 2>&1
}

# Validates every DPF_DEPLOYMENT_MODE=zero-trust input in .env. Called from
# preflight (fail fast) and again from dpf.sh (phases are independently
# re-runnable, so each phase validates what it needs).
require_zero_trust() {
  require_vars ZT_DPU_BMC_ROOT_PASSWORD ZT_DPU_DISCOVERY_MODE ZT_CONTROL_PLANE_MTU \
    HBN_HELM_REPO_URL HBN_HELM_CHART_VERSION HBN_IMAGE_REPO HBN_IMAGE_TAG \
    ZT_HBN_POOL1_CIDR ZT_HBN_POOL2_CIDR ZT_HBN_LOOPBACK_CIDR
  # The chassis is DPU-only in Zero Trust (no BareMetalHost, no workloads),
  # and the installer already power-cycles it unattended elsewhere in the
  # flow (power-on, rshim/host-privilege restore), so the provisioning power
  # cycle is automated by default too. Set ZT_AUTO_POWER_CYCLE=false in .env
  # to power-cycle manually instead.
  : "${ZT_AUTO_POWER_CYCLE:=true}"
  : "${WAIT_EXTERNAL_REBOOT:=1800}"
  export ZT_AUTO_POWER_CYCLE WAIT_EXTERNAL_REBOOT
  case "$ZT_AUTO_POWER_CYCLE" in
    true | false) ;;
    *) die "ZT_AUTO_POWER_CYCLE must be 'true' or 'false' (got '${ZT_AUTO_POWER_CYCLE}')" ;;
  esac
  require_seconds WAIT_EXTERNAL_REBOOT
  [[ "$NODES_MTU" == "9000" ]] || die "DPF_DEPLOYMENT_MODE=zero-trust requires NODES_MTU=9000"
  # NVIDIA's Zero Trust documentation caps controlPlaneMTU at 1500, separate
  # from the 9000 high-speed/data-plane MTU set from NODES_MTU above.
  [[ "$ZT_CONTROL_PLANE_MTU" =~ ^[0-9]+$ ]] || die "ZT_CONTROL_PLANE_MTU must be a number (got '${ZT_CONTROL_PLANE_MTU}')"
  ((ZT_CONTROL_PLANE_MTU > 0 && ZT_CONTROL_PLANE_MTU <= 1500)) || die "ZT_CONTROL_PLANE_MTU must be between 1 and 1500 (got '${ZT_CONTROL_PLANE_MTU}')"

  case "$ZT_DPU_DISCOVERY_MODE" in
    scanning | static) ;;
    *) die "ZT_DPU_DISCOVERY_MODE must be 'scanning' or 'static' (got '${ZT_DPU_DISCOVERY_MODE}')" ;;
  esac

  [[ -n "${DPU1_SERIAL:-}" ]] || die "DPF_DEPLOYMENT_MODE=zero-trust requires at least DPU1_SERIAL"
  # The DPU is powered by the server chassis. Those BMCs are the WORKER_*
  # credentials; Zero Trust uses them only to turn the chassis on.
  [[ "${WORKER_COUNT}" =~ ^[0-9]+$ ]] || die "WORKER_COUNT must be a number (got '${WORKER_COUNT}')"
  ((WORKER_COUNT >= 1)) || die "DPF_DEPLOYMENT_MODE=zero-trust requires WORKER_COUNT >= 1. The server BMC powers the chassis the DPU is plugged into. No BareMetalHost is created."
  require_host_bmc_inventory

  local serial_var serial seen_serials=" "
  while IFS= read -r serial_var; do
    serial="${!serial_var}"
    [[ -n "$serial" ]] || continue
    [[ "$seen_serials" == *" ${serial} "* ]] && die "${serial_var} duplicates another DPU serial: ${serial}"
    seen_serials+="${serial} "
  done < <(list_dpu_serial_variables)

  # Optional: DPU<n>_HOST maps DPU n to the chassis (WORKER index) it sits
  # in, so the reboot and host-privilege automation power-cycle only that
  # chassis instead of every configured one.
  local host_var host_index
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var}" ]] || continue
    host_var="${serial_var%_SERIAL}_HOST"
    [[ -n "${!host_var:-}" ]] || continue
    host_index="${!host_var}"
    [[ "$host_index" =~ ^[0-9]+$ ]] || die "${host_var} must be a chassis number between 1 and ${WORKER_COUNT} (got '${host_index}')"
    ((host_index >= 1 && host_index <= WORKER_COUNT)) || die "${host_var} must be a chassis number between 1 and ${WORKER_COUNT} (got '${host_index}')"
  done < <(list_dpu_serial_variables)

  if [[ "$ZT_DPU_DISCOVERY_MODE" == "static" ]]; then
    local bmc_ip_var bmc_ip seen_ips=" "
    while IFS= read -r serial_var; do
      serial="${!serial_var}"
      [[ -n "$serial" ]] || continue
      bmc_ip_var="${serial_var%_SERIAL}_BMC_IP"
      bmc_ip="${!bmc_ip_var:-}"
      [[ -n "$bmc_ip" ]] || die "Static Zero Trust inventory requires ${bmc_ip_var} for ${serial_var}"
      valid_ipv4 "$bmc_ip" || die "${bmc_ip_var} is not a valid IPv4 address: ${bmc_ip}"
      [[ "$seen_ips" == *" ${bmc_ip} "* ]] && die "${bmc_ip_var} duplicates another DPU BMC IP: ${bmc_ip}"
      seen_ips+="${bmc_ip} "
    done < <(list_dpu_serial_variables)
  else
    require_vars ZT_DPU_DISCOVERY_NAME ZT_DPU_BMC_IP_RANGE_START ZT_DPU_BMC_IP_RANGE_END
    local start_i end_i
    start_i=$(ipv4_to_int "$ZT_DPU_BMC_IP_RANGE_START") || die "ZT_DPU_BMC_IP_RANGE_START is not a valid IPv4 address: ${ZT_DPU_BMC_IP_RANGE_START}"
    end_i=$(ipv4_to_int "$ZT_DPU_BMC_IP_RANGE_END") || die "ZT_DPU_BMC_IP_RANGE_END is not a valid IPv4 address: ${ZT_DPU_BMC_IP_RANGE_END}"
    ((start_i <= end_i)) || die "ZT_DPU_BMC_IP_RANGE_START must not be greater than ZT_DPU_BMC_IP_RANGE_END"
  fi
}

# Loads HOST_BMC_NAME, HOST_BMC_IP, HOST_BMC_USER, and HOST_BMC_PASSWORD for
# chassis n. Chassis 1 uses the unnumbered BMC_* variables.
load_host_bmc() {
  local i="$1" name
  if ((i == 1)); then
    HOST_BMC_NAME="${WORKER_NAME:-worker-01}"
    HOST_BMC_IP="${BMC_IP:-}"
    HOST_BMC_USER="${BMC_USER:-}"
    HOST_BMC_PASSWORD="${BMC_PASSWORD:-}"
  else
    name="WORKER_${i}_NAME"
    HOST_BMC_NAME="${!name:-worker-${i}}"
    name="WORKER_${i}_BMC_IP"
    HOST_BMC_IP="${!name:-}"
    name="WORKER_${i}_BMC_USER"
    HOST_BMC_USER="${!name:-}"
    name="WORKER_${i}_BMC_PASSWORD"
    HOST_BMC_PASSWORD="${!name:-}"
  fi
  export HOST_BMC_NAME HOST_BMC_IP HOST_BMC_USER HOST_BMC_PASSWORD
}

# Requires the server BMC address, user, and password for every chassis
# 1..WORKER_COUNT. Used by Zero Trust (chassis power and reboot automation)
# and by restore-host-trusted-dpus.
require_host_bmc_inventory() {
  local host_index
  [[ "$WORKER_COUNT" =~ ^[0-9]+$ ]] || die "WORKER_COUNT must be a number (got '${WORKER_COUNT}')"
  ((WORKER_COUNT >= 1)) || die "WORKER_COUNT must be at least 1"
  for ((host_index = 1; host_index <= WORKER_COUNT; host_index++)); do
    load_host_bmc "$host_index"
    [[ -n "$HOST_BMC_IP" ]] || die "Requires the server BMC address for chassis ${host_index} (${HOST_BMC_NAME})"
    [[ -n "$HOST_BMC_USER" && -n "$HOST_BMC_PASSWORD" ]] || die "Requires the server BMC user and password for chassis ${host_index} (${HOST_BMC_NAME})"
    valid_ipv4 "$HOST_BMC_IP" || die "Server BMC address for ${HOST_BMC_NAME} is not a valid IPv4 address: ${HOST_BMC_IP}"
  done
}

# Performs one Redfish request against a BMC. Prints the response body, then
# a line with the HTTP status code. Credentials go through a 0600 curl config
# file so they never appear in a process listing.
bmc_redfish() {
  local user="$1" password="$2" method="$3" url="$4" data="${5:-}"
  local cfg out escaped
  command -v curl >/dev/null 2>&1 || die "curl is required to talk to a BMC over Redfish"
  command -v python3 >/dev/null 2>&1 || die "python3 is required to read BMC Redfish responses"
  [[ "$password" != *$'\n'* && "$password" != *$'\r'* ]] || die "A BMC password must not contain a line break"
  cfg="$(mktemp)"
  chmod 600 "$cfg"
  escaped="${password//\\/\\\\}"
  escaped="${escaped//\"/\\\"}"
  printf 'user = "%s:%s"\n' "$user" "$escaped" >"$cfg"
  if [[ -n "$data" ]]; then
    out="$(curl -sk --config "$cfg" --connect-timeout 8 --max-time 20 \
      -X "$method" -H 'Content-Type: application/json' --data "$data" \
      -w $'\n%{http_code}' "$url" || true)"
  else
    out="$(curl -sk --config "$cfg" --connect-timeout 8 --max-time 20 \
      -X "$method" -w $'\n%{http_code}' "$url" || true)"
  fi
  rm -f "$cfg"
  printf '%s\n' "$out"
}

# Performs one Redfish request against the server chassis BMC in HOST_BMC_*.
host_bmc_redfish() {
  bmc_redfish "$HOST_BMC_USER" "$HOST_BMC_PASSWORD" "$@"
}

# Performs one Redfish request against a DPU BMC, authenticating as root
# with ZT_DPU_BMC_ROOT_PASSWORD.
dpu_bmc_redfish() {
  [[ -n "${ZT_DPU_BMC_ROOT_PASSWORD:-}" ]] || die "ZT_DPU_BMC_ROOT_PASSWORD is required for DPU BMC access"
  bmc_redfish root "$ZT_DPU_BMC_ROOT_PASSWORD" "$@"
}

bmc_redfish_code() {
  printf '%s\n' "${1##*$'\n'}"
}

bmc_redfish_body() {
  local response="$1"
  printf '%s\n' "${response%$'\n'*}"
}

# Prints "<name> (<ip>)" for chassis n, from the WORKER_<n>_BMC_* variables.
host_bmc_label() {
  load_host_bmc "$1"
  printf '%s (%s)' "$HOST_BMC_NAME" "$HOST_BMC_IP"
}

# Performs one Redfish request against a server BMC, retrying transient
# failures (no answer, 429, any 5xx) for up to WAIT_SERVER_BMC. A Dell
# iDRAC commonly answers 503 for several minutes after a cold power-on,
# while it restarts its Redfish services behind the still-booting host —
# the same slow-POST window that delays power to the DPU slot. Permanent
# failures (other 4xx) die immediately. Stores the raw response (body plus
# status code, the bmc_redfish format) in the variable named by the fourth
# argument; it returns the value through that variable (never stdout) so
# the retry log lines stay out of any command substitution.
host_bmc_redfish_persistent() {
  local method="$1" url="$2" body="${3:-}" outvar="${4:-}"
  [[ -n "$outvar" ]] || die "host_bmc_redfish_persistent: an output variable name is required (method url body outvar)"
  # The locals below avoid the common response/body/code names on purpose:
  # printf -v resolves the outvar name in this scope, and a local with the
  # same name would shadow the caller's variable and silently drop the
  # value.
  local raw raw_code start=$SECONDS
  while true; do
    raw="$(host_bmc_redfish "$method" "$url" "$body")"
    raw_code="$(bmc_redfish_code "$raw")"
    if [[ "$raw_code" =~ ^2 ]]; then
      printf -v "$outvar" '%s' "$raw"
      return 0
    fi
    if [[ "$raw_code" =~ ^4 ]] && [[ "$raw_code" != "429" ]]; then
      die "Server BMC Redfish ${url} returned HTTP ${raw_code}"
    fi
    if ((SECONDS - start >= ${WAIT_SERVER_BMC:-300})); then
      die "Server BMC Redfish ${url} kept answering HTTP ${raw_code:-no answer} for ${WAIT_SERVER_BMC:-300}s. An iDRAC is transiently unavailable for minutes right after a cold boot; raise WAIT_SERVER_BMC in .env if this one is slower."
    fi
    log "Server BMC Redfish ${url} answered HTTP ${raw_code:-no answer}; retrying while the iDRAC settles (${WAIT_SERVER_BMC:-300}s budget)"
    sleep 10
  done
}

# Prints the Redfish path of the first ComputerSystem of a server chassis.
# Dies when the BMC cannot be reached or lists no computer system.
chassis_system_path() {
  local host_index="$1"
  load_host_bmc "$host_index"
  local response code body system_path
  host_bmc_redfish_persistent GET "https://${HOST_BMC_IP}/redfish/v1/Systems" "" response
  code="$(bmc_redfish_code "$response")"
  body="$(bmc_redfish_body "$response")"
  [[ "$code" =~ ^2 ]] || die "Server BMC ${HOST_BMC_IP} (${HOST_BMC_NAME}) Redfish /Systems returned HTTP ${code}"
  system_path="$(printf '%s\n' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); m=d.get("Members") or []; print(m[0].get("@odata.id","") if m else "")')"
  [[ -n "$system_path" ]] || die "Server BMC ${HOST_BMC_IP} (${HOST_BMC_NAME}) Redfish /Systems has no computer system"
  printf '%s\n' "$system_path"
}

# Prints the PowerState (On/Off/...) of a server chassis, or nothing when it
# cannot be read.
chassis_power_state() {
  local host_index="$1"
  load_host_bmc "$host_index"
  local system_path response body state
  system_path="$(chassis_system_path "$host_index")"
  response="$(host_bmc_redfish GET "https://${HOST_BMC_IP}${system_path}")"
  body="$(bmc_redfish_body "$response")"
  state="$(printf '%s\n' "$body" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("PowerState",""))' 2>/dev/null || true)"
  printf '%s' "$state"
}

# Sends one Redfish ResetType (On, PowerCycle, GracefulShutdown, ForceOff,
# ...) to a server chassis. Dies when the BMC cannot be reached or rejects
# the request.
chassis_reset() {
  local host_index="$1" reset_type="$2"
  load_host_bmc "$host_index"
  local system_path code response body reset_path
  system_path="$(chassis_system_path "$host_index")"
  host_bmc_redfish_persistent GET "https://${HOST_BMC_IP}${system_path}" "" response
  code="$(bmc_redfish_code "$response")"
  body="$(bmc_redfish_body "$response")"
  [[ "$code" =~ ^2 ]] || die "Server BMC ${HOST_BMC_IP} (${HOST_BMC_NAME}) Redfish ${system_path} returned HTTP ${code}"
  reset_path="$(printf '%s\n' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(((d.get("Actions") or {}).get("#ComputerSystem.Reset") or {}).get("target",""))')"
  [[ -n "$reset_path" ]] || die "Server BMC ${HOST_BMC_IP} (${HOST_BMC_NAME}) has no Redfish reset action"
  log "Sending ${reset_type} to server chassis $(host_bmc_label "$host_index")"
  host_bmc_redfish_persistent POST "https://${HOST_BMC_IP}${reset_path}" "{\"ResetType\":\"${reset_type}\"}" response
  code="$(bmc_redfish_code "$response")"
  [[ "$code" =~ ^2 ]] || die "${reset_type} request to server BMC ${HOST_BMC_IP} (${HOST_BMC_NAME}) returned HTTP ${code}"
}

# Polls a chassis PowerState until it matches `want`, up to `timeout_s`
# seconds. Returns 1 (does not die) on timeout so callers can fall back to
# another reset type.
chassis_wait_state() {
  local host_index="$1" want="$2" timeout_s="$3"
  local start=$SECONDS state=""
  while [[ "$state" != "$want" ]]; do
    if ((SECONDS - start >= timeout_s)); then
      log "WARNING: server chassis $(host_bmc_label "$host_index") did not reach ${want} within ${timeout_s}s (last state ${state:-unknown})"
      return 1
    fi
    sleep 5
    state="$(chassis_power_state "$host_index")"
  done
  log "Server chassis $(host_bmc_label "$host_index") is ${state}"
  return 0
}

# Powers on every configured server chassis, then waits until each static
# DPU BMC answers. Already-on chassis are left alone. No BareMetalHost is created.
power_on_zero_trust_hosts() {
  local host_index state powered_any=false
  log "Ensuring ${WORKER_COUNT} server chassis powered on"
  for ((host_index = 1; host_index <= WORKER_COUNT; host_index++)); do
    state="$(chassis_power_state "$host_index")"
    if [[ "$state" == "On" ]]; then
      log "Server chassis $(host_bmc_label "$host_index") is already powered on"
      continue
    fi
    log "Powering on server chassis $(host_bmc_label "$host_index"), current state ${state:-unknown}"
    chassis_reset "$host_index" On
    chassis_wait_state "$host_index" On "$WAIT_SHORT" \
      || die "Timed out waiting for server chassis $(host_bmc_label "$host_index") to power on"
    powered_any=true
  done

  # Only wait for the DPU BMCs when a chassis actually transitioned from off
  # to on. On re-runs every chassis is already on and DPF may be
  # mid-provisioning, when the DPU BMC Redfish service can be busy or the
  # BMC briefly unreachable while the DPU is being reset — a healthy install
  # must not fail over that.
  if [[ "$powered_any" == true ]]; then
    wait_zero_trust_dpu_bmcs_reachable "powering on the server chassis"
  fi
}

# Writes a curl config file (0600) with the DPU BMC root credentials into
# the DPU_BMC_CURL_CONFIG variable, so credentials never appear on a command
# line. Never call this inside command substitution: the file must outlive
# the call. In the main shell the files are removed by an EXIT trap (only
# when no trap exists yet); in a subshell, e.g. when wait_dpu_bmcs_reachable
# runs on the right side of a pipe, the trap fires when that subshell exits.
ZT_DPU_CURL_CONFIGS=()
DPU_BMC_CURL_CONFIG=""
dpu_bmc_curl_config() {
  local escaped
  [[ -n "${ZT_DPU_BMC_ROOT_PASSWORD:-}" ]] || die "ZT_DPU_BMC_ROOT_PASSWORD is required for DPU BMC access"
  [[ "$ZT_DPU_BMC_ROOT_PASSWORD" != *$'\n'* && "$ZT_DPU_BMC_ROOT_PASSWORD" != *$'\r'* ]] \
    || die "ZT_DPU_BMC_ROOT_PASSWORD must not contain a line break"
  DPU_BMC_CURL_CONFIG="$(mktemp)"
  chmod 600 "$DPU_BMC_CURL_CONFIG"
  escaped="${ZT_DPU_BMC_ROOT_PASSWORD//\\/\\\\}"
  escaped="${escaped//\"/\\\"}"
  printf 'user = "root:%s"\n' "$escaped" >"$DPU_BMC_CURL_CONFIG"
  if ((BASHPID == $$)); then
    ZT_DPU_CURL_CONFIGS+=("$DPU_BMC_CURL_CONFIG")
    if ((${#ZT_DPU_CURL_CONFIGS[@]} == 1)) && [[ -z "$(trap -p EXIT)" ]]; then
      trap 'rm -f -- "${ZT_DPU_CURL_CONFIGS[@]}"' EXIT
    fi
  else
    trap 'rm -f -- "$DPU_BMC_CURL_CONFIG"' EXIT
  fi
}

# Probes a DPU BMC Redfish endpoint and prints the HTTP status code, or
# nothing when the BMC did not answer at all. Any HTTP answer counts as the
# BMC being up: during BFB installation and DPU resets the Redfish service
# can reply with a busy error while the BMC itself is reachable.
dpu_bmc_probe() {
  local cfg="$1" bmc_ip="$2" code
  code="$(curl -sk --config "$cfg" --connect-timeout 5 --max-time 10 -o /dev/null \
    -w '%{http_code}' "https://${bmc_ip}/redfish/v1/Systems/Bluefield" || true)"
  [[ -n "$code" && "$code" != "000" ]] && printf '%s' "$code"
  return 0
}

# Attempts to restart a hung Redfish service (bmcweb) on a DPU BMC. The
# eBMC's Redfish daemon occasionally hangs under sustained polling (seen on
# BF-25.07-4): the BMC keeps answering ICMP and SSH — only HTTP dies — and
# 'systemctl restart bmcweb' revives it. Best effort: logs either way and
# never fails the caller; the wait's die message covers the manual path.
# The password goes through a 0600 temp file for sshpass -f so it never
# appears in a process listing, like bmc_redfish's curl config.
restart_bmcweb() {
  local bmc_ip="$1" passfile
  command -v sshpass >/dev/null 2>&1 || {
    log "WARNING: DPU BMC ${bmc_ip}: sshpass not found; 'ssh root@${bmc_ip} systemctl restart bmcweb' manually if its Redfish stays hung"
    return 0
  }
  passfile="$(mktemp)"
  chmod 600 "$passfile"
  printf '%s\n' "$ZT_DPU_BMC_ROOT_PASSWORD" >"$passfile"
  if sshpass -f "$passfile" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=8 -o PubkeyAuthentication=no "root@${bmc_ip}" 'systemctl restart bmcweb' >/dev/null 2>&1; then
    log "DPU BMC ${bmc_ip}: restarted the hung bmcweb service over SSH"
  else
    log "WARNING: DPU BMC ${bmc_ip}: bmcweb restart over SSH failed (SSH refused, or credentials rejected); 'ssh root@${bmc_ip} systemctl restart bmcweb' manually if its Redfish stays hung"
  fi
  rm -f "$passfile"
  return 0
}

# Reboots a DPU BMC entirely — out-of-band: host power and the NIC are
# unaffected, stored configuration (RShim, privileges) persists, and the BMC
# serves Redfish again one to two minutes after booting. Used when even a
# bmcweb restart does not recover Redfish, because the wedge can sit deeper
# than the web daemon. Best effort like restart_bmcweb: logs and returns.
reboot_dpu_bmc() {
  local bmc_ip="$1" passfile
  command -v sshpass >/dev/null 2>&1 || {
    log "WARNING: DPU BMC ${bmc_ip}: sshpass not found; reboot the eBMC manually ('ssh root@${bmc_ip} reboot') if its Redfish stays down"
    return 0
  }
  passfile="$(mktemp)"
  chmod 600 "$passfile"
  printf '%s\n' "$ZT_DPU_BMC_ROOT_PASSWORD" >"$passfile"
  sshpass -f "$passfile" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=8 -o PubkeyAuthentication=no "root@${bmc_ip}" 'reboot' >/dev/null 2>&1 || true
  log "DPU BMC ${bmc_ip}: eBMC reboot requested (out-of-band; Redfish answers again one to two minutes after it boots)"
  rm -f "$passfile"
  return 0
}

# Waits for each DPU BMC address read on stdin to answer Redfish. Used after
# a chassis power event. Any HTTP answer counts (see dpu_bmc_probe).
# Silently skipped if curl is unavailable. A cold-booted DPU BMC normally
# serves Redfish within a couple of minutes (every clean boot measured
# answered within seconds), so the WAIT_SHORT bound (180s by default) keeps
# failures fast; raise WAIT_SHORT in .env for an unusually slow BMC. Before
# the BMC even answers ping, though, the wait runs on WAIT_CHASSIS_BOOT
# (600s by default): the DPU slot has no power until the chassis finishes
# POST, and that is the host's boot budget, not the BMC's. When a
# BMC answers ICMP but not Redfish, a hint is logged once (the two
# explanations — a still-booting Redfish service and a hung one, which
# recovers only via 'systemctl restart bmcweb' over SSH — need opposite
# responses), and the timeout message names the state it observed.
wait_dpu_bmcs_reachable() {
  local after="${1:-the chassis power event}"
  local bmc_ip start cfg code icmp=false icmp_hinted=0
  command -v curl >/dev/null 2>&1 || return 0
  dpu_bmc_curl_config
  cfg="$DPU_BMC_CURL_CONFIG"
  log "Waiting up to ${WAIT_SHORT}s for each DPU BMC to answer after ${after}"
  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue
    start=$SECONDS
    icmp_hinted=0
    code="$(dpu_bmc_probe "$cfg" "$bmc_ip")"
    while [[ -z "$code" ]]; do
      if command -v ping >/dev/null 2>&1; then
        ping -c 1 -W 3 "$bmc_ip" >/dev/null 2>&1 && icmp=true || icmp=false
      fi
      # Escalation ladder while ICMP answers but Redfish does not:
      # 1. at 60s, restart bmcweb once (the common hung-daemon failure
      #    mode handles in seconds-to-minutes), extending the deadline;
      # 2. if that grace runs out, reboot the whole eBMC once (the wedge
      #    can sit deeper than the web daemon; a BMC reboot is out-of-band
      #    and safe), extending it again.
      if [[ "$icmp" == true && "$icmp_hinted" == 0 && $((SECONDS - start)) -ge 60 ]]; then
        log "DPU BMC ${bmc_ip} answers ping but not Redfish — restarting its bmcweb service (a hung eBMC Redfish daemon only recovers via a restart)"
        restart_bmcweb "$bmc_ip"
        icmp_hinted=1
      elif [[ "$icmp" == true && "$icmp_hinted" == 1 && $((SECONDS - start)) -ge WAIT_SHORT ]]; then
        log "DPU BMC ${bmc_ip} still answers ping but not Redfish after the bmcweb restart — rebooting the whole eBMC (out-of-band: host and NIC are unaffected)"
        reboot_dpu_bmc "$bmc_ip"
        icmp_hinted=2
      fi
      # Deadline: without ICMP the DPU BMC has no power yet, which runs on
      # the host's boot budget, not the BMC's. A bare PowerCycle puts the
      # chassis through a full cold POST; the DPU BMC is powered by PCIe
      # slot aux power and answers nothing until POST brings the slot up,
      # which on a slow server takes minutes. Only once ICMP answers does
      # the WAIT_SHORT-based bmcweb/eBMC escalation ladder apply.
      local deadline
      if [[ "$icmp" == true ]]; then
        deadline=$((WAIT_SHORT + icmp_hinted * 120))
      else
        deadline=${WAIT_CHASSIS_BOOT:-600}
      fi
      if ((SECONDS - start >= deadline)); then
        if [[ "$icmp" != true ]]; then
          die "DPU BMC ${bmc_ip} did not answer (or answer ping) within ${deadline}s of ${after}. The chassis may still be in POST, which powers the DPU slot late; raise WAIT_CHASSIS_BOOT in .env for a slow server, or check that the slot provides standby power while the chassis is on."
        fi
        case "$icmp_hinted" in
          2)
            die "DPU BMC ${bmc_ip} answers ping but did not answer Redfish even after a bmcweb restart and a full eBMC reboot. Investigate by hand ('ssh root@${bmc_ip}'; systemctl status bmcweb; journalctl -u bmcweb), then re-run 'make workers' and report the eBMC bug."
            ;;
          1)
            die "DPU BMC ${bmc_ip} answers ping but did not answer Redfish after a bmcweb restart and the extended grace. Reboot the eBMC by hand ('ssh root@${bmc_ip} reboot') to check for errors, then re-run 'make workers' and report the eBMC bug."
            ;;
          *)
            die "DPU BMC ${bmc_ip} answers ping but did not answer Redfish within ${WAIT_SHORT}s of ${after}. Restart it by hand ('ssh root@${bmc_ip} systemctl restart bmcweb'), then re-run 'make workers'."
            ;;
        esac
      fi
      sleep 10
      code="$(dpu_bmc_probe "$cfg" "$bmc_ip")"
    done
    if [[ "$code" =~ ^2 ]]; then
      log "DPU BMC ${bmc_ip} is reachable"
    else
      log "DPU BMC ${bmc_ip} answered HTTP ${code} (Redfish busy); treating it as reachable"
    fi
  done
  rm -f "$cfg"
}

# Waits until each statically configured DPU BMC answers. No-op in scanning
# mode, where BMC IPs aren't known individually.
wait_zero_trust_dpu_bmcs_reachable() {
  [[ "$ZT_DPU_DISCOVERY_MODE" == "static" ]] || return 0
  list_zero_trust_dpu_bmc_ips | wait_dpu_bmcs_reachable "${1:-the chassis power event}"
}

# Power-cycles the given server chassis indexes, regardless of current
# state. Used to satisfy a DPUNode's external-reboot requirement and to
# apply DPU host privilege control changes. Callers wait for whatever BMCs
# they need afterwards.
power_cycle_zero_trust_chassis() {
  local host_index
  (($# > 0)) || die "power_cycle_zero_trust_chassis requires at least one chassis index"
  log "Power-cycling server chassis $* to apply pending DPU firmware config"
  for host_index in "$@"; do
    chassis_reset "$host_index" PowerCycle
  done
}

# Power-cycles the given server chassis with a proven sequence: graceful
# ACPI shutdown (ForceOff as backstop), a pause in Off so the DPU's NIC
# loses power long enough to fully re-read its configuration, then power
# back on. Redfish PowerCycle alone can be too brief for the DPU to reset.
chassis_graceful_power_cycle() {
  local host_index="$1"
  chassis_reset "$host_index" GracefulShutdown
  if ! chassis_wait_state "$host_index" Off 120; then
    chassis_reset "$host_index" ForceOff
    chassis_wait_state "$host_index" Off 60 \
      || die "Server chassis $(host_bmc_label "$host_index") did not power off"
  fi
  sleep 20
  chassis_reset "$host_index" On
  chassis_wait_state "$host_index" On "$WAIT_SHORT" \
    || die "Server chassis $(host_bmc_label "$host_index") did not come back after the power cycle"
}

# Prints the DPU BMC addresses this install knows about, one per line: the
# static DPU<n>_BMC_IP inventory, plus (outside static mode) the DPUDevices
# already discovered in the cluster.
list_zero_trust_dpu_bmc_ips() {
  local serial_var bmc_ip_var bmc_ip
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var:-}" ]] || continue
    bmc_ip_var="${serial_var%_SERIAL}_BMC_IP"
    bmc_ip="${!bmc_ip_var:-}"
    [[ -n "$bmc_ip" ]] && printf '%s\n' "$bmc_ip"
  done < <(list_dpu_serial_variables)
  if [[ "${ZT_DPU_DISCOVERY_MODE:-}" != "static" ]]; then
    oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system \
      -o jsonpath='{range .items[*]}{.spec.bmcIp}{"\n"}{end}' 2>/dev/null || true
  fi
}

# Prints the chassis index (DPU<n>_HOST) the given DPU serial is plugged
# into, or nothing when it has no mapping.
chassis_index_for_serial() {
  local serial="$1" serial_var host_var
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var}" ]] || continue
    [[ "${!serial_var}" == "$serial" ]] || continue
    host_var="${serial_var%_SERIAL}_HOST"
    printf '%s' "${!host_var:-}"
    return 0
  done < <(list_dpu_serial_variables)
  return 0
}

# Prints the DPU OS (oob_net0-style) address configured for the given DPU
# serial (DPU<n>_OOB_IP), or nothing when it has no mapping.
dpu_oob_ip_for_serial() {
  local serial="$1" serial_var oob_var
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var}" ]] || continue
    [[ "${!serial_var}" == "$serial" ]] || continue
    oob_var="${serial_var%_SERIAL}_OOB_IP"
    printf '%s' "${!oob_var:-}"
    return 0
  done < <(list_dpu_serial_variables)
  return 0
}

# Prints the chassis index (DPU<n>_HOST) the given DPU BMC IP is plugged
# into, or nothing when it has no mapping.
chassis_index_for_dpu_bmc_ip() {
  local bmc_ip="$1" serial_var bmc_ip_var
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var}" ]] || continue
    bmc_ip_var="${serial_var%_SERIAL}_BMC_IP"
    [[ "${!bmc_ip_var:-}" == "$bmc_ip" ]] || continue
    chassis_index_for_serial "${!serial_var}"
    return 0
  done < <(list_dpu_serial_variables)
  return 0
}

# Prints the unique chassis indexes for the DPUNode names (dpu-node-<serial>)
# read on stdin, one per line, or nothing when any of them has no DPU<n>_HOST
# mapping. Callers fall back to power-cycling every configured chassis.
chassis_indexes_for_dpu_nodes() {
  local dpu_node serial index out=""
  local -A seen=()
  while IFS= read -r dpu_node; do
    [[ -n "$dpu_node" ]] || continue
    serial="${dpu_node#dpu-node-}"
    index="$(chassis_index_for_serial "$serial")"
    if [[ -z "$index" ]]; then
      # Nothing at all: a partial answer would power-cycle the wrong subset.
      return 1
    fi
    [[ -n "${seen[$index]:-}" ]] && continue
    seen[$index]=1
    out+="${index}"$'\n'
  done
  [[ -n "$out" ]] && printf '%s' "$out"
  return 0
}

# DPU BMC Redfish path for host RShim state (BlueField-3, all firmware
# generations).
ZT_HOST_RSHIM_PATH="redfish/v1/Systems/Bluefield/Oem/Nvidia"
ZT_HOST_RSHIM_SET_PATH="${ZT_HOST_RSHIM_PATH}/Actions/HostRshim.Set"
# Host privilege controls live at different Redfish locations across DPU BMC
# firmware generations; both expose the same eight granular controls:
# - "config" (older): HostPrivilegeConfig (plus /Settings for pending
#   values) under the network adapter, a PrivilegeSettings map with a
#   PrivilegeMode preset, written with PATCH.
# - "external" (newer): Connectx/ExternalHostPrivileges under the OEM
#   computer system, an ExternalHostPrivilege map of HostPriv* keys, written
#   by POSTing the ExternalHostPrivilege.Set action.
ZT_PRIVILEGE_CONFIG_PATH="redfish/v1/Chassis/Card1/NetworkAdapters/NvidiaNetworkAdapter/Oem/Nvidia/HostPrivilegeConfig"
ZT_PRIVILEGE_EXTERNAL_PATH="redfish/v1/Systems/Bluefield/Oem/Nvidia/Connectx/ExternalHostPrivileges"

# Prints the host privilege schema ("config" or "external") a DPU BMC
# firmware uses, or nothing when the firmware exposes no host privilege
# controls. Returns 1 when a privilege document cannot be read (BMC
# unreachable, credentials rejected), which callers treat as fatal. Warnings
# go to stderr: this function is called in command substitution, so its
# stdout must carry only the schema.
dpu_bmc_privilege_schema() {
  local bmc_ip="$1" response code
  response="$(dpu_bmc_redfish GET "https://${bmc_ip}/${ZT_PRIVILEGE_CONFIG_PATH}")"
  code="$(bmc_redfish_code "$response")"
  if [[ "$code" =~ ^2 ]]; then
    printf 'config\n'
    return 0
  fi
  if [[ "$code" != "404" ]]; then
    printf 'WARNING: DPU BMC %s: host privilege document %s returned HTTP %s\n' "$bmc_ip" "$ZT_PRIVILEGE_CONFIG_PATH" "${code:-no answer}" >&2
    return 1
  fi
  response="$(dpu_bmc_redfish GET "https://${bmc_ip}/${ZT_PRIVILEGE_EXTERNAL_PATH}")"
  code="$(bmc_redfish_code "$response")"
  if [[ "$code" =~ ^2 ]]; then
    printf 'external\n'
    return 0
  fi
  if [[ "$code" != "404" ]]; then
    printf 'WARNING: DPU BMC %s: host privilege document %s returned HTTP %s\n' "$bmc_ip" "$ZT_PRIVILEGE_EXTERNAL_PATH" "${code:-no answer}" >&2
    return 1
  fi
  return 0
}

# Prints the Redfish path of a host privilege document for a firmware
# schema: "force" is the document in force, "settings" the pending one.
# Newer firmware has no separate pending document, so both kinds read the
# same resource.
dpu_bmc_privilege_path() {
  local schema="$1" kind="$2"
  case "$schema" in
    config)
      if [[ "$kind" == "settings" ]]; then
        printf '%s/Settings' "$ZT_PRIVILEGE_CONFIG_PATH"
      else
        printf '%s' "$ZT_PRIVILEGE_CONFIG_PATH"
      fi
      ;;
    external)
      printf '%s' "$ZT_PRIVILEGE_EXTERNAL_PATH"
      ;;
  esac
}

# Prints the JSON key holding the granular controls for a firmware schema.
dpu_bmc_privilege_container() {
  case "$1" in
    config) printf 'PrivilegeSettings' ;;
    external) printf 'ExternalHostPrivilege' ;;
  esac
}

# Prints the comma-separated granular control keys for a firmware schema.
# The documents also carry non-control fields (a PrivilegeMode preset, bool
# flags), so only these keys are compared.
dpu_bmc_privilege_keys() {
  case "$1" in
    config) printf 'FirmwareUpdate,FlashAccess,GlobalParametersAccess,HostParametersAccess,InternalCPUAccess,NicReset,PccUpdate,PortAccess' ;;
    external) printf 'HostPrivFwUpdate,HostPrivFlashAccess,HostPrivNicReset,HostPrivNvGlobal,HostPrivNvHost,HostPrivNvInternalCpu,HostPrivNvPort,HostPrivPccUpdate' ;;
  esac
}

# Prints the number of network ports (eth*) of a DPU's adapter, read through
# the DPU BMC's Redfish Ports collection, or nothing when it cannot be read.
# The collection also lists the BMC's out-of-band management port (oob0),
# which is not a network port. Used by validate_dpu_hardware in Zero Trust
# mode, where the dpu-detector that sets the dpudevice-num-of-pfs label is
# disabled.
dpu_bmc_network_port_count() {
  local bmc_ip="$1" response code body
  response="$(dpu_bmc_redfish GET "https://${bmc_ip}/redfish/v1/Chassis/Card1/NetworkAdapters/NvidiaNetworkAdapter/Ports")"
  code="$(bmc_redfish_code "$response")"
  [[ "$code" =~ ^2 ]] || return 1
  body="$(bmc_redfish_body "$response")"
  printf '%s\n' "$body" | python3 -c '
import json, sys
try:
    members = json.load(sys.stdin).get("Members") or []
except Exception:
    sys.exit(1)
eth = [m for m in members if str(m.get("@odata.id", "")).rsplit("/", 1)[-1].startswith("eth")]
if not eth:
    sys.exit(1)
print(len(eth))
' 2>/dev/null
}

# Prints the ConnectX (NIC) firmware version of a DPU, read through the DPU
# BMC's Redfish firmware inventory (UpdateService/FirmwareInventory/DPU_NIC),
# or nothing when it cannot be read. The BMC reads it from the NIC over
# NCSI, so it is available before the DPU OS exists. The NIC firmware is
# what the mlx5 driver runs on during the generic RHCOS boot, before the
# bluefield-ocp layer updates it: a firmware the driver cannot switch to
# switchdev mode on fails provisioning with mlx5_core error -110
# (NVIDIA-1811).
dpu_bmc_nic_fw_version() {
  local bmc_ip="$1"
  dpu_bmc_redfish_value "$bmc_ip" \
    "redfish/v1/UpdateService/FirmwareInventory/DPU_NIC" "Version" || true
}

# Logs the boot-chain (ATF, BSP, UEFI) and installed OS image versions of a
# DPU through its BMC Redfish firmware inventory. Informational audit trail
# only: the BFB re-flashes all of these before the DPU boots, so unlike the
# NIC firmware they cannot affect provisioning. Entries the BMC does not
# report are skipped silently. Zero Trust only: it queries the DPU's own BMC,
# and a host chassis BMC does not expose the DPU's boot-chain inventory.
dpu_bmc_log_firmware_inventory() {
  local bmc_ip="$1" label="$2" id version
  for id in DPU_ATF DPU_BSP DPU_UEFI DPU_OS; do
    version="$(dpu_bmc_redfish_value "$bmc_ip" "redfish/v1/UpdateService/FirmwareInventory/${id}" "Version" || true)"
    [[ -n "$version" ]] || continue
    log "${label}: ${id} ${version}"
  done
}

# Logs the NIC firmware version one DPU runs and warns when it differs from
# the BFB_NIC_FW pin. Best effort and never fatal: Redfish (and the BMC's
# NCSI channel behind it) exposes the version but not whether the mlx5 driver
# can switch it to switchdev mode, and the versions known to differ there
# (32.49.1014 good, 32.49.1120 bad, NVIDIA-1811) share the same major.minor,
# so the version alone cannot decide support. A mismatch is only a warning:
# the first boot runs on the installed firmware and only the bluefield-ocp
# layer updates it afterwards.
check_dpu_nic_firmware() {
  local label="$1" version="$2"
  if [[ -z "$version" ]]; then
    log "WARNING: the NIC firmware version of ${label} could not be read; skipping its firmware check"
    return 0
  fi
  if [[ -z "${BFB_NIC_FW:-}" ]]; then
    log "${label} runs NIC firmware ${version} (BFB_NIC_FW unset; skipping the version comparison)"
    return 0
  fi
  if [[ "$version" == "$BFB_NIC_FW" ]]; then
    log "${label} runs NIC firmware ${version}, matching BFB_NIC_FW"
  else
    log "WARNING: ${label} runs NIC firmware ${version}, but BFB_NIC_FW pins ${BFB_NIC_FW}. The first boot runs on the installed firmware: when the mlx5 driver cannot switch it to switchdev mode it fails with error -110 and provisioning stalls before the bluefield-ocp layer can update it (NVIDIA-1811). Pre-flash the DPU (scripts/dpu-test.sh --reflash) or correct BFB_NIC_FW if the pin is stale."
  fi
}

# check_dpu_bmc_firmware <label> <bmc_ip>
# Reads the DPU BMC's own firmware version over Redfish and compares it
# against the BFB_BMC_FW pin. Best effort like the trust mode check: skipped
# with a warning when the version cannot be read. A mismatch warns loudly —
# the install can proceed on older BMC firmware, but the Redfish OOB
# privilege schema (HostPrivilegeConfig) that the mode-switch automation
# relies on was introduced in BMC v26.01, and on older firmware the mode
# switch needs the fragile ARM-side SSH fallback that requires the ZT-era
# DPU OS image with MFT tools to still be installed.
check_dpu_bmc_firmware() {
  local label="$1" bmc_ip="$2" version
  version="$(dpu_bmc_redfish_value "$bmc_ip" "redfish/v1/UpdateService/FirmwareInventory/BMC_Firmware" Version || true)"
  if [[ -z "$version" ]]; then
    log "WARNING: the BMC firmware version of ${label} could not be read; skipping its version check"
    return 0
  fi
  if [[ -z "${BFB_BMC_FW:-}" ]]; then
    log "${label} runs BMC firmware ${version} (BFB_BMC_FW unset; skipping the version comparison)"
    return 0
  fi
  if [[ "$version" == "$BFB_BMC_FW" ]]; then
    log "${label} runs BMC firmware ${version}, matching BFB_BMC_FW"
  else
    log "WARNING: ${label} runs BMC firmware ${version}, but BFB_BMC_FW pins ${BFB_BMC_FW}. On BMC firmware older than v26.01 the Redfish HostPrivilegeConfig schema does not exist: mode switching falls back to the granular controls and the ARM-side SSH recovery, which requires the ZT-era DPU OS image with MFT tools to still be installed (the host-trusted flow's image has none). Update the BMC (extract bf3-bmc-fw.fwpkg from a DOCA fw-bundle and push it via UpdateService), or correct BFB_BMC_FW if the pin is stale."
  fi
}

# Prints one dotted key's value from a JSON document on a DPU BMC, or
# nothing when the document or key is unreadable.
dpu_bmc_redfish_value() {
  local bmc_ip="$1" path="$2" key="$3"
  local response code body
  response="$(dpu_bmc_redfish GET "https://${bmc_ip}/${path}")"
  code="$(bmc_redfish_code "$response")"
  body="$(bmc_redfish_body "$response")"
  [[ "$code" =~ ^2 ]] || return 1
  printf '%s\n' "$body" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for part in sys.argv[1].split("."):
    d = d.get(part) if isinstance(d, dict) else None
    if d is None:
        sys.exit(1)
print(d)
' "$key" 2>/dev/null
}

# Reads a Redfish key, retrying for up to WAIT_SHORT until it matches the
# expected pattern: right after a chassis power-on or power cycle the
# bmcweb restart in wait_dpu_bmcs_reachable can leave the OEM documents
# unanswerable for another minute, and a single read mistakes that
# settling window for a permanent trust state. Sets the variable named by
# the fifth argument to the last value read and returns 1 when the budget
# runs out; it returns the value through that variable (never stdout) so
# the retry log lines stay out of any command substitution.
dpu_bmc_read_key_with_retry() {
  local bmc_ip="$1" path="$2" key="$3" pattern="$4" outvar="$5"
  # The locals below avoid common value names on purpose: printf -v resolves
  # the outvar name in this scope, and a local with the same name would
  # shadow the caller's variable and silently drop the value.
  local probe_value start=$SECONDS
  while true; do
    probe_value="$(dpu_bmc_redfish_value "$bmc_ip" "$path" "$key" || true)"
    if [[ "$probe_value" =~ $pattern ]]; then
      printf -v "$outvar" '%s' "$probe_value"
      return 0
    fi
    if ((SECONDS - start >= WAIT_SHORT)); then
      printf -v "$outvar" '%s' "${probe_value:-}"
      return 1
    fi
    log "DPU BMC ${bmc_ip}: ${key} reads '${probe_value:-no answer}'; retrying while bmcweb settles after the power event (${WAIT_SHORT}s budget)"
    sleep 10
  done
}

# Prints the granular host privilege controls of a DPU BMC whose value
# matches the comparison ("enabled", "not_default", or "not_enabled"), comma
# separated, or "none". Prints nothing when the document is unreadable.
dpu_bmc_host_privilege_controls() {
  local bmc_ip="$1" schema="$2" kind="$3" compare="$4"
  local path container keys response code body
  path="$(dpu_bmc_privilege_path "$schema" "$kind")"
  container="$(dpu_bmc_privilege_container "$schema")"
  keys="$(dpu_bmc_privilege_keys "$schema")"
  response="$(dpu_bmc_redfish GET "https://${bmc_ip}/${path}")"
  code="$(bmc_redfish_code "$response")"
  body="$(bmc_redfish_body "$response")"
  [[ "$code" =~ ^2 ]] || return 1
  printf '%s\n' "$body" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
keys = sys.argv[3].split(",")
s = d.get(sys.argv[2])
if not isinstance(s, dict) or any(not isinstance(s.get(k), str) for k in keys):
    sys.exit(1)
compare = sys.argv[1]
match = []
for key in keys:
    if compare == "enabled":
        ok = s[key] == "Enabled"
    elif compare == "not_default":
        ok = s[key] != "Default"
    else:
        ok = s[key] != "Enabled"
    if ok:
        match.append(key)
print(",".join(match) if match else "none")
' "$compare" "$container" "$keys" 2>/dev/null
}

# Prints "trusted" when the DPU BMC grants the host everything a
# host-trusted install needs — host RShim Enabled plus, on the config
# schema, PrivilegeMode Privileged, and on the external schema, every
# granular control Enabled — or "restricted" when it carries Zero Trust's
# host-isolating configuration. Prints nothing when the state cannot be
# read. This reports only what the BMC was asked to enforce: whether the
# DPU's NIC firmware actually enforces it is observable only from the host
# (see dms_host_trust_level), after a real chassis power cycle applied it.
dpu_bmc_host_trust_state() {
  local bmc_ip="$1" schema="$2" state mode not_enabled
  state="$(dpu_bmc_redfish_value "$bmc_ip" "$ZT_HOST_RSHIM_PATH" HostRshim || true)"
  [[ "$state" == "Enabled" || "$state" == "Disabled" ]] || return 1
  if [[ "$schema" == "config" ]]; then
    mode="$(dpu_bmc_redfish_value "$bmc_ip" "$ZT_PRIVILEGE_CONFIG_PATH" PrivilegeMode || true)"
    [[ -n "$mode" ]] || return 1
    if [[ "$state" == "Enabled" && "$mode" == "Privileged" ]]; then
      printf 'trusted'
    else
      printf 'restricted'
    fi
  else
    not_enabled="$(dpu_bmc_host_privilege_controls "$bmc_ip" "$schema" force not_enabled || true)"
    [[ -n "$not_enabled" ]] || return 1
    if [[ "$state" == "Enabled" && "$not_enabled" == "none" ]]; then
      printf 'trusted'
    else
      printf 'restricted'
    fi
  fi
}

# Sends a JSON body with METHOD to a DPU BMC path. Returns 1 (does not die)
# on anything but a 2xx answer so callers can collect failures.
dpu_bmc_redfish_write() {
  local method="$1" url="$2" body="$3"
  local response code
  response="$(dpu_bmc_redfish "$method" "$url" "$body")"
  code="$(bmc_redfish_code "$response")"
  if [[ "$code" =~ ^2 ]]; then
    return 0
  fi
  log "WARNING: ${method} ${url} returned HTTP ${code:-no answer}"
  return 1
}

# Body that resets every granular host privilege control to Default while
# keeping the host at the Privileged preset, for older (config-schema) DPU
# BMC firmware; see reset_zero_trust_privilege_controls.
ZT_HOST_PRIVILEGE_DEFAULT_BODY='{"PrivilegeSettings":{"FirmwareUpdate":"Default","FlashAccess":"Default","GlobalParametersAccess":"Default","HostParametersAccess":"Default","InternalCPUAccess":"Default","NicReset":"Default","PccUpdate":"Default","PortAccess":"Default","HostPrivilegeLevel":"Privileged","ManagementInterfaceEnabled":true,"PortOwnerEnabled":true,"ReadCountersEnabled":true,"TracerEnabled":true}}'

# Requests every granular host privilege control on a DPU BMC be set to the
# given value ("Default" or "Enabled"). Older (config-schema) firmware is
# written by PATCHing the HostPrivilegeConfig Settings document (Default
# sends the full reset body; Enabled sends the Privileged preset). Newer
# (external-schema) firmware is written by POSTing the
# ExternalHostPrivilege.Set action with every control. Returns 1 (does not
# die) on failure so callers can collect failures.
dpu_bmc_request_privilege_controls() {
  local bmc_ip="$1" schema="$2" value="$3"
  local response code out target json
  case "$schema" in
    config)
      if [[ "$value" == "Default" ]]; then
        dpu_bmc_redfish_write PATCH "https://${bmc_ip}/${ZT_PRIVILEGE_CONFIG_PATH}/Settings" "$ZT_HOST_PRIVILEGE_DEFAULT_BODY"
      else
        dpu_bmc_redfish_write PATCH "https://${bmc_ip}/${ZT_PRIVILEGE_CONFIG_PATH}/Settings" '{"PrivilegeMode":"Privileged"}'
      fi
      ;;
    external)
      response="$(dpu_bmc_redfish GET "https://${bmc_ip}/${ZT_PRIVILEGE_EXTERNAL_PATH}")"
      code="$(bmc_redfish_code "$response")"
      [[ "$code" =~ ^2 ]] || return 1
      out="$(printf '%s\n' "$(bmc_redfish_body "$response")" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
target = ((d.get("Actions") or {}).get("#ExternalHostPrivilege.Set") or {}).get("target", "")
values = {k: sys.argv[1] for k, v in (d.get("ExternalHostPrivilege") or {}).items() if isinstance(v, str)}
print(target)
print(json.dumps(values))
' "$value" 2>/dev/null)" || return 1
      target="$(head -n 1 <<<"$out")"
      json="$(tail -n +2 <<<"$out")"
      if [[ -z "$target" || "$json" == "{}" ]]; then
        log "WARNING: DPU BMC ${bmc_ip}: no ExternalHostPrivilege.Set action with controls was found"
        return 1
      fi
      dpu_bmc_redfish_write POST "https://${bmc_ip}${target}" "$json"
      ;;
    *)
      return 1
      ;;
  esac
}

# Before a Zero Trust install, prepares every DPU BMC for host isolation.
# Two layers, mirroring restore_host_trusted_dpus in the other direction:
# 1. The granular host privilege controls are set back to Default: a DPU
#    BMC with one of the eight controls Enabled rejects the host
#    restriction DPF applies during Zero Trust provisioning, so the DPU
#    would stall in the DPU Config phase.
# 2. Host RShim is requested Disabled: DPF enables the DPU BMC's own RShim
#    during Config FW Parameters, and RShim has exactly one owner — while
#    host RShim is in force the BMC RShim cannot attach, and Zero Trust
#    stalls with FWConfigured/BMCRShimWaitTimeout (hardware that last ran
#    host-trusted carries HostRShim Enabled from its restore). Host RShim
#    writes are pending-only: they apply at a chassis power cycle and the
#    BMC cannot show whether one is pending, so the request is sent on
#    every run until a cycle has applied it, exactly like the restore's
#    writes.
# Only chassis hosting a DPU whose privilege controls are Enabled in force
# or whose HostRshim is not Disabled in force are power-cycled, so a
# running Zero Trust host is never touched. Runs at the end of the dpf
# phase, once DPUDevices exist (scanning mode discovers the BMC addresses
# there).
reset_zero_trust_privilege_controls() {
  local bmc_ips bmc_ip schema state in_force pending index start not_applied
  local -a reset_ips=() verify_ips=() rshim_ips=() failed=()
  local -A cycle_set=() schema_for=()
  local cycle_all=false

  bmc_ips="$(list_zero_trust_dpu_bmc_ips)"
  if [[ -z "${bmc_ips//$'\n'/}" ]]; then
    log "No DPU BMC addresses are known yet; skipping the host privilege control and host RShim checks"
    return 0
  fi

  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue

    # Host RShim: single-owner with the BMC RShim Zero Trust needs. The
    # read retries: the bmcweb restart in the reachability wait can leave
    # Redfish unanswerable for another minute after a power event.
    dpu_bmc_read_key_with_retry "$bmc_ip" "$ZT_HOST_RSHIM_PATH" HostRshim '^(Enabled|Disabled)$' state || true
    if [[ "$state" != "Enabled" && "$state" != "Disabled" ]]; then
      die "DPU BMC ${bmc_ip}: HostRshim reads '${state:-no answer}'; no DPU BMC was changed"
    fi
    index="$(chassis_index_for_dpu_bmc_ip "$bmc_ip")"
    if [[ "$state" == "Disabled" ]]; then
      log "DPU BMC ${bmc_ip}: host RShim Disabled"
    else
      log "DPU BMC ${bmc_ip}: host RShim ${state}; requesting Disabled so the BMC RShim can engage"
      rshim_ips+=("$bmc_ip")
      if [[ -n "$index" ]]; then
        cycle_set["$index"]=1
      else
        cycle_all=true
      fi
    fi

    if ! schema="$(dpu_bmc_privilege_schema "$bmc_ip")"; then
      die "DPU BMC ${bmc_ip}: host privilege controls are not readable; no DPU BMC was changed"
    fi
    if [[ -z "$schema" ]]; then
      log "DPU BMC ${bmc_ip}: firmware exposes no host privilege controls; nothing to reset"
      continue
    fi
    schema_for["$bmc_ip"]="$schema"
    in_force="$(dpu_bmc_host_privilege_controls "$bmc_ip" "$schema" force enabled || true)"
    pending="$(dpu_bmc_host_privilege_controls "$bmc_ip" "$schema" settings enabled || true)"
    if [[ -z "$in_force" || -z "$pending" ]]; then
      die "DPU BMC ${bmc_ip}: host privilege controls are not readable; no DPU BMC was changed"
    fi
    if [[ "$in_force" == "none" && "$pending" == "none" ]]; then
      log "DPU BMC ${bmc_ip}: no granular host privilege control is Enabled"
      continue
    fi
    log "DPU BMC ${bmc_ip}: host privilege controls Enabled in force: ${in_force}, pending: ${pending}"
    reset_ips+=("$bmc_ip")
    if [[ "$in_force" != "none" ]]; then
      verify_ips+=("$bmc_ip")
      if [[ -n "$index" ]]; then
        cycle_set["$index"]=1
      else
        cycle_all=true
      fi
    fi
  done <<<"$bmc_ips"

  if ((${#reset_ips[@]} == 0 && ${#rshim_ips[@]} == 0)); then
    log "Every DPU BMC already has Default privilege controls and Disabled host RShim"
    return 0
  fi

  for bmc_ip in "${rshim_ips[@]}"; do
    if ! dpu_bmc_redfish_write POST "https://${bmc_ip}/${ZT_HOST_RSHIM_SET_PATH}" '{"HostRshim":"Disabled"}'; then
      failed+=("$bmc_ip")
      continue
    fi
    log "DPU BMC ${bmc_ip}: host RShim Disabled requested (pending until the chassis power cycle)"
  done
  for bmc_ip in "${reset_ips[@]}"; do
    if ! dpu_bmc_request_privilege_controls "$bmc_ip" "${schema_for[$bmc_ip]}" Default; then
      failed+=("$bmc_ip")
      continue
    fi
    pending="$(dpu_bmc_host_privilege_controls "$bmc_ip" "${schema_for[$bmc_ip]}" settings not_default || true)"
    if [[ "$pending" != "none" ]]; then
      if [[ "${schema_for[$bmc_ip]}" == "config" ]]; then
        log "WARNING: DPU BMC ${bmc_ip}: host privilege Settings has '${pending:-no answer}' not Default after the PATCH"
        failed+=("$bmc_ip")
        continue
      fi
      # Newer firmware has no separate pending document; the values can
      # apply at the next power cycle. The in-force check after the cycle
      # below is the gate.
      log "DPU BMC ${bmc_ip}: privilege values do not read Default yet; they may apply at the next power cycle"
    fi
    log "DPU BMC ${bmc_ip}: granular host privilege controls Default requested"
  done
  if ((${#failed[@]} > 0)); then
    die "Could not prepare the DPU BMCs ${failed[*]} for Zero Trust (host privilege controls Default / host RShim Disabled). Set each up by hand (see the 'Host privilege controls before a Zero Trust install' section in README.md), then power-cycle the chassis of each and re-run 'make reset-dpu-privilege-controls'."
  fi

  if ((${#verify_ips[@]} == 0 && ${#rshim_ips[@]} == 0)); then
    log "No host privilege control is Enabled in force and no host RShim is Enabled; no power cycle is needed"
    return 0
  fi

  if [[ "$cycle_all" == true ]]; then
    power_cycle_zero_trust_chassis $(seq 1 "$WORKER_COUNT")
  else
    power_cycle_zero_trust_chassis $(printf '%s\n' "${!cycle_set[@]}")
  fi
  # Wait for the BMC of every DPU this reset touched — privilege resets and
  # host RShim requests alike: the cycle above just dropped their chassis,
  # and the in-force checks below would race a still-booting BMC otherwise.
  { printf '%s\n' "${verify_ips[@]}"
    printf '%s\n' "${rshim_ips[@]}"
  } | sort -u | wait_dpu_bmcs_reachable "the chassis power cycle"

  # Redfish can answer before the NIC record is current, so retry for 2 minutes.
  start=$SECONDS
  while true; do
    not_applied=""
    for bmc_ip in "${verify_ips[@]}"; do
      in_force="$(dpu_bmc_host_privilege_controls "$bmc_ip" "${schema_for[$bmc_ip]}" force not_default || true)"
      [[ "$in_force" == "none" ]] || not_applied+=" ${bmc_ip} (${in_force:-no answer})"
    done
    [[ -z "$not_applied" ]] && break
    if ((SECONDS - start >= 120)); then
      die "Host privilege controls are not Default in force after the power cycle on${not_applied}. The Zero Trust install would stay in DPU Config; re-run 'make reset-dpu-privilege-controls'."
    fi
    sleep 20
  done
  if ((${#verify_ips[@]} > 0)); then
    log "Granular host privilege controls are Default in force on every power-cycled DPU BMC"
  fi

  start=$SECONDS
  while true; do
    problems=""
    for bmc_ip in "${rshim_ips[@]}"; do
      state="$(dpu_bmc_redfish_value "$bmc_ip" "$ZT_HOST_RSHIM_PATH" HostRshim || true)"
      if [[ -z "$state" ]]; then
        # The BMC was just power-cycled; Redfish can answer before its
        # records are current, or not answer at all while it boots. Keep
        # retrying rather than treating silence as a wrong value.
        problems+="${bmc_ip} (no answer from its BMC),"
      elif [[ "$state" != "Disabled" ]]; then
        problems+="${bmc_ip} (HostRshim ${state}),"
      fi
    done
    [[ -z "$problems" ]] && break
    if ((SECONDS - start >= 300)); then
      problems="${problems%,}"
      problems="${problems//,/ and }"
      die "Host RShim did not become Disabled in force after the power cycle: ${problems}. While it stays Enabled the BMC RShim cannot engage (RShim has a single owner) and the Zero Trust install stalls in Config FW Parameters; re-run 'make reset-dpu-privilege-controls'."
    fi
    sleep 20
  done
  if ((${#rshim_ips[@]} > 0)); then
    log "Host RShim is Disabled in force on every power-cycled DPU BMC"
  fi
}

# Turns host access back on after a Zero Trust install, undoing both layers
# of its hardware changes. Zero Trust disables host RShim through the DPU
# BMC and restricts the host with mlxprivhost; a host-trusted install needs
# the DPU OS installed from the host over RShim with the host unrestricted.
# The two layers need different treatment:
# - The BMC layer (host RShim + host privilege controls) is rewritten over
#   Redfish and applied by a chassis power cycle.
# - The mlxprivhost restriction is latched by the DPU's ARM CPU and survives
#   every BMC setting and power cycle. It is cleared by running
#   'mlxprivhost ... p' on the DPU OS itself, which this function attempts
#   over SSH (core@DPU<n>_OOB_IP with the cluster SSH_KEY) while the Zero
#   Trust-era DPU OS — which ships the MFT tools and the cluster key via its
#   ignition — is still installed: the workers phase reimages the DPU right
#   after this, and the replacement image carries no MFT tools.
# Unless every BMC already grants host access and every reachable DPU OS
# already reads PRIVILEGED, the chassis is power-cycled at the end
# (graceful shutdown with a pause in Off) and each DPU BMC is re-read to
# confirm its configuration survived. The chassis ends powered on; the
# workers phase (BareMetalHost) provisions from there and verifies the
# enforced state (see ensure_dpus_host_unrestricted).
restore_host_trusted_dpus() {
  local bmc_ips bmc_ip schema state mode not_enabled trusted=true
  local serial_var serial oob_ip unrestrict serial_with_oob=false
  local arm_cleared_any=false
  local -a failed=()

  bmc_ips="$(list_zero_trust_dpu_bmc_ips)"
  if [[ -z "${bmc_ips//$'\n'/}" ]]; then
    log "No DPU BMC addresses are known (set DPU<n>_BMC_IP, or run against a cluster with DPUDevices); skipping the host RShim restore"
    return 0
  fi
  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue
    valid_ipv4 "$bmc_ip" || die "DPU BMC address '${bmc_ip}' is not a valid IPv4 address"
  done <<<"$bmc_ips"

  power_on_zero_trust_hosts
  printf '%s\n' "$bmc_ips" | wait_dpu_bmcs_reachable "powering on the chassis"

  local -A schema_for=()
  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue
    if ! schema="$(dpu_bmc_privilege_schema "$bmc_ip")"; then
      die "DPU BMC ${bmc_ip}: host privilege controls are not readable; no DPU BMC was changed"
    fi
    [[ -n "$schema" ]] || die "DPU BMC ${bmc_ip}: firmware exposes no host privilege controls; turn host RShim back on manually with POST '{\"HostRshim\":\"Enabled\"}' to https://${bmc_ip}/${ZT_HOST_RSHIM_SET_PATH}"
    schema_for["$bmc_ip"]="$schema"
    dpu_bmc_read_key_with_retry "$bmc_ip" "$ZT_HOST_RSHIM_PATH" HostRshim '^(Enabled|Disabled)$' state || true
    if [[ "$state" != "Enabled" && "$state" != "Disabled" ]]; then
      die "DPU BMC ${bmc_ip}: HostRshim reads '${state:-no answer}'; no DPU BMC was changed"
    fi
    if [[ "$schema" == "config" ]]; then
      mode="$(dpu_bmc_redfish_value "$bmc_ip" "$ZT_PRIVILEGE_CONFIG_PATH" PrivilegeMode || true)"
      if [[ -z "$mode" ]]; then
        die "DPU BMC ${bmc_ip}: host privilege mode is not readable; no DPU BMC was changed"
      fi
      log "DPU BMC ${bmc_ip}: HostRshim ${state}, host privilege ${mode}"
      [[ "$state" == "Enabled" && "$mode" == "Privileged" ]] || trusted=false
    else
      not_enabled="$(dpu_bmc_host_privilege_controls "$bmc_ip" "$schema" force not_enabled || true)"
      if [[ -z "$not_enabled" ]]; then
        die "DPU BMC ${bmc_ip}: host privilege controls are not readable; no DPU BMC was changed"
      fi
      log "DPU BMC ${bmc_ip}: HostRshim ${state}, host privilege controls not Enabled: ${not_enabled}"
      [[ "$state" == "Enabled" && "$not_enabled" == "none" ]] || trusted=false
    fi
  done <<<"$bmc_ips"

  # The BMC documents only reflect what was requested. The enforced Zero
  # Trust host restriction is latched by the DPU's ARM CPU with mlxprivhost
  # and survives every BMC setting and power cycle; clearing it requires
  # 'mlxprivhost ... p' on the DPU OS itself, run here over SSH while the
  # Zero Trust-era DPU OS (which ships the MFT tools and the cluster SSH
  # key via its ignition) is still installed — the workers phase below
  # reimages the DPU, and the replacement image carries no MFT tools. Only
  # possible when DPU<n>_OOB_IP addresses the DPU OS in .env; otherwise the
  # workers phase detects the leftover restriction after the reimage and
  # explains the manual procedure.
  serial_with_oob=false
  while IFS= read -r serial_var; do
    serial="${!serial_var:-}"
    [[ -n "$serial" ]] || continue
    oob_ip="$(dpu_oob_ip_for_serial "$serial")"
    [[ -n "$oob_ip" ]] || continue
    serial_with_oob=true
    # The chassis was just powered on above, and only the DPU BMC was
    # awaited; the DPU OS boots minutes after it. The un-restrict needs the
    # OS's sshd (and, on ZT-era images, its MFT tools), so wait for it
    # before declaring the ARM-side restriction un-clearable.
    if ! dpu_wait_dpu_os_ssh "$oob_ip" 300; then
      log "WARNING: DPU ${serial}: the DPU OS at ${oob_ip} did not answer SSH within 300s (still booting, or the installed DPU OS image configures no OOB interface — the host-trusted flow's image does not). The workers phase re-checks the enforced level on its own and recovers if needed"
      continue
    fi
    unrestrict="$(dpu_unrestrict_via_ssh "$oob_ip" || true)"
    case "$unrestrict" in
      cleared)
        log "DPU ${serial}: ARM-side host restriction was RESTRICTED, now PRIVILEGED"
        arm_cleared_any=true
        ;;
      privileged)
        log "DPU ${serial}: ARM-side host restriction already PRIVILEGED"
        ;;
      *)
        log "WARNING: DPU ${serial}: could not clear the ARM-side host restriction over SSH to ${oob_ip}; the workers phase retries clearance on its own discovery"
        ;;
    esac
  done < <(list_dpu_serial_variables)
  if [[ "$serial_with_oob" == false ]]; then
    log "No DPU<n>_OOB_IP is configured; skipping the ARM-side host restriction check (set it in .env to automate clearing the Zero Trust mlxprivhost restriction)"
  fi

  if [[ "$trusted" == true && "$arm_cleared_any" == false ]]; then
    log "Every DPU BMC already has host RShim Enabled and host privilege fully granted in force; nothing to restore"
    return 0
  fi

  if [[ "$trusted" != true ]]; then
    while IFS= read -r bmc_ip; do
      [[ -n "$bmc_ip" ]] || continue
      if ! dpu_bmc_redfish_write POST "https://${bmc_ip}/${ZT_HOST_RSHIM_SET_PATH}" '{"HostRshim":"Enabled"}'; then
        failed+=("$bmc_ip")
        continue
      fi
      if ! dpu_bmc_request_privilege_controls "$bmc_ip" "${schema_for[$bmc_ip]}" Enabled; then
        failed+=("$bmc_ip")
        continue
      fi
      if [[ "${schema_for[$bmc_ip]}" == "config" ]]; then
        mode="$(dpu_bmc_redfish_value "$bmc_ip" "${ZT_PRIVILEGE_CONFIG_PATH}/Settings" PrivilegeMode || true)"
        if [[ "$mode" != "Privileged" ]]; then
          log "WARNING: DPU BMC ${bmc_ip}: host privilege Settings reads '${mode:-no answer}' after the PATCH"
          failed+=("$bmc_ip")
          continue
        fi
      fi
      log "DPU BMC ${bmc_ip}: host RShim Enabled and host privilege requested"
    done <<<"$bmc_ips"
    if ((${#failed[@]} > 0)); then
      die "Could not request host RShim and host privilege on DPU BMC ${failed[*]}. Make both changes on each listed DPU BMC while its chassis is on (POST '{\"HostRshim\":\"Enabled\"}' to https://<dpu-bmc>/${ZT_HOST_RSHIM_SET_PATH} and grant every host privilege control; see the 'Returning to host-trusted after Zero Trust' section in README.md), then re-run 'make workers'."
    fi
  fi

  # Power cycle so the requested BMC settings and the cleared ARM-side
  # restriction both take effect: the restore state stays latched until
  # the DPU actually loses power. A graceful shutdown with a pause in Off
  # (chassis_graceful_power_cycle) is used because a bare Redfish
  # PowerCycle can be too brief for the DPU to fully reset. Without this,
  # DPF stalls in Initialize Interface (flint MFE_NO_FLASH_DETECTED); the
  # workers phase (see ensure_dpus_host_unrestricted) verifies the enforced
  # state and fails fast if the cycle did not clear it.
  local host_index trust trust_start
  log "Power-cycling ${WORKER_COUNT} server chassis so the restored host access takes effect"
  for ((host_index = 1; host_index <= WORKER_COUNT; host_index++)); do
    chassis_graceful_power_cycle "$host_index"
  done
  printf '%s\n' "$bmc_ips" | wait_dpu_bmcs_reachable "power-cycling the chassis"

  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue
    # The trust-state read retries: the bmcweb restart inside the
    # reachability wait can leave the privilege document unanswerable briefly,
    # which a single read mistakes for an unapplied restore.
    trust_start=$SECONDS
    trust=""
    while true; do
      trust="$(dpu_bmc_host_trust_state "$bmc_ip" "${schema_for[$bmc_ip]}" || true)"
      [[ "$trust" == "trusted" ]] && break
      if ((SECONDS - trust_start >= WAIT_SHORT)); then
        die "DPU BMC ${bmc_ip}: host privilege still reads ${trust:-unreadable} ${WAIT_SHORT}s after the power cycle. Grant host RShim and every host privilege control on it again (see the 'Returning to host-trusted after Zero Trust' section in README.md), then re-run 'make workers'."
      fi
      log "DPU BMC ${bmc_ip}: host privilege reads '${trust:-unreadable}'; retrying while bmcweb settles after the power cycle (${WAIT_SHORT}s budget)"
      sleep 10
    done
    log "DPU BMC ${bmc_ip}: host RShim Enabled and host privilege granted, applied by the power cycle"
  done <<<"$bmc_ips"
  # No guard priming here: this cycle applied the BMC layer only. The
  # workers loop's recovery (SSH un-restrict + its own cycle) stays
  # available for a DPU whose ARM-side restriction could not be cleared
  # above, which is the one case that still needs it.
}

# Preflight comparison of every known DPU BMC's host trust configuration
# against DPF_DEPLOYMENT_MODE. The BMC documents show only what was
# requested — Zero Trust writes the host-isolating configuration there,
# restore_host_trusted_dpus grants host access — and each phase script
# reconciles its own mode ('make dpf' resets the controls in zero-trust,
# 'make workers' restores them in host-trusted, both followed by a chassis
# power cycle that applies them). This check front-loads the obvious
# mismatch: hardware whose DPU BMC still carries the other mode's
# configuration is reported before anything is installed, instead of
# surfacing an hour later as a stall in DPF's Initialize Interface phase.
# Best effort, like check_dpu_hardware_bmc: read failures never abort (a
# fresh host-trusted install has its chassis powered off at preflight, so
# the DPU BMCs legitimately may not answer yet), and unknown BMCs are
# skipped. The enforced state on the host is verified separately by the
# workers phase (ensure_dpus_host_unrestricted).
check_dpu_host_trust_mode() {
  local bmc_ips bmc_ip schema trust probe_code checked=0 warned=false
  command -v oc >/dev/null 2>&1 || return 0
  command -v curl >/dev/null 2>&1 || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  [[ -n "${ZT_DPU_BMC_ROOT_PASSWORD:-}" ]] || return 0
  bmc_ips="$(list_zero_trust_dpu_bmc_ips)"
  if [[ -z "${bmc_ips//$'\n'/}" ]]; then
    log "No DPU BMC addresses are known yet; skipping the DPU host trust mode check"
    return 0
  fi
  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue
    # Reachable and unreadable are different situations: the chassis is
    # usually powered off at preflight (its DPU BMC is dark, and the dpf /
    # workers phases power it on and reconcile the trust state), while a
    # BMC that answers but exposes no readable privilege documents is a
    # firmware oddity worth its own words.
    probe_code="$(bmc_redfish_code "$(dpu_bmc_redfish GET "https://${bmc_ip}/redfish/v1/Systems/Bluefield")")"
    if [[ -z "$probe_code" || "$probe_code" == "000" ]]; then
      log "DPU BMC ${bmc_ip} did not answer (its chassis may be powered off; the install powers it on and reconciles the trust state); skipping its mode check"
      continue
    fi
    checked=$((checked + 1))
    check_dpu_bmc_firmware "DPU BMC ${bmc_ip}" "$bmc_ip"
    schema="$(dpu_bmc_privilege_schema "$bmc_ip" || true)"
    if [[ -z "$schema" ]]; then
      log "WARNING: DPU BMC ${bmc_ip} answered but exposed no readable host privilege controls; skipping its mode check"
      continue
    fi
    trust="$(dpu_bmc_host_trust_state "$bmc_ip" "$schema" || true)"
    if [[ -z "$trust" ]]; then
      log "DPU BMC ${bmc_ip} did not answer (its chassis may be powered off); skipping its mode check"
      continue
    fi
    if is_zero_trust; then
      if [[ "$trust" == "trusted" ]]; then
        log "WARNING: DPU BMC ${bmc_ip} still grants host RShim/host privilege (hardware last ran host-trusted). 'make dpf' resets the privilege controls to Default, disables host RShim (RShim has a single owner: while the host owns it, the BMC RShim Zero Trust needs cannot engage) and power-cycles its chassis to apply both, then Zero Trust restricts the host again during provisioning."
        warned=true
      fi
    else
      if [[ "$trust" == "restricted" ]]; then
        log "WARNING: DPU BMC ${bmc_ip} still carries Zero Trust's host restriction (hardware last ran Zero Trust). 'make workers' restores host RShim and host privilege, clears the ARM-latched mlxprivhost restriction over SSH, and power-cycles its chassis before provisioning; a DPU that somehow stays restricted is recovered the same way mid-provisioning (HT_AUTO_POWER_CYCLE)."
        warned=true
      fi
    fi
  done <<<"$bmc_ips"
  if [[ "$warned" != true ]]; then
    if ((checked > 0)); then
      log "Every reachable DPU BMC matches DPF_DEPLOYMENT_MODE=${DPF_DEPLOYMENT_MODE}"
    else
      log "No DPU BMC answered; there was nothing to compare against DPF_DEPLOYMENT_MODE"
    fi
  fi
  return 0
}

# Names of DPUNodes currently annotated
# provisioning.dpu.nvidia.com/dpunode-external-reboot-required=true.
list_zero_trust_external_reboot_pending() {
  oc get dpunodes.provisioning.dpu.nvidia.com -n dpf-operator-system -o json 2>/dev/null |
    python3 -c '
import json, sys
data = json.load(sys.stdin)
for item in data.get("items", []):
    annotations = item.get("metadata", {}).get("annotations") or {}
    if annotations.get("provisioning.dpu.nvidia.com/dpunode-external-reboot-required") == "true":
        print(item["metadata"]["name"])
' 2>/dev/null || true
}

# Automates the manual step from the README: power-cycle the chassis, then
# clear the dpunode-external-reboot-required annotation. DPUNodes are named
# dpu-node-<serial>; when a DPU<n>_HOST mapping covers a pending DPUNode,
# only that chassis is power-cycled. Without a mapping every configured
# chassis is power-cycled, since the DPU-to-chassis association is unknown.
#
# Without --force, this only acts when ZT_AUTO_POWER_CYCLE=true; otherwise it
# falls back to printing the manual instructions, unchanged from before this
# automation existed.
wait_zero_trust_external_reboots() {
  local force=false
  [[ "${1:-}" == "--force" ]] && force=true

  if [[ "$force" != true && "${ZT_AUTO_POWER_CYCLE:-false}" != "true" ]]; then
    print_zero_trust_next_steps
    return 0
  fi

  command -v oc >/dev/null 2>&1 || die "oc is required to automate the Zero Trust external reboot step"
  log "Watching for DPUs that need an external power cycle (up to ${WAIT_EXTERNAL_REBOOT}s)"

  local start=$SECONDS pending dpu_node chassis_indexes handled_any=false
  while true; do
    pending="$(list_zero_trust_external_reboot_pending)"

    if [[ -z "$pending" ]]; then
      if ((SECONDS - start >= WAIT_EXTERNAL_REBOOT)); then
        log "No DPUNode has requested an external reboot within ${WAIT_EXTERNAL_REBOOT}s; nothing more to do"
        return 0
      fi
      if [[ "$handled_any" == true ]]; then
        log "No DPUNodes are waiting on an external reboot anymore"
        return 0
      fi
      sleep 15
      continue
    fi

    log "DPUNode(s) requesting an external reboot: $(tr '\n' ' ' <<<"$pending")"
    chassis_indexes="$(chassis_indexes_for_dpu_nodes <<<"$pending" || true)"
    if [[ -n "$chassis_indexes" ]]; then
      power_cycle_zero_trust_chassis $chassis_indexes
    else
      log "No DPU<n>_HOST mapping covers those DPUNodes; power-cycling every configured chassis"
      power_cycle_zero_trust_chassis $(seq 1 "$WORKER_COUNT")
    fi
    wait_zero_trust_dpu_bmcs_reachable "the chassis power cycle"

    while IFS= read -r dpu_node; do
      [[ -n "$dpu_node" ]] || continue
      log "Clearing dpunode-external-reboot-required on ${dpu_node}"
      oc -n dpf-operator-system annotate dpunode "$dpu_node" \
        provisioning.dpu.nvidia.com/dpunode-external-reboot-required- --overwrite
    done <<<"$pending"
    handled_any=true
    start=$SECONDS
  done
}

# Waits until `oc get <kind> <name> -n dpf-operator-system` succeeds.
wait_for_named() {
  local kind="$1" name="$2" timeout_s="$3"
  local start=$SECONDS
  log "Waiting up to ${timeout_s}s for ${kind}/${name} in dpf-operator-system"
  while ! oc get "$kind" "$name" -n dpf-operator-system >/dev/null 2>&1; do
    if ((SECONDS - start >= timeout_s)); then
      die "Timed out waiting for ${kind}/${name} in dpf-operator-system"
    fi
    sleep 10
  done
}

# The BFB spec (url, versions) is immutable: applying a changed pin fails
# with "Value is immutable". Delete the stale resource first so oc apply
# recreates it with the new pin; the operator re-downloads the BFB and
# re-provisions DPUs against it. Run before every bfb.yaml apply.
recreate_immutable_bfb() {
  local url atf bsp doca uefi
  url="$(oc get bfb bf-bundle -n dpf-operator-system -o jsonpath='{.spec.url}' 2>/dev/null)" || true
  [[ -n "$url" ]] || return 0
  if [[ "$url" == "${BFB_URL:-}" ]]; then
    atf="$(oc get bfb bf-bundle -n dpf-operator-system -o jsonpath='{.spec.versions.atf}' 2>/dev/null)"
    bsp="$(oc get bfb bf-bundle -n dpf-operator-system -o jsonpath='{.spec.versions.bsp}' 2>/dev/null)"
    doca="$(oc get bfb bf-bundle -n dpf-operator-system -o jsonpath='{.spec.versions.doca}' 2>/dev/null)"
    uefi="$(oc get bfb bf-bundle -n dpf-operator-system -o jsonpath='{.spec.versions.uefi}' 2>/dev/null)"
    if [[ "$atf" == "${BFB_ATF:-}" && "$bsp" == "${BFB_BSP:-}" && "$doca" == "${BFB_DOCA:-}" && "$uefi" == "${BFB_UEFI:-}" ]]; then
      return 0
    fi
  fi
  log "The pinned BFB changed (stored ${url}, pin ${BFB_URL:-}); deleting the immutable BFB resource so it is recreated"
  # --wait=false: oc delete otherwise blocks until the operator releases
  # its finalizer, which it does not do while a DPU still references the
  # BFB (it can sit in DPU Cluster Config indefinitely).
  oc delete bfb bf-bundle -n dpf-operator-system --wait=false
  local bfb_deadline=$((SECONDS + ${WAIT_SHORT:-60}))
  while oc get bfb bf-bundle -n dpf-operator-system >/dev/null 2>&1; do
    if ((SECONDS >= bfb_deadline)); then
      log "The old BFB resource is stuck on the operator's finalizer; removing the finalizer so the recreation can proceed"
      oc -n dpf-operator-system patch bfb bf-bundle -p '{"metadata":{"finalizers":[]}}' --type=merge
      local force_deadline=$((SECONDS + ${WAIT_SHORT:-60}))
      while oc get bfb bf-bundle -n dpf-operator-system >/dev/null 2>&1; do
        if ((SECONDS >= force_deadline)); then
          die "The old BFB resource refuses to delete even without finalizers"
        fi
        sleep 5
      done
      break
    fi
    sleep 5
  done
}

# The BFB registry needs no installer-side plumbing anymore: the DPF
# operator publishes it through its own NodePort Service and derives the
# Redfish-visible address itself from the API VIP
# (spec.overrides.kubernetesAPIServerVIP) plus the allocated NodePort.
# spec.provisioningController.registry.loadBalancerAddress is only for a
# real external load balancer and stays unset here.

# Applies the DPU inventory (DPUDiscovery for scanning, or DPUDevice+DPUNode
# per serial for static), then waits for DPF to register each configured DPU
# and normalizes the DPUNode label DPUDeployment selects on.
configure_zero_trust_dpu_inventory() {
  local serial_var serial

  if [[ "$ZT_DPU_DISCOVERY_MODE" == "scanning" ]]; then
    log "Applying DPUDiscovery ${ZT_DPU_DISCOVERY_NAME} (scanning ${ZT_DPU_BMC_IP_RANGE_START}-${ZT_DPU_BMC_IP_RANGE_END})"
    apply_manifest "$(manifest dpf/zero-trust/dpudiscovery.yaml)"
  else
    log "Applying static Zero Trust DPUDevice/DPUNode inventory"
    while IFS= read -r serial_var; do
      serial="${!serial_var}"
      [[ -n "$serial" ]] || continue
      use_dpu "$serial_var"
      apply_manifest "$(manifest dpf/zero-trust/dpudevice.yaml)"
      apply_manifest "$(manifest dpf/zero-trust/dpunode.yaml)"
    done < <(list_dpu_serial_variables)
  fi

  while IFS= read -r serial_var; do
    serial="${!serial_var}"
    [[ -n "$serial" ]] || continue
    wait_for_named dpudevices.provisioning.dpu.nvidia.com "$serial" "$WAIT_MEDIUM"
    wait_for_named dpunodes.provisioning.dpu.nvidia.com "dpu-node-${serial}" "$WAIT_MEDIUM"
    log "Normalizing the DPUNode label for dpu-node-${serial}"
    oc label dpunode.provisioning.dpu.nvidia.com "dpu-node-${serial}" -n dpf-operator-system \
      feature.node.kubernetes.io/dpu-enabled= --overwrite
  done < <(list_dpu_serial_variables)

  oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system
  oc get dpunodes.provisioning.dpu.nvidia.com -n dpf-operator-system
}

kube_apiserver_clusteroperator_healthy() {
  local avail prog degr
  avail=$(oc get clusteroperator kube-apiserver -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)
  prog=$(oc get clusteroperator kube-apiserver -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}' 2>/dev/null || true)
  degr=$(oc get clusteroperator kube-apiserver -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}' 2>/dev/null || true)
  [[ "$avail" == "True" && "$prog" == "False" && "$degr" == "False" ]]
}

kube_apiserver_clusteroperator_progressing() {
  local prog
  prog=$(oc get clusteroperator kube-apiserver -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}' 2>/dev/null || true)
  [[ "$prog" == "True" ]]
}

# DPU agents bootstrap-join the hosted cluster with a kube-apiserver
# bootstrap token rather than a host-signed CSR (there is no trusted host to
# sign one). This is needed in both deployment modes. The patch is
# cluster-wide, triggers a kube-apiserver rollout, and is applied once and
# left in place.
apply_dpu_agent_bootstrap_auth() {
  local patch_file enabled start
  patch_file="$(manifest dpf/kube-apiserver-bootstrap-auth.patch.yaml)"
  enabled=$(oc get kubeapiserver cluster \
    -o 'jsonpath={.spec.unsupportedConfigOverrides.apiServerArguments.enable-bootstrap-token-auth[0]}' \
    2>/dev/null || true)

  if [[ "$enabled" == "true" ]]; then
    log "kube-apiserver bootstrap-token authentication is already enabled"
  else
    log "Enabling kube-apiserver bootstrap-token authentication for DPU agents"
    oc patch kubeapiserver cluster --type=merge --patch-file "$patch_file"

    # A fast rollout can transition back to Progressing=False between polls.
    # The authoritative check below still requires the operator to be
    # Available and neither Progressing nor Degraded.
    log "Watching up to ${WAIT_SHORT}s for the kube-apiserver rollout to start"
    start=$SECONDS
    while ! kube_apiserver_clusteroperator_progressing; do
      if ((SECONDS - start >= WAIT_SHORT)); then
        log "WARNING: the kube-apiserver Progressing transition was not observed; checking final health"
        break
      fi
      sleep 5
    done
  fi

  log "Waiting up to ${WAIT_HOSTED}s for the kube-apiserver ClusterOperator to become healthy"
  start=$SECONDS
  while ! kube_apiserver_clusteroperator_healthy; do
    if ((SECONDS - start >= WAIT_HOSTED)); then
      oc get clusteroperator kube-apiserver || true
      die "kube-apiserver rollout did not complete after enabling bootstrap-token authentication"
    fi
    sleep 15
  done
  log "kube-apiserver ClusterOperator is healthy"
}

# Builds the perDPUValuesYAML block (hostnamePattern + vlan/AS per DPU) that
# the Zero Trust HBN DPUServiceConfiguration template substitutes via
# ${DPU_VALUES}. DPU<n> gets VLANs (10+n)/(20+n) and AS 65001+(n*100), e.g.
# DPU1 -> VLANs 11/21, AS 65101; DPU2 -> VLANs 12/22, AS 65201.
build_zero_trust_dpu_values() {
  local serial_var serial index vlan1 vlan2 autonomous_system out=""
  while IFS= read -r serial_var; do
    serial="${!serial_var}"
    [[ -n "$serial" ]] || continue
    index="${serial_var#DPU}"
    index="${index%_SERIAL}"
    vlan1=$((10 + index))
    vlan2=$((20 + index))
    autonomous_system=$((65001 + (index * 100)))
    out+="            - hostnamePattern: \"dpu-node-${serial}*\"
              values:
                vlan1: ${vlan1}
                vlan2: ${vlan2}
                bgp_autonomous_system: ${autonomous_system}
"
  done < <(list_dpu_serial_variables)
  printf '%s' "$out"
}

# Best-effort, non-fatal: warns (does not fail preflight) if a configured DPU
# BMC Redfish endpoint doesn't answer. Skipped for scanning mode, where BMC
# IPs aren't known individually, and silently skipped if curl is unavailable.
check_zero_trust_bmc_reachability() {
  [[ "$ZT_DPU_DISCOVERY_MODE" == "static" ]] || return 0
  command -v curl >/dev/null 2>&1 || return 0

  local serial_var serial bmc_ip_var bmc_ip cfg code
  dpu_bmc_curl_config
  cfg="$DPU_BMC_CURL_CONFIG"
  while IFS= read -r serial_var; do
    serial="${!serial_var}"
    [[ -n "$serial" ]] || continue
    bmc_ip_var="${serial_var%_SERIAL}_BMC_IP"
    bmc_ip="${!bmc_ip_var:-}"
    [[ -n "$bmc_ip" ]] || continue
    code="$(dpu_bmc_probe "$cfg" "$bmc_ip")"
    if [[ "$code" =~ ^2 ]]; then
      log "DPU ${serial} Redfish endpoint ${bmc_ip} is reachable"
    elif [[ -n "$code" ]]; then
      log "WARNING: DPU ${serial} Redfish endpoint ${bmc_ip} answered HTTP ${code}. 'make dpf' powers on the server chassis before provisioning. A 401 usually means the shared root password (ZT_DPU_BMC_ROOT_PASSWORD) is wrong; other codes usually mean Redfish is busy."
    else
      log "WARNING: DPU ${serial} Redfish endpoint ${bmc_ip} did not answer. 'make dpf' powers on the server chassis before provisioning. Confirm rshim is enabled and the shared root password is correct."
    fi
  done < <(list_dpu_serial_variables)
  rm -f "$cfg"
}

# Best-effort, non-fatal: reads the NIC firmware version of every DPU this
# install knows about — the static DPU<n>_BMC_IP inventory plus, outside
# static mode, the DPUDevices discovery created — and warns on a BFB_NIC_FW
# mismatch (see check_dpu_nic_firmware). Called at the end of the dpf phase,
# where the scanning-mode BMC addresses first become known (preflight cannot
# check them: discovery has not run yet); static mode is checked here again
# in case a DPU was swapped between preflight and dpf.
check_known_dpus_nic_firmware() {
  is_zero_trust || return 0
  command -v oc >/dev/null 2>&1 || return 0
  command -v curl >/dev/null 2>&1 || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local bmc_ips bmc_ip version
  local -A seen=()
  bmc_ips="$(list_zero_trust_dpu_bmc_ips || true)"
  if [[ -z "${bmc_ips//$'\n'/}" ]]; then
    log "WARNING: no DPU BMC addresses are known; skipping the NIC firmware check"
    return 0
  fi
  while IFS= read -r bmc_ip; do
    [[ -n "$bmc_ip" ]] || continue
    [[ -n "${seen[$bmc_ip]:-}" ]] && continue
    seen["$bmc_ip"]=1
    version="$(dpu_bmc_nic_fw_version "$bmc_ip")"
    check_dpu_nic_firmware "DPU at BMC ${bmc_ip}" "$version"
    dpu_bmc_log_firmware_inventory "$bmc_ip" "DPU at BMC ${bmc_ip}"
  done <<<"$bmc_ips"
}

# Best-effort, non-fatal: reads the NIC firmware version of every statically
# configured DPU through its own BMC (Redfish firmware inventory, DPU_NIC)
# and warns when it does not match the BFB_NIC_FW pin (NVIDIA-1811: a NIC
# firmware the mlx5 driver cannot switch to switchdev mode on fails
# provisioning with error -110 before the bluefield-ocp layer updates it).
# The same pass also logs each DPU's boot-chain and OS image versions as an
# informational pre-install audit trail (see dpu_bmc_log_firmware_inventory).
# Skipped in scanning mode, where the DPU BMC IPs are not known individually
# before DPF discovery runs, and silently skipped if curl or python3 are
# unavailable.
check_zero_trust_dpu_nic_firmware() {
  [[ "$ZT_DPU_DISCOVERY_MODE" == "static" ]] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local serial_var serial bmc_ip_var bmc_ip version
  while IFS= read -r serial_var; do
    serial="${!serial_var}"
    [[ -n "$serial" ]] || continue
    bmc_ip_var="${serial_var%_SERIAL}_BMC_IP"
    bmc_ip="${!bmc_ip_var:-}"
    [[ -n "$bmc_ip" ]] || continue
    version="$(dpu_bmc_nic_fw_version "$bmc_ip")"
    check_dpu_nic_firmware "DPU ${serial} (BMC ${bmc_ip})" "$version"
    dpu_bmc_log_firmware_inventory "$bmc_ip" "DPU ${serial}"
  done < <(list_dpu_serial_variables)
}

# ---------------------------------------------------------------------------
# Pinned external artifacts
#
# Every artifact the install downloads whose version is pinned in .env is
# resolved here during preflight, so a typo'd or not-yet-published pin fails
# in seconds instead of mid-install. These are existence checks only: they
# never inspect artifact contents. Content correctness is a pin-time concern;
# record it by pinning the chart digests the install prints. Pin availability
# depends on the deployment mode and on optional phases, so each check runs
# only for a pin that is set and that this configuration will actually pull.
#
# KATA_RHCOS_LAYER_IMAGE is deliberately not checked: it is digest-pinned to
# a private quay repository that cannot be verified anonymously.
# ---------------------------------------------------------------------------

ARTIFACT_FAILURES=()

artifact_check_failed() {
  ARTIFACT_FAILURES+=("$1")
  log "FAIL: $1"
}

# Transport-level error texts (oc image info, helm, and curl wrap Go's
# net/http): registry/CDN/TLS blips are transient, and preflight runs while
# the network — often a laptop docking or a VPN settling — may not be fully
# up. Such errors are retried (see artifact_retry_warning) so a blip cannot
# masquerade as a broken pin; definitive answers (manifest unknown,
# unauthorized) fail immediately, as before.
ARTIFACT_TRANSIENT_RE='TLS handshake timeout|i/o timeout|connection refused|connection reset|no route to host|network is unreachable|context deadline exceeded|request canceled|Client\.Timeout|dial tcp|proxyconnect|unexpected EOF'

# Logs one transport-error retry and pauses briefly, giving a settling
# network a chance to recover before preflight fails.
artifact_retry_warning() {
  local kind="$1" label="$2" what="$3" err="$4" attempt="$5"
  log "WARNING: ${label}: reading ${kind} ${what} failed with a network error (${attempt}/2): $(head -n1 <<<"$err")"
  sleep 5
}

# check_oci_chart <label> <chart-url> <version>
check_oci_chart() {
  local label="$1" chart_url="$2" version="$3" out attempt
  local -a regcfg=()
  [[ -n "${OPENSHIFT_PULL_SECRET:-}" ]] \
    && regcfg=(--registry-config "$OPENSHIFT_PULL_SECRET")
  for attempt in 1 2 3; do
    if out="$(helm show chart "$chart_url" --version "$version" "${regcfg[@]}" 2>&1)"; then
      return 0
    fi
    if [[ "$out" =~ $ARTIFACT_TRANSIENT_RE ]] && ((attempt < 3)); then
      artifact_retry_warning chart "$label" "${chart_url}:${version}" "$out" "$attempt"
      continue
    fi
    if [[ "$out" =~ $ARTIFACT_TRANSIENT_RE ]]; then
      artifact_check_failed "${label}: OCI chart ${chart_url} version ${version} could not be read after 3 attempts (network: $(head -n1 <<<"$out")). Check connectivity and re-run"
    else
      artifact_check_failed "${label}: OCI chart ${chart_url} version ${version} does not resolve"
    fi
    return 0
  done
}

# check_repo_chart <label> <repo-alias> <repo-url> <chart> <version>
# Uses a stable helm repository alias (the dpf phase re-adds dpf-repository
# with --force-update) so the local helm configuration stays consistent
# between preflight and install.
check_repo_chart() {
  local label="$1" repo_alias="$2" repo_url="$3" chart="$4" version="$5" out attempt
  if [[ "$repo_url" == oci://* ]]; then
    # OCI repositories have no index to add; query the chart reference directly.
    for attempt in 1 2 3; do
      if out="$(helm show chart "${repo_url}/${chart}" --version "$version" 2>&1)"; then
        return 0
      fi
      if [[ "$out" =~ $ARTIFACT_TRANSIENT_RE ]] && ((attempt < 3)); then
        artifact_retry_warning chart "$label" "${repo_url}/${chart}:${version}" "$out" "$attempt"
        continue
      fi
      if [[ "$out" =~ $ARTIFACT_TRANSIENT_RE ]]; then
        artifact_check_failed "${label}: chart ${chart} version ${version} could not be read from ${repo_url} after 3 attempts (network: $(head -n1 <<<"$out")). Check connectivity and re-run"
      else
        artifact_check_failed "${label}: chart ${chart} version ${version} not found in ${repo_url}"
      fi
      return 0
    done
    return 0
  fi
  for attempt in 1 2 3; do
    helm repo add --force-update "$repo_alias" "$repo_url" >/dev/null 2>&1
    if out="$(helm show chart "${repo_alias}/${chart}" --version "$version" 2>&1)"; then
      return 0
    fi
    if [[ "$out" =~ $ARTIFACT_TRANSIENT_RE ]] && ((attempt < 3)); then
      artifact_retry_warning chart "$label" "${repo_alias}/${chart}:${version}" "$out" "$attempt"
      continue
    fi
    if [[ "$out" =~ $ARTIFACT_TRANSIENT_RE ]]; then
      artifact_check_failed "${label}: chart ${chart} version ${version} could not be read from ${repo_url} after 3 attempts (network: $(head -n1 <<<"$out")). Check connectivity and re-run"
    else
      artifact_check_failed "${label}: chart ${chart} version ${version} not found in ${repo_url}"
    fi
    return 0
  done
}

# check_image_tag <label> <image-reference>
# oc image info answers "error: the image is a manifest list" with exit 1
# even though the tag resolved, so that error counts as success. Every image
# pinned in .env is anonymously readable; a private image fails with
# "unauthorized", which is also worth knowing before the install starts.
# Transport-level errors are retried three times before the image is
# declared unreadable, and reported as network failures, not as a bad pin.
check_image_tag() {
  local label="$1" ref="$2" err attempt
  for attempt in 1 2 3; do
    if err="$(oc image info "$ref" 2>&1 >/dev/null)"; then
      return 0
    fi
    [[ "$err" == *"is a manifest list"* ]] && return 0
    if [[ "$err" =~ $ARTIFACT_TRANSIENT_RE ]] && ((attempt < 3)); then
      artifact_retry_warning image "$label" "$ref" "$err" "$attempt"
      continue
    fi
    if [[ "$err" =~ $ARTIFACT_TRANSIENT_RE ]]; then
      artifact_check_failed "${label}: image ${ref} could not be read after 3 attempts (network: $(head -n1 <<<"$err")). Check connectivity and re-run"
    else
      artifact_check_failed "${label}: image ${ref} does not resolve ($(head -n1 <<<"$err"))"
    fi
    return 0
  done
}

# check_url <label> <url>
# HEAD with redirect following; falls back to a 1-byte ranged GET for servers
# that reject HEAD with 405. Best-effort without curl, like the BMC checks.
# No answer at all (HTTP 000) is a transport failure and is retried before
# the URL is declared unreachable.
check_url() {
  local label="$1" url="$2" code attempt
  command -v curl >/dev/null 2>&1 \
    || { log "WARNING: curl not found; skipping the ${label} URL check"; return 0; }
  for attempt in 1 2 3; do
    code="$(curl -sIL -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 30 "$url" || true)"
    if [[ "$code" == "405" ]]; then
      code="$(curl -sL -r 0-0 -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 60 "$url" || true)"
    fi
    [[ "$code" =~ ^2 ]] && return 0
    if [[ "$code" == "000" || -z "$code" ]] && ((attempt < 3)); then
      artifact_retry_warning URL "$label" "$url" "no answer from ${url}" "$attempt"
      continue
    fi
    artifact_check_failed "${label}: ${url} is not reachable (HTTP ${code})"
    return 0
  done
}

# Shared wait budget for unreadable-catalog reads: the first strict
# check_olm_csv call that cannot read a PackageManifest waits up to
# WAIT_SHORT for the catalog to come up; the other operator pins share the
# same window, so a total catalog outage costs one wait instead of one wait
# per pin followed by a long apparent hang.
OLM_CATALOG_WAIT_DEADLINE=""

# check_olm_csv <label> <package> <channel> <csv>
# The CSV pin is a startingCSV, which may be older than the channel's
# current CSV, so every entry in the channel is searched. When the catalog
# cannot be read at all, PREFLIGHT_STRICT_ARTIFACTS (default true) waits up
# to WAIT_SHORT for the catalog and then fails the preflight: an unreadable
# catalog (OLM packageserver down, or a control plane still recovering from
# a reboot) also means subscriptions cannot resolve into InstallPlans, so
# the install would time out in the platform phase anyway. Set it to false
# for the old best-effort behavior (warn and skip).
check_olm_csv() {
  local label="$1" package="$2" channel="$3" csv="$4" entries
  while true; do
    if entries="$(oc get packagemanifest "$package" \
        -o jsonpath="{.status.channels[?(@.name==\"${channel}\")].entries[*].name}" 2>/dev/null)"; then
      [[ " ${entries} " == *" ${csv} "* ]] \
        || artifact_check_failed "${label}: CSV ${csv} not found in channel ${channel} of PackageManifest ${package}"
      return 0
    fi
    if [[ "${PREFLIGHT_STRICT_ARTIFACTS:-true}" != true ]]; then
      log "WARNING: ${label}: PackageManifest ${package} is not readable yet (catalog still syncing?); skipping the ${csv} check"
      return 0
    fi
    if [[ -z "$OLM_CATALOG_WAIT_DEADLINE" ]]; then
      OLM_CATALOG_WAIT_DEADLINE=$((SECONDS + WAIT_SHORT))
      log "OLM catalog not readable yet; waiting up to ${WAIT_SHORT}s for it (PREFLIGHT_STRICT_ARTIFACTS)"
    fi
    if ((SECONDS < OLM_CATALOG_WAIT_DEADLINE)); then
      sleep 15
      continue
    fi
    artifact_check_failed "${label}: PackageManifest ${package} is not readable (OLM catalog unavailable after ${WAIT_SHORT}s). An unreadable catalog also means subscriptions cannot resolve into InstallPlans; check 'oc get apiservice v1.packages.operators.coreos.com' and the marketplace operators, then re-run — or set PREFLIGHT_STRICT_ARTIFACTS=false to skip this check"
    return 0
  done
}

check_pinned_artifacts() {
  ARTIFACT_FAILURES=()
  log "Validating that every pinned external artifact resolves"

  # Helm charts.
  check_repo_chart "DPF operator" dpf-repository "$DPF_HELM_REPO" dpf-operator "$DPF_VERSION"
  if [[ -n "${HBN_HELM_REPO_URL:-}" && -n "${HBN_HELM_CHART_VERSION:-}" ]]; then
    check_repo_chart "HBN chart" hbn-repository "$HBN_HELM_REPO_URL" doca-hbn "$HBN_HELM_CHART_VERSION"
  fi
  if ! is_zero_trust; then
    # The dpu-worker-config chart is installed by the platform phase, which
    # skips it in zero-trust mode: no host joins the management cluster.
    check_oci_chart "DPU worker config" "$DPU_WORKER_CONFIG_CHART" "$DPU_WORKER_CONFIG_VERSION"
  fi
  check_oci_chart "Maintenance operator" "$MAINTENANCE_OPERATOR_CHART" "$MAINTENANCE_OPERATOR_VERSION"
  check_oci_chart "DPF HCP provisioner chart" "$DPF_HCP_PROVISIONER_CHART" "$DPF_HCP_PROVISIONER_VERSION"
  [[ -n "${GRAFANA_OPERATOR_CHART:-}" ]] \
    && check_oci_chart "Grafana operator" "$GRAFANA_OPERATOR_CHART" "$GRAFANA_OPERATOR_VERSION"
  if ! is_zero_trust && [[ -n "${OVN_TEMPLATE_CHART_URL:-}" ]]; then
    # The OVN chart is installed by the injector phase, which refuses to run
    # in zero-trust mode.
    check_oci_chart "OVN-Kubernetes injector" "${OVN_TEMPLATE_CHART_URL}/ovn-kubernetes-chart" "$OVN_CHART_VERSION"
  fi

  # Container images.
  if [[ -n "${DPF_HCP_PROVISIONER_IMAGE_REPO:-}" && -n "${DPF_HCP_PROVISIONER_IMAGE_TAG:-}" ]]; then
    check_image_tag "DPF HCP provisioner image" "${DPF_HCP_PROVISIONER_IMAGE_REPO}:${DPF_HCP_PROVISIONER_IMAGE_TAG}"
  fi
  if [[ -n "${HBN_IMAGE_REPO:-}" && -n "${HBN_IMAGE_TAG:-}" ]]; then
    check_image_tag "HBN image" "${HBN_IMAGE_REPO}:${HBN_IMAGE_TAG}"
  fi
  # One retry with a pause: registries occasionally rate-limit anonymous pulls
  # (quay.io returns 429 under repeated probing), which would otherwise fail
  # preflight for a release that exists.
  if ! oc adm release info "$OCP_RELEASE_IMAGE" >/dev/null 2>&1; then
    sleep 15
    if ! oc adm release info "$OCP_RELEASE_IMAGE" >/dev/null 2>&1; then
      artifact_check_failed "Hosted OpenShift release: ${OCP_RELEASE_IMAGE} does not resolve"
    fi
  fi

  # BFB bundle.
  check_url "BFB bundle" "$BFB_URL"

  # OLM operators.
  check_olm_csv "GitOps operator" openshift-gitops-operator "$GITOPS_OPERATOR_CHANNEL" "$GITOPS_OPERATOR_CSV"
  check_olm_csv "cert-manager operator" openshift-cert-manager-operator stable-v1 "$CERT_MANAGER_OPERATOR_CSV"
  check_olm_csv "MetalLB operator" metallb-operator stable "$METALLB_OPERATOR_CSV"

  if ((${#ARTIFACT_FAILURES[@]} > 0)); then
    printf '  - %s\n' "${ARTIFACT_FAILURES[@]}"
    die "Pinned artifact validation failed (${#ARTIFACT_FAILURES[@]} item(s) above). Bump the pin in .env or wait for the artifact to be published."
  fi
  log "All pinned external artifacts resolve"
}

print_zero_trust_next_steps() {
  local dpu_node
  local dpu_nodes=()
  while IFS= read -r dpu_node; do
    [[ -n "$dpu_node" ]] || continue
    dpu_nodes+=("$dpu_node")
  done < <(oc get dpunodes.provisioning.dpu.nvidia.com -n dpf-operator-system \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)

  printf '\n'
  printf '%s\n' "================================================================================"
  printf '%s\n' "DPU provisioning is running in the background - manual action may be required"
  printf '%s\n' "================================================================================"
  printf '%s\n' "Monitor progress:"
  printf '%s\n' "  oc get dpu -A -w"
  printf '\n'
  printf '%s\n' "For each DPU that reaches the Rebooting phase:"
  printf '%s\n' "  1. Power-cycle the bare-metal host it sits in (or run 'make external-reboot',"
  printf '%s\n' "     which power-cycles just the chassis each DPU<n>_HOST maps to, or every"
  printf '%s\n' "     chassis when no DPU<n>_HOST is set)."
  printf '%s\n' "  2. After the DPU is back up, clear the external-reboot annotation:"
  if ((${#dpu_nodes[@]} > 0)); then
    for dpu_node in "${dpu_nodes[@]}"; do
      printf '     oc -n dpf-operator-system annotate dpunode %s \\\n' "$dpu_node"
      printf '       provisioning.dpu.nvidia.com/dpunode-external-reboot-required-\n'
    done
  else
    printf '     oc -n dpf-operator-system annotate dpunode <dpunode-name> \\\n'
    printf '       provisioning.dpu.nvidia.com/dpunode-external-reboot-required-\n'
  fi
  printf '%s\n' "================================================================================"
}

load_env
apply_derived
build_envsubst_format
