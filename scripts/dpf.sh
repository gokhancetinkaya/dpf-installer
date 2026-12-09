#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging dpf

log "Phase: dpf"
require_cmds oc helm envsubst
require_cluster
require_vars \
  DPF_HELM_REPO DPF_VERSION \
  HOST_CLUSTER_API NODES_MTU TARGETCLUSTER_API_SERVER_PORT FLANNEL_POD_CIDR

if is_zero_trust; then
  require_zero_trust
  power_on_zero_trust_hosts
fi

# DPU agents request their first client certificate with either a
# kube-apiserver bootstrap token (BootstrapToken; the patch below enables the
# matching kube-apiserver authentication) or a per-DPU ServiceAccount token
# (ServiceAccountToken; no kube-apiserver override needed).
if [[ "${DPU_AGENT_BOOTSTRAP_CREDENTIAL:-BootstrapToken}" == "ServiceAccountToken" ]]; then
  log "DPU agents use per-DPU ServiceAccount tokens; skipping the kube-apiserver bootstrap-token patch"
else
  apply_dpu_agent_bootstrap_auth
fi

# The DPF chart comes either from a classic Helm repository or an OCI
# registry (for example the quay.io/itsoiref development stack).
registry_config=()
if [[ "$DPF_HELM_REPO" == oci://* ]]; then
  dpf_chart="${DPF_HELM_REPO}/dpf-operator"
  [[ -n "${OPENSHIFT_PULL_SECRET:-}" ]] \
    && registry_config=(--registry-config "$OPENSHIFT_PULL_SECRET")
else
  helm repo add --force-update dpf-repository "$DPF_HELM_REPO"
  helm repo update dpf-repository
  dpf_chart="dpf-repository/dpf-operator"
fi

log "Installing dpf-operator ${DPF_VERSION}"
helm_upgrade dpf-operator "$dpf_chart" \
  "${registry_config[@]}" \
  --namespace dpf-operator-system \
  --version "$DPF_VERSION" \
  --set kamajiEtcdDefrag.enabled=false \
  --set isOpenshift=true \
  --set enableNodeFeatureRules=false \
  --wait \
  --timeout "$HELM_TIMEOUT"

wait_rollout dpf-operator-system dpf-operator-controller-manager "$WAIT_MEDIUM"

log "Creating dpf-pull-secret for DPF operator image pulls from private registries"
oc create secret generic dpf-pull-secret \
  -n dpf-operator-system \
  --from-file=.dockerconfigjson="${OPENSHIFT_PULL_SECRET}" \
  --type=kubernetes.io/dockerconfigjson \
  --dry-run=client -o yaml | oc apply -f -

if is_zero_trust; then
  log "Zero Trust mode: granting the privileged SCC to the DPF default service account"
  oc adm policy add-scc-to-user privileged -z default -n dpf-operator-system

  apply_manifest "$(manifest dpf/zero-trust/bmc-shared-password.yaml)"

  export SKIP_DPU_NODE_DISCOVERY=false
  [[ "$ZT_DPU_DISCOVERY_MODE" == "static" ]] && SKIP_DPU_NODE_DISCOVERY=true
fi

apply_manifest "$(manifest "$(dpfoperatorconfig_manifest)")"
wait_rollout dpf-operator-system dpf-provisioning-controller-manager "$WAIT_MEDIUM"
wait_rollout dpf-operator-system dpuservice-controller-manager "$WAIT_MEDIUM"
oc get pods -n dpf-operator-system

if is_zero_trust; then
  configure_zero_trust_dpu_inventory
  # Check every known DPU's NIC firmware here: in scanning mode these BMC
  # addresses first become known now that discovery has created the
  # DPUDevices (preflight cannot check them); static mode is re-checked in
  # case a DPU was swapped since preflight. Warns only; see
  # check_dpu_nic_firmware.
  check_known_dpus_nic_firmware
  # After the inventory exists (scanning mode discovers the DPU BMC addresses
  # there), reset any granular DPU BMC host privilege control to Default so
  # the mlxprivhost host restriction is not rejected during provisioning.
  reset_zero_trust_privilege_controls
fi

log "DPF operator configured"
