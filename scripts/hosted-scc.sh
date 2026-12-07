#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
start_logging hosted-scc

log "Phase: hosted-scc"
require_cmds oc
require_cluster
require_vars HOSTED_CLUSTER_NAME CLUSTERS_NAMESPACE

hosted_kubeconfig="$(ensure_hosted_kubeconfig)"
log "Using hosted kubeconfig ${hosted_kubeconfig}"

(
  export KUBECONFIG="$hosted_kubeconfig"
  oc apply -f "$(manifest hosted-scc/dpu-cluster-scc.yaml)"
)
log "Applied privileged SCC binding on the hosted cluster"
