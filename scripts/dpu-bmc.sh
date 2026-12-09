#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging dpu-bmc

# Standalone DPU BMC operations that are also wired into the phase scripts:
# - reset-privilege-controls (Zero Trust only) runs automatically at the end
#   of 'make dpf'; exposed here to re-run it by hand.
# - restore-host-trusted (host-trusted mode) runs automatically at the start
#   of 'make workers'; exposed here to undo a Zero Trust install's hardware
#   changes without a full re-install.

case "${1:-}" in
  reset-privilege-controls)
    log "Operation: reset-dpu-privilege-controls"
    is_zero_trust || die "make reset-dpu-privilege-controls only applies to DPF_DEPLOYMENT_MODE=zero-trust"
    require_cmds oc curl python3
    require_cluster
    require_zero_trust
    power_on_zero_trust_hosts
    reset_zero_trust_privilege_controls
    ;;
  restore-host-trusted)
    log "Operation: restore-host-trusted-dpus"
    is_zero_trust && die "make restore-host-trusted-dpus is a host-trusted operation; DPF_DEPLOYMENT_MODE must be host-trusted. Zero Trust disables host RShim by design."
    require_cmds oc curl python3
    require_cluster
    require_vars ZT_DPU_BMC_ROOT_PASSWORD
    require_host_bmc_inventory
    restore_host_trusted_dpus
    ;;
  *)
    die "Usage: $0 reset-privilege-controls|restore-host-trusted"
    ;;
esac
