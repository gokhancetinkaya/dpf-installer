#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging verify

# Verifies the deployment end state. Zero Trust (ported from openshift-dpf's
# verify-zt-deployment): every configured DPU reaches phase Ready and its
# hosted-cluster Node (named after the DPU) is Ready, the DPUDeployment
# exists, and the hosted cluster is stable. Host-trusted: every DPU reaches
# phase Ready. 'make install' runs this automatically at the end of a
# Zero Trust install with ZT_AUTO_POWER_CYCLE=true; it can be re-run at any
# time with 'make verify'.

log "Phase: verify"
require_cmds oc python3
require_cluster
require_seconds DPU_READY_TIMEOUT

require_vars HOSTED_CLUSTER_NAME CLUSTERS_NAMESPACE

# Prints the status of every configured DPU and returns 0 only when each has
# a DPU in phase Ready whose hosted-cluster Node (named after the DPU) is
# Ready. One line per DPU: "DPU <name> (serial <serial>): phase <phase>,
# hosted Node Ready=<True|False|missing>".
zero_trust_dpus_status() {
  local hosted_kubeconfig="$1"
  local serial_var
  local -a serials=()
  while IFS= read -r serial_var; do
    [[ -n "${!serial_var}" ]] || continue
    serials+=("${!serial_var}")
  done < <(list_dpu_serial_variables)

  local dpus_json nodes_json
  dpus_json="$(oc get dpus.provisioning.dpu.nvidia.com -n dpf-operator-system -o json 2>/dev/null || echo '{"items":[]}')"
  nodes_json="$(KUBECONFIG="$hosted_kubeconfig" oc get nodes -o json 2>/dev/null || echo '{"items":[]}')"

  DPUS_JSON="$dpus_json" NODES_JSON="$nodes_json" python3 - "${serials[@]}" <<'PY'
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

ok = True
for serial in serials:
    dpu = by_device.get(serial)
    if dpu is None:
        print("serial %s: no DPU object yet" % serial)
        ok = False
        continue
    name = dpu["metadata"]["name"]
    phase = (dpu.get("status") or {}).get("phase") or "none"
    node = next((n for n in nodes if n["metadata"]["name"] == name), None)
    if node is None:
        ready = "missing"
    else:
        conditions = (node.get("status") or {}).get("conditions") or []
        ready = next((c.get("status") for c in conditions if c.get("type") == "Ready"), "missing")
    print("DPU %s (serial %s): phase %s, hosted Node Ready=%s" % (name, serial, phase, ready))
    if phase != "Ready" or ready != "True":
        ok = False
sys.exit(0 if ok else 1)
PY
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

  # Zero Trust always creates the DPUDeployment, so a missing one fails
  # instead of skipping.
  require_dpudeployment
  hosted_kubeconfig="$(ensure_hosted_kubeconfig)"
  log "Using hosted kubeconfig ${hosted_kubeconfig}"

  log "Waiting up to ${DPU_READY_TIMEOUT}s for every configured DPU to reach phase Ready and join the hosted cluster"
  start=$SECONDS
  while true; do
    ready=true
    if ! zero_trust_dpus_status "$hosted_kubeconfig"; then
      ready=false
    fi
    if [[ "$ready" == true ]]; then
      log "Every configured DPU is Ready and its hosted Node is Ready"
      break
    fi
    if ((SECONDS - start >= DPU_READY_TIMEOUT)); then
      zero_trust_dpus_status "$hosted_kubeconfig" || true
      print_dpu_conditions
      die "Timed out waiting for the configured DPUs to become Ready. Watch 'oc get dpu -A -w' and re-run 'make verify'."
    fi
    sleep 30
  done
  oc get dpu -n dpf-operator-system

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

verify_host_trusted() {
  local start=$SECONDS
  require_dpudeployment
  log "Waiting up to ${DPU_READY_TIMEOUT}s for every DPU to reach phase Ready"
  while ! dpus_all_ready; do
    if ((SECONDS - start >= DPU_READY_TIMEOUT)); then
      oc get dpu -n dpf-operator-system || true
      print_dpu_conditions
      die "Timed out waiting for the DPUs to become Ready. Re-run 'make verify'."
    fi
    sleep 30
  done
  oc get dpu -n dpf-operator-system
  log "Every DPU is Ready"
}

if is_zero_trust; then
  require_zero_trust
  verify_zero_trust
else
  verify_host_trusted
fi

log "Deployment verification passed"
