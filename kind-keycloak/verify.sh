#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright 2026 Stacklok, Inc.
# SPDX-License-Identifier: Apache-2.0
#
# Smoke test of a running kind-keycloak architecture, through the same public hostnames a
# browser uses. Exits non-zero on the first check that fails.
#
#   1. alice, an ordinary user, signs in to the console through Keycloak.
#   2. A user added to Keycloak is refused until sync-users.sh pushes it, then accepted.
#   3. admin sets the org-wide default budget, when none is set.
#   4. alice sends one AI Gateway request, her day's spend rises, and the gateway journals
#      the request and its response on its stdout.
#   5. admin registers the sample MCP server as a connector and grants it to the everyone
#      group; alice then sees it among her connectors and turns it on.
#   6. alice signs in to the Connector Gateway as an MCP client does, and lists the
#      connector's tools.
#   7. The platform summary ConfigMap names the chart and the components that run, the
#      Connector Gateway logs each connector's configuration and what its OAuth server says,
#      and Enterprise Manager logs why a connector failed its check or was refused.
#   8. When the scheduled support bundle upload is on, one run collects the Gateway API
#      routes and uploads a bundle.
#   9. When terraform/ was applied, its connector is registered, a member of its group calls
#      the connector's tool, and a user outside the group is rejected.
#
# It changes the install only in ways a re-run expects: a default budget when none exists,
# a connector named verify-fetch replaced on every run, a directory user named verify-sync,
# reused by every run and left deactivated, and one registered OAuth client per user and run
# on the Connector Gateway. Step 7 adds the connectors verify-oauth-metadata and verify-unreachable
# and deletes them again; the connector it asks Directory to refuse is never saved. With terraform/ applied, alice also turns its connector on. With the upload on, each
# run also sends Stacklok support one bundle.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

UI="https://$HOST_UI"
GATEWAY="https://$HOST_AIGW"
CONNECTORS="https://$HOST_CONNECTORS"
# Step 4's model, which an Anthropic-API provider behind the gateway must serve.
MODEL="${VERIFY_MODEL:-claude-haiku-4-5}"
CONNECTOR=verify-fetch

ensure_tools
require_cluster
USER_PASSWORD="$(secret_value kind-keycloak-keycloak user-password)"
WORK="$(mktemp -d)"
EM="https://$HOST_EM"
SCIM_TOKEN="$(secret_value kind-keycloak-scim-token token)"
# Step 2's user. Every run reuses the name: the directory's SCIM API deactivates a user but
# cannot delete one, so a fresh name per run would leave a user behind each time.
SYNC_USER=verify-sync
# Set while step 2's user exists in Keycloak, so remove_sync_user runs however the run ends.
sync_user_id=""

# remove_sync_user deletes step 2's user from Keycloak and deactivates it in the directory,
# so a later sync-users.sh pushes nothing for it. It mints its own Keycloak admin token,
# because the one step 2 used is short-lived, and reports a change it could not make.
remove_sync_user() {
  [ -n "$sync_user_id" ] || return 0
  local scim_id token
  scim_id="$(https -H "Authorization: Bearer $SCIM_TOKEN" \
    "$EM/scim/keycloak/v2/Users?filter=$(jq -rn --arg f "userName eq \"$SYNC_USER\"" '$f|@uri')" |
    jq -r '.Resources[0].id // empty' 2>/dev/null || true)"
  if [ -n "$scim_id" ]; then
    https -fo /dev/null -X PATCH -H "Authorization: Bearer $SCIM_TOKEN" -H 'Content-Type: application/scim+json' \
      "$EM/scim/keycloak/v2/Users/$scim_id" \
      -d '{"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],"Operations":[{"op":"replace","path":"active","value":false}]}' ||
      log "could not deactivate $SYNC_USER in the directory"
  fi
  { token="$(keycloak_admin_token)" &&
    https -fo /dev/null -X DELETE -H "Authorization: Bearer $token" \
      "https://$HOST_AUTH/admin/realms/$REALM/users/$sync_user_id"; } ||
    log "could not delete $SYNC_USER from Keycloak; delete it in the admin console"
  sync_user_id=""
}
# Step 7's connectors, which it adds and deletes again. Each id is listed while the connector
# exists, so remove_step7_connectors runs however the run ends.
OAUTH_CONNECTOR=verify-oauth-metadata
UNREACHABLE_CONNECTOR=verify-unreachable
step7_connector_ids=()
# remove_step7_connectors deletes step 7's connectors with a fresh admin token, and reports a
# deletion it could not make.
remove_step7_connectors() {
  [ "${#step7_connector_ids[@]}" -gt 0 ] || return 0
  local token id
  token="$(password_token admin "$USER_PASSWORD")" || token=""
  for id in "${step7_connector_ids[@]}"; do
    if [ -z "$token" ] || ! https -fo /dev/null -X DELETE -H "Authorization: Bearer $token" \
      "$EM/v1/gateways/$CONNECTOR_GATEWAY_ID/connectors/$id"; then
      log "could not delete the connector $id that step 7 added; delete it in the console"
    fi
  done
  step7_connector_ids=()
}
trap 'remove_sync_user; remove_step7_connectors; rm -rf "$WORK"' EXIT

step() { log "$*"; }
pass() { printf '  \033[32mok\033[0m %s\n' "$*" >&2; }
fail() { die "FAIL: $*"; }

# call <method> <url> <token|-> [body]: prints the body, then a line with the status code.
call() {
  local args=(-X "$1" "$2" -w '\n%{http_code}')
  [ "$3" = - ] || args+=(-H "Authorization: Bearer $3")
  [ -z "${4:-}" ] || args+=(-H 'Content-Type: application/json' -d "$4")
  https "${args[@]}" || printf '\n000'
}
status() { printf '%s' "${1##*$'\n'}"; }
body() { printf '%s' "${1%$'\n'*}"; }
expect() { # expect <want> <response> <what>
  [ "$(status "$2")" = "$1" ] || fail "$3 returned $(status "$2"), want $1: $(body "$2" | head -c 400)"
}

# keycloak_login <cookie-jar> <login-page-html> <username>: submits Keycloak's login form as
# the user and prints where Keycloak redirects next.
keycloak_login() {
  local action
  action="$(grep -o 'id="kc-form-login"[^>]*action="[^"]*"' <<<"$2" | sed 's/.*action="//; s/"$//; s/&amp;/\&/g')"
  [ -n "$action" ] || fail "Keycloak's login page has no login form"
  https -c "$1" -b "$1" -o /dev/null -w '%{redirect_url}' \
    --data-urlencode "username=$3" --data-urlencode "password=$USER_PASSWORD" "$action"
}

# --- 1. Console sign-in --------------------------------------------------------------------
step "1. alice signs in to the console through Keycloak"
jar="$WORK/cookies"
start="$(https -c "$jar" -b "$jar" -X POST "$UI/api/auth/sign-in/social" \
  -H 'Content-Type: application/json' -H "Origin: $UI" \
  -d '{"provider":"oidc","callbackURL":"/"}')" || fail "the console did not start a sign-in"
authorize="$(jq -r '.url // empty' <<<"$start")"
[ -n "$authorize" ] || fail "the console's sign-in returned no authorization URL: $start"
login_page="$(https -c "$jar" -b "$jar" -L "$authorize")" || fail "Keycloak's login page did not load"
callback="$(keycloak_login "$jar" "$login_page" alice)"
case "$callback" in "$UI"/*) ;; *) fail "Keycloak did not redirect back to the console after login (got '$callback')" ;; esac
https -c "$jar" -b "$jar" -L -o /dev/null "$callback" || fail "the console's OIDC callback failed"
email="$(https -b "$jar" "$UI/api/auth/get-session" | jq -r '.user.email // empty')"
[ "$email" = alice@example.com ] || fail "the console session is for '$email', want alice@example.com"
pass "console session for $email"

admin_token="$(password_token admin "$USER_PASSWORD")" || fail "Keycloak issued no token for admin"
alice_token="$(password_token alice "$USER_PASSWORD")" || fail "Keycloak issued no token for alice"
expect 401 "$(call GET "$EM/v1/me" -)" "Enterprise Manager without a token"
expect 200 "$(call GET "$EM/v1/me" "$alice_token")" "GET /v1/me as alice"
pass "Enterprise Manager accepts alice's token and refuses a missing one"

# --- 2. SCIM sync --------------------------------------------------------------------------
step "2. a user added to Keycloak is in the directory once sync-users.sh runs"
kc_token="$(keycloak_admin_token)" || fail "could not sign in to Keycloak's admin API"
kc_admin="https://$HOST_AUTH/admin/realms/$REALM"
# A run that was killed outright can leave the user in Keycloak.
for id in $(https -f -H "Authorization: Bearer $kc_token" "$kc_admin/users?exact=true&username=$SYNC_USER" | jq -r '.[].id'); do
  https -fo /dev/null -X DELETE -H "Authorization: Bearer $kc_token" "$kc_admin/users/$id" ||
    fail "could not delete a leftover $SYNC_USER from Keycloak"
done
new_password="$(openssl rand -hex 16)"
jq -n --arg u "$SYNC_USER" --arg pw "$new_password" '{
  username: $u, enabled: true, email: ($u + "@example.com"), emailVerified: true,
  firstName: "Verify", lastName: "User", groups: ["/everyone"],
  credentials: [{type: "password", value: $pw, temporary: false}]}' |
  https -f -X POST -H "Authorization: Bearer $kc_token" -H 'Content-Type: application/json' \
    "$kc_admin/users" -d @- >/dev/null || fail "could not add $SYNC_USER to Keycloak"
sync_user_id="$(https -f -H "Authorization: Bearer $kc_token" "$kc_admin/users?exact=true&username=$SYNC_USER" | jq -re '.[0].id')" ||
  fail "could not read back $SYNC_USER from Keycloak"
new_token="$(password_token "$SYNC_USER" "$new_password")" || fail "Keycloak issued no token for $SYNC_USER"
# The AI Gateway refuses a caller the directory cannot resolve, so it shows whether the
# directory knows the user. The user is new to Keycloak, so its sub is new to the directory.
expect 403 "$(call GET "$GATEWAY/anthropic/v1/models" "$new_token")" "the AI Gateway as $SYNC_USER before the sync"
"$ARCH_DIR/sync-users.sh" || fail "sync-users.sh failed"
expect 200 "$(call GET "$GATEWAY/anthropic/v1/models" "$new_token")" "the AI Gateway as $SYNC_USER after the sync"
pass "the directory refused $SYNC_USER before the sync and accepts them after it"
remove_sync_user

# --- 3. Budget -----------------------------------------------------------------------------
step "3. admin sets the default budget"
r="$(call GET "$EM/v1/budgets/default" "$admin_token")"
case "$(status "$r")" in
  200) pass "a default budget exists: $(body "$r" | jq -c '{limit_usd, period}')" ;;
  404)
    expect 204 "$(call PUT "$EM/v1/budgets/default" "$admin_token" '{"limit_usd":"5.000000000","period":"day"}')" \
      "PUT /v1/budgets/default as admin"
    expect 200 "$(call GET "$EM/v1/budgets/default" "$admin_token")" "GET /v1/budgets/default after the write"
    pass "set the default budget to 5 USD a day"
    ;;
  *) fail "GET /v1/budgets/default as admin returned $(status "$r")" ;;
esac
expect 403 "$(call PUT "$EM/v1/budgets/default" "$alice_token" '{"limit_usd":"1000.000000000","period":"day"}')" \
  "PUT /v1/budgets/default as alice"
pass "alice cannot change the budget"

# --- 4. Spend ------------------------------------------------------------------------------
step "4. alice sends an AI Gateway request and her spend rises"
# spent: alice's spend today in USD. Fails unless the summary answers 200 with the field, so a
# failed read cannot pass for zero spend.
spent() {
  local r
  r="$(call GET "$EM/v1/me/budgets/summary" "$alice_token")"
  [ "$(status "$r")" = 200 ] || fail "GET /v1/me/budgets/summary as alice returned $(status "$r"): $(body "$r")"
  body "$r" | jq -re '.day.used_usd' || fail "alice's budget summary has no day.used_usd: $(body "$r")"
}
before="$(spent)" || exit 1
# A marker unique to this run, so the journal check finds this request's line and no other.
marker="verify-$(openssl rand -hex 8)"
message="$(jq -cn --arg m "$MODEL" --arg t "Say hello. ($marker)" \
  '{model: $m, max_tokens: 16, messages: [{role: "user", content: $t}]}')"
anthropic() { https -X POST "$GATEWAY/anthropic/v1/messages" -H 'anthropic-version: 2023-06-01' \
  -H 'Content-Type: application/json' -w '\n%{http_code}' "$@" -d "$message"; }
expect 401 "$(anthropic)" "the AI Gateway without a token"
r=""
for _ in $(seq 1 24); do
  r="$(anthropic -H "Authorization: Bearer $alice_token" -H 'x-app: verify.sh')"
  [ "$(status "$r")" = 200 ] && break
  sleep 5
done
expect 200 "$r" "POST /anthropic/v1/messages as alice"
[ "$(body "$r" | jq -r '.content[0].text // empty')" != "" ] || fail "the AI Gateway's reply has no text: $(body "$r")"
pass "the gateway answered $MODEL"
after="$before"
for _ in $(seq 1 30); do
  after="$(spent)" || exit 1
  awk -v a="$after" -v b="$before" 'BEGIN { exit !(a > b) }' && break
  sleep 2
done
awk -v a="$after" -v b="$before" 'BEGIN { exit !(a > b) }' ||
  fail "alice's spend today stayed at $before USD after the request"
pass "alice's spend today rose from $before to $after USD"

# journal_lines: the gateway's journal lines that contain $1, or nothing while it has not
# written one yet. It never fails, so the caller's retry loop runs under errexit.
journal_lines() {
  kubectl -n "$NAMESPACE" logs -l "app.kubernetes.io/name=ai-gateway-v2,app.kubernetes.io/instance=$RELEASE" \
    --tail=-1 2>/dev/null | grep -F "$1" | jq -c 'select(.logger == "journal")' 2>/dev/null || true
}
line=""
for _ in $(seq 1 15); do
  line="$(journal_lines "$marker" | head -n 1)"
  [ -n "$line" ] && break
  sleep 2
done
[ -n "$line" ] || fail "the AI Gateway wrote no journal line for alice's request"
printf '%s' "$line" | jq -e --arg m "$MODEL" \
  '.record.admission == "admitted" and .record.target.model == $m and (.record.interaction_id | length > 0)' \
  >/dev/null || fail "the journal line for alice's request is missing its admission, model or interaction_id: $line"
printf '%s' "$line" | jq -e \
  '.record.subject.claims == {preferred_username: "alice", email: "alice@example.com"}' \
  >/dev/null || fail "the journal line does not name alice by her username and email: $line"
printf '%s' "$line" | jq -e '.record.request_headers["x-app"] == "verify.sh"' \
  >/dev/null || fail "the journal line does not record the request's x-app header: $line"
interaction="$(printf '%s' "$line" | jq -r '.record.interaction_id')"
pass "the gateway journaled alice's request ($interaction)"
# The response line carries none of the request, so it is found by the request's interaction_id.
response=""
for _ in $(seq 1 15); do
  response="$(journal_lines "$interaction" | jq -c 'select(.record.record_kind == "response")' | head -n 1)"
  [ -n "$response" ] && break
  sleep 2
done
[ -n "$response" ] || fail "the AI Gateway wrote no response line for alice's request ($interaction)"
printf '%s' "$response" | jq -e '.record.response.outcome == "delivered" and .record.response.status == 200' \
  >/dev/null || fail "the response line for alice's request is not a delivered 200: $response"
pass "the gateway journaled the reply alice got"

# --- 5. Connector --------------------------------------------------------------------------
step "5. admin adds a connector and alice sees it"
gw="$EM/v1/gateways/$CONNECTOR_GATEWAY_ID/connectors"
endpoint="$(kubectl -n "$NAMESPACE" get mcpserver fetch -o jsonpath='{.status.url}')"
[ -n "$endpoint" ] || fail "the sample MCP server has no URL yet (kubectl -n $NAMESPACE get mcpserver fetch)"
r="$(call GET "$gw" "$admin_token")"
expect 200 "$r" "GET the gateway's connectors as admin"
for id in $(body "$r" | jq -r --arg n "$CONNECTOR" '.items[] | select(.name == $n) | .id'); do
  expect 204 "$(call DELETE "$gw/$id" "$admin_token")" "DELETE the previous $CONNECTOR"
done
connector="$(jq -cn --arg n "$CONNECTOR" --arg e "$endpoint" '{
  name: $n, description: "The sample fetch MCP server, added by verify.sh.",
  endpoint: $e, transport: "streamable-http", draft: false, allow_private_ips: true,
  auth: {type: "none"}}')"
r="$(call POST "$gw" "$admin_token" "$connector")"
expect 201 "$r" "POST a connector as admin"
connector_id="$(body "$r" | jq -r '.id')"
everyone="$(https -H "Authorization: Bearer $SCIM_TOKEN" \
  "$EM/scim/keycloak/v2/Groups?filter=$(jq -rn '"displayName eq \"everyone\""|@uri')" | jq -r '.Resources[0].id // empty')"
[ -n "$everyone" ] || fail "the directory has no everyone group; did sync-users.sh run?"
# The policy write is optimistic: it carries the ETag of the policy it replaces.
etag="$(https -o /dev/null -D - -H "Authorization: Bearer $admin_token" "$EM/v1/connectors/$connector_id/policy" |
  awk 'tolower($1) == "etag:" { sub(/\r$/, ""); print $2 }')"
[ -n "$etag" ] || fail "GET /v1/connectors/$connector_id/policy returned no ETag"
r="$(https -X PUT "$EM/v1/connectors/$connector_id/policy/groups" -w '\n%{http_code}' \
  -H "Authorization: Bearer $admin_token" -H 'Content-Type: application/json' -H "If-Match: $etag" \
  -d "{\"group_ids\":[\"$everyone\"]}" || printf '\n000')"
case "$(status "$r")" in 200 | 204) ;; *) fail "granting $CONNECTOR to everyone returned $(status "$r"): $(body "$r")" ;; esac
# A new connector reaches a user's list once the directory has verified it and applied the
# grant, which can take a few seconds.
for _ in $(seq 1 24); do
  r="$(call GET "$EM/v1/me/gateways/$CONNECTOR_GATEWAY_ID/connectors" "$alice_token")"
  expect 200 "$r" "GET /v1/me/gateways/$CONNECTOR_GATEWAY_ID/connectors as alice"
  body "$r" | jq -e --arg n "$CONNECTOR" 'any(.items[]; .name == $n)' >/dev/null && break
  sleep 5
done
body "$r" | jq -e --arg n "$CONNECTOR" 'any(.items[]; .name == $n)' >/dev/null ||
  fail "alice does not see $CONNECTOR among her connectors after two minutes: $(body "$r")"
pass "alice sees $CONNECTOR"
# The Connector Gateway serves a user only the connectors they turned on.
expect 201 "$(call POST "$EM/v1/me/connections" "$alice_token" "$(jq -cn --arg c "$connector_id" --arg g "$CONNECTOR_GATEWAY_ID" \
  '{connector_id: $c, gateway_id: $g, enabled: true, tools_enabled_by_default: true}')")" \
  "POST /v1/me/connections for $CONNECTOR as alice"
pass "alice turned $CONNECTOR on"

# --- MCP helpers, used by step 6 and by step 9 ---------------------------------------------
MCP="$CONNECTORS/gw/mcp"
uri() { jq -rn --arg v "$1" '$v|@uri'; }

# mcp_login <username>: signs the user in to the Connector Gateway as an MCP client does and
# prints the gateway's access token. The client registers itself, then runs the authorization
# code flow with PKCE. The gateway's authorization server asks the user to consent, then sends
# them to Keycloak to sign in. Nothing listens on the redirect URI: the flow stops at the
# redirect that carries the code.
mcp_login() {
  local user=$1 redirect_uri=http://127.0.0.1:8976/callback client_id verifier challenge state jar consent handle login_page next code
  client_id="$(jq -cn --arg r "$redirect_uri" '{client_name: "verify.sh", redirect_uris: [$r],
    grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], token_endpoint_auth_method: "none"}' |
    https -f -X POST "$CONNECTORS/oauth/register" -H 'Content-Type: application/json' -d @- | jq -re '.client_id')" ||
    fail "the Connector Gateway did not register an OAuth client"
  verifier="$(openssl rand -hex 32)"
  challenge="$(printf %s "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
  state="$(openssl rand -hex 16)"
  # A new jar for every sign-in: a jar from an earlier one holds Keycloak's SSO cookies, and
  # Keycloak would then skip the login form this flow reads.
  jar="$(mktemp "$WORK/mcp-cookies-$user.XXXXXX")"
  consent="$(https -c "$jar" -b "$jar" -L "$CONNECTORS/oauth/authorize?response_type=code&client_id=$client_id&redirect_uri=$(uri "$redirect_uri")&scope=$(uri 'openid offline_access')&state=$state&code_challenge=$challenge&code_challenge_method=S256&resource=$(uri "$MCP")")" ||
    fail "the Connector Gateway's authorization endpoint failed"
  handle="$(grep -o 'name="handle" value="[^"]*"' <<<"$consent" | sed 's/.*value="//; s/"$//')"
  [ -n "$handle" ] || fail "the Connector Gateway showed no consent form"
  login_page="$(https -c "$jar" -b "$jar" -L -H "Origin: $CONNECTORS" \
    --data-urlencode "handle=$handle" --data-urlencode decision=approve "$CONNECTORS/oauth/consent")" ||
    fail "the Connector Gateway refused $user's consent"
  next="$(keycloak_login "$jar" "$login_page" "$user")"
  # Keycloak redirects to the gateway's callback, which redirects to the client with the code.
  for _ in 1 2 3; do
    case "$next" in "$redirect_uri"*) break ;; "$CONNECTORS"/*) ;; *) fail "unexpected redirect during $user's MCP sign-in: '$next'" ;; esac
    next="$(https -c "$jar" -b "$jar" -o /dev/null -w '%{redirect_url}' "$next")"
  done
  case "$next" in "$redirect_uri"*) ;; *) fail "$user's MCP sign-in did not reach the client's redirect URI (got '$next')" ;; esac
  [ "$(sed -n 's/.*[?&]state=\([^&]*\).*/\1/p' <<<"$next")" = "$state" ] || fail "$user's MCP sign-in returned a different state"
  code="$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$next")"
  https -f -X POST "$CONNECTORS/oauth/token" --data-urlencode grant_type=authorization_code \
    --data-urlencode "code=$code" --data-urlencode "redirect_uri=$redirect_uri" --data-urlencode "client_id=$client_id" \
    --data-urlencode "code_verifier=$verifier" --data-urlencode "resource=$MCP" | jq -re '.access_token' ||
    fail "the Connector Gateway did not exchange $user's code for a token"
}

# mcp <token> <session-id|-> <json-rpc>: posts one JSON-RPC message to the gateway. It prints
# the response headers, a blank line, the body and a line with the status code.
mcp() {
  local args=(-D - -X POST "$MCP" -w '\n%{http_code}' -H "Authorization: Bearer $1"
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d "$3")
  [ "$2" = - ] || args+=(-H "Mcp-Session-Id: $2")
  https "${args[@]}" || printf '\n000'
}
# rpc_result: the JSON-RPC message in a response body, plain JSON or a server-sent event.
rpc_result() { sed -n 's/^data: //; /^{/p'; }

# mcp_session <token>: opens an MCP session and prints its id.
mcp_session() {
  local r session
  r="$(mcp "$1" - "$(jq -cn '{jsonrpc: "2.0", id: 1, method: "initialize", params: {protocolVersion: "2025-06-18",
    capabilities: {}, clientInfo: {name: "verify.sh", version: "1"}}}')")"
  expect 200 "$r" "MCP initialize"
  session="$(awk 'tolower($1) == "mcp-session-id:" { sub(/\r$/, ""); print $2 }' <<<"$r")"
  [ -n "$session" ] || fail "MCP initialize returned no Mcp-Session-Id"
  expect 202 "$(mcp "$1" "$session" '{"jsonrpc":"2.0","method":"notifications/initialized"}')" "the MCP initialized notification"
  echo "$session"
}

# mcp_tools <token> <session-id>: the names of the tools the session lists, as a JSON array.
mcp_tools() {
  local r
  r="$(mcp "$1" "$2" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')"
  expect 200 "$r" "MCP tools/list"
  body "$r" | rpc_result | jq -c '[.result.tools[].name]'
}

# connector_tool <connector> <tools-json>: the connector's fetch tool when listed.
connector_tool() {
  jq -r --arg n "$1" 'map(select(startswith($n + "_") and endswith("_fetch")))[0] // empty' <<<"$2"
}

# --- 6. Connector Gateway ------------------------------------------------------------------
step "6. alice signs in to the Connector Gateway as an MCP client and lists the tools"
expect 401 "$(call POST "$MCP" - '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')" "the Connector Gateway without a token"
mcp_token="$(mcp_login alice)" || fail "alice's MCP sign-in failed"
pass "alice signed in to the Connector Gateway"
session="$(mcp_session "$mcp_token")" || fail "alice's MCP session did not open"
# The gateway learns of a new connection asynchronously, so the tool can take a moment to appear.
tools=""
for _ in $(seq 1 30); do
  tools="$(mcp_tools "$mcp_token" "$session")" || fail "alice's tools/list failed"
  [ -z "$(connector_tool "$CONNECTOR" "$tools")" ] || break
  sleep 2
done
[ -n "$(connector_tool "$CONNECTOR" "$tools")" ] ||
  fail "alice's tools/list has no fetch tool from $CONNECTOR: $tools"
pass "alice's MCP session lists $(jq -r --arg n "$CONNECTOR" 'map(select(startswith($n + "_"))) | join(", ")' <<<"$tools")"
jq -e 'index("execute_tool_script")' <<<"$tools" >/dev/null ||
  fail "alice's tools/list has no execute_tool_script, though the values turn code mode on: $tools"
pass "alice's MCP session lists the code mode tool"

# --- 7. Configuration for support bundles --------------------------------------------------
# A support bundle reads the install's configuration from the platform summary ConfigMap and
# a connector's from the Connector Gateway's log, so both must hold the current values.
step "7. the platform summary and the Connector Gateway's log describe the install"
summary="$(kubectl -n "$NAMESPACE" get configmap "$RELEASE-platform-summary" -o jsonpath='{.data.summary\.yaml}' 2>/dev/null || true)"
[ -n "$summary" ] || fail "there is no $RELEASE-platform-summary ConfigMap with a summary.yaml"
# summary_value <section> <key>: the value of a key one level under a top-level section.
summary_value() { awk -v s="$1:" -v k="$2:" '/^[^ ]/ { sec = $1 } sec == s && $1 == k { print $2 }' <<<"$summary"; }
chart="$(helm -n "$NAMESPACE" list -o json | jq -r --arg r "$RELEASE" '.[] | select(.name == $r) | .chart')"
[ "$(summary_value chart version)" = "${chart#stacklok-enterprise-platform-}" ] ||
  fail "the platform summary names chart version '$(summary_value chart version)', but the release runs $chart"
[ "$(summary_value components connectorGateway)" = true ] ||
  fail "the platform summary does not show the Connector Gateway on: $summary"
# AI Gateway is the component an install most often leaves off, so its switch must match
# whether it runs.
aigw_runs=false
[ -z "$(kubectl -n "$NAMESPACE" get deployment -l "app.kubernetes.io/name=ai-gateway-v2,app.kubernetes.io/instance=$RELEASE" -o name)" ] || aigw_runs=true
[ "$(summary_value components aiGateway)" = "$aigw_runs" ] ||
  fail "the platform summary shows aiGateway: $(summary_value components aiGateway), but an AI Gateway Deployment running is $aigw_runs"
[ "$(summary_value hosts primaryIdp)" = "$HOST_AUTH" ] ||
  fail "the platform summary names the primary IdP host '$(summary_value hosts primaryIdp)', want $HOST_AUTH"
pass "the platform summary names chart ${chart#stacklok-enterprise-platform-}, aiGateway: $aigw_runs and the primary IdP host"

# gateway_line <msg> <connector-id>: the newest line with that message for that connector in
# the Connector Gateway's logs, or nothing while no replica has written one. It never fails,
# so the caller's retry loop runs under errexit.
gateway_line() {
  kubectl -n "$NAMESPACE" logs -l "app.kubernetes.io/name=connector-gateway,app.kubernetes.io/instance=$RELEASE" \
    --tail=-1 2>/dev/null | grep -F "\"msg\":\"$1\"" | grep -F "\"connector_id\":\"$2\"" | tail -n 1 || true
}
# wait_gateway_line <msg> <connector-id>: as gateway_line, waiting up to two minutes. The
# gateway reads Directory every 30 seconds and writes a line when a connector changes.
wait_gateway_line() {
  local line=""
  for _ in $(seq 1 60); do
    line="$(gateway_line "$1" "$2")"
    [ -n "$line" ] && break
    sleep 2
  done
  printf '%s' "$line"
}
line="$(wait_gateway_line connector.config "$connector_id")"
[ -n "$line" ] || fail "the Connector Gateway logged no connector.config line for $CONNECTOR ($connector_id)"
jq -e --arg e "$endpoint" '.served == true and .endpoint == $e' <<<"$line" >/dev/null ||
  fail "the connector.config line for $CONNECTOR does not show it served at $endpoint: $line"
pass "the Connector Gateway logged $CONNECTOR's configuration"

# The gateway fetches OAuth metadata only for a connector whose auth names an identity
# provider. The primary IdP is the one provider the gateway trusts this install's CA for, so
# this connector names it. A gateway holds one connector per endpoint, so this one reaches the
# sample server through a second spelling of the same Service.
oauth_endpoint="${endpoint/.$NAMESPACE.svc.cluster.local/.$NAMESPACE.svc}"
[ "$oauth_endpoint" != "$endpoint" ] ||
  fail "cannot derive a second spelling of the sample MCP server's URL $endpoint"
r="$(call GET "$EM/v1/connector-identity-providers" "$admin_token")"
expect 200 "$r" "GET the identity providers as admin"
primary="$(body "$r" | jq -r '.items[] | select(.source == "primary_idp") | .id')"
[ -n "$primary" ] || fail "the identity providers list no primary IdP: $(body "$r" | head -c 400)"
r="$(call GET "$gw" "$admin_token")"
expect 200 "$r" "GET the gateway's connectors as admin"
for id in $(body "$r" | jq -r --arg a "$OAUTH_CONNECTOR" --arg b "$UNREACHABLE_CONNECTOR" \
  '.items[] | select(.name == $a or .name == $b) | .id'); do
  expect 204 "$(call DELETE "$gw/$id" "$admin_token")" "DELETE a connector a previous run left"
done
r="$(call POST "$gw" "$admin_token" "$(jq -cn --arg n "$OAUTH_CONNECTOR" --arg e "$oauth_endpoint" --arg p "$primary" '{
  name: $n, description: "The sample fetch MCP server behind the primary IdP, added and deleted by verify.sh.",
  endpoint: $e, transport: "streamable-http", draft: false, allow_private_ips: true,
  auth: {type: "upstreamInject", upstream_inject: {provider_id: $p}}}')")"
expect 201 "$r" "POST $OAUTH_CONNECTOR as admin"
oauth_connector_id="$(body "$r" | jq -r '.id')"
step7_connector_ids+=("$oauth_connector_id")
[ "$(body "$r" | jq -r '.status')" = available ] ||
  fail "$OAUTH_CONNECTOR was saved as $(body "$r" | jq -r '.status'): $(body "$r" | jq -c '.verification_diagnostic')"
line="$(wait_gateway_line connector.config "$oauth_connector_id")"
[ -n "$line" ] || fail "the Connector Gateway logged no connector.config line for $OAUTH_CONNECTOR"
jq -e --arg p "$primary" '.served == true and .provider_id == $p and .provider_known == true' <<<"$line" >/dev/null ||
  fail "the connector.config line for $OAUTH_CONNECTOR does not show it served with the primary IdP: $line"
line="$(wait_gateway_line connector.oauth_metadata "$oauth_connector_id")"
[ -n "$line" ] || fail "the Connector Gateway logged no connector.oauth_metadata line for $OAUTH_CONNECTOR"
jq -e '.mcp_server_reachable == true and (.fetches | length > 0)' <<<"$line" >/dev/null ||
  fail "the connector.oauth_metadata line for $OAUTH_CONNECTOR does not show the MCP server reachable: $line"
pass "the Connector Gateway logged $OAUTH_CONNECTOR's configuration and OAuth metadata"

# A connector that fails Directory's check, or that Directory refuses, never reaches the
# gateway, so its cause is only in Enterprise Manager's log. The support bundles runbook reads
# these lines, so their fields must stay as it describes.
# em_line <text>...: the newest Enterprise Manager log line that holds every text, or nothing.
em_line() {
  local lines
  lines="$(kubectl -n "$NAMESPACE" logs -l "app.kubernetes.io/name=enterprise-manager,app.kubernetes.io/instance=$RELEASE" \
    --tail=-1 2>/dev/null || true)"
  for t in "$@"; do lines="$(grep -F -- "$t" <<<"$lines" || true)"; done
  tail -n 1 <<<"$lines"
}
# An endpoint under .invalid never resolves (RFC 6761). With allow_private_ips the write
# checks only the scheme, so Directory saves the connector and its reachability check fails.
r="$(call POST "$gw" "$admin_token" "$(jq -cn --arg n "$UNREACHABLE_CONNECTOR" '{
  name: $n, description: "An unreachable MCP server URL, added and deleted by verify.sh.",
  endpoint: "http://verify-unreachable.invalid/mcp", transport: "streamable-http", draft: false,
  allow_private_ips: true, auth: {type: "none"}}')")"
expect 201 "$r" "POST $UNREACHABLE_CONNECTOR as admin"
unreachable_id="$(body "$r" | jq -r '.id')"
step7_connector_ids+=("$unreachable_id")
[ "$(body "$r" | jq -r '.status')" = failure ] ||
  fail "$UNREACHABLE_CONNECTOR, whose URL does not resolve, was saved as $(body "$r" | jq -r '.status')"
line="$(em_line '"msg":"connector write persisted as failure' "\"connector_id\":\"$unreachable_id\"")"
jq -e '.check == "endpoint_reachability" and .error_code == "nxdomain" and .setting == "endpoint"' <<<"$line" >/dev/null 2>&1 ||
  fail "Enterprise Manager logged no failed-check line naming the unresolvable endpoint of $UNREACHABLE_CONNECTOR: $line"
pass "Enterprise Manager logged why $UNREACHABLE_CONNECTOR failed its check"
# A connector that names a provider Directory does not hold is refused. A fresh name per run
# finds this run's audit line, and a refused write leaves nothing behind.
refused="verify-unknown-provider-$(openssl rand -hex 4)"
missing="$(openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/')"
r="$(call POST "$gw" "$admin_token" "$(jq -cn --arg n "$refused" --arg e "$oauth_endpoint" --arg p "$missing" '{
  name: $n, endpoint: $e, transport: "streamable-http", draft: false, allow_private_ips: true,
  auth: {type: "upstreamInject", upstream_inject: {provider_id: $p}}}')")"
expect 400 "$r" "POST a connector that names a provider Directory does not hold"
line="$(em_line '"logger":"audit"' '"type":"directory.connector.create"' "\"name\":\"$refused\"")"
jq -e '.outcome == "failure" and .metadata.extra.reason == "reference_missing"' <<<"$line" >/dev/null 2>&1 ||
  fail "Enterprise Manager logged no refused-write audit event with reason reference_missing for $refused: $line"
pass "Enterprise Manager's audit log records the refused write and its reason"
for id in "${step7_connector_ids[@]}"; do
  expect 204 "$(call DELETE "$gw/$id" "$admin_token")" "DELETE the connector $id that step 7 added"
done
step7_connector_ids=()

# --- 8. Scheduled support bundle upload ----------------------------------------------------
UPLOAD_CRONJOB="$RELEASE-support-bundle-upload"
upload_on="$(helm -n "$NAMESPACE" get values "$RELEASE" -o json | jq -r '.supportBundle.scheduledUpload.enabled // false')"
if ! kubectl -n "$NAMESPACE" get cronjob "$UPLOAD_CRONJOB" >/dev/null 2>&1; then
  # The chart ignores a value it does not know, so a chart without the upload renders no
  # CronJob even when the values turn it on.
  [ "$upload_on" != true ] ||
    fail "the values turn the scheduled support bundle upload on, but there is no $UPLOAD_CRONJOB CronJob; install a chart version that has the upload"
  step "8. skipped: the scheduled support bundle upload is off"
else
  step "8. one run of the scheduled support bundle upload collects the routes and sends a bundle"
  job="verify-support-bundle-$(date +%s)"
  kubectl -n "$NAMESPACE" create job --from="cronjob/$UPLOAD_CRONJOB" "$job" >/dev/null ||
    fail "could not start a run of $UPLOAD_CRONJOB"
  # The Job has no retries, so it ends either succeeded or failed. It may run for up to an
  # hour, the Job's own deadline.
  outcome=""
  for _ in $(seq 1 720); do
    outcome="$(kubectl -n "$NAMESPACE" get job "$job" -o jsonpath='{.status.succeeded}/{.status.failed}')"
    case "$outcome" in 1/*) break ;; */1) break ;; esac
    sleep 5
  done
  run_log="$(kubectl -n "$NAMESPACE" logs "job/$job" 2>&1 || true)"
  case "$outcome" in
    1/*) ;;
    */1) fail "the upload run $job failed: $(tail -n 5 <<<"$run_log")" ;;
    *) fail "the upload run $job did not finish within an hour" ;;
  esac
  # A run that finds the license expired also succeeds, but sends nothing.
  sent="$(grep 'upload: sent' <<<"$run_log" || true)"
  [ -n "$sent" ] || fail "the upload run $job sent no bundle: $(tail -n 5 <<<"$run_log")"
  # The bundle holds the HTTPRoutes the run listed, which shows how each hostname reaches
  # the platform. This install routes every hostname through one, so the run must list them all.
  routes="$(kubectl -n "$NAMESPACE" get httproutes -o name | wc -l | tr -d ' ')"
  [ "$routes" -gt 0 ] || fail "there are no HTTPRoutes in $NAMESPACE to collect"
  grep -qF "routes: $routes httproutes in namespace $NAMESPACE" <<<"$run_log" ||
    fail "the upload run $job did not collect the $routes HTTPRoutes in $NAMESPACE: $(grep 'routes:' <<<"$run_log" || true)"
  kubectl -n "$NAMESPACE" delete job "$job" >/dev/null
  pass "${sent#*upload: }, with the $routes HTTPRoutes in $NAMESPACE"
fi

# --- 9. Terraform ---------------------------------------------------------------------------
# Runs only when apply-terraform.sh applied terraform/, which is when it left its state here.
if [ ! -f "$TF_STATE_FILE" ]; then
  step "9. skipped: terraform/ was not applied (set TERRAFORM=1 for up.sh, or run apply-terraform.sh)"
else
  TF_CONNECTOR=tf-fetch
  GRANTED_USER=alice
  UNGRANTED_USER=bob
  step "9. the connector terraform/ declares is registered, and only its group can use it"
  command -v terraform >/dev/null || fail "terraform is required on PATH to check the applied config"
  [ "$(tf output -raw connector_status)" = available ] ||
    fail "Terraform reports the connector as '$(tf output -raw connector_status)', want available"
  tf_connector_id="$(tf output -raw connector_id)"
  pipeline="$(pipeline_token)" || fail "Keycloak issued no token for terraform-pipeline"
  r="$(call GET "$gw" "$pipeline")"
  expect 200 "$r" "GET the gateway's connectors as the pipeline"
  body "$r" | jq -e --arg id "$tf_connector_id" --arg n "$TF_CONNECTOR" 'any(.items[]; .id == $id and .name == $n)' >/dev/null ||
    fail "the gateway does not list connector $tf_connector_id as $TF_CONNECTOR: $(body "$r" | head -c 400)"
  pass "$TF_CONNECTOR is registered on gateway $CONNECTOR_GATEWAY_ID and available"
  rc=0
  tf plan -input=false -detailed-exitcode >"$WORK/plan.txt" 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "terraform plan exited $rc, want 0 (no changes): $(tail -n 20 "$WORK/plan.txt")"
  pass "a second plan changes nothing"

  # lists_tf_connector <user-token>: the user's connector list names the Terraform connector.
  lists_tf_connector() {
    local r names
    r="$(call GET "$EM/v1/me/gateways/$CONNECTOR_GATEWAY_ID/connectors" "$1")"
    expect 200 "$r" "GET /v1/me/gateways/$CONNECTOR_GATEWAY_ID/connectors"
    # Parse first, so a body of an unexpected shape fails the run instead of reading as "absent".
    names="$(body "$r" | jq -ce '[.items[].name]')" || fail "the connector list has an unexpected shape: $(body "$r" | head -c 400)"
    jq -e --arg n "$TF_CONNECTOR" 'any(.[]; . == $n)' <<<"$names" >/dev/null
  }
  turn_on() { # turn_on <user-token>: asks to turn the Terraform connector on
    call POST "$EM/v1/me/connections" "$1" "$(jq -cn --arg c "$tf_connector_id" --arg g "$CONNECTOR_GATEWAY_ID" \
      '{connector_id: $c, gateway_id: $g, enabled: true, tools_enabled_by_default: true}')"
  }

  granted_token="$(password_token "$GRANTED_USER" "$USER_PASSWORD")" || fail "Keycloak issued no token for $GRANTED_USER"
  for _ in $(seq 1 24); do
    lists_tf_connector "$granted_token" && break
    sleep 5
  done
  lists_tf_connector "$granted_token" || fail "$GRANTED_USER does not see $TF_CONNECTOR among their connectors after two minutes"
  # The connector outlives a run, so on a re-run alice already has a connection to it (409).
  r="$(turn_on "$granted_token")"
  case "$(status "$r")" in 201 | 409) ;; *) fail "POST /v1/me/connections for $TF_CONNECTOR as $GRANTED_USER returned $(status "$r"), want 201 or 409: $(body "$r" | head -c 400)" ;; esac
  granted_mcp="$(mcp_login "$GRANTED_USER")" || fail "$GRANTED_USER's MCP sign-in failed"
  session="$(mcp_session "$granted_mcp")" || fail "$GRANTED_USER's MCP session did not open"
  tool=""
  for _ in $(seq 1 30); do
    granted_tools="$(mcp_tools "$granted_mcp" "$session")" || fail "$GRANTED_USER's tools/list failed"
    tool="$(connector_tool "$TF_CONNECTOR" "$granted_tools")"
    [ -z "$tool" ] || break
    sleep 2
  done
  [ -n "$tool" ] || fail "$GRANTED_USER's MCP session lists no tool from $TF_CONNECTOR: $granted_tools"
  r="$(mcp "$granted_mcp" "$session" "$(jq -cn --arg t "$tool" '{jsonrpc: "2.0", id: 3, method: "tools/call",
    params: {name: $t, arguments: {url: "https://example.com"}}}')")"
  expect 200 "$r" "MCP tools/call $tool as $GRANTED_USER"
  # A failed tool run is a normal result with isError set, not a JSON-RPC error.
  body "$r" | rpc_result | jq -e 'has("result") and (has("error") | not) and ((.result.isError // false) | not)' >/dev/null ||
    fail "calling $tool as $GRANTED_USER failed: $(body "$r" | head -c 400)"
  pass "$GRANTED_USER, in the granted group, called $tool"

  # The grant has reached the gateway for $GRANTED_USER, so an absence below is not a delay.
  ungranted_token="$(password_token "$UNGRANTED_USER" "$USER_PASSWORD")" || fail "Keycloak issued no token for $UNGRANTED_USER"
  ! lists_tf_connector "$ungranted_token" || fail "$UNGRANTED_USER sees $TF_CONNECTOR, which is granted only to terraform/'s group"
  r="$(turn_on "$ungranted_token")"
  case "$(status "$r")" in 403) ;; *) fail "turning $TF_CONNECTOR on as $UNGRANTED_USER returned $(status "$r"), want 403: $(body "$r" | head -c 400)" ;; esac
  ungranted_mcp="$(mcp_login "$UNGRANTED_USER")" || fail "$UNGRANTED_USER's MCP sign-in failed"
  session="$(mcp_session "$ungranted_mcp")" || fail "$UNGRANTED_USER's MCP session did not open"
  # The list is assigned on its own so a failed call stops the run instead of reading as an
  # empty list.
  ungranted_tools="$(mcp_tools "$ungranted_mcp" "$session")" || fail "listing $UNGRANTED_USER's MCP tools failed"
  jq -e 'type == "array"' <<<"$ungranted_tools" >/dev/null ||
    fail "$UNGRANTED_USER's tools/list returned no tool array: $ungranted_tools"
  [ -z "$(connector_tool "$TF_CONNECTOR" "$ungranted_tools")" ] ||
    fail "$UNGRANTED_USER's MCP session lists a tool from $TF_CONNECTOR"
  pass "$UNGRANTED_USER, in no granted group, does not see $TF_CONNECTOR and cannot turn it on, so his MCP session has no tool from it"
fi

log "all checks passed"
