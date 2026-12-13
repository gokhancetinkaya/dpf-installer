#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging platform

log "Phase: platform"
require_cmds oc helm envsubst
require_cluster
require_vars \
  OPENSHIFT_PULL_SECRET \
  DPU_WORKER_CONFIG_CHART DPU_WORKER_CONFIG_VERSION \
  MAINTENANCE_OPERATOR_CHART MAINTENANCE_OPERATOR_VERSION \
  CERT_MANAGER_OPERATOR_CSV METALLB_OPERATOR_CSV \
  GITOPS_OPERATOR_CHANNEL GITOPS_OPERATOR_CSV

if is_zero_trust; then
  # Zero Trust provisions DPUs over Redfish: no host ever joins the
  # management cluster, so the worker-dpu MachineConfigPool would stay empty
  # (MACHINECOUNT 0). openshift-dpf skips this chart in zero-trust mode too.
  log "Zero Trust mode: skipping dpu-worker-config (no host joins the management cluster)"
else
  log "Installing dpu-worker-config ${DPU_WORKER_CONFIG_VERSION}"
  helm_upgrade dpu-worker-config \
    "$DPU_WORKER_CONFIG_CHART" \
    --version "$DPU_WORKER_CONFIG_VERSION" \
    --registry-config "$OPENSHIFT_PULL_SECRET" \
    --namespace dpf-hcp-provisioner-system \
    --create-namespace \
    --disable-openapi-validation \
    --wait \
    --timeout "$HELM_TIMEOUT"

  oc get mcp worker-dpu || log "worker-dpu MachineConfigPool is not listed yet"
  oc get machineconfig dpu-worker-configuration || log "dpu-worker-configuration MachineConfig is not listed yet"
fi

oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: dpf-operator-system
EOF

apply_manifest "$(manifest platform/cert-manager-operator.yaml)"
# cert-manager uses installPlanApproval: Manual; approve exactly the pinned CSV's plan.
approve_installplan_for_csv cert-manager "$CERT_MANAGER_OPERATOR_CSV"
wait_pods_match cert-manager cert-manager "$WAIT_MEDIUM"

apply_manifest "$(manifest platform/metallb-operator.yaml)"
# MetalLB uses installPlanApproval: Manual; approve exactly the pinned CSV's plan.
approve_installplan_for_csv openshift-operators "$METALLB_OPERATOR_CSV"
wait_pods_match openshift-operators metallb-operator "$WAIT_MEDIUM"

apply_manifest "$(manifest platform/gitops-operator.yaml)"
# The GitOps subscription uses installPlanApproval: Manual so the pinned
# GITOPS_OPERATOR_CSV stays installed; approve exactly that CSV's plan here.
approve_installplan_for_csv openshift-gitops-operator "$GITOPS_OPERATOR_CSV"
wait_pods_match openshift-gitops-operator openshift-gitops-operator "$WAIT_MEDIUM"

log "Installing maintenance-operator ${MAINTENANCE_OPERATOR_VERSION}"
helm_upgrade maintenance-operator "$MAINTENANCE_OPERATOR_CHART" \
  --namespace dpf-operator-system \
  --create-namespace \
  --disable-openapi-validation \
  --version "$MAINTENANCE_OPERATOR_VERSION" \
  --values "$(manifest platform/maintenance-operator-values.yaml)" \
  --wait \
  --timeout "$HELM_TIMEOUT"

oc get pods -n dpf-operator-system
log "Platform operators installed"
