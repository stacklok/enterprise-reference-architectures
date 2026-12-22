# SPDX-FileCopyrightText: Copyright 2026 Stacklok, Inc.
# SPDX-License-Identifier: Apache-2.0

# What an approval committee signs off, as config: one group, who is in it, one MCP server
# and which group may use it. The identity provider owns the users; Terraform only reads
# them.
terraform {
  required_providers {
    stacklok = {
      source = "stacklok/stacklok"
    }
  }
}

# The address, the bearer token and the private CA come from STACKLOK_ADDRESS,
# STACKLOK_TOKEN and STACKLOK_CA_CERT_FILE, which tf() in lib/common.sh sets for each run.
provider "stacklok" {}

data "stacklok_user" "member" {
  for_each = toset(var.member_emails)
  email    = each.value
}

resource "stacklok_group" "mcp_users" {
  display_name = "MCP Users"
  description  = "Approved to use the fetch MCP server"
}

resource "stacklok_group_member" "member" {
  for_each = data.stacklok_user.member
  group_id = stacklok_group.mcp_users.id
  user_id  = each.value.id
}

# The server needs no credential, so no Secret reference is involved. A server that does
# takes a bearerToken or headerInjection block with a Kubernetes Secret or Vault reference.
resource "stacklok_connector" "fetch" {
  gateway_id        = var.connector_gateway_id
  name              = "tf-fetch"
  description       = "Fetches web pages as markdown. Applied with Terraform."
  endpoint          = var.fetch_endpoint
  transport         = "streamable-http"
  allow_private_ips = true # the server runs behind a cluster-internal address

  auth = {
    type = "none"
  }
}

# The complete set of groups that may use the connector. Everyone else is refused.
resource "stacklok_connector_group_access" "fetch" {
  connector_id = stacklok_connector.fetch.id
  group_ids    = [stacklok_group.mcp_users.id]
}
