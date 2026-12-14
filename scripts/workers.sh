#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging workers

log "Phase: workers"
require_cmds oc envsubst
require_cluster

if is_zero_trust; then
  die "DPF_DEPLOYMENT_MODE=zero-trust provisions DPUs directly over Redfish during 'make dpf'; 'make workers' (BareMetalHost) is a host-trusted-only operation."
fi

if [[ "$WORKER_COUNT" == "0" ]]; then
  log "WORKER_COUNT=0, skipping worker provisioning"
  exit 0
fi
require_workers

# Whether the wait loop may power-cycle a worker chassis unattended when a
# joined DPU still enforces the Zero Trust host restriction (see
# ensure_dpus_host_unrestricted in lib.sh). The restore that runs just below
# already power-cycles every chassis to apply the restored host access, so
# this only fires when the DPU stays restricted anyway.
: "${HT_AUTO_POWER_CYCLE:=true}"
export HT_AUTO_POWER_CYCLE
case "$HT_AUTO_POWER_CYCLE" in
  true | false) ;;
  *) die "HT_AUTO_POWER_CYCLE must be 'true' or 'false' (got '${HT_AUTO_POWER_CYCLE}')" ;;
esac

# Hardware that last ran Zero Trust has host RShim disabled and the host
# restricted through the DPU BMC; a host-trusted install needs both turned
# back on before the DPU OS can be installed from the host over RShim. No-op
# when no DPU BMC addresses are known and the cluster has no DPUDevices.
prepare_dpu_for_host_trusted

apply_manifest "$(manifest workers/provisioning.yaml)"

log "Waiting for secret worker-dpu-user-data-managed"
secret_deadline=$((SECONDS + WAIT_MEDIUM))
while true; do
  if oc get secret worker-dpu-user-data-managed -n openshift-machine-api >/dev/null 2>&1; then
    break
  fi
  if ((SECONDS >= secret_deadline)); then
    die "Timed out waiting for secret worker-dpu-user-data-managed in openshift-machine-api. The HCP provisioner creates it."
  fi
  sleep 10
done

worker_index=1
while ((worker_index <= WORKER_COUNT)); do
  use_worker "$worker_index"
  log "Provisioning BareMetalHost ${WORKER_NAME}"
  if ! ping -c 1 -W 3 "$BMC_IP" >/dev/null 2>&1; then
    log "BMC ${BMC_IP} did not answer ping; continuing with Redfish virtual media"
  fi
  apply_manifest "$(manifest workers/bmc-secret.yaml)"
  apply_manifest "$(manifest workers/baremetalhost.yaml)"
  worker_index=$((worker_index + 1))
done

dpu_watch_pid=""
stop_dpu_watch() {
  if [[ -n "$dpu_watch_pid" ]]; then
    kill "$dpu_watch_pid" 2>/dev/null || true
    wait "$dpu_watch_pid" 2>/dev/null || true
    dpu_watch_pid=""
  fi
}
trap stop_dpu_watch EXIT

log "Watching DPUs in dpf-operator-system until the worker node is Ready"
watch_dpu_phases &
dpu_watch_pid=$!

baseline="$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null || true)"
claimed=""
script_dir="$(dirname "${BASH_SOURCE[0]}")"

# Apply the hosted-cluster privileged SCC binding before waiting for
# anything: the DOCA DPU-service DaemonSets are rejected by OpenShift SCC
# admission without it, so the DPU node can never become Ready. This must
# not depend on worker node detection, which fails on customDeploy BMHs
# with introspection disabled (the BMH hostname stays empty). Idempotent.
"${script_dir}/hosted-scc.sh"

worker_index=1
while ((worker_index <= WORKER_COUNT)); do
  use_worker "$worker_index"
  log "Waiting up to ${WORKER_JOIN_TIMEOUT}s for ${WORKER_NAME} to join"
  join_deadline=$((SECONDS + WORKER_JOIN_TIMEOUT))
  join_start=$SECONDS
  deadline_extended=0
  node_ready_logged=0
  dpu_wait_logged=0
  heartbeat_at=$SECONDS
  last_state=""
  last_hostname=""
  while true; do
    approve_pending_csrs
    # Fail fast when the discovered hardware is outside the supported
    # envelope: more than one DPU per node, or a non-dual-port DPU.
    validate_dpu_hardware
    # Fail fast when a joined DPU still enforces the Zero Trust host
    # restriction; without this it only surfaces as a stall in DPF's
    # Initialize Interface phase until DPU_READY_TIMEOUT.
    ensure_dpus_host_unrestricted "$worker_index"
    state="$(oc_poll get bmh "$WORKER_NAME" -n openshift-machine-api -o jsonpath='{.status.provisioning.state}' || true)"
    hostname="$(oc_poll get bmh "$WORKER_NAME" -n openshift-machine-api -o jsonpath='{.status.hardware.hostname}' || true)"
    if [[ "$state" != "$last_state" || "$hostname" != "$last_hostname" ]]; then
      log "BareMetalHost ${WORKER_NAME}: state=${state:-unknown} hostname=${hostname:-unknown}"
      last_state="$state"
      last_hostname="$hostname"
    fi
    if [[ "$deadline_extended" == "0" ]] && [[ "$state" == "provisioned" ]]; then
      deadline_extended=1
      join_deadline=$((SECONDS + DPU_READY_TIMEOUT))
      log "BareMetalHost ${WORKER_NAME} is provisioned. Waiting up to ${DPU_READY_TIMEOUT}s for the worker node and its DPUs to become Ready."
    fi
    if worker_node_ready "$WORKER_NAME"; then
      if [[ "$node_ready_logged" == "0" ]]; then
        node_ready_logged=1
        log "Node ${WORKER_READY_NODE} is Ready"
        oc label node "${WORKER_READY_NODE}" k8s.ovn.org/dpu-host= --overwrite 2>/dev/null || true
      fi
      claimed+=" ${WORKER_READY_NODE}"
      # Do not finish on node readiness alone: the DPU can still be
      # provisioning, and exiting would leave it unwatched.
      if dpus_all_ready; then
        break
      elif [[ "$dpu_wait_logged" == "0" ]]; then
        dpu_wait_logged=1
        log "Node is Ready; waiting for its DPUs to become Ready as well"
      fi
    fi
    if new_node="$(new_ready_node "${baseline} ${claimed}")"; then
      if [[ "$node_ready_logged" == "0" ]]; then
        node_ready_logged=1
        log "Node ${new_node} is Ready"
        oc label node "${new_node}" k8s.ovn.org/dpu-host= --overwrite 2>/dev/null || true
      fi
      claimed+=" ${new_node}"
      if dpus_all_ready; then
        break
      elif [[ "$dpu_wait_logged" == "0" ]]; then
        dpu_wait_logged=1
        log "Node is Ready; waiting for its DPUs to become Ready as well"
      fi
    fi
    # Completion must not live only inside the detection branches above:
    # new_ready_node matches each node exactly once (the claim excludes it
    # from later iterations), and a customDeploy BMH's hostname never
    # resolves through find_worker_node, so on a re-run against an already
    # joined node — or right after the first claim — neither branch runs.
    # Without this check, the loop spins past fully Ready DPUs until
    # DPU_READY_TIMEOUT. A Ready DPU implies its node joined and passed
    # DPF's operational checks.
    if dpus_all_ready; then
      break
    fi
    # Long waits stay informational without repeating themselves: the
    # state-change lines above carry every meaningful event, and this
    # heartbeat fires only every 5 minutes so a silent phase never looks
    # like a hang.
    if ((SECONDS - heartbeat_at >= 300)); then
      heartbeat_at=$SECONDS
      log "Still waiting for ${WORKER_NAME} to join (elapsed $((SECONDS - join_start))s of ${WORKER_JOIN_TIMEOUT}s; BMH state=${state:-unknown}, joined node=${new_node:-none})"
    fi
    if ((SECONDS >= join_deadline)); then
      oc get bmh "$WORKER_NAME" -n openshift-machine-api || true
      oc get nodes || true
      oc get csr -o go-template='{{range .items}}{{if not .status}}{{.metadata.name}} {{.spec.signerName}} {{.spec.username}}{{"\n"}}{{end}}{{end}}' || true
      if [[ "$deadline_extended" == "1" ]]; then
        die "Timed out after ${DPU_READY_TIMEOUT}s waiting for ${WORKER_NAME} and its DPUs to become Ready. Re-run 'make workers'."
      fi
      die "Timed out waiting for ${WORKER_NAME} to be provisioned and join. Re-run 'make workers' to keep approving CSRs."
    fi
    sleep 20
  done
  worker_index=$((worker_index + 1))
done
log "Workers joined"
