# SPDX-FileCopyrightText: Copyright 2026 Stacklok, Inc.
# SPDX-License-Identifier: Apache-2.0

variable "connector_gateway_id" {
  description = "The Connector Gateway install that serves the connector (global.connectorGatewayId in the chart)."
  type        = string
}

variable "fetch_endpoint" {
  description = "URL of the MCP server the connector points at."
  type        = string
}

variable "member_emails" {
  description = "Emails of the users in the group. Each must already be in the directory."
  type        = set(string)
  default     = ["alice@example.com"]
}
