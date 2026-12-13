#!/usr/bin/env bash
# -E (errtrace) so the ERR trap below also fires when set -e exits from
# inside run_phase; without it the "install failed during <phase>" message
# is never printed.
set -euoE pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging install

require_install_vars
scripts="$(dirname "${BASH_SOURCE[0]}")"
current_phase="preflight"
trap 'printf "ERROR: install failed during %s (elapsed %s)\n" "$current_phase" "$(format_duration "$SECONDS")" >&2' ERR

ALL_PHASES=(preflight platform cluster-prep dpf dpu-services hosted hosted-scc injector workers verify)
declare -A SKIP_PHASE_SET=()
if [[ -n "${SKIP_PHASES:-}" ]]; then
  IFS=',' read -ra _skip_list <<< "${SKIP_PHASES}"
  for _phase in "${_skip_list[@]}"; do
    _phase="$(trim "$_phase")"
    [[ -n "$_phase" ]] || continue
    case " ${ALL_PHASES[*]} " in
      *" ${_phase} "*) ;;
      *) die "Unknown phase '${_phase}' in SKIP_PHASES (valid: ${ALL_PHASES[*]})" ;;
    esac
    SKIP_PHASE_SET[$_phase]=1
  done
fi

# Wall-clock timing: the total install time and how long each phase took,
# printed at the end (and the elapsed time whenever a phase fails, so a
# timeout is visible in the mirrored log). $SECONDS counts real time since
# this script started, including while phase child processes run.
phase_start_at=0
declare -A PHASE_SECONDS=()

format_duration() {
  local total="$1" h m s
  h=$((total / 3600))
  m=$(((total % 3600) / 60))
  s=$((total % 60))
  if ((h > 0)); then
    printf '%dh %02dm %02ds' "$h" "$m" "$s"
  elif ((m > 0)); then
    printf '%dm %02ds' "$m" "$s"
  else
    printf '%ds' "$s"
  fi
}

phase_timer_begin() {
  phase_start_at=$SECONDS
}

phase_timer_end() {
  local label="$1"
  PHASE_SECONDS["$label"]=$(( ${PHASE_SECONDS[$label]:-0} + SECONDS - phase_start_at ))
}

# Prints one line per run phase with its duration, skips as "(skipped)",
# and phases this mode never runs only when they were not recorded at all.
print_phase_report() {
  local name secs
  log "Phase timings:"
  for name in "${ALL_PHASES[@]}"; do
    secs="${PHASE_SECONDS[$name]:-}"
    if [[ -n "$secs" ]]; then
      printf '      %-16s %s\n' "$name" "$(format_duration "$secs")"
    elif [[ -n "${SKIP_PHASE_SET[$name]:-}" ]]; then
      printf '      %-16s (skipped)\n' "$name"
    fi
  done
  secs="${PHASE_SECONDS[external-reboot]:-}"
  if [[ -n "$secs" ]]; then
    printf '      %-16s %s\n' "external-reboot" "$(format_duration "$secs")"
  fi
}

run_phase() {
  current_phase="$1"
  if [[ -n "${SKIP_PHASE_SET[$current_phase]:-}" ]]; then
    log ""
    log "Skipping ${current_phase} (SKIP_PHASES)"
    return 0
  fi
  log ""
  phase_timer_begin
  "${scripts}/${current_phase}.sh"
  phase_timer_end "$current_phase"
}

# Live DPU stage display for Zero Trust provisioning, mirroring what the
# workers phase's watch shows in host-trusted mode: DPU objects appear and
# advance through phases once 'make dpu-services' applies the BFB and the
# DPU inventory, with no live display of their own otherwise — only the
# verify phase's periodic summary lines would show later. The watch is
# stopped where verify takes over, like the host-trusted watch (which dies
# with the workers phase) — and on any exit.
dpu_watch_pid=""
stop_dpu_watch() {
  if [[ -n "$dpu_watch_pid" ]]; then
    kill "$dpu_watch_pid" 2>/dev/null || true
    wait "$dpu_watch_pid" 2>/dev/null || true
    dpu_watch_pid=""
  fi
}

run_phase preflight
run_phase platform
run_phase cluster-prep
run_phase dpf
if is_zero_trust; then
  log "Watching DPUs in dpf-operator-system until verification takes over"
  oc get dpu -n dpf-operator-system -w &
  dpu_watch_pid=$!
  trap stop_dpu_watch EXIT
fi
run_phase dpu-services
run_phase hosted

if is_zero_trust; then
  if [[ -n "${SKIP_PHASE_SET[hosted-scc]:-}" ]]; then
    current_phase="hosted-scc"
    log ""
    log "Skipping hosted-scc (SKIP_PHASES)"
  else
    current_phase="hosted-scc"
    log ""
    log "Zero Trust mode: applying the hosted-cluster privileged SCC binding for DPU services"
    phase_timer_begin
    "${scripts}/hosted-scc.sh"
    phase_timer_end hosted-scc
    log ""
    log "Zero Trust mode: skipping injector and workers. DPUs are provisioned directly"
    log "over Redfish/OOB instead of joining as BareMetalHosts (see README.md)."
    phase_timer_begin
    wait_zero_trust_external_reboots
    phase_timer_end external-reboot
    stop_dpu_watch
    if [[ "${ZT_AUTO_POWER_CYCLE:-false}" == "true" ]]; then
      log ""
      log "Zero Trust mode: verifying the end state (every DPU Ready, every hosted Node Ready)"
      current_phase="verify"
      phase_timer_begin
      "${scripts}/verify.sh"
      phase_timer_end verify
    else
      log ""
      log "After the manual chassis power cycle and 'make external-reboot', run 'make verify'"
      log "to confirm every DPU reached phase Ready and joined the hosted cluster."
    fi
  fi
else
  run_phase injector
  run_phase workers
  # Identical end state in both modes: every DPU Ready, its hosted Node
  # Ready, and a stable hosted cluster (see verify.sh). Zero Trust waits for
  # its external reboots first and runs the same phase below.
  run_phase verify
fi

log ""
log "DPF install complete."
log "DPF install took $(format_duration "$SECONDS")"
print_phase_report
log "Optional dashboards: make observability"
if [[ "${KATA_ENABLED:-false}" == "true" ]]; then
  log "KATA_ENABLED=true: run Kata DPU cold-plug setup with make kata"
fi
log "Current objects: make status"
