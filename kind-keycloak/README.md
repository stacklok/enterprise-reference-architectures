# kind + Keycloak

SEP on a local [kind](https://kind.sigs.k8s.io/) cluster, signing in through a bundled
Keycloak. A proof of concept needs no production identity provider. The scripts need no
terminal input, so CI can run them as they are.

| Script | What it does |
|---|---|
| `up.sh` | Creates the cluster and installs everything below. Safe to re-run. |
| `verify.sh` | Smoke-tests a running install and exits non-zero on the first failure. |
| `sync-users.sh` | Pushes Keycloak's users and groups into SEP's directory over SCIM. |
| `apply-terraform.sh` | Optional. Applies [`terraform/`](terraform/main.tf) with the Stacklok Terraform provider. |
| `down.sh` | Deletes the cluster and the local state. |

With [Task](https://taskfile.dev) installed, each one is also a task in this directory:
`task up`, `task verify`, and so on.

## What runs

```
browser / curl ──https://*.127-0-0-1.sslip.io──▶ host port 443 ──▶ Traefik Gateway (kind NodePort)
                                                                   │
   ui.  ──▶ Cloud UI          em.  ──▶ Enterprise Manager (directory, budgets)
   auth.──▶ Keycloak          aigw.──▶ AI Gateway ──▶ your LLM provider
   registry. ──▶ Registry Server      connectors. ──▶ Connector Gateway ──▶ MCP servers
```

- **Hostnames.** Public DNS resolves every `*.127-0-0-1.sslip.io` name to `127.0.0.1`, and
  kind maps host port 443 to Traefik. Inside the cluster, CoreDNS rewrites the same names to
  Traefik's Service. A browser, this machine and every pod therefore use one issuer URL,
  `https://auth.127-0-0-1.sslip.io/realms/stacklok`.
- **TLS.** cert-manager issues a wildcard certificate from a CA the install creates. `up.sh`
  writes the CA to `.state/ca.crt`.
  - Accept the browser's warning, or trust the CA.
  - The CA carries a name constraint, so a machine that trusts it trusts it for
    `127-0-0-1.sslip.io` names only.
  - Each `up.sh` on a new cluster makes a new CA. Remove the old one from your trust store
    after `down.sh`.
- **Local state.** `.state/` holds the cluster's admin kubeconfig, so `up.sh` makes it
  readable by you alone.
- **Identity.** Keycloak runs in development mode with the realm in
  [`manifests/realm.json`](manifests/realm.json).
  - Groups: `everyone`, `engineering`, `finance` and `platform-admins`.
  - Users: `admin` (a platform admin), `alice` and `bob`.
  - Every SEP surface trusts the realm, and the directory binds tokens on `sub`.
- **Data.** PostgreSQL for Enterprise Manager and the Registry Server, and Valkey for the
  Connector Gateway. Each is a single replica on a small volume.
- **LLM traffic.** The AI Gateway needs an LLM provider: add yours as in
  [Use a real LLM provider](#use-a-real-llm-provider). The gateway is metered, so requests
  are refused until an admin sets a budget.
- **Connectors.** A sample `fetch` MCP server runs in the cluster, ready to register as a
  connector.

Docker needs about 6 GiB of memory, and host ports 80 and 443 on `127.0.0.1` must be free.

## Bring it up

`up.sh` installs a released chart from `oci.stacklok.com` and pulls the release's images with
your license. It needs only Docker, `curl` and `openssl`:

```sh
export SEP_LICENSE_ID=...            # the license ID; treat it as a secret
export SEP_LICENSE_EMAIL=...         # the email on the license's customer record
./up.sh
```

`CHART_VERSION` picks the release. It defaults to the `VERSION` file in this directory, the
release these values were written for, so the values and the chart agree. Without that file,
set it. `values/sep.yaml` keeps the keys older charts read.

`CHART_CHANNEL` picks the channel: `stable` (the default), `beta` or `unstable`. A version
reaches `stable` only once it is promoted, so install a newer one from `beta` or `unstable`.

The AI Gateway needs an LLM provider before it answers. Add yours in the same `up.sh` run
with `EXTRA_VALUES`, as in [Use a real LLM provider](#use-a-real-llm-provider).

To install a chart you already have instead, name its directory in `CHART`. The license is
then optional: without it nothing pulls from the license-gated image proxy, so every image the
chart runs must already be in the cluster. `LOAD_IMAGES` lists images in your local Docker
to load into the cluster before SEP installs, and an `EXTRA_VALUES` file points the chart at
them:

```sh
CHART=./stacklok-enterprise-platform LOAD_IMAGES="registry.example/sep/ai-gateway:dev ..." \
  EXTRA_VALUES=my-images.yaml ./up.sh
```

`kind`, `kubectl`, `helm` and `jq` are downloaded at pinned versions into
`~/.cache/sep-reference-architectures/bin`. Set `TOOLS_FROM_PATH=1` to use your own copies
instead.

`up.sh` prints the URLs when it finishes. Sign in to `https://ui.127-0-0-1.sslip.io` as
`admin`.

## Secrets

Nothing in this directory is a credential. `up.sh` generates every secret into a Kubernetes
Secret in the `stacklok` namespace the first time it runs, and later runs reuse it. The
exceptions come from the environment:

| Variable | Used for |
|---|---|
| `SEP_LICENSE_ID`, `SEP_LICENSE_EMAIL` | the released chart and its image pulls |
| `SEP_USER_PASSWORD` | the example users' password; generated when unset, and a new value replaces it on the next `up.sh` |

Read the generated passwords with:

```sh
export KUBECONFIG=.state/kubeconfig
kubectl -n stacklok get secret kind-keycloak-keycloak -o jsonpath='{.data.user-password}' | base64 -d
kubectl -n stacklok get secret kind-keycloak-keycloak -o jsonpath='{.data.admin-password}' | base64 -d   # Keycloak's own admin console
```

## Add your team

1. Add people to the `stacklok` realm at `https://auth.127-0-0-1.sslip.io/admin`.
2. Put them in `everyone` so they can see the catalog. Put them in `platform-admins` to make
   them SEP admins.
3. Run `./sync-users.sh`.

SEP's directory accepts a user only after the sync, so a new user can sign in once it has
run. Each sync replaces group membership to match Keycloak. It does not remove a user who was
deleted from Keycloak.

## Automate with a client-credentials token

The realm has a `terraform-pipeline` client for pipelines and scripts that call SEP's admin
API with no one signing in. Its service account is in `platform-admins`, so its tokens carry
the admin group and the platform audience. Request one and pass it to the tool as a bearer
token:

```sh
export KUBECONFIG=.state/kubeconfig
SECRET="$(kubectl -n stacklok get secret kind-keycloak-terraform-pipeline -o jsonpath='{.data.client-secret}' | base64 -d)"
export STACKLOK_TOKEN="$(curl -sS --cacert .state/ca.crt https://auth.127-0-0-1.sslip.io/realms/stacklok/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=terraform-pipeline -d client_secret="$SECRET" | jq -r .access_token)"
```

Tokens last an hour. A cluster created before this client existed keeps its old realm, so
`./down.sh` and `./up.sh` again to get it.

## Manage groups, a connector and its access with Terraform

[`terraform/`](terraform/main.tf) is a configuration for the Stacklok Terraform provider that
declares what an approval committee signs off:

| Resource | In this example |
|---|---|
| `stacklok_group` | `MCP Users`, an admin-authored group |
| `stacklok_group_member` | `alice@example.com`, read from the directory with `stacklok_user` |
| `stacklok_connector` | `tf-fetch`, the sample `fetch` MCP server, with no credential |
| `stacklok_connector_group_access` | `MCP Users` is the whole set that may use `tf-fetch` |

`bob` is in the directory and in no granted group, so step 9 of `verify.sh` uses him as the
refused user. The Terraform step is off by default. Turn it on with the provider binary from
your Stacklok release, unpacked from its archive for this machine's OS and CPU. `terraform`
must be on `PATH`, and step 9's tool call needs outbound internet access:

```sh
TERRAFORM=1 PROVIDER_BINARY=/path/to/terraform-provider-stacklok ./up.sh
```

Or, on a running install:

```sh
PROVIDER_BINARY=/path/to/terraform-provider-stacklok ./apply-terraform.sh
```

Terraform runs the binary in place, with no registry or network install. It authenticates as
the realm's `terraform-pipeline` client (see
[Automate with a client-credentials token](#automate-with-a-client-credentials-token)) and takes a
fresh token before each command, as a pipeline stage would. Its state is
`.state/terraform.tfstate`, which `down.sh` deletes with the cluster.

[`./verify.sh`](#verify) then adds step 9. To adapt `terraform/` to your pipeline:

1. Install the provider from a mirror or your own registry instead of `PROVIDER_BINARY`.
2. Point it at your Enterprise Manager with `STACKLOK_ADDRESS`, and at a private CA with
   `STACKLOK_CA_CERT_FILE`.
3. Give your pipeline's identity the platform admin action, as this install does for the
   `platform-admins` group, and request its token right before each `plan` and `apply` as
   `STACKLOK_TOKEN`.
4. Replace the group, members and connector with the approved ones, and set
   `connector_gateway_id` to the chart's `global.connectorGatewayId`. Drop
   `allow_private_ips`, which the sample server needs because it runs at a cluster-internal
   address.
5. For a connector that needs a credential, use a `bearerToken` or `headerInjection` block with
   a Kubernetes Secret or Vault reference, and list that reference in the chart's
   `directory.kubernetesSecretRefs.allowed` or `directory.vaultSecretRefs.allowed`. This install
   sets neither, because the sample server needs no credential.
6. Keep Terraform's state in your pipeline's own backend.

Out of scope: installing or upgrading the platform, which is Helm's job, and standalone MCP
servers, which are managed through their CRDs. `fetch` here is applied by this directory, and
Terraform only registers a connector to it. The provider manages users as group members only,
and refuses connectors that need each user's own sign-in.

## Use a real LLM provider

`values/sep.yaml` points the gateway at an in-cluster mock provider that this directory does
not ship, so until you add a provider every LLM request fails. Put yours in your own values
file and name it in `EXTRA_VALUES`, a space-separated list of files layered last. Helm
replaces a list whole, so your `providers` list replaces the mock entries:

```sh
KUBECONFIG=.state/kubeconfig kubectl -n stacklok create secret generic anthropic-api-key --from-literal=api-key="$ANTHROPIC_API_KEY"
cat > my-providers.yaml <<'EOF'
ai-gateway-v2:
  providers:
    - kind: anthropic
      baseUrl: https://api.anthropic.com
      models: ["claude-sonnet-4-5"]
      credentialSecretRef: {name: anthropic-api-key, key: api-key}
EOF
EXTRA_VALUES=my-providers.yaml ./up.sh
```

With a real provider, the [conversation journal](#conversation-journal) records your users'
real prompts and the model's replies, unredacted, on the AI Gateway's stdout. This install
runs no PII scanner, so anyone who can read the pod's logs can read them.

## Conversation journal

The AI Gateway writes one JSON line on its stdout for each request, tagged
`"logger":"journal"`. Read the lines with:

```sh
KUBECONFIG=.state/kubeconfig kubectl -n stacklok logs -l app.kubernetes.io/name=ai-gateway-v2 \
  --tail=-1 | jq 'select(.logger == "journal") | .record'
```

The `journal` block in `values/sep.yaml` names the caller by username and email, adds a
line for each refused request and each delivered response, records the `x-app` header, and
bounds each line to fit CloudWatch Logs; its comments say what each value does.

## Scheduled support bundle upload

During a proof of concept, the install can send Stacklok support a
[support bundle](https://troubleshoot.sh/docs/support-bundle/introduction/) every six hours,
so support can read the logs without asking you for them. It is off unless you turn it on:

```sh
EXTRA_VALUES=values/support-bundle-upload.yaml ./up.sh
```

- **What it sends.** Up to the last 24 hours of logs and the Kubernetes resources of the
  `stacklok` namespace, plus cluster metadata such as nodes and CRDs. It reads no Secret, drops
  the AI Gateway's conversation journal lines, and masks credentials, the license ID and the
  part of each email address before the `@`. The masking works line by line, so a secret that
  a component logs across three or more lines, such as pretty-printed JSON, is not masked.
- **Where it goes.** The Replicated SDK uploads each bundle to Replicated, where Stacklok
  support opens it.
- **When it stops.** Each run checks the license first. Once the license expires, runs send
  nothing.
- **What it needs.** The released chart, because the SDK reads the license that chart
  carries, so it does not work with `CHART`. The cluster also needs a route to
  `replicated.app`.

To send a bundle now instead of at the next six-hour mark:

```sh
KUBECONFIG=.state/kubeconfig kubectl -n stacklok create job --from=cronjob/stacklok-support-bundle-upload support-bundle-now
```

To see what a bundle holds before you turn it on, generate one on your machine with the same
recipe and redactor, `kubectl support-bundle --load-cluster-specs`, and open the archive. To
turn the upload off, run `./up.sh` again without the file.

## Verify

`./verify.sh` checks a running install through the public hostnames, using the APIs and,
for the journal, the AI Gateway's logs:

1. `alice`, an ordinary user, signs in to the console through Keycloak, and Enterprise
   Manager accepts her token.
2. The check adds `verify-sync` to Keycloak. The directory-gated AI Gateway refuses that user
   until `sync-users.sh` runs, then accepts them. The check then deletes the user from
   Keycloak and deactivates it in the directory, whose SCIM API cannot delete a user. Every
   run reuses the name, so nothing piles up.
3. `admin` sets the org-wide default budget (5 USD a day) when none is set. `alice` cannot
   change it.
4. `alice` sends one AI Gateway request. The request without a token is refused, her spend
   for the day rises, and the gateway writes the request to its
   [conversation journal](#conversation-journal). The request line names her by her Keycloak
   username and email under `subject.claims` and records the request's `x-app` header, and a
   response line with the same `interaction_id` holds the reply she got.
5. `admin` registers the sample MCP server as the connector `verify-fetch` and grants it to
   `everyone`. `alice` then sees it among her connectors and turns it on. Each run replaces
   `verify-fetch`.
6. `alice` signs in to the Connector Gateway as an MCP client does: the client registers
   itself, she consents and signs in through Keycloak, and the client exchanges the code for a
   token. Her MCP session then lists the `fetch` tool from `verify-fetch`. A request without a
   token is refused.
7. The configuration a support bundle carries is current:
   - The `stacklok-platform-summary` ConfigMap names the installed chart version and the
     primary IdP's host, and shows the AI Gateway on exactly when it runs.
   - The Connector Gateway's log holds a `connector.config` line that shows `verify-fetch`
     served at the sample server's URL.
   - `admin` adds the connector `verify-oauth-metadata`, which signs in through the primary
     IdP. The gateway logs its `connector.config` line and a `connector.oauth_metadata` line
     that shows the MCP server reachable.
   - `admin` adds `verify-unreachable`, whose URL does not resolve. Directory saves it as
     failed, and Enterprise Manager logs the failed check with `error_code: nxdomain`.
   - `admin` adds a connector that names an identity provider that does not exist. Directory
     refuses it, and Enterprise Manager's audit log records the refusal with its reason.
   - The check then deletes the connectors it added.
8. When the [scheduled support bundle upload](#scheduled-support-bundle-upload) is on, the
   check starts one run and confirms that it collected every HTTPRoute in `stacklok` and
   uploaded a bundle. That bundle reaches Stacklok support like a scheduled one. When the
   upload is off, the step is skipped. When the values turn it on but the installed chart
   version has no upload, the step fails.

Step 9 runs only when `terraform/` was applied. It checks that:

- The connector Terraform declares is registered and `available`, and a second `terraform plan`
  finds nothing to change.
- `alice`, a member of the granted group, sees `tf-fetch`, turns it on, signs in to the
  Connector Gateway as an MCP client does, and calls its tool.
- `bob`, in no granted group, does not see `tf-fetch` and cannot turn it on, so his MCP
  session lists no tool from it. The gateway serves a user only the connectors they turned
  on, so that last check follows from the refusal and does not test the group rule again.

Step 4 sends one request through the gateway's Anthropic API, so it needs a provider: it
asks for `VERIFY_MODEL`, `claude-haiku-4-5` unless you set it, which must be a model your
provider serves. A run takes about a minute. Step 8 adds the time one bundle takes
to collect and upload, and step 9 adds a `terraform plan`, two more MCP sign-ins and up to two
minutes while the grant reaches the gateway.

## Tear it down

```sh
./down.sh
```

This deletes the cluster and `.state/`. The downloaded tools are kept for the next `up.sh`.

## Troubleshooting

- **`up.sh` fails creating the cluster.** Another process holds host port 80 or 443. A
  second kind cluster with the same mapping counts too.
- **Keycloak is not reachable at its issuer.** Your DNS resolver may refuse names that
  resolve to `127.0.0.1` (DNS rebinding protection). Allow `sslip.io`, or use a resolver
  that does not filter.
- **Pods stuck in `ImagePullBackOff` on the released chart.** The license ID is wrong, or
  the license does not include the chart version.
- **Pods stuck in `ErrImageNeverPull` or `ImagePullBackOff` with `CHART`.** The chart names
  an image that is not in the cluster. Add it to `LOAD_IMAGES`.
- **Enterprise Manager crash-loops with `no migration found for version N` after switching
  charts.** The database already holds migrations newer than the chart you installed, for
  example an older release over a newer one. SEP does not downgrade its schema, so run
  `./down.sh` first.
- **A changed `SEP_USER_PASSWORD` has no effect.** It takes effect on the next `up.sh`, which
  resets the example users' password in Keycloak.
