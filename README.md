# Crossplane compositions for Enterprise Agentgateway

Common Enterprise Agentgateway tasks need three to five Kubernetes resources
that must agree on names, namespaces, and target references. This repo wraps
six of those tasks in Crossplane v2 composite resources. A team writes one
short resource; Crossplane creates and reconciles the rest.

| API (`agw.platform.example.com/v1alpha1`) | Task | Composed resources |
|---|---|---|
| `SecuredAgent` | Expose an agent behind JWT authentication | `HTTPRoute`, `EnterpriseAgentgatewayPolicy` |
| `RateLimitedMCPServer` | Expose an MCP server with a rate limit keyed on a subject taken from a custom header | `EnterpriseAgentgatewayBackend`, `HTTPRoute`, `RateLimitConfig`, `EnterpriseAgentgatewayPolicy` |
| `GovernedLLMRoute` | Expose an LLM provider behind JWT, with claim-based access and a per-user token budget | `HTTPRoute`, `AgentgatewayModel` (one per model), `RateLimitConfig`, `EnterpriseAgentgatewayPolicy` |
| `ProtectedMCPServer` | Expose an MCP server behind OIDC with per-tool authorization | `EnterpriseAgentgatewayBackend`, `HTTPRoute`, `EnterpriseAgentgatewayPolicy` |
| `AgentWaypoint` (cluster-scoped) | Platform: create an Istio ambient namespace served by an agentgateway waypoint | `Namespace`, `Gateway` |
| `A2AAgent` | Allow only named agent identities (and optionally users) to call an A2A agent through the waypoint | `Service`, `EnterpriseAgentgatewayPolicy` |

The first four APIs configure the ingress Gateway (`agentgateway-proxy`).
The last two configure east-west traffic between agents inside an Istio
ambient mesh, where agentgateway runs as the waypoint.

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
examples/prereqs/a2a/          two A2A agents and a denied caller (sections 5 and 6)
test/validate.sh               offline render + schema validation
```

## Prerequisites

- Enterprise Agentgateway installed, with the `agentgateway-proxy` Gateway from
  workshop lab 001. Its listener sets `allowedRoutes.namespaces.from: All`, so
  routes in team namespaces can attach. If your Gateway restricts namespaces,
  allow the team namespaces or create the resources in `agentgateway-system`.
- For the rate-limit compositions: the enterprise rate-limit service that
  ships with Enterprise Agentgateway.
- For sections 5 and 6: Istio in ambient mode, with Enterprise Agentgateway
  installed so the `enterprise-agentgateway-waypoint` GatewayClass exists.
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
              -f apis/governedllmroute/ -f apis/protectedmcpserver/ \
              -f apis/agentwaypoint/ -f apis/a2aagent/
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

## 5. AgentWaypoint: ambient namespace with an agentgateway waypoint

Sections 5 and 6 need Istio in ambient mode in addition to Enterprise
Agentgateway. They are for traffic between agents inside the cluster, not
traffic coming in through `agentgateway-proxy`.

In ambient mode, ztunnel carries pod-to-pod traffic over mTLS (HBONE). When a
namespace has a waypoint, ztunnel sends traffic for that namespace's Services
through it. With an agentgateway waypoint, an agent's call to another agent
goes through agentgateway, which knows the caller's SPIFFE identity and can
apply L7 policy.

```yaml
apiVersion: agw.platform.example.com/v1alpha1
kind: AgentWaypoint
metadata:
  name: agents            # cluster-scoped: no namespace
spec:
  namespace: agents
  waypointName: waypoint  # default
  manageNamespace: true   # default
```

**What Crossplane creates**

- `Namespace/agents` with `istio.io/dataplane-mode: ambient` and
  `istio.io/use-waypoint: waypoint`.
- `Gateway/waypoint` in `agents`, class `enterprise-agentgateway-waypoint`,
  one `HBONE` listener on 15008. This class turns on Istio integration and
  takes the trust domain from the mesh config, so no
  `EnterpriseAgentgatewayParameters` are needed.

This is a platform-team API. It is cluster-scoped because it creates a
Namespace.

**Warning:** with `manageNamespace: true`, Crossplane owns the Namespace.
Deleting the `AgentWaypoint` deletes the namespace and everything in it.
For a namespace that already exists, set `manageNamespace: false` and apply
the two labels yourself:

```bash
kubectl label namespace agents istio.io/dataplane-mode=ambient istio.io/use-waypoint=waypoint
```

**Try it**

```bash
kubectl apply -f examples/agentwaypoint.yaml
kubectl get gateway -n agents waypoint
kubectl apply -f examples/prereqs/a2a/agents.yaml
kubectl rollout status -n agents deploy/research-agent
```

---

## 6. A2AAgent: identity-based authorization between agents

**Without the composition** you set `appProtocol: agentgateway.dev/a2a` on the
agent's Service port, then write an `EnterpriseAgentgatewayPolicy` that
targets the **Service** (`group: ""`, `kind: Service`) with one
`source.identity.*` CEL expression per allowed caller. Policies for waypoint
traffic attach to Services, not to an `HTTPRoute` on the ingress Gateway.

**With it:**

```yaml
apiVersion: agw.platform.example.com/v1alpha1
kind: A2AAgent
metadata:
  name: research-agent
  namespace: agents
spec:
  selector:
    app: research-agent
  port: 9090
  callers:
    - serviceAccount: planner-agent      # namespace defaults to agents
    - serviceAccount: triage-agent
      namespace: support
  allowAgentCardDiscovery: true          # default
```

Full examples: `examples/a2aagent.yaml`, and `examples/a2aagent-with-user.yaml`
for the user-context variant below.

**What Crossplane creates**

- `Service/research-agent` selecting the agent pods, with
  `appProtocol: agentgateway.dev/a2a` on the port. That setting tells
  agentgateway to parse A2A traffic: JSON-RPC methods such as
  `message/send`, and agent-card requests. The method appears as `a2a.method`
  in access logs and traces.
- `EnterpriseAgentgatewayPolicy/research-agent-a2a-authz` targeting that
  Service, with `traffic.authorization` (Allow):

  ```
  source.identity.namespace == "agents" && source.identity.serviceAccount == "planner-agent"
  source.identity.namespace == "support" && source.identity.serviceAccount == "triage-agent"
  has(source.identity.serviceAccount) && request.method == "GET" &&
    (request.path.endsWith("/.well-known/agent-card.json") || request.path.endsWith("/.well-known/agent.json"))
  ```

  Expressions are OR'd. Every other caller is denied, including other
  workloads in the same namespace. The third expression lets any mesh
  workload read the agent card; set `allowAgentCardDiscovery: false` to
  remove it. `source.identity` comes from the caller's mesh mTLS
  certificate, so a caller cannot forge it the way it can forge a header.

**Adding the user: `userContext`**

Mesh identity says which agent is calling, not on whose behalf. With
`userContext`, each call must also carry an end-user JWT, and each caller
expression is ANDed with `require`:

```yaml
spec:
  trustDomain: cluster.local             # optional: also pin the trust domain
  callers:
    - serviceAccount: planner-agent
  userContext:
    issuer: https://idp.example.com/realms/agents
    jwksUrl: https://idp.example.com/realms/agents/protocol/openid-connect/certs
    mode: Optional
    require: 'jwt.scope.contains("research")'
```

The policy gains `traffic.jwtAuthentication`, and the caller expression
becomes:

```
(source.identity.trustDomain == "cluster.local" && source.identity.namespace == "agents"
  && source.identity.serviceAccount == "planner-agent") && (jwt.scope.contains("research"))
```

`mode: Strict` rejects every request without a token, agent-card discovery
included. `mode: Optional` lets tokenless requests reach the authorization
step, where discovery passes and calls fail `require`. The calling agent must
forward the user's token. Exchanging it for a narrower token on each hop is
not in this composition.

**Try it**

```bash
kubectl apply -f examples/a2aagent.yaml

A2A_CALL='{"jsonrpc":"2.0","id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m1","parts":[{"kind":"text","text":"hello"}]}}}'

# Allowed identity: 200 with an A2A response
kubectl exec -n agents planner-agent -- curl -s -X POST http://research-agent.agents:9090/ \
  -H 'content-type: application/json' -d "$A2A_CALL"

# Same namespace, different service account: 403
kubectl exec -n agents rogue-agent -- curl -s -o /dev/null -w '%{http_code}\n' -X POST \
  http://research-agent.agents:9090/ -H 'content-type: application/json' -d "$A2A_CALL"

# Any mesh workload may read the agent card: 200
kubectl exec -n agents rogue-agent -- curl -s http://research-agent.agents:9090/.well-known/agent-card.json

# The waypoint's access log shows the caller identity and a2a.method
kubectl logs -n agents -l gateway.networking.k8s.io/gateway-name=waypoint --tail 5
```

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

Current result: all eight examples render. Every composite resource and every
composed agentgateway, rate-limit, and Gateway API resource passes schema and
CEL validation (29 resources). `crossplane beta validate` has no schemas for
core kinds, so it reports the composed `Service` and `Namespace` as "missing
schemas" and does not check them.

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
  - `AgentWaypoint` and `A2AAgent` come from the agentgateway-enterprise
    waypoint e2e fixtures (waypoint Gateway, Service-targeted policy,
    `source.identity.*`) and the agentgateway A2A `appProtocol` docs. Those
    sources test A2A parsing only behind an ingress Gateway, and waypoint
    authorization only with plain HTTP. A2A through a waypoint, and JWT
    authentication on a Service-targeted waypoint policy, are not yet
    covered by any test.
- `A2AAgent` authorizes by caller identity, not by A2A method. The
  dataplane records `a2a.method` in logs but has no `a2a.*` CEL variable for
  authorization.
- Per-tool limits apply to all callers together, not per subject.
- Header-keyed limits trust the client. Use a JWT claim for enforcement.
- The provider Secret for `GovernedLLMRoute` is created outside Crossplane.

## Clean up

```bash
kubectl delete -f examples/prereqs/a2a/ --ignore-not-found
kubectl delete -f examples/ --ignore-not-found   # also deletes the agents namespace
kubectl delete secret openai-secret -n team-a --ignore-not-found
kubectl delete -f examples/prereqs/
kubectl delete -f apis/securedagent/ -f apis/ratelimitedmcpserver/ \
               -f apis/governedllmroute/ -f apis/protectedmcpserver/ \
               -f apis/agentwaypoint/ -f apis/a2aagent/
kubectl delete -f crossplane/
```

Deleting a composite resource deletes everything it composed.
