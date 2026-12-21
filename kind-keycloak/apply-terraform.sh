#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright 2026 Stacklok, Inc.
# SPDX-License-Identifier: Apache-2.0
#
# Applies terraform/ to a running install with the Stacklok Terraform provider: a group, its
# members, a connector and the group that may use it. up.sh runs it when TERRAFORM=1; run it
# on its own to apply again after editing terraform/. Safe to re-run: Terraform changes only
# what differs.
#
#   PROVIDER_BINARY=/path/to/terraform-provider-stacklok ./apply-terraform.sh
#
# PROVIDER_BINARY is the provider binary from your Stacklok release, unpacked from its
# archive for this machine's OS and CPU. Terraform runs it in place, with no registry or
# network install. See README.md.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

check_terraform_inputs
ensure_tools
require_cluster

# The connector's endpoint is the sample server's URL, and Enterprise Manager checks that the
# endpoint answers when it writes the connector. Wait until the server runs, so a first
# up.sh does not record the connector as unavailable.
mcp_server_running() {
  kubectl -n "$NAMESPACE" get mcpserver "$MCP_SERVER" -o json 2>/dev/null |
    jq -e '(.status.url // "") != "" and (.status.phase == "Running" or any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null
}
log "waiting for the $MCP_SERVER MCP server"
retry 60 5 mcp_server_running ||
  die "the $MCP_SERVER MCP server is not running after five minutes (kubectl -n $NAMESPACE get mcpserver $MCP_SERVER)"

mkdir -p "$TF_PLUGIN_DIR"
cp "$PROVIDER_BINARY" "$TF_PLUGIN_DIR/terraform-provider-stacklok"
cat >"$TF_CLI_CONFIG" <<RC
provider_installation {
  dev_overrides {
    "stacklok/stacklok" = "$TF_PLUGIN_DIR"
  }
  direct {}
}
RC

log "applying terraform/"
tf init -input=false >/dev/null
tf apply -input=false -auto-approve
