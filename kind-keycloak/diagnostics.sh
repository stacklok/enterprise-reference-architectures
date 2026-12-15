#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright 2026 Stacklok, Inc.
# SPDX-License-Identifier: Apache-2.0
#
# Prints what a failed up.sh or verify.sh needs to be debugged: every pod, recent events,
# and the logs of each pod that is not ready or has restarted. Never fails, so CI can run it after a failure.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
set +e

# ensure_tools exits through die when Docker is down or a download fails; diagnostics then
# have nothing to read, so that ends the script without failing it.
(ensure_tools) || exit 0
[ "${TOOLS_FROM_PATH:-0}" = 1 ] || export PATH="$TOOLS_DIR:$PATH"
cluster_exists || { log "kind cluster $CLUSTER_NAME does not exist"; exit 0; }
ensure_state_dir
kind get kubeconfig --name "$CLUSTER_NAME" >"$KUBECONFIG"

log "pods"
kubectl get pods -A -o wide
log "events"
kubectl get events -A --sort-by=.lastTimestamp | tail -n 100
kubectl get pods -A -o json |
  jq -r '.items[] | select(.status.phase != "Succeeded" and (((.status.containerStatuses // []) | length) == 0 or any(.status.containerStatuses[]; (.ready | not) or .restartCount > 0))) | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns pod; do
    log "logs of $ns/$pod"
    kubectl -n "$ns" describe pod "$pod" | tail -n 30
    kubectl -n "$ns" logs "$pod" --all-containers --tail 200
    # A container that restarted took its reason with it; the previous run's log has it.
    kubectl -n "$ns" logs "$pod" --all-containers --previous --tail 200 2>/dev/null
  done

# A pod can be ready and still be failing a request, so the SEP namespace's warnings and
# errors are printed for every pod, not only the ones above.
kubectl -n "$NAMESPACE" get pods -o name 2>/dev/null |
  while read -r pod; do
    log "recent warnings and errors of $pod"
    kubectl -n "$NAMESPACE" logs "$pod" --all-containers --tail 2000 2>/dev/null |
      grep -iE 'level=(warn|error)|"level":"(warn|error)"' | tail -n 40 | cut -c1-600
  done
exit 0
