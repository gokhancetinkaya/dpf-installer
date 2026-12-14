#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging dpu-bmc

# Standalone DPU hardware preparation operations that are also wired into
# the phase scripts:
# - prepare-zero-trust (Zero Trust only) runs automatically at the end of
#   'make dpf'; exposed here to re-run it by hand.
# - prepare-host-trusted (host-trusted mode) runs automatically at the start
#   of 'make workers'; exposed here to undo a Zero Trust install's hardware
#   changes without a full re-install.

case "${1:-}" in
  prepare-zero-trust)
    log "Operation: prepare-dpu-for-zero-trust"
    is_zero_trust || die "make prepare-dpu-for-zero-trust only applies to DPF_DEPLOYMENT_MODE=zero-trust"
    require_cmds oc curl python3
    require_cluster
    require_zero_trust
    power_on_zero_trust_hosts
    prepare_dpu_for_zero_trust
    ;;
  prepare-host-trusted)
    log "Operation: prepare-dpu-for-host-trusted"
    is_zero_trust && die "make prepare-dpu-for-host-trusted is a host-trusted operation; DPF_DEPLOYMENT_MODE must be host-trusted. Zero Trust disables host RShim by design."
    require_cmds oc curl python3
    require_cluster
    require_vars ZT_DPU_BMC_ROOT_PASSWORD
    require_host_bmc_inventory
    prepare_dpu_for_host_trusted
    ;;
  *)
    die "Usage: $0 prepare-zero-trust|prepare-host-trusted"
    ;;
esac
