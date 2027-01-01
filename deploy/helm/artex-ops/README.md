# artex Helm chart

Runs the ARTEX panel on a cluster with Cilium, Tetragon, Traefik and an
external PostgreSQL (CloudNativePG). Built for one cluster, not for general use:
the chart assumes those components exist and fails to render without them.

```
            WireGuard / LAN
                  |
        +---------v----------+
        | Traefik            |  IngressRoute or HTTPRoute
        +---------+----------+
                  | :8787 (Cilium: only Traefik)
        +---------v-----------------+   :8789 token   +-----------------------------+
        | panel (root, Tetragon)    |---------------->| runner (SA: pods, services, |
        | UI, API, LLM loop, DB     |                 | netpol in ns; admission     |
        +---------------------------+                 | policies gate every object) |
                                                      +--------------+--------------+
                                                                     | per task
                      +-------------------+     :3128/1080    +------v------------+
                      | artex-w-<hash>    |------------------>| artex-p-<hash>    |---> task scope
                      | worker, uid 10001 |                   | egress proxy      |
                      | no creds          |                   | egress.jsonl      |
                      +-------------------+                   +-------------------+
```

## Defense layers

| Layer | Scope | What it stops |
|---|---|---|
| Pod split (`ARTEX_SANDBOX=required`) | pod | Agent commands run in a per-task worker pod with no credentials, never next to the server. |
| Admission policies (vendored) | API | The runner creates only the exact worker/proxy/Service/NetworkPolicy shapes `sandbox/kube.go` builds. |
| Cilium | pod | Who reaches the panel and the runner; `tasks-deny` refuses task pods the release, the database, the LLM gateway, the API server, nodes and private ranges, whatever NetworkPolicies the runner writes. |
| Egress proxy | task | Task scope, and a per-task audit log (`egress-audit/<task>/egress.jsonl` on the sandbox volume). Not trusted as a wall. |
| Tetragon | process, in-kernel | Panel: what anything but the server may open or connect to. Task pods: no escalation syscalls, every connect audited, no exemptions. |

`upstream-runner.yaml`, `upstream-admission.yaml` and `_upstream_helpers.tpl` are copied from
`deploy/helm/artex` with helpers renamed `artex.*` to `upstream.*`, plus the changes marked
`artex-ops:` (runner Secret, pull secrets). Copy them again after an
upstream merge: the admission CEL must match `sandbox/kube.go`
(`deploy/helm/test/check.sh` tests that pairing upstream).

Cilium sees one identity per pod, so inside the panel pod it cannot tell the server from anything
else. Tetragon can, by binary and uid. That is why both exist.

## Prerequisites

- Cilium with the L7 proxy (DNS rules feed `toFQDNs`).
- Tetragon with `TracingPolicyNamespaced` and kernel support for `Override` and
  `Sigkill` (`tetra probe`: `fmodret`, `override_return`, `signal`).
- Traefik CRDs (`traefik.io/v1alpha1`) and/or Gateway API.
- A PostgreSQL Secret holding a full libpq URI. The CNPG `<cluster>-app` Secret
  (`uri` key) works as-is.
- An LLM gateway. Direct provider access is not supported.
- Kubernetes 1.31+ (ValidatingAdmissionPolicy) and the right to create cluster-scoped
  ValidatingAdmissionPolicies and bindings.
- Runner, worker and egress-proxy images (`images.*`). For a private registry set
  `sandbox.taskImagePullSecret`: the task ServiceAccount carries it and the admission policy admits
  exactly that one (upstream admits none; this is the one local change to the vendored files).
- A Secret with `ARTEX_RUNNER_TOKEN` (`runner.existingSecret`), read by the panel and the runner.
- `sandbox.clusterCIDRs` (pod, service, node CIDRs) and `networkPolicy.apiServerCIDRs`
  (kubernetes Service IP and API server endpoints):

  ```sh
  kubectl get nodes -o jsonpath='{.items[*].spec.podCIDRs}'
  kubectl get servicecidrs
  kubectl get svc kubernetes -n default -o jsonpath='{.spec.clusterIP}'
  kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].endpoints[*].addresses[*]}'
  ```

## Install

Pushes to `main` publish the chart to `oci://packages.buildkite.com/dougefresher/charts/artex`
(Buildkite, `.buildkite/chart-publish.sh`), tagged with the `Chart.yaml` version. Published
versions are never overwritten: a PR that changes the chart must bump `version` (CI checks it).
The registry is private; `helm registry login packages.buildkite.com` with a registry token
before pulling. Versions up to 0.3.1 were also published to `oci://ghcr.io/dougefresher/charts/artex`.

```sh
helm upgrade --install artex oci://packages.buildkite.com/dougefresher/charts/artex --version 0.3.6 -n artex --rollback-on-failure -f my-values.yaml
```

Upgrade the chart and all four images together, with no `artex.managed_by=artex-runner` pods or
Services left: the admission policies accept only the proxy pods of the matching runner, and the
runner does not add new ports to an existing task Service. 0.3.6 needs images with upstream #2598.

From a checkout, start from `ci/test-values.yaml`; keep your copy out of git (`values-test.yaml`
is ignored):

```sh
cp deploy/helm/artex-ops/ci/test-values.yaml deploy/helm/artex-ops/values-test.yaml
$EDITOR deploy/helm/artex-ops/values-test.yaml
helm upgrade --install artex deploy/helm/artex-ops -n artex -f deploy/helm/artex-ops/values-test.yaml
```

Required values. `database.existingSecret` and `llm.gateway.baseURL` are always
required; the `endpointSelector` values only while `cilium.networkPolicy.enabled`
is true (they feed its egress rules):

```yaml
database:
  existingSecret: artex-db-app
  dsnKey: uri
  endpointSelector: {cnpg.io/cluster: artex-db}
llm:
  gateway:
    baseURL: http://agw-pentest.agw-pentest.svc.cluster.local:8080/v1
    provider: openai
    model: gpt-6.1-sol
    existingSecret: artex-llm-gateway
    apiKeyKey: API_KEY
    endpointSelector: {app.kubernetes.io/name: agentgateway-standalone}
    namespace: agw-pentest
    privateEndpoints: [agw-pentest.agw-pentest.svc.cluster.local:8080]
```

`privateEndpoints` is needed for an in-cluster gateway: ARTEX's model URL guard
refuses private addresses unless their exact `host:port` is listed.

With `provider` and `existingSecret` set, the LLM is configured from the
environment and nothing needs entering in the web UI. ARTEX reads the key from a
provider-specific variable, which the chart picks: `OPENAI_API_KEY` for `openai`
and `openai-responses`, `ANTHROPIC_API_KEY` for `anthropic`, `ARTEX_LLM_API_KEY`
for `bedrock-gateway`. ARTEX unsets them after startup so agent processes do not
inherit them. The startup log says `engine idle` when no key was found.

First login: the server prints a one-time setup token while no admin password exists.

```sh
kubectl -n artex logs deploy/artex | grep -i setup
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
  existingSecret: artex-secret-key
  key: secret-key
```

## Storage

Three PVCs: `data` (traffic captures, reports), `keys`, and `sandbox` (task workspaces under
`tasks/`, per-task egress logs under `egress-audit/`). With `persistence.sandbox.accessMode:
ReadWriteOnce` the panel, the runner and every task pod run on one node. With a node-local class (OpenEBS hostpath or ZFS) the panel is
pinned to the node where the volumes were provisioned; choose it explicitly with
`persistence.*.storageClass` and `nodeSelector`. PVCs created by the chart carry
`helm.sh/resource-policy: keep` and survive `helm uninstall`; claims passed in via
`existingClaim` follow their own lifecycle.

`/tmp` is an emptyDir. An init container sets it to `1777`: without the sticky
bit ARTEX refuses to start, because uid 10001 could swap `/tmp/norma`, which root
writes background-task output into.

`initContainers` appends raw containers after it, rendered through `tpl` (same
mechanics as `extraTpl`), so they can reuse the panel image and the chart's volumes:

```yaml
initContainers:
  - name: seed
    image: '{{ include "artex.image" . }}'
    command: [sh, -c, "cp -rn /seed/. /app/data/"]
    volumeMounts:
      - {name: data, mountPath: /app/data}
```

The Deployment uses `Recreate` with one replica. Do not scale it.

## Cilium

`cilium.networkPolicy` renders one CiliumNetworkPolicy for the panel pod.

Ingress: only `ingressFrom` (Traefik by default) on `port` (8787, also the
Service port). `kubectl port-forward`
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
`tetragon.mode` (`monitor` or `enforce`). A policy's own `mode` overrides it, so a
new policy can roll out in `monitor` while the rest enforce:

```yaml
tetragon:
  mode: enforce
  policies:
    agentNoPanelAPI:
      mode: monitor
```

The server is the pair (binary `/app/artex`, uid 0). Every rule applies to
everything else, as two ORed selectors per hook:

```
binary != /app/artex   OR   uid != 0
```

Both selectors also require the pod PID namespace. runc joins the pod with
`setns`/`unshare` on every `kubectl exec` while still in the host PID namespace;
without this, enforcement kills every exec. Exempting runc by path would not do:
paths are matched inside the container, where a root agent can plant one.

Neither binary nor uid alone is enough. Binary alone trusts uid 10001 running
`/app/artex` (it is `0755`); uid alone misses a root agent, `start.sh` and
`kubectl exec` shells.

| Policy | Hook | Rule | Action |
|---|---|---|---|
| `protect-secrets` | `security_file_open` | Opening `/app/keys/`, `/app/config.json`, the MITM CA key | `EACCES` |
| `protect-procmem` | `security_file_open` | Opening `*/environ` or `*/mem` | `EACCES` |
| `agent-no-db` | `security_socket_connect` | Connecting to the database port | `EPERM` |
| `agent-no-panel-api` | `security_socket_connect` | Connecting to the panel port (`port`), any address | `EPERM` |
| `no-escalation` | syscalls | ptrace, process_vm_*, setns, unshare, mount, module loading, bpf | Sigkill |
| `audit-connect` | `tcp_connect` | Every connection | Event only |

Notes:

- The file rules return `EACCES` through `Override` on a `security_file_open`
  kprobe. Tetragon refuses `Override` on `security_*` functions attached through
  kprobe_multi, so those two policies set the per-policy option
  `disable-kprobe-multi: "true"` (so do `agent-no-db` and `agent-no-panel-api`);
  everything else keeps kprobe_multi.
  Requires `fmodret: true` in `tetra probe`.
- A denied open fails like a normal permission error, so a debug shell survives a
  mistaken `cat`, and ARTEX's self-test gets the refusal it expects.
- `agent-no-db` refuses with `EPERM` for the same reason: the self-test connects to
  the database as uid 10001 on purpose and expects a failure. Under `Sigkill` the
  probe died and the panel refused to start. It hooks `security_socket_connect`
  because `tcp_connect` cannot be overridden. After switching to `enforce`,
  restart the pod and confirm the log shows `self-test passed`.
- `agent-no-panel-api` keeps agents off the panel API. Cilium does not see
  loopback inside the pod, and ARTEX's target gate pins `localhost:8787` once a
  human, or a task in Turbo mode, approves it. The port matches on any address,
  so the pod IP and Service IP are covered too. The recording proxy (`:8788`)
  stays reachable.
- `kubectl exec` shells are covered too: reading keys or environ fails with
  `EACCES`, and `strace`/`gdb` get killed. Debug with `tetragon.mode=monitor`.
- The CA *certificate* stays readable: agents need it to trust the recording proxy.
- Check that every policy loaded: `tetra tracingpolicy list` must show `enabled`,
  not `load_error`. A policy that fails to load protects nothing and the Kubernetes
  object still looks fine.
- Run `tetra` in the Tetragon agent on the panel's node (`$T` below). Events and the
  `NPOST`/`NENFORCE`/`NMONITOR` counters are per node: `exec ds/tetragon` picks an
  arbitrary agent and shows nothing.
- Tetragon fails open while its DaemonSet restarts on a node. The other layers
  still hold.
- `extraPolicies` takes more policies, rendered through `tpl` like `extraTpl`.

Roll out in `monitor`, watch, then `enforce`:

```sh
node=$(kubectl -n artex get pod -l app.kubernetes.io/instance=artex,app.kubernetes.io/component=panel -o jsonpath='{.items[0].spec.nodeName}')
T=$(kubectl -n kube-system get pod -l app.kubernetes.io/name=tetragon --field-selector spec.nodeName="$node" -o name)
kubectl -n kube-system exec "$T" -c tetragon -- tetra getevents -o compact --namespaces artex
kubectl -n kube-system exec "$T" -c tetragon -- tetra tracingpolicy list
helm upgrade artex deploy/helm/artex-ops -n artex -f deploy/helm/artex-ops/values-test.yaml --set tetragon.mode=enforce
```

`tetragon.mode` does not reach a policy with its own `mode`: a policy left at
`mode: monitor` keeps only logging after the global switch. Remove the override
(or set it to `enforce`) once its events are clean. NOTES lists every policy
still in monitor after each upgrade.

`no-escalation` may be too strict for tools that `unshare` (Chromium, some
scanners). Check monitoring output before enforcing.

### Kernel support (Linux 7.x)

Tetragon's highest compiled BPF object tier is
[`v61`](https://github.com/cilium/tetragon/blob/v1.8.0/pkg/config/config_linux.go#L195-L201)
(`>= 6.1`:
[`bpf_generic_kprobe_v61.o`, `bpf_multi_kprobe_v61.o`, `bpf_generic_fentry_v61.o`, `bpf_generic_lsm_core_v61.o`](https://github.com/cilium/tetragon/blob/v1.8.0/pkg/config/config_linux.go#L61-L152)).
Moving from a modern 6.x kernel to 7.x does not unlock a new Tetragon program
tier by itself, but on Linux 7.x (verified on `7.3.11-zen1-2-zen` with Tetragon
`v1.8.0`) every single one of Tetragon's
[23 probed BPF features](https://github.com/cilium/tetragon/blob/v1.8.0/pkg/bpf/probes.go#L6-L30)
reports `true`:

- **Full `v61` BPF tier (`large`, `mix_bpf_and_tail_calls`):** Higher
  instruction budgets, BPF loops, deeper path resolution, and `ringbuf` event
  streaming without hitting older verifier ceilings.
- **Synchronous in-kernel enforcement (`fmodret`, `fmodret_syscall`,
  `override_return`, `lsm`, `signal`):** `protect-secrets`, `protect-procmem`,
  `agent-no-db`, and `agent-no-panel-api` return `EACCES`/`EPERM` inline before
  the kernel completes the call, closing TOCTOU gaps while keeping self-tests
  and debug shells alive. `no-escalation` kills offending tasks in-kernel via
  `bpf_send_signal`. Native BPF LSM (`lsm: true`) is available for policies that
  do not need kprobe-only `data` selectors.
- **Low-overhead attachment primitives (`kprobe_multi`, `uprobe_multi`,
  `fentry`, `get_func_ret`, `link_pin`, `missed_stats_kprobe*`):** Single-program
  multi-function attachment for `no-escalation` and `audit-connect` (the four
  `security_*` `Override` policies still set `disable-kprobe-multi: "true"`
  because Tetragon disallows `Override` over `kprobe_multi`), trampoline-based
  `fentry`/`fexit`, and kernel-side missed-probe accounting.
- **Modern kfuncs and userspace tracing
  ([`substring_kfunc`, `copy_from_user_str`](https://github.com/cilium/tetragon/blob/v1.8.0/pkg/bpf/detect_linux.go#L723-L733),
  `uprobe_regs_change`, `uprobe_refctroff`, `uprobe_immediate_caller_address_amd64`):**
  `bpf_strnstr`/`bpf_strncasestr` unlock in-kernel `SubString` and
  `SubStringIgnCase` selector operators; `bpf_copy_from_user_str` enables
  sleepable userspace string preloading for uprobe argument/register reads.
- **Linux 7.x BPF subsystem gains:** Binary-search BTF type lookups (7.0+) cut
  BPF load and CO-RE relocation time during policy reloads and DaemonSet
  restarts (shortening the fail-open window). Verifier and kfunc improvements
  handle complex selectors and CEL-in-BPF filters more cleanly, and 7.3+ adds
  lockless `bpf_sock_read_xattr` for socket-tagged BPF LSM policies.
- **Note on checking features:** Check the daemon startup log
  (`BPF detected features:`) rather than standalone `tetra probe`. In Tetragon
  v1.8.0, `tetra probe` does not initialize the cached `/sys/kernel/btf/vmlinux`
  path, so [`HasKfunc`](https://github.com/cilium/tetragon/blob/v1.8.0/pkg/bpf/detect_linux.go#L699-L706)-backed
  probes (`substring_kfunc`, `copy_from_user_str`) and several kprobe/uprobe
  probes report `false` in the CLI even when the daemon detects them as `true`:

  ```sh
  node=$(kubectl -n artex get pod -l app.kubernetes.io/instance=artex,app.kubernetes.io/component=panel -o jsonpath='{.items[0].spec.nodeName}')
  T=$(kubectl -n kube-system get pod -l app.kubernetes.io/name=tetragon --field-selector spec.nodeName="$node" -o name)
  kubectl -n kube-system logs "$T" -c tetragon | grep -E 'BPF detected features|BTF discovery|Loading kernel version'
  ```

## Routing

Traefik:

```yaml
ingressRoute:
  enabled: true
  host: artex.example.com
  entryPoints: [websecure]
  middlewares: [{name: artex-ipallow}]
  tls: {secretName: artex-tls}
  annotations:
    external-dns.kubernetes.io/target: example.com
```

external-dns (`--source=traefik-proxy`) needs the `target` annotation: an
IngressRoute has no status IP to publish.

Gateway API:

```yaml
httpRoute:
  enabled: true
  parentRefs: [{name: main, namespace: gateway, sectionName: https}]
  hostnames: [artex.example.com]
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
      secretName: artex-tls
      issuerRef: {name: issuer, kind: ClusterIssuer, group: cert-manager.io}
      dnsNames: [artex.example.com]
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

- PostgreSQL TLS verification (`sslmode=verify-full` with the CNPG CA).
