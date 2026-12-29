# Axera platform chart

The central Axera platform: console, API, flow analytics (Radar), policy engine, NetworkPolicy
watcher and, optionally, the MCP tool server and a local AI model. It runs on:

| Distribution | `global.distribution` | Front door by default | PostgreSQL image |
|---|---|---|---|
| OpenShift 4.12+ | `openshift` | Route | Red Hat (`rhel`) |
| k3s | `k3s` | Ingress, class `traefik` | community (`alpine`) |
| RKE2 / Rancher | `rke2` | Ingress, class `nginx` | community (`alpine`) |
| Anthos (GKE Enterprise) | `anthos` | Istio VirtualService | community (`alpine`) |
| Other Kubernetes 1.25+ | `vanilla` | Ingress, default class | community (`alpine`) |

`global.distribution: auto` (the default) detects OpenShift from its APIs and k3s, RKE2 and GKE
from a node's kubelet version. A render that cannot see the cluster (`helm template`, `--dry-run`,
Argo CD and other GitOps tools) falls back to `vanilla`: set the distribution explicitly there.
The easiest way is to start from the matching profile in `profiles/`.

The product images are built for **amd64** only. Off OpenShift every pod carries
`nodeSelector: kubernetes.io/arch: amd64` (`global.archNodeSelector`).

The agents that observe each cluster (flow agent, process sensor, packet capture) come from the
separate **axera-force** chart.

## Install shapes

| Shape | What goes where | Kafka / PostgreSQL |
|---|---|---|
| **(a) Full, one cluster** | `axera` in `axera-central` and `axera-force` in `axera` on the same cluster | in-cluster (lab, proof of concept) |
| **(b) Central + remote agents** | `axera` on one cluster, `axera-force` on every monitored cluster | your Kafka and PostgreSQL |
| **(c) Agent only** | `axera-force` on a cluster that reports to an existing platform | see the axera-force README |
| **(d) Central + remote agents, in-cluster Kafka** | as (b), the agents writing to the platform's own Kafka | in-cluster, `kafka.remoteAccess` on |

The in-cluster Kafka is single-node and PLAINTEXT, advertised on its in-cluster DNS name: only
agents on the same cluster can reach it, unless `kafka.remoteAccess` opens a second listener for
agents on other clusters (shape (d)). Shape (b) needs your own Kafka.

### (a) Full, one cluster

```bash
helm repo add axera https://axerasecurity.github.io/helm-charts && helm repo update
helm pull axera/axera --untar          # axera/profiles, axera/examples
helm pull axera/axera-force --untar    # axera-force/profiles

kubectl create namespace axera-central
kubectl label namespace axera-central pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/audit=baseline pod-security.kubernetes.io/warn=baseline
# the agent namespace: its node sensors need privileged
kubectl create namespace axera
kubectl label namespace axera pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged

cp axera/examples/values-full-k3s.yaml my-full.yaml   # edit it first, see below
helm upgrade --install axera axera/axera -n axera-central --wait --timeout 15m \
  -f axera/profiles/values-k3s.yaml -f my-full.yaml

helm upgrade --install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-k3s.yaml \
  --set clusterName=k3s-lab \
  --set kafka.bootstrapServers=kafka.axera-central.svc.cluster.local:9092 \
  --set kafka.securityProtocol=Plaintext \
  --set integration.create=false \
  --set 'capture.integrationNamespaces={axera-central}'
```

Edit `expose.frontend.host`, `kafka.clusters` and `networkPolicies.kafkaClients.cidrs` in
`my-full.yaml` (the copy of `examples/values-full-k3s.yaml`) first. On this shape the platform owns
the integration identity (`axera-central/axera-integration-sa`), so the agent chart must not create
a second one (`integration.create=false`). Register the cluster in the UI under the same name as
`clusterName` and `kafka.clusters`. `--wait` brings the platform up before the agent starts
producing (here Radar creates the topics, and the in-cluster broker does not auto-create them).
With the agent namespace created first, the platform's packet-capture Role lands in it on the first
install (created later, it needs one more `helm upgrade` of the platform).

Audit stream (optional): the agent's `auditForwarder.targetUri` is
`http://api.axera-central.svc:8080/api/Internal/Audit` (in-cluster), its `internalToken` the key
`Internal__Token` of `axera-central/axera-app-secret`, and the platform needs
`networkPolicies.apiClients.namespaces: [axera]` (the example sets it).

GPUs on this cluster: with `gpu.enabled: true` the agent chart installs a GPU reader, which does not use the host
network. Set `networkPolicies.kafkaClients.gpuReaderNamespaces: [axera]`, so the in-cluster Kafka admits that pod.

### (b) Central platform, remote agents

Layer `profiles/values-external-data.yaml` and a copy of `examples/values-central-external.yaml`
over the distribution profile (edit the copy, not the file inside the extracted chart):

```bash
cp axera/examples/values-central-external.yaml my-central.yaml
helm upgrade --install axera axera/axera -n axera-central \
  -f axera/profiles/values-<distribution>.yaml -f axera/profiles/values-external-data.yaml \
  -f my-central.yaml
```

Then, for each monitored cluster, in this order:

1. Create its topics on your Kafka, `<cluster>` (3 partitions) and `<cluster>-process` (1), plus
   `<cluster>-dns` with DNS visibility and `external-flows` once, all with `retention.ms=7200000`,
   and on a cluster with a GPU reader `<cluster>-gpu` (axera-force README, "GPU reader"),
   and grant the agent's and the platform's users their ACLs ([Kafka topics](#kafka-topics) and the
   axera-force README, "Kafka topics and ACLs"). With an external Kafka the platform only verifies
   topics; records sent to a missing topic are dropped.
2. Create namespace `axera` with the `privileged` Pod Security labels (as in (a)).
3. Create Secrets `kafka-ca` and `kafka-sasl` in `axera` (axera-force README, "Create the Kafka Secrets").
4. Install `axera-force` with that cluster's name and your broker list in a values file (a comma
   inside `--set` splits the list), without `--create-namespace`.
5. Add the cluster to `kafka.clusters` in `my-central.yaml` and `helm upgrade` the platform with the
   same `-f` files.
6. Register it with that cluster's API URL and its `axera/axera-sa-token` token, under the same name.

The audit stream of remote clusters reaches the platform on one exact path, `/api/ingest/audit`:
`routes.api.enabled` on OpenShift (`https://<routes.api.host>/api/ingest/audit`),
`expose.auditIngest.enabled` with an Ingress or Istio front door
(`https://<expose.frontend.host>/api/ingest/audit`). Each remote cluster's forwarder (axera-force 2.2.0
or newer) posts with that cluster's own audit-ingest token, never the platform's internal token. Mint
it, once the cluster is registered, as a user who may edit cluster registrations:
`POST /api/SetupThirdParty/<registration id>/audit-ingest-token` (the answer shows the `axai_…` token
once; a new mint stops the previous one). The console has no screen for it yet.

### (c) Agent only

Install only the axera-force chart (its README) and register the cluster in the existing platform.

### (d) Central platform, remote agents on its in-cluster Kafka

As (a), plus `kafka.remoteAccess` ([Agents on other clusters](#agents-on-other-clusters-kafkaremoteaccess)):
the remote agents write to the platform's own Kafka through a second listener, with no Kafka of
your own.

On a single VM with k3s, for agents on other networks and clouds: layer a copy of
`examples/values-vm-central.yaml` over `profiles/values-k3s.yaml`. It sets the listener (SaslSsl on
NodePort 30094), the front door's certificate and the audit path, and its comments give the order of
the steps. The data paths, the firewall openings and how each cloud's cluster API is reached from the
VM are in the platform's `docs/central-on-vm.md`. This shape has not run on a cloud yet.

## Prerequisites

| | OpenShift | k3s | RKE2 / Rancher | Anthos | Vanilla |
|---|---|---|---|---|---|
| StorageClass (RWO) | default | `local-path` (built in) | **none built in**: set `global.storageClass` | `standard-rwo` | default |
| Front door | router (Routes) | Traefik (built in) | rke2-ingress-nginx (Traefik on clusters created on 1.36+) | an Istio ingress Gateway, or a LoadBalancer | an IngressClass, or a LoadBalancer |
| Pod Security | SCC created by the chart | namespace `baseline` | namespace `baseline` (the CIS profile defaults to `restricted`) | namespace `baseline` | namespace `baseline` |
| Nodes | amd64 | amd64 | amd64 | amd64 | amd64 |

Sizing of the default all-internal install: about 1.3 CPU and 3.5 GiB memory requested (memory limits
up to about 16 GiB), and about 90 GiB of ReadWriteOnce storage (PostgreSQL 2 x 20 GiB, Kafka 50 GiB,
128 MiB for the DataProtection key ring). The local AI model adds 6 GiB memory and 20 GiB storage.

### Prepare the namespace

Use your own namespace, never `axera` (the agent namespace; the chart refuses it). Create it with the
Pod Security labels: every pod of this chart passes `baseline` (the in-cluster PostgreSQL, Kafka and
AI model start as root, so `restricted` is not reachable).

```bash
kubectl create namespace axera-central
kubectl label namespace axera-central pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/audit=baseline pod-security.kubernetes.io/warn=baseline
# Anthos only: keep the namespace out of the mesh
kubectl label namespace axera-central istio-injection=disabled
```

`global.createNamespace=true` makes the chart create and own the namespace with these labels, but
`helm uninstall` then deletes the namespace with every volume in it. Helm stores the release record
before it creates the chart's objects, so the record must live in another namespace that already
exists. Do not create `axera-central` beforehand and do not pass `--create-namespace`:

```bash
helm upgrade --install axera axera/axera -n default \
  --set global.namespace=axera-central --set global.createNamespace=true -f ...
```

On OpenShift the chart creates SecurityContextConstraints `axera-scc-<namespace>` instead of the
labels (`global.createSCC`). It lets a pod choose its user and group (the API, PostgreSQL and Kafka need theirs)
and nothing else: no privileged container, no host access, no privilege escalation, every capability dropped. Only
with the in-cluster AI model server it allows the four file capabilities that server asks for (`CHOWN`,
`DAC_OVERRIDE`, `FOWNER`, `FSETID`), because its image runs as root and writes the model files. The SCC lists only
`runtime/default` as a seccomp profile; no pod asks for one itself, so with `global.createSCC=false` the SCC your
administrator grants decides, as before.

Every container names a CPU and a memory request, so a namespace with a ResourceQuota admits the pods. The defaults ask
for 1.4 CPUs and 4 GiB of memory (with the AI model server and MCP 2 CPUs and 10.5 GiB), and for 0.2 CPU and 0.2 GiB
more while the Jobs of an install or an upgrade run. A quota on `limits.memory` has to allow 18 GiB (with both, 32 GiB)
and needs a limit in `resources.backup`, and in `resources.aiModelCopy` with `ai.modelSource=image`. A quota on
`limits.cpu` needs one for every component (`resources.<component>.limits.cpu`): the chart sets none on the application
pods.

## Install per distribution

Every profile marks the site-specific values with `<<< FILL ... >>>`; the install is refused while
one is left. Keep the same `-f` files for every later `helm upgrade`.

```bash
helm repo add axera https://axerasecurity.github.io/helm-charts
helm pull axera/axera --untar     # for the profiles/ and examples/ files

# OpenShift
helm upgrade --install axera axera/axera -n axera-central -f axera/profiles/values-openshift.yaml
# k3s
helm upgrade --install axera axera/axera -n axera-central -f axera/profiles/values-k3s.yaml \
  --set expose.frontend.host=axera.example.com
# RKE2 / Rancher (fill storageClass, host and the IngressClass in a copy of the profile)
helm upgrade --install axera axera/axera -n axera-central -f my-values-rke2.yaml
# Anthos with Cloud Service Mesh / Istio, or with a LoadBalancer
helm upgrade --install axera axera/axera -n axera-central -f my-values-anthos-istio.yaml
helm upgrade --install axera axera/axera -n axera-central -f my-values-anthos-lb.yaml
# Other Kubernetes (fill host and the IngressClass in a copy of the profile)
helm upgrade --install axera axera/axera -n axera-central -f my-values-vanilla.yaml
```

The release notes print the UI URL, how to read the generated admin password and the follow-ups
for your distribution. `helm test axera -n axera-central` checks that the API answers; its pod
`axera-test-connection` stays `Completed` for `kubectl logs` and is replaced on the next run.

## Exposure (`expose.type`)

| Value | What is rendered | `/api/mcp` |
|---|---|---|
| `auto` | Route on OpenShift, Istio on anthos, Ingress elsewhere | |
| `Route` | OpenShift Routes (`routes.*`); OpenShift only | yes |
| `Ingress` | Ingress `frontend` on `expose.ingress.className` (empty: `traefik` on k3s, `nginx` on RKE2, the default class elsewhere) | yes |
| `Istio` | VirtualService on `istio.virtualService.gateway`, or a Gateway the chart creates | yes |
| `LoadBalancer` | the `frontend` Service becomes type LoadBalancer (plain HTTP from the pod: terminate TLS in front) | no |
| `ClusterIP` | nothing external (`kubectl port-forward svc/frontend 3000:3000`) | no |

`expose.frontend.host` is the name users browse to. It also feeds CORS, the OAuth issuer of the
MCP sign-in and the app URL, so set it for every front door except Route (where the Route host is
used). `expose.frontend.tls` must be an unquoted `true` or `false`. With Ingress, a TLS certificate
comes from `expose.ingress.tlsSecretName` (or cert-manager annotations in
`expose.ingress.annotations`); without one the controller serves its default certificate. With
LoadBalancer the pod serves plain HTTP: terminate TLS on a load balancer in front, then set
`expose.frontend.tls=true` so the generated URLs use https. `expose.frontend.externalTrafficPolicy:
Local` keeps the client address (the anthos-lb profile sets it, see NetworkPolicies).

The vanilla and RKE2 profiles ask for `expose.ingress.className` (`kubectl get ingressclass`): most
controllers ignore an Ingress without a class when none is marked default, and clusters created on
RKE2 1.36 or newer default to Traefik (clusters upgraded to 1.36 keep rke2-ingress-nginx). On
OpenShift without a Route host, `/api/mcp` shares the frontend Route's generated host.

Remote agents post the cluster API audit stream to `/api/ingest/audit` on the api Service, each with
its own cluster's token. Expose that one path with `routes.api.enabled` (OpenShift) or
`expose.auditIngest.enabled` (Ingress, Istio: an Exact-path rule on the UI host; refused with
LoadBalancer and ClusterIP). `/api/Internal/Audit` is never published (since 3.2.0): an agent on the
platform's own cluster posts there in-cluster.

Request timeouts form a ladder: the front door (Route 330 s, Ingress and Istio 180 s) outlasts the
console proxy (150 s), which outlasts the heaviest API reads (120 s). The ingress-nginx annotations
(timeouts 180 s, body size 52m) are added unless the class is Traefik (`expose.ingress.nginxDefaults`).

### Traefik read timeout

Traefik has no per-Ingress timeout. Traefik 2.11.2 or newer, including the Traefik 3 that current
k3s and RKE2 releases bundle, reads a request for at most 60 s, which cuts slow reads and large
uploads. Raise it to 180 s with entry point flags, which every Traefik Helm chart passes through.
The Traefik chart's own `ports.<name>.transport` key exists only in newer Traefik charts; older
ones, such as the chart 27 that older k3s releases bundle, ignore it without an error.

```yaml
# k3s: name traefik; RKE2 with Traefik: name rke2-traefik
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
spec:
  valuesContent: |-
    additionalArguments:
      - "--entrypoints.web.transport.respondingTimeouts.readTimeout=180s"
      - "--entrypoints.websecure.transport.respondingTimeouts.readTimeout=180s"
```

A list in `valuesContent` replaces the chart's list: if your HelmChartConfig already sets
`additionalArguments`, add these two lines to it. Check the result with
`kubectl -n kube-system get deploy,ds -o yaml | grep readTimeout` (Traefik runs as a Deployment on
k3s and as a DaemonSet on RKE2). Only Traefik 2.11.1 and older set no limit. Apply it unless you know the bundled Traefik is older.

With `expose.frontend.tls: true` the chart binds the Ingress to Traefik's `websecure` entry point
only, so `http://<host>` answers 404 instead of serving the UI unencrypted: browse to
`https://<host>`. For a redirect from http to https, add it under `ports.web` in the same
HelmChartConfig. It redirects every HTTP request on that entry point, for all Ingresses on the
cluster, not only Axera's. The key depends on the Traefik Helm chart your distribution bundles
(`kubectl -n kube-system get deploy,ds -L helm.sh/chart`). Use one of the three forms:

```yaml
    ports:
      web:
        # Traefik charts 25 to 33 (chart 27 on older k3s releases):
        redirectTo: { port: websecure }
        # Traefik charts before 25, instead:
        # redirectTo: websecure
        # Traefik chart 34 or newer, instead:
        # redirections: { entryPoint: { to: websecure, scheme: https, permanent: true } }
```

## Data: PostgreSQL and Kafka

### In-cluster (default)

Two PostgreSQL 16 StatefulSets (`postgres-app`, `postgres-radar`) and a single-node KRaft Kafka.
`images.postgres.flavor: auto` picks the Red Hat image on OpenShift (data in `/var/lib/pgsql/data`,
uid 26) and the community alpine image elsewhere (data in a `pgdata` subdirectory, uid 70). The two
keep their data in different layouts, so the flavour cannot change on an existing install. Size the
server with `postgres.tuning` together with `resources.postgres`; `postgres.tuning.devShmSize` sizes
its `/dev/shm`. The Kafka cluster ID is kept in
ConfigMap `kafka-cluster-id`; a new install takes the fixed ID the earlier charts used, so an
upgrade finds its formatted volume. `kafka.clusterId` overrides both.

### External (production)

`profiles/values-external-data.yaml`: `postgres.external=true` with two Npgsql connection strings,
`kafka.external=true` with the brokers, `SaslSsl` and `ScramSha512`, and `app.dpKeysStore: Database`
(no volume at all). For `SslMode=VerifyCA` or `VerifyFull` against a private CA, put the CA in a
Secret under `ca.crt` and name it in `postgres.caSecret`: the migration and trial Jobs and the api,
radar, networkpolicywatcher and allowdropmonitor pods trust it (the backup Jobs the API starts do
not). Without `caSecret` the Jobs use the image's public CA bundle. The migration Jobs read
Host, Port, Database, Username, Password and SslMode from the connection strings (no `;` in the
password). With an external database, set `backup.pgImage` to a PostgreSQL image of the server's
major version (`pg_dump` must be at least as new as the server; a newer `pg_restore` fails against
an older server).

Kafka over Kerberos: `kafka.saslMechanism: Gssapi` logs Radar in with `kafka.kerberos.principal`, its
keytab (a Secret named in `kafka.kerberos.keytabSecret`, or with `secrets.source: Files` the secret
file `kafka.kerberos.keytabKey`) and your `kafka.kerberos.krb5Conf`; no SASL user or password. Bump
`kafka.kerberos.keytabVersion` after rotating the keytab. The axera-force 2.2.0 agents still need Plain or
ScramSha512 on that broker.

### Kafka topics

Radar follows the clusters registered in Axera (the console's cluster connections). For each one it
consumes `<cluster>` (flows), `<cluster>-process`, `<cluster>-dns` and `<cluster>-gpu` (written only where a
GPU reader runs), plus the shared `external-flows`, `ingress-flows` and `intercluster-flows`. A cluster registered later needs no values
change and no Radar restart: Radar provisions its topics as the mode below says and starts reading them.

Without a GPU reader nothing is lost when `<cluster>-gpu` is missing or closed to the platform: Settings ›
Integrations › Kafka topics lists it as needed only with a GPU reader, and System Health does not count it.

`kafka.topicProvisioning.mode`:
- `Create` (the default with the in-cluster Kafka) creates missing topics and never alters existing ones.
- `Verify` (the default with an external Kafka) only checks and reports. Create a new cluster's topics
  before its agents start; Settings › Integrations › Kafka topics has the command.
- `Strimzi` renders one KafkaTopic per topic of the clusters in `kafka.clusters`. List each cluster
  there by its registered name.

Each `kafka.clusters` name is part of topic names (`<cluster>`, `<cluster>-process`, `<cluster>-dns`,
`<cluster>-gpu`), so the schema takes letters, digits, `.`, `_` and `-`, at most 240 characters.

`kafka.clusters` also sets which clusters the log-forwarding option **Forward every connection
(evidence)** covers. Radar reads that list when it starts.

The legacy explicit lists (`kafka.topics`, `processTopics`, ...)
still work and are merged with the derived ones. A topic named in an explicit list never gets a
KafkaTopic in `Strimzi` mode; the default `kafka.topics` names `external-flows`, so create that
one yourself (or set `kafka.topics: []` to have it rendered).

ACLs for the platform's Kafka user, per cluster `$C` (`admin.properties` holds your admin client's
settings): Read and Describe on the topics and Read on the consumer groups; DescribeConfigs
for `Verify`, and Create as well for `Create`. A cluster without a GPU reader needs neither `$C-gpu` nor the
group `axera-gpu`; give both before you switch its reader on:

```bash
kafka-acls.sh --bootstrap-server $B --command-config admin.properties --add \
  --allow-principal User:<platform user> \
  --operation Read --operation Describe --operation DescribeConfigs \
  --topic $C --topic $C-process --topic $C-dns --topic $C-gpu \
  --topic external-flows --topic ingress-flows --topic intercluster-flows
kafka-acls.sh --bootstrap-server $B --command-config admin.properties --add \
  --allow-principal User:<platform user> --operation Read \
  --group axera-radar --group axera-process --group axera-dns --group axera-gpu
```

(Two commands: older `kafka-acls.sh` accept only Read, Describe and Delete on a group and reject a
command that also asks DescribeConfigs for it.)

Groups: `axera-radar` reads the flow, `external-flows`, `ingress-flows` and `intercluster-flows`
topics, `axera-process` the process topics, `axera-dns` the DNS topics, `axera-gpu` the GPU topics. The
agent's ACLs are in the axera-force README.

### Agents on other clusters (`kafka.remoteAccess`)

Agents on other clusters can write to the in-cluster Kafka through a second listener on port 9094,
exposed by Service `kafka-remote` (NodePort or LoadBalancer) or, on OpenShift, through the router on 443
(Route). Off by default;
never with `kafka.external`. One broker, as before. Radar, the API and the local agents keep using
`kafka:9092`.

| Key | Default | Meaning |
|---|---|---|
| `kafka.remoteAccess.enabled` | `false` | opens the second listener |
| `kafka.remoteAccess.serviceType` | `NodePort` | `NodePort`, `LoadBalancer` or `Route` (OpenShift only: the router on 443 with TLS passthrough; `Ssl` or `SaslSsl` only; `advertisedHost` becomes the Route's host, a lower-case DNS name the remote clusters resolve to this cluster's router; `nodePort`, `port` and `loadBalancerSourceRanges` don't apply; the router doesn't admit a host another Route already holds) |
| `kafka.remoteAccess.advertisedHost` | none | required when enabled: what the remote agents dial and the broker advertises (a VIP, a worker IP or a DNS name; no scheme, port or IPv6). For LoadBalancer, an address you reserve or a DNS name you point at the load balancer |
| `kafka.remoteAccess.nodePort` | `30094` | NodePort only, 30000 to 32767; it must be free on the cluster, so a second install needs another one |
| `kafka.remoteAccess.port` | `9094` | LoadBalancer only: the Service port |
| `kafka.remoteAccess.serviceAnnotations` | `{}` | for example an internal load balancer |
| `kafka.remoteAccess.loadBalancerSourceRanges` | `[]` | LoadBalancer only |
| `kafka.remoteAccess.routeAnnotations` | `{}` | Route only: annotations on Route `kafka-remote`, for example the router's source allowlist (`haproxy.router.openshift.io/ip_whitelist`) |
| `kafka.remoteAccess.securityProtocol` | `SaslSsl` | `Plaintext`, `Ssl`, `SaslPlaintext` or `SaslSsl` |
| `kafka.remoteAccess.users` | `[]` | one name per remote cluster (a DNS label, at most 64); SaslPlaintext and SaslSsl only, and then at least one |
| `kafka.remoteAccess.tls.secretName` | `""` | empty: the chart issues the certificate; set: your Secret with `tls.crt` (chain allowed), `tls.key` (PKCS#1, PKCS#8 or SEC1) and optionally `ca.crt`, naming `advertisedHost` |

**SaslSsl and SaslPlaintext.** Each name in `users` is a Kafka user `axera-remote-<name>` that logs in
with SCRAM-SHA-512 and may only write to topics that exist, never the internal `__` ones: it can't
read, create, delete or change anything. Its password is generated into Secret `kafka-remote-users`
(one key per name) and never sits in a values file. A sidecar in the Kafka pod, `kafka-users`, applies
the users within 2 minutes of a change to that Secret; open connections log in again every 10
minutes, so a removed or rotated password stops working within 10 minutes. To rotate a password,
delete its key from `kafka-remote-users` and run `helm upgrade`. The in-cluster listener on 9092 is
unchanged and keeps no login.

**Plaintext and Ssl.** No login: any pod on this cluster, and anyone who reaches the port from
outside, can read, write and delete every topic and change the broker's settings. Ssl only encrypts.
Use these modes only for a test, or behind a firewall that admits the remote clusters' nodes alone,
on a cluster whose workloads you trust. On a Route, Ssl has no login and the router's 443 is open to
everyone who reaches the cluster's apps, not only to the remote clusters: restrict it with the router's
source allowlist in `routeAnnotations`, or use SaslSsl. A Route never takes Plaintext or SaslPlaintext:
the router picks the Route by the TLS server name.

**The certificate** (Ssl and SaslSsl, `tls.secretName` empty). The chart creates a CA once (Secret
`kafka-remote-ca`, 10 years; it holds the CA key and never leaves this namespace) and issues the
listener's certificate from it into Secret `kafka-remote-tls` (`tls.crt`, `tls.key`, `ca.crt`), valid
730 days for `advertisedHost`. A `helm upgrade` issues it again when `advertisedHost` changes or
within its last 30 days, from the same CA, so the remote agents keep trusting it; the Kafka pod then
restarts once. Run a `helm upgrade` within those 30 days, or bring your own certificate. With
your own (`tls.secretName`), replace the Secret to renew it and restart the Kafka pod. The three
Secrets carry `helm.sh/resource-policy: keep`. With `secrets.create=false` or
`secrets.source: Files`, create `kafka-remote-users` (and `kafka-remote-tls`, or set
`tls.secretName`) yourself. GitOps installs (`helm template`) do the same: without `lookup`, every
render would issue a new CA and new passwords.

**On the platform,** for each remote cluster:
- Register it in the console, so Radar creates its topics and reads them. A write to a missing topic
  fails. In `Strimzi` mode, list the cluster in `kafka.clusters` too ([Kafka topics](#kafka-topics)).
- Add its name to `kafka.remoteAccess.users`.

NetworkPolicy `allow-remote-agents-to-kafka` admits 9094 to the Kafka
pod from any source, because NodePort traffic usually arrives NATed by the node; with `Route`,
`allow-router-to-kafka-remote` admits 9094 from the router alone. With remote access
on, the Kafka pod gets no service-account token.

**On each remote cluster,** in the agent namespace `axera`, create the agent's two Secrets by hand
so no password sits in a CR (`charts/axera-force/examples/values-remote-bundled-kafka.yaml` is a
complete example):

```bash
# On the platform cluster: the user's password and the CA certificate to trust.
kubectl -n <ns> get secret kafka-remote-users -o jsonpath='{.data.cluster-a}' | base64 -d > cluster-a.password
kubectl -n <ns> get secret kafka-remote-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > kafka-remote-ca.crt
# On the remote cluster:
kubectl -n axera create secret generic kafka-sasl --from-literal=username=axera-remote-cluster-a \
  --from-file=password=cluster-a.password
kubectl -n axera create secret generic kafka-ca --from-file=ca.crt=kafka-remote-ca.crt
rm cluster-a.password
```

Never copy `kafka-remote-ca`: it holds the CA key. Then install `axera-force` with
`kafka.bootstrapServers: <advertisedHost>:<nodePort, port for LoadBalancer, or 443 for Route>`, the listener's
`securityProtocol`, `saslMechanism: ScramSha512` and `createSecret: false`. After a rotation, update
`kafka-sasl` and restart the agent pods.

**Without a CA,** for example through a Route, the remote agents may set `kafka.insecureSkipVerify: true`
and skip `kafka-ca`: with Ssl nothing is copied to the remote cluster, with SaslSsl only `kafka-sasl`. The
link stays encrypted, but the agent no longer checks that it reached this broker. Switching `serviceType`
restarts the Kafka pod once when the advertised address changes.

**Turning it off** removes the listener, the Service (and the Route), the policy and the sidecar; the Kafka pod
restarts once. It leaves the three Secrets and the `axera-remote-*` users and their ACLs in the
broker. They do nothing while off, and turning it on again reuses them with the same passwords. To
remove a user for good, run these from the Kafka pod before turning it off:

```bash
U=axera-remote-cluster-a
kubectl -n <ns> exec kafka-0 -c kafka -- /opt/kafka/bin/kafka-configs.sh --bootstrap-server localhost:9092 \
  --alter --entity-type users --entity-name $U --delete-config SCRAM-SHA-512
kubectl -n <ns> exec kafka-0 -c kafka -- /opt/kafka/bin/kafka-acls.sh --bootstrap-server localhost:9092 \
  --remove --force --allow-principal User:$U --operation Write --topic '*'
kubectl -n <ns> exec kafka-0 -c kafka -- /opt/kafka/bin/kafka-acls.sh --bootstrap-server localhost:9092 \
  --remove --force --deny-principal User:$U --operation Write --topic __ --resource-pattern-type prefixed
```

### Data tier guard

The chart records on its Secrets where the data lives (internal or external PostgreSQL and Kafka,
and the PostgreSQL image flavour). A `helm upgrade` whose values ask for something else is refused,
because the usual cause is a values file left out of the command, which would start the platform on
new, empty databases. To change it on purpose after moving the data, pass
`--set dataTier.allowChange=true` to that one command.

## Secrets

With the defaults the chart renders three Secrets and fills every blank value once, at install:

| Secret | Keys |
|---|---|
| `axera-db-secrets` | `POSTGRES_USER`, `POSTGRES_PASSWORD`, `APP_DB_NAME`, `RADAR_DB_NAME`, `APP_DB_CONNSTR`, `RADAR_DB_CONNSTR` |
| `axera-app-secret` | `AccessTokenSecret` (64+ characters), `AdminCredentials__Username`, `AdminCredentials__Email`, `AdminCredentials__Password`, `Encryption__Key` (base64, 32 bytes), `Encryption__IV` (base64, 16 bytes), `Secrets__EncryptionKey` (base64, 32 bytes: the stored cluster tokens and integration credentials), `Internal__Token` |
| `kafka-external-secret` | `KafkaServer`, `Kafka__BootstrapServers`, `Kafka__SecurityProtocol`, `Kafka__SaslMechanism`, `Kafka__SaslUsername`, `Kafka__SaslPassword`, `Kafka__SslCaLocation` (`/etc/kafka-certs/ca.crt` or empty), `ca.crt` |

Upgrades read the values back, so they never change. The Secrets, the integration ServiceAccount
and its token carry `helm.sh/resource-policy: keep`. Keep a copy of `axera-app-secret`: data
encrypted with a lost encryption key cannot be read back. `meshMonitoring.ingestTokens` renders a
fourth Secret, `axera-mesh-ingest-tokens` (an entry removed from the map is removed from it).

To bring your own, create a Secret with the same keys and name it in
`secrets.existingSecrets.db|app|kafka` (the chart then renders no Secret of that kind), or set
`secrets.create=false` and create all three under the names above. A value changed through the
chart's values restarts the pods that read it; after rotating a Secret you manage yourself, run
`kubectl -n axera-central rollout restart deploy`.

### Secrets as files

`secrets.source: Files` renders no Secret. Every pod that read one reads files named like the keys
above (all three Secrets') from `secrets.files`: a Secrets Store CSI volume (`secrets.files.csi`,
mounted read-only at `/var/run/secrets/axera`) or the directory an injecting vault agent writes
(`secrets.files.directory` plus its `secrets.files.podAnnotations`). The scripts stop when a file is
missing. With an external Kafka over TLS, the file `Kafka__SslCaLocation` names the CA file in that
directory. `secrets.vault` (same shape) mounts the integration credentials whose console field holds
`vault:<key>`, read from `<directory>/<integration>/<key>`, in every .NET service.
`meshMonitoring.ingestTokens` is refused with `Files`: add `MeshMonitoring__IngestTokens__<cluster>`
files instead. Switching an install to `Files` leaves its old Secrets in place.

### GitOps (Argo CD, Flux with `helm template`)

Generated values, the Kafka cluster ID and the namespaced Roles rely on Helm `lookup`, which answers
empty when the chart is rendered without a cluster. There:

- create the Secrets yourself and use `secrets.existingSecrets` or `secrets.create=false`;
- optionally pin `kafka.clusterId` (22 characters, base64url of 16 bytes);
- set `integration.namespacedRoles=always` (create the agent namespace `axera` first);
- set `global.distribution` explicitly;
- apply on the server side (`kubectl apply --server-side`, Argo CD `ServerSideApply=true`): the ConfigMap
  `axera-db-init` holds the database schema and is larger than what a client-side apply may note on an object
  (262,144 bytes). `helm install` and `helm upgrade` have no such limit.

## NetworkPolicies

`networkPolicies.enabled` (default true) isolates the namespace for ingress: pods reach each other
inside it; the front door reaches only the published pods (`frontend`, plus `mcp` and `kafka-ui`
when published); the monitoring namespace reaches the metrics port 9090; only the API reaches the
local AI model. Egress is not restricted.

- Front door peers: on OpenShift the router's policy group. Elsewhere `networkPolicies.ingressFrom`
  (raw NetworkPolicyPeer objects); empty means any source on ports 3000/8080. The k3s profile
  narrows it to the Traefik pods; the other profiles show examples.
- Agents producing to the in-cluster Kafka run on the host network. On OpenShift the host-network
  policy group admits them. Elsewhere list the node subnet(s) and the cluster (pod) CIDR in
  `networkPolicies.kafkaClients.cidrs`; with none listed the policy admits any source on 9092 and
  the release notes say so. On dataplanes where cross-node host traffic matches no ipBlock (GKE
  Dataplane V2) set `networkPolicies.kafkaClients.unrestricted=true`.
  The anthos profiles set it.
- The agent's GPU reader does not use the host network. When it runs on this cluster, list its namespace in
  `networkPolicies.kafkaClients.gpuReaderNamespaces` (`[axera]`): that one pod is admitted, nothing else there.
- In-cluster API callers from other namespaces: `networkPolicies.apiClients.namespaces` (default
  none). List `axera` when the agent's audit forwarder runs on the same cluster.
- Metrics scrapers: `monitoring.scrapeNamespaces`, by default `openshift-user-workload-monitoring`,
  `cattle-monitoring-system` (RKE2), `gmp-system` (Anthos) or `monitoring`.

## Licensing

A 15-day trial is seeded at install on every distribution (`licensing.trial`); Axera caps a trial at 60
days and runs it as the full NDR edition. Upload the licence under Settings > System > License. A
licence bound to a cluster is checked against the OpenShift ClusterVersion ID, and off OpenShift
against the UID of the `kube-system` namespace (`kubectl get namespace kube-system -o
jsonpath='{.metadata.uid}'`; the chart lets the API read it). The worker-node count uses the label
`node-role.kubernetes.io/worker`, which k3s, RKE2 and GKE do not set by themselves:

```bash
kubectl label node <worker-node> node-role.kubernetes.io/worker=
```

## Registering clusters

Settings > Integrations > Connections > Kubernetes Clusters > Manage Clusters > Add Cluster, with API URL
`https://kubernetes.default.svc` and the token of the integration identity:

```bash
kubectl -n axera-central get secret axera-sa-token -o jsonpath='{.data.token}' | base64 -d; echo
```

`integration.leastPrivilege=true` binds only the read-and-policy ClusterRole and leaves out the
mesh routing writes, cluster-wide pod logs, Namespace changes and the flow-agent install from the
UI. Packet capture needs the Role the chart renders in the agent namespace `axera`
(`integration.namespacedRoles`).

## Optional components

| Key | Default | Notes |
|---|---|---|
| `mcp.enabled` | `false` | MCP tool server at `<UI URL>/api/mcp` (Route, Ingress or Istio). |
| `ai.enabled` | `false` | Local AI model for incident triage (6 GiB memory), or `ai.external=true` with your endpoint. `ai.modelSource`: `registry` (download), `image` (air-gapped) or `preloaded`. |
| `kafka.enableUI` | `false` | kafka-ui without authentication; a ClusterIP Service, reach it with port-forward. |
| `backup.storage.createPvc` | `false` | Volume for Settings > System > Backup & Restore, `backup.storage.accessMode` ReadWriteMany by default (needs an RWX StorageClass; the k3s profile sets ReadWriteOnce). A custom `pvcClaimName` or an NFS share must also be entered, identically, on that Settings page. |
| `allowDropMonitor.enabled` | `auto` | OVN-Kubernetes ACL log collector: OpenShift only. |
| `kerberos.enabled` | `false` | SPNEGO sign-in with a keytab Secret. |
| `consoleLink.enabled` | `true` | OpenShift only: "Axera Console" in the console's application menu (section "Axera"), where the cluster serves ConsoleLink and the UI has an https address (`consoleLink.url`, else the UI URL or the frontend Route's host). |

## Air-gapped installs

Every image is pinned by digest; Chart.yaml lists them under `artifacthub.io/images`. Mirror them and
set `global.imageRegistry` (and `images.postgres.rhel.registry`, `images.postgresBackup.*.registry`
for the Red Hat images). `tests.image` is the helm test image. For the local AI model use
`ai.modelSource=image` with a weights image.

Red Hat certification: `profiles/values-certify.yaml` renders only certified images (in-cluster
Red Hat PostgreSQL, external Kafka, no local AI model) and sets `global.distribution=openshift`,
because an offline render would otherwise resolve to vanilla.

## Main values

| Key | Default | Meaning |
|---|---|---|
| `global.distribution` | `auto` | openshift, k3s, rke2, anthos or vanilla |
| `global.namespace` | release namespace | never `axera` |
| `global.storageClass` | `""` | default StorageClass when empty |
| `global.createSCC` | `auto` | OpenShift SCC |
| `global.archNodeSelector` | `auto` | amd64 nodeSelector off OpenShift |
| `podSecurity.hardenAppContainers` | `auto` | non-root, no capabilities, RuntimeDefault seccomp off OpenShift |
| `podSecurity.readOnlyRootFilesystem` | `true` | read-only root for every container, with an emptyDir per written path; the frontend and the rhel PostgreSQL server keep a writable root. `false` = as 3.4.0 |
| `podSecurity.seccompProfile` | `auto` | RuntimeDefault for every pod off OpenShift; on OpenShift the chart's SCC lists `runtime/default`. `none` = as 3.4.0 |
| `expose.type`, `expose.frontend.*`, `expose.ingress.*` | `auto` | the front door |
| `routes.*` | | OpenShift Routes |
| `istio.*` | | VirtualService, Gateway, Job sidecar opt-out |
| `images.postgres.flavor` | `auto` | `rhel` or `alpine` |
| `postgres.*`, `kafka.*` | in-cluster | data tier |
| `kafka.remoteAccess.*` | off | agents on other clusters write to the in-cluster Kafka (see above) |
| `secrets.*`, `dataTier.allowChange` | | see above; `secrets.source` `Kubernetes` or `Files` |
| `networkPolicies.*`, `monitoring.*` | | see above |
| `scheduling.<component>` | `{}` | nodeSelector, affinity, tolerations, priorityClassName |
| `resources.<component>` | | requests and limits of every container; `resources.backup` is for the backup and restore Jobs the API starts. For a quota see "Prepare the namespace" |
| `app.collectionExclude` | `[]` | per registered cluster (`cluster` `""` = every cluster): `namespaces` (exact or `prefix*`) and `cidrs` whose records Radar drops before storage; `crossTraffic` `Keep` (default) or `Drop`. Keep CIDRs in an entry of their own: one invalid value voids its whole entry |
| `app.flowWindows` | `{}` | install defaults of the flow windows: `idleMinutes` (1–1440, built-in 15) and `liveWindowDays` (1–14, built-in 7); each cluster can override both in the console |
| `app.egressConnections.enabled` | `true` | per-connection egress NAT (needs axera-force 2.1.1+ agents) |
| `app.reachability.loadedCodeConsoleApply` | `false` | Process Activity may apply and remove the shipped loaded-code process policy on a registered cluster (`RadarFlow` Write); Radar removes only a copy it applied itself |
| `app.threatIntel.offline` | `null` | `true` = offline profile: the API downloads no threat-intel feed on its own (start or schedule), the bundled lists serve, and Refresh now downloads the enabled feeds only; `null` keeps the API's default (online) |
| `app.aiTraces.enabled` | `null` | `true` = Radar accepts request traces of AI model servers (experimental) from an OpenTelemetry Collector on a registered cluster, with that cluster's ingest token; it keeps the hashed request id, model, pool, endpoint, times, token counts and status for 24 hours, never prompts or answers. `app.aiTraces.samplePercent` (1–100, built-in 10) and `app.aiTraces.maxPerPoolPerMinute` (1–6000, built-in 60) limit what is kept; `null` = off |
| `auth.accessTokenLifetimeMinutes` | `30` | minutes a sign-in access token lasts (5–1440); `auth.refreshPermitPerMinute` caps token refreshes per client (null: the API's default) |
| `auth.localSignInBreakGlass` | `false` | break-glass: local Admin sign-in stays possible although a directory or OpenShift admin exists; emergency only, clear it afterwards |
| `auth.browserRefreshTokenInBody` | `false` | legacy: the sign-in and refresh answers carry the refresh token in the body, for automation that cannot keep the cookie |
| `auth.refreshCookieOverHttp` | `false` | plain-http console only: the refresh cookie is written without Secure and with SameSite=Lax, so a reload keeps the session; leave it off behind TLS |
| `systemHealth.enabled`, `systemHealth.namespaces` | `true`, `[]` | read-only Roles for Settings > System > System Health in this namespace, `axera-central`, `axera` and the listed ones |

`values.yaml` documents every key; `values.schema.json` validates them.

## Upgrading

Within 3.x: `helm upgrade` with the same `-f` files as the install.

### 3.8.0 to 3.9.0

- Axera 19.19.0 brings the application schema from 190 to 194 migrations (`NetworkPolicyLiveSeen`, `BackupRestoreNote`,
  `ShiftLeftAiStep` and `VirtualPatchGitPushes`) and the analytics schema from 100 to 101 (`SightingInsideStarts`). They add
  columns that may stay empty and one small table. No row is changed, no index is built, and nothing of 19.18.0 is dropped.
  Both migration Jobs have new names and run once on upgrade; check that they completed (`kubectl -n <ns> get jobs`). A
  migration waits at most 5 seconds for a lock and fails otherwise; the Job then tries again. With
  `postgres.runMigrations: false` no Job is made: back up both databases, see both backups completed, then apply both files
  of `sql/` before you upgrade.
- The API, Radar, AllowDropMonitor, the Policy Watcher, MCP and the console restart: their images change. The first four stop
  before their new pod starts, so a console page that is open meanwhile can fail to read or save. Reload open tabs afterwards:
  the server takes no changes from a console of 19.18.0. Kafka and the in-cluster PostgreSQL keep running.
- New: `resources.backup`, the requests and limits of the backup and restore Jobs that the API starts. The default asks for
  50m CPU and 128Mi of memory and sets no memory limit, because one set too low would end a restore half-way. A namespace
  with a quota on `limits.memory` needs a limit there; start with 1Gi.
- Tools that apply the rendered chart (Argo CD, `kubectl apply`): apply on the server side. The ConfigMap `axera-db-init` is
  larger than what a client-side apply may note on an object.
- Page answers for egress, DNS, the ingress diagram, waypoints and STRICT readiness are worked out once and shared for up to
  30 seconds. The page shows the answer's age, and Refresh asks for a new one.
- **A restore no longer switches on anything that changes a cluster.** Automated response and threat-intelligence blocking
  stay as they were before the restore, playbooks that differ from those before it come back switched off, and scheduled
  pushes are stopped until you resume them.
- Don't upgrade with `--reuse-values`: it keeps the image digests of 3.8.0. With Helm 3.14 or later use
  `--reset-then-reuse-values`, or give your values files again.
- Going back to 3.8.0: 19.18.0 ignores the new columns and the new table. Before you go back, resume or cancel the schedules
  that a restore stopped, and lift virtual patches that were pushed to more than one Git repository.

### 3.7.0 to 3.8.0

- Axera 19.18.0 brings the application schema from 180 to 190 migrations and the analytics schema from 85 to 100.
  Application: `ClusterConnectionTls`, `VirtualPatchRuntimeCountBaseline`, `WatcherRulesAndAdoption`,
  `PolicyAppliedMetadata`, `WatcherContention`, `WatcherIncidentTrigger`, `AiTriageEvidenceAndEvaluation`,
  `AiPolicyStatements`, `NetworkOperatorSchedules` and `OpenShiftSignInTls`. Analytics: `AiInventoryCountingDefinition2`, `AiFirstConnectionBounds`,
  `AiInventoryServiceIdLength`, `AiInventoryDeniedWorkloads`, `GpuHistory`, `GpuSourceSettings`, `GpuRollupMarks`,
  `MeshVerdictDeniedBy`, `AiFirstConnectionWorkloadName`, `AiInventoryElsewhere`, `AiApprovalPeriod`,
  `GpuMemoryAlerts`, `AiRequestTraces`, `AiBomSchedules` and `FlowVolumeHours`. They add tables, columns and one small
  index on the policy records, and give the built-in role NetworkOperator the rights to see and cancel the scheduled pushes
  it could already create; no table, column or row of 19.17.0 is dropped. Both migration Jobs have new names and run
  once on upgrade; each block checks the migration history, so a rerun changes nothing. A migration waits at most 5
  seconds for a lock and fails otherwise; the Job then tries again, so on a busy database it can need more than one run.
  Check that both Jobs completed (`kubectl -n <ns> get jobs`): a started pod doesn't prove it. With
  `postgres.runMigrations: false` no Job is made: back up both databases, see both backups completed, then apply both
  files of `sql/` before you upgrade.
- Four large indexes are no longer built by the migrations but by the API and Radar after they start, with
  `CREATE INDEX CONCURRENTLY`. An install that comes from 3.7.0 with its standard schema has them already.
- **Clusters registered before the upgrade keep working and are marked "TLS not verified".** 3.7.0 did not check the
  certificate of a cluster's API server. A cluster added from now on is checked: add its CA certificate, or choose to
  skip the check. Turn it on for the existing ones under Settings, Integrations, Connections; one with an `http://`
  address needs its `https://` address and its token first. Scripts that call
  `POST api/SetupThirdParty` may send `caCertPem` and `allowInsecureTls`; without either the certificate is checked.
- OpenShift sign-in: 3.7.0 did not check the certificates of the API server and of the sign-in page. An existing sign-in
  keeps working and is marked "TLS not verified"; add the CA certificate under Settings, Identity & Access, OpenShift SSO.
  Redirects are no longer followed: enter the final addresses.
- A binary-block process policy goes into Enforce only after it ran in Observe with the same list: at least two minutes,
  and until the programs that connected during the learning time before it (24 hours by default) connected again, at most
  for that time once more. A policy that is in Enforce already stays as it is. Scripts that went to Enforce at once get a
  refusal with the reason.
- The Policy Watcher takes its settings without a restart, leaves protected namespaces alone
  (`app.protectedNamespaces`) and gets ordered rules; none exists after the upgrade, so the general actions apply as
  before. `PUT api/WatcherFeature` now needs `isEnabled`.
- Approval policies cover more ways to make the same change; the release notes list them. Schedules that write
  straight to a cluster leave out a target such a policy covers.
- Large installations: Radar keeps the traffic volume of every closed hour in a table of its own and sums the kept hours
  once after the upgrade, in the background. Going back to 3.7.0 for a while and forward again: empty `FlowVolumeHours`
  with Radar stopped.
- The Kafka topics page and the topic check no longer count a missing or refused `<cluster>-gpu` topic: only a cluster
  that runs the GPU reader needs it.
- The integration role gets `get` on `ingresses.config.openshift.io`, and on OpenShift the read-only
  `cluster-monitoring-view` is bound to the integration account (`integration.monitoringView.enabled: false` leaves
  the binding out). Radar reads GPU metrics with them.
- The integration role gets `get`, `list` and `watch` on `inferencepools` and `inferencemodels` (Gateway API
  Inference Extension) and on `rayclusters` (`ray.io`), read only.
- The integration role gets `get` and `list` on seven kinds a virtual patch reads: `replicationcontrollers`,
  `endpointslices`, `runtimeclasses`, `mutatingwebhookconfigurations`, `validatingwebhookconfigurations`, `apiservices` and
  OpenShift's `deploymentconfigs`. No earlier chart granted them: without a wider role of its own the account could not see them.
- New, off by default: `app.threatIntel.offline: true` stops the API from downloading threat-intel feeds on its own.
- New, off by default: `app.aiTraces.enabled` lets Radar take request traces of model servers from an OpenTelemetry
  Collector.
- The Axera pods restart: their images change, and their migration wait names the new migrations. The API, Radar,
  AllowDropMonitor and the Policy Watcher stop before their new pod starts: a console page stays open meanwhile, but its
  reads and writes can fail; reload open tabs afterwards. Kafka and the in-cluster PostgreSQL keep running. Keep Radar at
  one replica, as the chart sets it.
- Don't upgrade with `--reuse-values`: it keeps the image digests of 3.7.0. With Helm 3.14 or later use
  `--reset-then-reuse-values`, or give your values files again.
- **With an external PostgreSQL the pods now wait** for the database update, as they do with the in-cluster
  one: an init container asks your PostgreSQL for the newest migration of each schema before the pod starts. It
  waits at most 5 minutes for the migration Jobs, or 60 seconds for a PostgreSQL it cannot reach, prints why and
  lets the pod start. A failed migration Job is still yours to look at (`kubectl -n <ns> get jobs`): its last log
  lines are now in the pod's termination message, so `kubectl describe pod` shows them. With
  `postgres.runMigrations: false` nothing waits: back up both databases, see both backups completed, then apply the SQL
  before you upgrade.
- OpenShift: the chart's SCC `axera-scc-<namespace>` no longer allows privilege escalation and drops every
  capability; no Axera pod used either. The in-cluster AI model server, where enabled, now asks for the four file
  capabilities it needs and restarts once. An SCC of your own (`global.createSCC: false`) needs no change.
- New: `networkPolicies.kafkaClients.gpuReaderNamespaces` admits the agent's new GPU reader to the in-cluster
  Kafka (see [NetworkPolicies](#networkpolicies)). The reader is off by default. With an external Kafka, create
  `<cluster>-gpu` and its ACLs for a cluster before you switch its reader on ([Kafka topics](#kafka-topics)).

### 3.6.0 to 3.7.0

- Axera 19.17.0 brings the application schema from 166 to 180 migrations. The 14 additions are
  `MeshAccessApprovalPolicy`, eleven for virtual patches (from `VirtualPatches` through
  `VirtualPatchAdvisoryMatchIndexes`), `ApprovalExecutionWarning` and `ContainmentOperations`.
  The analytics schema moves from 80 to 85 migrations with `AuthzBundlePreviews`,
  `MeshVerdictSrcIdentityIndex`, `MeshIdentityRollup`, `ExternalFlowFirstSeen` and `AuthzPendingCleanup`.
  These migrations add tables, columns and indexes without dropping or rewriting existing data.
  Both migration Jobs have new names and run once on upgrade. Each block checks the migration
  history so a rerun changes nothing. With the built-in PostgreSQL, the pods wait for
  `ContainmentOperations` and Radar also waits for `AuthzPendingCleanup`. With external PostgreSQL,
  the pods start without waiting. Check that both Jobs completed (`kubectl -n <ns> get jobs`).
- Mesh access requests are now approval requests, decided in Approvals. The upgrade adds an enabled
  approval policy, "Mesh access requests", unless one with that name exists: one approval from the
  Admin role or a role holding `MeshPolicy` Write or Manage. A request that no enabled policy covers
  is refused, so keep one; change its deciders under Roles, Approval policies. At its first start the
  API moves the open requests filed before the upgrade into Approvals as pending requests; one whose
  requester is no longer an Axera user is closed as withdrawn.
- Custom roles get the new `VirtualPatch` permissions from the ones they hold: Incident Read gives
  VirtualPatch Read, and Incident Manage gives VirtualPatch Read, Write and Manage.
- Traffic rules (VirtualService and DestinationRule writes from Mesh Traffic) now follow a namespace's
  change-control mandate, as AuthorizationPolicy writes do: where the mandate asks for a ticket or a
  Git reference, a write without one is refused. The console sends it with the change.
  `app.mesh.trafficPolicies.enforceChangeControl: false` turns only this gate off.
- Radar now also records when it first sees each external destination, from the upgrade on; an external
  destination it already knew reads as first seen at an unknown time, never as new. In-cluster connections
  keep the first-seen times they already had.
- At the default log level (Warning), and at Error or Fatal, Radar's request diagnostics (`Radar.Diagnostics`)
  now stay at Information: one line per heavy read with its time, the only server-side read time a log carries.
  At Information or Debug nothing changes. `logging.overrides` with `Radar.Diagnostics: Warning` keeps the 3.6.0
  output.
- `kafka.clusters` names are checked on install and upgrade: letters, digits, `.`, `_` and `-`, at most 240
  characters, because each name is part of Kafka topic names. A name outside these never gave a usable topic;
  a values file that has one now stops `helm upgrade` with a schema error.
- The Axera pods restart: their images change, and their migration wait names the new migrations.
  Both PostgreSQL pods restart once too, for the volume below. Kafka and the other pods keep running.
- PostgreSQL mounts `/dev/shm` from a memory-backed volume of up to `postgres.tuning.devShmSize`
  (1Gi). The container runtime's own is 64 MB, and a parallel query or a parallel VACUUM on a large
  table outgrew it with SQLSTATE 53100. Only what is in use is held, and it counts against
  `resources.postgres`'s memory limit.
- New, off by default:
  - `integration.routeWrite.enabled` lets a virtual patch write an OpenShift Route's source
    allowlist: ClusterRole and ClusterRoleBinding `axera-integration-route-write-<namespace>`, `patch`
    on routes for the integration account. Off, the integration RBAC renders as in 3.6.0.
  - `kafka.remoteAccess.serviceType: Route` (OpenShift) lets remote agents reach Kafka through the
    router on 443 with TLS passthrough (`Ssl` or `SaslSsl`); see "Agents on other clusters". With
    remote access off, or on with `NodePort` or `LoadBalancer`, the Kafka pod is the same as in 3.6.0.
  - `app.reachability.loadedCodeConsoleApply` lets a user with `RadarFlow` Write apply and remove the shipped
    loaded-code process policy on a registered cluster from Process Activity, through that cluster's
    integration account; Radar removes only a copy it applied itself. Process Activity's refusal already
    named this value; the chart now has it.

### 3.5.0 to 3.6.0

- Axera 19.16.0. The schema moves to 166 application migrations (`NotificationCenter`, `Approvals`,
  `AiDetectors`, `EgressDeniedDomains`) and 80 analytics migrations (`GpuHourly`,
  `AiAccessScopeAndDenied`, `InventoryMcpExposed`, `AiDetectorRuns`, `AiFirstSeen`,
  `RuntimeFileFacts`). The new ones add tables and columns with defaults; nothing is dropped or
  rewritten. Both migration Jobs have new names and run once on the upgrade; every block is guarded,
  so a rerun changes nothing. The pods wait for `EgressDeniedDomains`, Radar also for
  `RuntimeFileFacts`. With an external PostgreSQL the pods do not wait: check that both Jobs
  completed (`kubectl -n <ns> get jobs`).
- Custom roles get the two new permissions from the ones they hold: Incident Read gives Notifications
  Read, Incident Manage gives Notifications Read and Manage, and Audit (Read or Manage) gives
  Approvals Read.
- In its first minutes the API moves the incident notification channels into the new notification
  center, once. They send for the same incidents as before; a resolved incident now also closes its
  OpsGenie alert.
- Only the Axera pods restart: their images change, and their migration wait names the new
  migrations. PostgreSQL, Kafka and the other pods keep running.
- New, off by default: `kafka.remoteAccess` lets agents on other clusters write to the in-cluster
  Kafka through a second listener with TLS and SCRAM users (see "Agents on other clusters"). Off,
  the Kafka pod is the same as in 3.5.0.

### 3.4.0 to 3.5.0

- Axera 19.15.0. The schema moves to 162 application migrations (`DocsTickets`) and 74 analytics
  migrations (`FlowNameEntries`, `AiAccessEntries`, `AiVolumeAndInventoryHistory`); the new ones only
  add tables. Both migration Jobs have new names and run once on the upgrade; every block is guarded,
  so a rerun changes nothing. The pods wait for `DocsTickets`, Radar also for
  `AiVolumeAndInventoryHistory`. With an external PostgreSQL the pods do not wait: check that both
  Jobs completed (`kubectl -n <ns> get jobs`).
- Containers now run with a read-only root filesystem (`podSecurity.readOnlyRootFilesystem`, default
  `true`): every container the chart renders, init containers, Jobs and the `helm test` pod included,
  except the frontend and the rhel PostgreSQL server (`images.postgres.flavor`, the default on
  OpenShift), which keep a writable root. Each path a container writes outside its volumes gets an
  emptyDir of its own: `/tmp` everywhere, the .NET services' key ring cache, Kafka's logs, the
  PostgreSQL socket and the AI model server's key. `false` renders neither the read-only root nor the
  extra emptyDirs, as in 3.4.0.
- Seccomp (`podSecurity.seccompProfile`, default `auto`): off OpenShift every pod asks for the
  container runtime's default profile (`RuntimeDefault`). On OpenShift no pod asks for one: the
  chart's SCC `axera-scc-<namespace>` now lists `runtime/default`, and an SCC gives the first profile
  it lists to a pod that asks for none. With `global.createSCC=false` the SCC your administrator
  grants decides, as before. `none` renders neither, as in 3.4.0.
- The six Axera images change, so their pods restart. The two defaults above also restart the
  in-cluster PostgreSQL and Kafka pods (and Kafka UI, where enabled) once, and give two more Jobs new
  names, so they run once: the trial Job (`licensing.trial.enabled`, the default), which seeds nothing
  once a licence exists, and, with the local AI model server, its model download Job
  (`ai.modelSource: registry`). To keep those pods running and those Jobs from running again, set
  `podSecurity.readOnlyRootFilesystem=false`, and off OpenShift also `podSecurity.seccompProfile=none`.
- **The console now enforces its script policy.** Axera 19.14.0 only reported scripts its
  Content-Security-Policy would block; 19.15.0 blocks them. If a proxy or WAF in front of the console
  injects scripts, the console stops working after the upgrade until you set
  `frontend.cspScriptSrc=report` (or `off`). The new optional `frontend.cspScriptSrc` sets the script-src
  mode. Unset renders `enforce`: the browser runs only the console's own scripts and blocks any other.
  `report` blocks nothing and reports each script `enforce` would block. `off` sends no script-src: only
  for a proxy or WAF in front of the console that injects its own scripts, until they can be allowed
  another way. The frontend reads its ConfigMap `frontend-env` only at start, so a change to it now
  restarts the frontend pod.
- The local AI model server (`ai.enabled` without `ai.external`) no longer calls its vendor's cloud
  (model recommendations, cloud tags): it serves only the models on its volume. Its pod restarts once,
  whatever the two `podSecurity` settings.

### 3.3.0 to 3.4.0

- Axera 19.14.0. The schema moves to 161 application migrations (`McpReadOnlyMode`,
  `LocalAdminSignInSetting`, `EgressRuleNeededBy`, `PolicySetsByNamespace`,
  `AdminPolicyScopedNamespace`; 71 analytics migrations, unchanged). The application migration Job
  has a new name and runs once on the upgrade; every block is guarded, so a rerun changes nothing.
  The analytics Job keeps its name and does not run again. The pods wait for
  `AdminPolicyScopedNamespace`. With an external PostgreSQL the pods do not wait: check that the Job
  completed (`kubectl -n <ns> get jobs`).
- New optional `secrets.source: Files` (with `secrets.files`) and `secrets.vault`: secrets read from
  files instead of Kubernetes Secrets (Secrets, "Secrets as files"). Unset, nothing changes.
- New optional `kafka.saslMechanism: Gssapi` with `kafka.kerberos.*`: Radar's Kafka clients over
  Kerberos (Data, "External"). Other mechanisms render as before.
- OpenShift: a cluster-scoped ConsoleLink `axera-console-<ns>` puts "Axera Console" in the console's
  application menu (`consoleLink.enabled`, `consoleLink.url`). The installing user needs permission to
  create ConsoleLinks; set `consoleLink.enabled=false` otherwise.
- Sign-in access tokens last 30 minutes (`auth.accessTokenLifetimeMinutes`, 5–1440). The new key in
  `axera-app-config` restarts the pods that read it once.
- The browser keeps the refresh token only in an HttpOnly, Secure cookie. A console served over
  plain http needs `auth.refreshCookieOverHttp=true`: without it the browser drops the cookie and
  every reload signs the user out. Leave it off behind TLS.

### 3.2.0 to 3.3.0

- Axera 19.13.0. The schema is unchanged (156 application and 71 analytics migrations), so the
  migration Jobs keep their names and do not run again. Only the six Axera images change.
- Backups: with `backup.enabled` and no backup volume (the default: no `backup.storage.createPvc`,
  `pvcClaimName` or NFS share), the api mounts nothing at `/backups` and every scheduled and manual
  backup is refused. `helm install` and `helm upgrade` now print a WARNING for it, and Settings >
  System > System Health shows it too. Set one of the three (see `backup.storage.*` in
  `values.yaml`), or `backup.enabled=false`.
- No agent change: axera-force 2.2.0 stays the agent chart.

### 3.1.0 to 3.2.0

- Axera 19.12.0. The schema moves to 156 application and 71 analytics migrations; the migration Jobs
  have new names and run once on the upgrade. Every block is guarded, so a rerun changes nothing.
  With an external PostgreSQL the application pods do not wait for the Jobs: check that both Jobs
  completed (`kubectl -n <ns> get jobs`), and restart the `api` pod if it logged a missing column
  (42703) before they did.
- Remote audit stream: `routes.api` and `expose.auditIngest` now publish `/api/ingest/audit` instead
  of `/api/Internal/Audit` (`routes.api.path` is ignored), so the platform's internal token no longer
  leaves the cluster. Remote forwarders of axera-force 2.1.x are refused from this upgrade on. Upgrade
  the platform first, then for each remote cluster mint its audit-ingest token (Install shapes, (b)), create
  the Secret on that cluster and upgrade its agent to axera-force 2.2.0 with
  `auditForwarder.targetUri: https://<audit host>/api/ingest/audit` and
  `auditForwarder.ingestToken.secretName`. Audit events of the window in between are not delivered.
  A forwarder on the platform's own cluster (in-cluster `http://api.<ns>.svc:8080/api/Internal/Audit`)
  is unaffected.
- New Roles: `axera-system-health-reader-<ns>` (pods, PVCs and pod metrics, read-only) in this
  namespace, `axera-central` and `axera`, as `integration.namespacedRoles` allows; the licence reader
  ClusterRole may get the `kube-system` namespace.
- New optional values: `app.flowWindows`, `app.egressConnections.enabled` (on), `systemHealth.*` (on).
- `licensing.trial.edition` is ignored and `licensing.trial.days` is capped at 60 by Axera itself.

### 3.0.0 to 3.1.0

- Axera 19.0.0. The schema moves to 141 application and 65 analytics migrations; the migration Jobs
  have new names and run once on the upgrade. Every block is guarded, so a rerun changes nothing.
  With an external PostgreSQL the application pods do not wait for the Jobs: check that both Jobs
  completed (`kubectl -n <ns> get jobs`), and restart the `api` pod if it logged a missing column
  (42703) before they did.
- The analytics migration builds two indexes on the process tables. While an index builds, writes
  to that table wait; the block gives up after 5 s without the lock and the Job retries.
- New optional `app.collectionExclude` (see Main values).
- The integration ClusterRole may create, update and delete OVN `egressfirewalls`, for the console's
  Egress Rules > Apply. Axera keeps the rules it did not write and does not write a rule set it
  could not read.

### In place: the 2.0.0 package, or 1.x outside namespace `axera`

`helm upgrade` the existing release with this chart and values in the new layout:

- Values in an earlier layout (`images.postgres.repo`, the earlier AI model image and resource
  keys, `namespace.create`, ...) are refused with the new key for each.
- If the earlier chart created the namespace (1.x `global.createNamespace=true`, 2.x
  `namespace.create=true`), the upgrade is refused until you keep it: add
  `--set global.createNamespace=true`, or run
  `kubectl annotate namespace <ns> helm.sh/resource-policy=keep` first. Otherwise Helm deletes the
  namespace, with its volumes, at the end of the upgrade.
- The 2.0.0 package and the first OpenShift Helm chart (delivered before this repository) run the
  community PostgreSQL image, on OpenShift too: keep `images.postgres.flavor: alpine` there (the upgrade is
  refused otherwise).
- The in-cluster broker keeps the cluster ID its volume was formatted with. If Kafka crash-loops on
  a cluster ID mismatch after an upgrade, add `--set kafka.clusterId=MkU3OEVBNTcwNTJENDM2Qk` (the ID
  of the earlier charts); it overrides the kept ConfigMap.
- Earlier charts kept `meshMonitoring.ingestTokens` in `axera-app-secret`, and Helm never removes
  those keys. To revoke one, remove it by hand, then restart Radar:
  `kubectl -n <ns> patch secret axera-app-secret --type=json -p '[{"op":"remove","path":"/data/MeshMonitoring__IngestTokens__<cluster>"}]'`
  and `kubectl -n <ns> rollout restart deploy radar`.

### From 1.x in namespace `axera`

3.0.0 reserves `axera` for the agents, so this is a new install plus a restore of the databases.
1.x has no Backup & Restore page; dump the databases by hand:

1. Dump both databases and keep a copy of the application Secret (`<db user>`: key
   `POSTGRES_USER` of the 1.x database Secret):

   ```bash
   kubectl -n axera exec postgres-app-0 -- pg_dump -Fc -U <db user> MicrosegmentationDB > app.dump
   kubectl -n axera exec postgres-radar-0 -- pg_dump -Fc -U <db user> AxeraRadarDB > radar.dump
   kubectl -n axera get secret axera-app-secret -o yaml > axera-app-secret.yaml
   ```

2. Create that Secret in the new namespace under another name (drop the metadata other than the
   name) and add any key of the [Secrets](#secrets) table it lacks, at least
   `Secrets__EncryptionKey` (`openssl rand -base64 32`). The encryption keys must stay the same to
   read the restored data.
3. Install this chart so that nothing writes into the empty databases:
   `--set secrets.existingSecrets.app=<copy> --set postgres.runMigrations=false
   --set licensing.trial.enabled=false` (no `--wait`: the application pods wait for the
   migrations). Wait until `postgres-app-0` and `postgres-radar-0` are Ready.
4. Restore each dump into its still-empty database, as the platform's database user
   (`postgres.user`, default `postgres`):

   ```bash
   kubectl -n axera-central exec -i postgres-app-0 -- pg_restore --no-owner --no-acl -U postgres -d MicrosegmentationDB < app.dump
   kubectl -n axera-central exec -i postgres-radar-0 -- pg_restore --no-owner --no-acl -U postgres -d AxeraRadarDB < radar.dump
   ```

5. `helm upgrade` with the same files plus `--set secrets.existingSecrets.app=<copy>` and without
   the two other overrides: the migration Jobs take the schema to this chart's version and the pods start.
6. Register the clusters again with the new integration token. Uninstall the 1.x release before
   installing axera-force into `axera`: a 1.x release that created namespace `axera` (its default)
   deletes it on uninstall, with anything installed there in the meantime.

With an external PostgreSQL, restore into new, empty databases before the first 3.x install.
Never restore over a database that 3.x has already migrated: the migrations then fail on tables
that exist.

## Uninstall

```bash
helm uninstall axera -n axera-central
```

Left behind on purpose: the three Secrets, ServiceAccount `axera-integration-sa` and its token
Secret `axera-sa-token`, PVC `axera-dp-keys`, the backup PVC the chart created, ConfigMap
`kafka-cluster-id`, any KafkaTopic it rendered, and (as with every StatefulSet) the PostgreSQL and
Kafka volumes `data-postgres-app-0`, `data-postgres-radar-0` and `data-kafka-0`, plus the local AI
model's volume (its name is kept from earlier charts). A reinstall with the same release name picks
them up. The pod of the last `helm test` stays as well. To remove everything:

```bash
kubectl -n axera-central delete pvc --all
kubectl delete namespace axera-central
```

## Troubleshooting

| Symptom | Cause |
|---|---|
| Pods Pending, "didn't match Pod's node affinity/selector" | no amd64 node (`global.archNodeSelector`) |
| PVCs Pending | no default StorageClass (RKE2): set `global.storageClass` |
| Install refused: "Replace every <<< FILL >>> placeholder" | a profile value left unfilled |
| Upgrade refused: "DATA TIER GUARD" | a values file left out of the command |
| Refused: "layout of an earlier chart" | a reused values file; the message names each new key |
| Upgrade refused: "This release owns namespace" | see [Upgrading](#upgrading) |
| UI times out on long pages behind Traefik | Traefik read timeout (above) |
| Agents on other nodes cannot reach Kafka | `networkPolicies.kafkaClients` |
| Packet capture answers 403 | the agent namespace did not exist at install: `helm upgrade` again |

Support: https://axerasecurity.com/support
