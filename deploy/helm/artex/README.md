# artex Helm chart

Runs the ARTEX panel on a cluster with Cilium, Tetragon, Traefik and an
external PostgreSQL (CloudNativePG). Built for one cluster, not for general use:
the chart assumes those components exist and fails to render without them.

```
            WireGuard / LAN
                  |
        +---------v----------+
        | Traefik            |  IngressRoute or HTTPRoute, TLS from cert-manager
        +---------+----------+
                  | :8787 (only Traefik may connect: CiliumNetworkPolicy)
        +---------v---------------------------------------------+
        | artex panel pod (root, minimal caps)                  |
        |                                                       |
        |   /app/artex (root)  -- privilege drop -->  uid 10001 |
        |   server, keys, DSN                         agent cmds|
        |                                                       |
        |   Tetragon: what uid 10001 may open / connect / call  |
        +----+-----------------+---------------------+----------+
             |                 |                     |
        PostgreSQL       LLM gateway           internet targets
        (CNPG -rw)       (agentgateway)        (RFC1918 excluded)
```

## Defense layers

| Layer | Scope | What it stops |
|---|---|---|
| ARTEX privilege drop | process | Agent commands run as uid 10001 with a stripped environment; a startup self-test refuses to boot when the agent can read keys, config or the server process. |
| Cilium | pod | Who may reach the panel, and where the pod may connect. |
| Tetragon | process, in-kernel | What uid 10001 may open, connect to or call, even if the privilege drop is broken. |
| Sandbox (`sandbox.mode`) | per task | Not available yet: `kube` needs an artex-runner Kubernetes backend. Only `off` renders. |

Cilium sees one identity per pod, so it cannot tell the server talking to
PostgreSQL from an agent shell doing the same. Tetragon can, by uid. That is why
both exist.

## Prerequisites

- Cilium with the L7 proxy (DNS rules feed `toFQDNs`).
- Tetragon with `TracingPolicyNamespaced` and kernel support for `Override` and
  `Sigkill` (`tetra probe`: `override_return`, `lsm`, `signal`).
- Traefik CRDs (`traefik.io/v1alpha1`) and/or Gateway API.
- A PostgreSQL Secret holding a full libpq URI. The CNPG `<cluster>-app` Secret
  (`uri` key) works as-is.
- An LLM gateway. Direct provider access is not supported.

## Install

```sh
helm upgrade --install artext deploy/helm/artex -n artext -f deploy/helm/artex/values-test.yaml
```

Required values (the chart fails without them):

```yaml
database:
  existingSecret: artext-db-app
  dsnKey: uri
  endpointSelector: {cnpg.io/cluster: artext-db}
llm:
  gateway:
    baseURL: http://agw-pentest.agw-pentest.svc.cluster.local:8080/v1
    endpointSelector: {app.kubernetes.io/name: agentgateway-standalone}
    namespace: agw-pentest
    privateEndpoints: [agw-pentest.agw-pentest.svc.cluster.local:8080]
```

`privateEndpoints` is needed for an in-cluster gateway: ARTEX's model URL guard
refuses private addresses unless their exact `host:port` is listed.

First login: the server prints a one-time setup token while no admin password exists.

```sh
kubectl -n artext logs deploy/artext | grep -i setup
```

## Images

Built by `.github/workflows/images.yml` on every push to `main`, tagged
`sha-<short>` and `main`. Pin the digest, not the tag:

```sh
docker buildx imagetools inspect ghcr.io/dougefresher/artex:sha-<short> --format '{{.Manifest.Digest}}'
```

```yaml
image:
  repository: ghcr.io/dougefresher/artex
  digest: sha256:...
```

## Secrets and keys

| File | Purpose | Losing it |
|---|---|---|
| `jwt.key` | Signs web UI and API sessions | Everyone logs in again. |
| `secret.key` | Seals credentials stored in PostgreSQL (LLM keys, MCP credentials) | Those rows become unreadable. |

Both are generated on the `keys` PVC on first start. Supply `secret.key` from a
Secret managed outside the chart and back it up with the database:

```yaml
secretKey:
  existingSecret: artext-secret-key
  key: secret-key
```

## Storage

Two PVCs, `data` (task workspaces, traffic captures) and `keys`, both
`ReadWriteOnce`. With a node-local class (OpenEBS hostpath or ZFS) the panel is
pinned to the node where the volumes were provisioned; choose it explicitly with
`persistence.*.storageClass` and `nodeSelector`. PVCs carry
`helm.sh/resource-policy: keep` and survive `helm uninstall`.

The Deployment uses `Recreate` with one replica. Do not scale it.

## Cilium

`cilium.networkPolicy` renders one CiliumNetworkPolicy for the panel pod.

Ingress: only `ingressFrom` (Traefik by default) on 8787. `kubectl port-forward`
is not covered by this and may be refused.

Egress:

- DNS to kube-dns, with an L7 DNS rule (required for `toFQDNs`).
- PostgreSQL via `database.endpointSelector`.
- LLM gateway via `llm.gateway.endpointSelector`, or `llm.gateway.fqdns` for an
  external one.
- Scanning (`scanning.enabled`): `0.0.0.0/0` minus `exceptCIDRs` (RFC1918, CGNAT,
  link-local, loopback). Internal cluster ranges stay unreachable on purpose; that
  is where an agent turned against you does the most damage.
- `extraEgress` for anything else, as raw CiliumNetworkPolicy rules.

## Tetragon

All policies are `TracingPolicyNamespaced`, scoped to the panel pod, and follow
`tetragon.mode` (`monitoring` or `enforcement`).

| Policy | Hook | Rule | Action |
|---|---|---|---|
| `protect-secrets` | LSM `file_open` | Any binary except `/app/artex` opening `/app/keys/`, `/app/config.json`, the MITM CA key | `EACCES` |
| `protect-procmem` | `security_file_open` | uid 10001 opening `*/environ` or `*/mem` | `EACCES` |
| `agent-no-db` | `tcp_connect` | uid 10001 connecting to the database port | Sigkill |
| `no-escalation` | syscalls | uid 10001 calling ptrace, process_vm_*, setns, unshare, mount, module loading, bpf | Sigkill |
| `audit-connect` | `tcp_connect` | Every connection from uid 10001 | Event only |

Notes:

- `protect-secrets` also blocks `kubectl exec` shells from reading the keys.
- The CA *certificate* stays readable: agents need it to trust the recording proxy.
- `tetragon.execUID` must match ARTEX's `-exec-uid` (default 10001).
- Tetragon fails open while its DaemonSet restarts on a node. The other layers
  still hold.
- `extraPolicies` takes more policies, rendered through `tpl` like `extraTpl`.

Roll out in `monitoring`, watch, then enforce:

```sh
kubectl -n kube-system exec ds/tetragon -c tetragon -- \
  tetra getevents -o compact --namespaces artext
helm upgrade artext deploy/helm/artex -n artext -f values-test.yaml --set tetragon.mode=enforcement
```

`no-escalation` may be too strict for tools that `unshare` (Chromium, some
scanners). Check monitoring output before enforcing.

## Routing

Traefik:

```yaml
ingressRoute:
  enabled: true
  host: artext.example.com
  entryPoints: [websecure]
  middlewares: [{name: artext-ipallow}]
  tls: {secretName: artext-tls}
  annotations:
    external-dns.alpha.kubernetes.io/target: example.com
```

external-dns (`--source=traefik-proxy`) needs the `target` annotation: an
IngressRoute has no status IP to publish.

Gateway API:

```yaml
httpRoute:
  enabled: true
  parentRefs: [{name: main, namespace: gateway, sectionName: https}]
  hostnames: [artext.example.com]
```

Set `trustedProxies` to the CIDR Traefik connects from (the pod network), or
the login rate limiter sees every client as Traefik.

## extraTpl

A list of extra manifests rendered through `tpl`. Entries are YAML objects, or
strings when an expression must produce non-string YAML.

```yaml
extraTpl:
  - apiVersion: cert-manager.io/v1
    kind: Certificate
    metadata:
      name: '{{ include "artex.fullname" . }}-tls'
    spec:
      secretName: artext-tls
      issuerRef: {name: issuer, kind: ClusterIssuer, group: cert-manager.io}
      dnsNames: [artext.example.com]
  - |
    apiVersion: traefik.io/v1alpha1
    kind: Middleware
    metadata:
      name: {{ include "artex.fullname" . }}-ipallow
    spec:
      ipAllowList:
        sourceRange: ["172.29.0.0/16"]
```

## Security context

The panel runs as root with `allowPrivilegeEscalation: false`, all capabilities
dropped except `CHOWN DAC_OVERRIDE FOWNER SETUID SETGID KILL`, and the default
seccomp profile. ARTEX needs root to drop agent processes to uid 10001; running
it non-root forces a degraded start where the agent can read keys and config.
`readOnlyRootFilesystem` is off: the image writes caches outside the volumes and
has not been verified read-only.

## Not done yet

- `sandbox.mode=kube`: an artex-runner backend that creates per-task worker pods
  and per-task CiliumNetworkPolicies, replacing the Docker socket.
- PostgreSQL TLS verification (`sslmode=verify-full` with the CNPG CA).
