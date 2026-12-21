# SPDX-FileCopyrightText: Copyright 2026 Stacklok, Inc.
# SPDX-License-Identifier: Apache-2.0

output "connector_id" {
  value = stacklok_connector.fetch.id
}

output "connector_status" {
  description = "available once Enterprise Manager reached the endpoint when it wrote the connector."
  value       = stacklok_connector.fetch.status
}

output "group_id" {
  value = stacklok_group.mcp_users.id
}
