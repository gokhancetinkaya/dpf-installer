#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging verify

# Verifies the deployment end state, identically in both modes: every DPU
# reaches phase Ready, its hosted-cluster Node (named after the DPU in both
# modes) is Ready, the DPUDeployment exists, and the hosted cluster is
# stable. With serials configured (zero-trust inventory), only those DPUs
# are checked; in host-trusted mode DPUs come from dpu-detector discovery,
# so every DPU object is checked. 'make install' runs this automatically at
# the end of both modes; it can be re-run at any time with 'make verify'.

log "Phase: verify"
require_cmds oc python3
require_cluster
require_seconds DPU_READY_TIMEOUT

require_vars HOSTED_CLUSTER_NAME CLUSTERS_NAMESPACE

# Prints the status of every checked DPU and returns 0 only when each has
# phase Ready and a Ready hosted-cluster Node with the same name (the DPU
# joins the hosted cluster as a node named after itself in both modes).
# One line per DPU: "DPU <name> (serial <serial>): phase <phase>, hosted
# Node Ready=<True|False|missing>". With serial arguments, only those DPUs
# are checked and each must exist (zero-trust serial inventory); without
# them, every DPU object in dpf-operator-system is checked, and at least
# one must exist (host-trusted dpu-detector discovery).
dpus_status() {
  local hosted_kubeconfig="$1"
  shift
  local dpus_json nodes_json
  dpus_json="$(oc get dpus.provisioning.dpu.nvidia.com -n dpf-operator-system -o json 2>/dev/null || echo '{"items":[]}')"
  nodes_json="$(KUBECONFIG="$hosted_kubeconfig" oc get nodes -o json 2>/dev/null || echo '{"items":[]}')"

  DPUS_JSON="$dpus_json" NODES_JSON="$nodes_json" python3 - "$@" <<'PY'
import json, os, sys

serials = sys.argv[1:]

def load(name):
    try:
        return json.loads(os.environ[name])
    except Exception:
        return {"items": []}

dpus = load("DPUS_JSON").get("items") or []
nodes = load("NODES_JSON").get("items") or []
by_device = {}
for dpu in dpus:
    device = (dpu.get("spec") or {}).get("dpuDeviceName")
    if device and device not in by_device:
        by_device[device] = dpu

def check(dpu, serial=None):
    name = dpu["metadata"]["name"]
    phase = (dpu.get("status") or {}).get("phase") or "none"
    node = next((n for n in nodes if n["metadata"]["name"] == name), None)
    if node is None:
        ready = "missing"
    else:
        conditions = (node.get("status") or {}).get("conditions") or []
        ready = next((c.get("status") for c in conditions if c.get("type") == "Ready"), "missing")
    label = "DPU %s (serial %s)" % (name, serial) if serial else "DPU %s" % name
    print("%s: phase %s, hosted Node Ready=%s" % (label, phase, ready))
    return phase == "Ready" and ready == "True"

ok = True
if serials:
    for serial in serials:
        dpu = by_device.get(serial)
        if dpu is None:
            print("serial %s: no DPU object yet" % serial)
            ok = False
            continue
        ok = check(dpu, serial) and ok
else:
    if not dpus:
        print("no DPU objects in dpf-operator-system yet")
        sys.exit(1)
    for dpu in dpus:
        ok = check(dpu) and ok
sys.exit(0 if ok else 1)
PY
}

# Waits until the hosted cluster behind the given kubeconfig reports stable
# (clusteroperators settle for 2m), when this oc supports it.
wait_hosted_cluster_stable() {
  local hosted_kubeconfig="$1"
  if oc adm wait-for-stable-cluster --help >/dev/null 2>&1; then
    log "Waiting for the hosted cluster to be stable"
    (
      export KUBECONFIG="$hosted_kubeconfig"
      oc adm wait-for-stable-cluster --minimum-stable-period=2m --timeout=20m
    )
  else
    log "WARNING: 'oc adm wait-for-stable-cluster' is not available in this oc; skipping the hosted-cluster stability check"
  fi
}

# Prints the phase and the non-True conditions of every DPU that is not Ready.
print_dpu_conditions() {
  oc get dpus.provisioning.dpu.nvidia.com -n dpf-operator-system -o json 2>/dev/null | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items") or []
except Exception:
    sys.exit(0)
for item in items:
    status = item.get("status") or {}
    if status.get("phase") == "Ready":
        continue
    print("DPU %s: phase %s" % (item["metadata"]["name"], status.get("phase")))
    for condition in status.get("conditions") or []:
        if condition.get("status") != "True":
            print("  %s=%s %s: %s" % (condition.get("type"), condition.get("status"),
                                      condition.get("reason", ""), condition.get("message", "")))
' || true
}

require_dpudeployment() {
  if ! oc get dpudeployment dpudeployment -n dpf-operator-system >/dev/null 2>&1; then
    die "DPUDeployment dpudeployment was not found in dpf-operator-system. Run 'make dpu-services' first."
  fi
  log "DPUDeployment dpudeployment exists"
}

verify_zero_trust() {
  local hosted_kubeconfig start ready
  local -a serials=()
  local serial_var
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var}" ]] || continue
    serials+=("${!serial_var}")
  done < <(list_dpu_serial_variables)

  # Zero Trust always creates the DPUDeployment, so a missing one fails
  # instead of skipping.
  require_dpudeployment
  hosted_kubeconfig="$(ensure_hosted_kubeconfig)"
  log "Using hosted kubeconfig ${hosted_kubeconfig}"

  log "Waiting up to ${DPU_READY_TIMEOUT}s for every configured DPU to reach phase Ready and join the hosted cluster"
  start=$SECONDS
  while true; do
    ready=true
    if ! dpus_status "$hosted_kubeconfig" "${serials[@]}"; then
      ready=false
    fi
    if [[ "$ready" == true ]]; then
      log "Every configured DPU is Ready and its hosted Node is Ready"
      break
    fi
    if ((SECONDS - start >= DPU_READY_TIMEOUT)); then
      dpus_status "$hosted_kubeconfig" "${serials[@]}" || true
      print_dpu_conditions
      die "Timed out waiting for the configured DPUs to become Ready. Watch 'oc get dpu -A -w' and re-run 'make verify'."
    fi
    sleep 30
  done
  oc get dpu -n dpf-operator-system

  wait_hosted_cluster_stable "$hosted_kubeconfig"
}

# The host-trusted end state is the Zero Trust end state: every DPU in phase
# Ready, its hosted-cluster Node Ready (the DPU joins the hosted cluster as
# a node named after itself in both modes), and a stable hosted cluster.
# DPUs come from dpu-detector discovery instead of a serial inventory, so
# every DPU object in dpf-operator-system is checked.
verify_host_trusted() {
  local start=$SECONDS hosted_kubeconfig
  require_dpudeployment
  hosted_kubeconfig="$(ensure_hosted_kubeconfig)"
  log "Using hosted kubeconfig ${hosted_kubeconfig}"

  log "Waiting up to ${DPU_READY_TIMEOUT}s for every DPU to reach phase Ready and join the hosted cluster"
  while true; do
    if dpus_status "$hosted_kubeconfig"; then
      log "Every DPU is Ready and its hosted Node is Ready"
      break
    fi
    if ((SECONDS - start >= DPU_READY_TIMEOUT)); then
      dpus_status "$hosted_kubeconfig" || true
      print_dpu_conditions
      die "Timed out waiting for the DPUs to become Ready. Watch 'oc get dpu -A -w' and re-run 'make verify'."
    fi
    sleep 30
  done
  oc get dpu -n dpf-operator-system

  wait_hosted_cluster_stable "$hosted_kubeconfig"
}

if is_zero_trust; then
  require_zero_trust
  verify_zero_trust
else
  verify_host_trusted
fi

log "Deployment verification passed"
