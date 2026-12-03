# Crossplane compositions for Enterprise Agentgateway

Common Enterprise Agentgateway tasks need three to five Kubernetes resources
that must agree on names, namespaces, and target references. This repo wraps
four of those tasks in Crossplane v2 composite resources. A team writes one
short resource; Crossplane creates and reconciles the rest.

| API (`agw.platform.example.com/v1alpha1`) | Task | Composed resources |
|---|---|---|
| `SecuredAgent` | Expose an agent behind JWT authentication | `HTTPRoute`, `EnterpriseAgentgatewayPolicy` |
| `RateLimitedMCPServer` | Expose an MCP server with a rate limit keyed on a subject taken from a custom header | `EnterpriseAgentgatewayBackend`, `HTTPRoute`, `RateLimitConfig`, `EnterpriseAgentgatewayPolicy` |
| `GovernedLLMRoute` | Expose an LLM provider behind JWT, with claim-based access and a per-user token budget | `HTTPRoute`, `AgentgatewayModel` (one per model), `RateLimitConfig`, `EnterpriseAgentgatewayPolicy` |
| `ProtectedMCPServer` | Expose an MCP server behind OIDC with per-tool authorization | `EnterpriseAgentgatewayBackend`, `HTTPRoute`, `EnterpriseAgentgatewayPolicy` |

Each composition reproduces YAML from the
[Enterprise Agentgateway workshop](https://github.com/solo-io/fe-enterprise-agentgateway-workshop)
labs. The source lab is named in a comment at the top of each `composition.yaml`.

## Layout

```
apis/<name>/definition.yaml    CompositeResourceDefinition (the API teams use)
apis/<name>/composition.yaml   Composition (what Crossplane creates)
crossplane/functions.yaml      function-go-templating package
crossplane/rbac.yaml           lets Crossplane manage the agentgateway kinds
examples/*.yaml                one example per API, plus a remote-MCP variant
examples/prereqs/              team namespace, a stand-in agent, an MCP server
test/validate.sh               offline render + schema validation
```

## Prerequisites

- Enterprise Agentgateway installed, with the `agentgateway-proxy` Gateway from
  workshop lab 001. Its listener sets `allowedRoutes.namespaces.from: All`, so
  routes in team namespaces can attach. If your Gateway restricts namespaces,
  allow the team namespaces or create the resources in `agentgateway-system`.
- For the rate-limit compositions: the enterprise rate-limit service that
  ships with Enterprise Agentgateway.
- Crossplane v2.0 or later (the XRDs use `apiextensions.crossplane.io/v2` and
  namespaced composite resources, so no claims and no provider are needed).

## Install

```bash
# Crossplane, if not installed
helm repo add crossplane-stable https://charts.crossplane.io/stable
helm install crossplane crossplane-stable/crossplane \
  --namespace crossplane-system --create-namespace

# Function and RBAC
kubectl apply -f crossplane/functions.yaml
kubectl apply -f crossplane/rbac.yaml
kubectl wait function.pkg.crossplane.io/function-go-templating --for=condition=Healthy --timeout=180s

# APIs
kubectl apply -f apis/securedagent/ -f apis/ratelimitedmcpserver/ \
              -f apis/governedllmroute/ -f apis/protectedmcpserver/
kubectl wait xrd --all --for=condition=Established --timeout=60s

# Example workloads
kubectl apply -f examples/prereqs/namespace.yaml
kubectl apply -f examples/prereqs/
kubectl rollout status -n team-a deploy/echo-agent deploy/mcp-server-everything
```

`crossplane/rbac.yaml` is a ClusterRole with the label
`rbac.crossplane.io/aggregate-to-crossplane: "true"`. Crossplane v2 composes
plain Kubernetes resources itself, so its service account needs rights on
`httproutes`, `agentgatewaymodels`, `enterpriseagentgatewaybackends`,
`enterpriseagentgatewaypolicies`, and `ratelimitconfigs`.

All commands below assume:

```bash
export GATEWAY_IP=$(kubectl get svc -n agentgateway-system \
  --selector=gateway.networking.k8s.io/gateway-name=agentgateway-proxy \
  -o jsonpath='{.items[*].status.loadBalancer.ingress[0].ip}{.items[*].status.loadBalancer.ingress[0].hostname}')

# Workshop test token, signed by the public test key in the examples.
# Claims: iss=solo.io, org=solo.io, sub=user-id, team=team-id
export TOKEN=eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InNvbG8tcHVibGljLWtleS0wMDEifQ.eyJpc3MiOiJzb2xvLmlvIiwib3JnIjoic29sby5pbyIsInN1YiI6InVzZXItaWQiLCJ0ZWFtIjoidGVhbS1pZCIsImV4cCI6MjA3OTU1NjEwNCwibGxtcyI6eyJvcGVuYWkiOlsiZ3B0LTRvIl19fQ.e49g9XE6yrttR9gQAPpT_qcWVKe-bO6A7yJarMDCMCh8PhYs67br00wT6v0Wt8QXMMN09dd8UUEjTunhXqdkF5oeRMXiyVjpTPY4CJeoF1LfKhgebVkJeX8kLhqBYbMXp3cxr2GAmc3gkNfS2XnL2j-bowtVzwNqVI5D8L0heCpYO96xsci37pFP8jz6r5pRNZ597AT5bnYaeu7dHO0a5VGJqiClSyX9lwgVCXaK03zD1EthwPoq34a7MwtGy2mFS_pD1MTnPK86QfW10LCHxtahzGHSQ4jfiL-zp13s8MyDgTkbtanCk_dxURIyynwX54QJC_o5X7ooDc3dxbd8Cw
```

The test key and token are public workshop material. Use your own identity
provider for anything beyond a demo.

---

## 1. SecuredAgent: expose an agent behind JWT authentication

**Without the composition** you write an `HTTPRoute` to the agent Service and
an `EnterpriseAgentgatewayPolicy` that targets that route with
`jwtAuthentication`, `authorization`, and a `transformation` that copies
claims into headers. The policy must name the route exactly.

**With it:**

```yaml
apiVersion: agw.platform.example.com/v1alpha1
kind: SecuredAgent
metadata:
  name: support-agent
  namespace: team-a
spec:
  path: /agents/support
  stripPath: true            # agent receives / instead of /agents/support
  service:
    name: echo-agent         # same namespace as this resource
    port: 8080
  jwt:
    issuer: solo.io
    jwksInline: '{"keys":[...]}'   # or jwksUrl: https://idp.example.com/jwks
  allow:
    - 'jwt.org == "solo.io" && jwt.team == "team-id"'
  forwardClaims:
    - claim: sub
      header: x-user-id
    - claim: team
      header: x-team
```

Full example: `examples/securedagent.yaml`.

**What Crossplane creates**

- `HTTPRoute/support-agent`: `PathPrefix /agents/support` to
  `echo-agent:8080`, with a `URLRewrite` filter when `stripPath` is true.
- `EnterpriseAgentgatewayPolicy/support-agent-jwt`, targeting only that route:
  - `traffic.jwtAuthentication` with the issuer, optional audiences, and an
    inline or remote JWKS
  - `traffic.authorization` from `allow`. Expressions are OR'd. Leave `allow`
    out to admit every valid token.
  - `traffic.transformation.request.set` with `x-user-id: jwt['sub']` and
    `x-team: jwt['team']`

The policy targets the route, not the Gateway. A Gateway-wide JWT policy
would also strip tokens from MCP routes that do their own authentication.

**Other fields**

| Field | Default | Purpose |
|---|---|---|
| `gateway.name` / `gateway.namespace` | `agentgateway-proxy` / `agentgateway-system` | Gateway to attach to |
| `timeout` | `120s` | Route request timeout. Use `0s` for long streams. |
| `jwt.audiences` | none | Required `aud` values |
| `jwt.mode` | `Strict` | `Strict`, `Optional`, or `Permissive` |
| `jwt.preserveToken` | `false` | Pass the `Authorization` header on to the agent, for on-behalf-of flows |

**Try it**

```bash
kubectl apply -f examples/securedagent.yaml
kubectl get securedagent -n team-a

# No token: 401
curl -i "$GATEWAY_IP:8080/agents/support/"

# Valid token: 200. The echo agent's response shows x-user-id and x-team.
curl -s "$GATEWAY_IP:8080/agents/support/" -H "Authorization: Bearer $TOKEN" | jq .headers
```

---

## 2. RateLimitedMCPServer: MCP server with a header-keyed rate limit

**Without the composition** you write an `EnterpriseAgentgatewayBackend` for
the MCP target, an `HTTPRoute` to it, a `RateLimitConfig` with a CEL action
that reads the header, and an `EnterpriseAgentgatewayPolicy` that attaches the
config to the route with `entRateLimit`. Four names must line up.

**With it:**

```yaml
apiVersion: agw.platform.example.com/v1alpha1
kind: RateLimitedMCPServer
metadata:
  name: everything
  namespace: team-a
spec:
  path: /mcp/everything
  target:
    inCluster:
      serviceLabels:
        app: mcp-server-everything
  subject:
    header: x-client-id      # the subject comes from this header
    fallback: anonymous      # used when the header is missing
    forwardAs: x-agw-subject # optional: send the resolved subject upstream
  limit:
    requestsPerUnit: 30      # per distinct subject
    unit: MINUTE
  toolLimits:                # optional, shared by all callers
    - tool: get-env
      requestsPerUnit: 3
      unit: MINUTE
```

Full examples: `examples/ratelimitedmcpserver.yaml` (in-cluster) and
`examples/remote-mcp.yaml` (remote server over TLS).

**What Crossplane creates**

- `EnterpriseAgentgatewayBackend/everything` with one MCP target. For
  `inCluster`, a label selector on Services in the given namespace (default:
  this resource's namespace). The Service port needs
  `appProtocol: agentgateway.dev/mcp`. For `remote`, a `static` target with
  host, port (default 443), protocol (default `StreamableHTTP`), and TLS
  (default on).
- `HTTPRoute/everything` to that backend, with a `0s` timeout so MCP streams
  stay open.
- `RateLimitConfig/everything`, domain `team-a-everything`:
  - Descriptor `subject` with no fixed value, so each subject value gets its
    own counter. The action is
    `default(request.headers.join()["x-client-id"], "anonymous")`.
  - With `toolLimits`: one `tool_name` descriptor per tool, and an action that
    reads the tool name from `tools/call` request bodies.
- `EnterpriseAgentgatewayPolicy/everything-ratelimit` on the route, with
  `traffic.entRateLimit` and, when `forwardAs` is set, a transformation that
  sets that header to the resolved subject.

The subject limit counts every MCP JSON-RPC request (`initialize`,
`tools/list`, `tools/call`, and so on), not only tool calls. A header is
caller-supplied, so a client can change it to get a new counter. For a limit
a client cannot evade, key on a verified JWT claim as `GovernedLLMRoute` does.

**Try it**

```bash
kubectl apply -f examples/ratelimitedmcpserver.yaml

for i in $(seq 1 35); do
  curl -s -o /dev/null -w "%{http_code} " -X POST "$GATEWAY_IP:8080/mcp/everything" \
    -H "x-client-id: alice" \
    -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'
done; echo
# Expect 200s, then 429 after 30 requests. x-client-id: bob still gets 200.
```

To exercise the `get-env` limit, connect MCP Inspector
(`npx @modelcontextprotocol/inspector`) to `http://$GATEWAY_IP:8080/mcp/everything`
and call `get-env` four times in a minute.

---

## 3. GovernedLLMRoute: LLM behind JWT with a per-user token budget

**Without the composition** you write an `HTTPRoute` whose backend is
`AgentgatewayModel "*"`, one `AgentgatewayModel` per model with `parentRefs`
back to the route, a `RateLimitConfig` of `type: TOKEN` keyed on a JWT claim,
and a policy that combines `jwtAuthentication`, `authorization`, and
`entRateLimit`.

**With it:**

```yaml
apiVersion: agw.platform.example.com/v1alpha1
kind: GovernedLLMRoute
metadata:
  name: openai
  namespace: team-a
spec:
  path: /openai
  provider: OpenAI
  models: [gpt-5.4-nano, gpt-5.4-mini]   # default ["*"]
  credentialsSecretRef:
    name: openai-secret
  jwt:
    issuer: solo.io
    jwksInline: '{"keys":[...]}'
  allow:
    - 'jwt.org == "solo.io"'
  tokenBudget:                            # optional
    tokensPerUnit: 10000
    unit: HOUR
    subjectClaim: sub                     # or team, org, ...
```

Full example: `examples/governedllmroute.yaml`.

**What Crossplane creates**

- `HTTPRoute/openai` with backend `AgentgatewayModel` name `"*"`, which
  selects every model whose `parentRefs` name this route.
- `AgentgatewayModel/openai-0`, `openai-1`, one per entry in `models`, each
  matching one model name, with `provider` and `policies.auth.secretRef`.
- `RateLimitConfig/openai` (only with `tokenBudget`): a `subject` descriptor
  fed by `jwt.sub`, `type: TOKEN`, so the limit counts input tokens.
- `EnterpriseAgentgatewayPolicy/openai` on the route with JWT authentication,
  authorization, and `entRateLimit`.

The budget is keyed on a verified claim, so a caller cannot reset it by
changing a header. The composition does not create the provider Secret; keep
credentials out of Git and create them through your secret workflow.

**Try it**

```bash
kubectl create secret generic openai-secret -n team-a \
  --from-literal="Authorization=Bearer $OPENAI_API_KEY"
kubectl apply -f examples/governedllmroute.yaml

curl -s "$GATEWAY_IP:8080/openai/v1/chat/completions" \
  -H "Authorization: Bearer $TOKEN" -H "content-type: application/json" \
  -d '{"model":"gpt-5.4-nano","messages":[{"role":"user","content":"hello"}]}'
# No token: 401. Token without org=solo.io: 403. Budget spent: 429.
```

This example calls OpenAI and costs money.

---

## 4. ProtectedMCPServer: MCP server behind OIDC with per-tool access

**Without the composition** you write the backend and route, then a policy
that targets the **backend** (not the route) with `backend.mcp.authentication`
and `backend.mcp.authorization`. Only a backend-attached policy can see
`mcp.tool.name`, and you build CEL such as
`(<claim check>) && mcp.tool.name in ["echo"]` by hand.

**With it:**

```yaml
apiVersion: agw.platform.example.com/v1alpha1
kind: ProtectedMCPServer
metadata:
  name: everything-secure
  namespace: team-a
spec:
  path: /mcp/secure
  target:
    inCluster:
      serviceLabels:
        app: mcp-server-everything
  auth:
    issuer: https://idp.example.com/realms/agents
    audiences: [mcp-gateway]
    jwksUrl: https://idp.example.com/realms/agents/protocol/openid-connect/certs
  toolAccess:
    - when: '"engineering" in jwt.groups'
      tools: [echo, get-sum]
    - when: 'jwt.role == "admin"'          # no tools list: all tools
```

Full example: `examples/protectedmcpserver.yaml`. Replace the issuer, audience,
and JWKS URL with your identity provider's values.

**What Crossplane creates**

- `EnterpriseAgentgatewayBackend/everything-secure` and
  `HTTPRoute/everything-secure`, as in `RateLimitedMCPServer`.
- `EnterpriseAgentgatewayPolicy/everything-secure-mcp-auth` targeting the
  backend:
  - `backend.mcp.authentication` with issuer, audiences, `jwks.url`, mode,
    and optional `provider` and `resourceMetadata` for MCP OAuth discovery
  - `backend.mcp.authorization` with one expression per grant:

    ```
    ("engineering" in jwt.groups) && mcp.tool.name in ["echo", "get-sum"]
    jwt.role == "admin"
    ```

Grants are OR'd. Tools a caller may not use are removed from `tools/list`, so
the caller does not see them. With no `toolAccess`, every authenticated caller
sees every tool.

---

## How the compositions work

Each composition is one `function-go-templating` step with an inline
template. The template reads the composite resource and emits the composed
resources. Every resource:

- takes its name from the composite resource (`<name>`, `<name>-jwt`, and so
  on) and lives in the composite resource's namespace
- carries `gotemplating.fn.crossplane.io/ready: "True"`, because these kinds
  do not report a `Ready` condition Crossplane can read

Defaults (gateway name, timeouts, mode) are in the XRD schema and repeated in
the template, so `crossplane render` works without an API server. The XRDs
reject invalid combinations up front, for example both `jwksInline` and
`jwksUrl`, or both `inCluster` and `remote`.

Change the API group by replacing `agw.platform.example.com` in `apis/` and
`examples/`.

## Validate without a cluster

`test/validate.sh` renders every example with `crossplane render` (needs
Docker) and checks the composite resource against its XRD and every composed
resource against the CRD schemas with `crossplane beta validate`.

```bash
AGW_CRDS_DIR=/path/to/enterprise-agentgateway-crds test/validate.sh
```

`AGW_CRDS_DIR` is a directory of Enterprise Agentgateway CRD YAML
(`EnterpriseAgentgatewayPolicy`, `EnterpriseAgentgatewayBackend`,
`AgentgatewayModel`, `RateLimitConfig`). The script downloads the Gateway API
CRDs (`GATEWAY_API_VERSION`, default `v1.4.0`).

Current result: all five examples render, and all 23 resources pass schema
and CEL validation.

## Status and limits

These are samples, not a supported product.

- **Tested:** rendering and schema validation, as above.
- **Not yet tested on a live cluster.** The field combinations come from
  workshop labs, with these differences:
  - The examples create resources in a team namespace (`team-a`). The labs
    use `agentgateway-system`.
  - `RateLimitedMCPServer` puts a per-subject limit and per-tool limits in one
    `RateLimitConfig`. The labs use one or the other.
  - `ProtectedMCPServer` uses `jwks.url`. The MCP auth labs use
    `jwks.backendRef` with `jwksPath`.
- Per-tool limits apply to all callers together, not per subject.
- Header-keyed limits trust the client. Use a JWT claim for enforcement.
- The provider Secret for `GovernedLLMRoute` is created outside Crossplane.

## Clean up

```bash
kubectl delete -f examples/ --ignore-not-found
kubectl delete secret openai-secret -n team-a --ignore-not-found
kubectl delete -f examples/prereqs/
kubectl delete -f apis/securedagent/ -f apis/ratelimitedmcpserver/ \
               -f apis/governedllmroute/ -f apis/protectedmcpserver/
kubectl delete -f crossplane/
```

Deleting a composite resource deletes everything it composed.
