# axera-force

The Axera cluster agent for one Kubernetes cluster. It connects the cluster to a central Axera
platform: network flows and process events go to the platform's Kafka, and the platform talks to
the cluster's API with an integration identity this chart creates.

The chart installs, in namespace `axera`:

| Object | What it is |
|---|---|
| DaemonSet `axera-agent` (label `app=axera-agent`) | One pod per node: the eBPF flow agent, the flow pipeline, the process sensor, the shipper and an idle packet-capture sidecar. |
| Three ConfigMaps | The flow pipeline, process sensor and shipper configuration. |
| TracingPolicy `axera-force-egress-axera` + CRDs in `crds/` | The observe-only `tcp_connect` policy of the process sensor (CRDs v1.7.1). |
| ServiceAccount `axera-integration-sa`, Secret `axera-sa-token`, ClusterRoles `axera-integration-*-axera` | The identity you register in Axera (`integration.create`). The ServiceAccount and the token Secret are kept on `helm uninstall`; the ClusterRoles and bindings are removed. |
| Role `axera-capture-exec-agent` | Lets the registered identity exec into the agent pods, for packet capture in the `pcap-capture` sidecar. RBAC cannot narrow exec to one container, and the process sensor container runs as root with `SYS_ADMIN` in the host PID namespace, so **the registered token is equivalent to root on every node** (see [Security](#security)). |
| DaemonSet `axera-audit-forwarder` (opt-in) | Forwards selected Kubernetes API audit events to the central platform. |
| SecurityContextConstraints `axera-ebpf-axera` | OpenShift only. |

Container names are kept for compatibility with the Axera platform: `ebpf-agent` (flow agent),
`flowlogs-pipeline` (flow pipeline), `tetragon` (process sensor), `shipper`, `pcap-capture`.

## Supported distributions

`global.distribution` selects the defaults. `auto` (the default) detects the distribution during
`helm install` / `helm upgrade`; renders that cannot see the cluster (`helm template`, Argo CD)
silently fall back to `vanilla`: they show no release notes, so nothing warns.
**Always set `global.distribution` (and `podCIDR`) for offline renders.**

| Setting | `openshift` | `k3s` / `rke2` | `anthos` | `gke` | `vanilla` |
|---|---|---|---|---|---|
| OpenShift SCC (`createSCC: auto`) | yes | no | no | no | no |
| `podCIDR` default | read from the Network object (live install); **required** offline | 10.42.0.0/16, refused when a node's pod range lies outside it (live install); **required** offline | **required** | **required** | **required** |
| `serviceCIDR` default | read from the Network object (live install), else 172.30.0.0/16 | 10.43.0.0/16 | none (set it) | none (set it) | none (set it) |
| `flow.tcAttachMode` default | `any` | `any` | `tcx` (tc / any refused) | `tcx` with Dataplane V2 or offline, else `any` | `any` |
| CRI socket hint | none | /run/k3s/containerd/containerd.sock | /run/containerd/containerd.sock | /run/containerd/containerd.sock | none |
| AppArmor | n/a (SELinux) | unconfined for the eBPF containers and the capture sidecar (`appArmorProfile` on 1.30+, annotations before) | same | same | same |
| Pod network namespace access | off on OVN-Kubernetes / OpenShiftSDN | on | on | on | on |
| North-south ingress lane (`flow.ingress`) | allowed | refused | refused | refused | refused |
| Audit forwarder | `/var/log/kube-apiserver` | `auditForwarder.logDir` (profile sets it) | refused | refused | `auditForwarder.logDir` required |

`gke` is GKE Standard on Google Cloud: `auto` detects it from a kubelet version with `-gke.` on a Compute Engine
node (providerID `gce://`), so GKE on VMware and bare metal stay `anthos`, and RKE2, k3s or kubeadm on Compute
Engine keep their own distribution. Amazon EKS and Azure AKS run as `vanilla`; their profiles
(`values-eks.yaml`, `values-aks.yaml`) set what differs. None of the three has been tested on a cloud
account yet.

`profiles/values-<distribution>.yaml` holds only what differs for each distribution.

**Where the agent runs.** On Linux nodes only and, with `requireAmd64` (the default), amd64 nodes only:
the chart merges both into `nodeSelector`. It also adds to every required node term of `affinity` (one when
`affinity` sets none) the exclusion of Fargate (`eks.amazonaws.com/compute-type: fargate`) and
virtual-kubelet (`type: virtual-kubelet`) nodes, which never run a DaemonSet pod. Pods on Windows, arm64,
Fargate and virtual nodes are therefore not seen.

## Prerequisites

Check the cluster first with the OneBox bundle's preflight, which needs only bash and kubectl:
`./preflight.sh --cluster --context <name>` (in `deploy/Axera-OneBox/` of the Axera release). It
reports which nodes the agent can run on (Windows, arm64, Fargate, virtual-kubelet and GKE Autopilot nodes
cannot) and what enforces NetworkPolicy on the cluster, and warns when a managed cluster has no engine, where
policies are accepted and block nothing.

- Kubernetes 1.25 or later; Linux **amd64** nodes (the shipper and capture images are amd64-only,
  and `requireAmd64: true` keeps the agent off other nodes, unless `nodeSelector` names another
  `kubernetes.io/arch`). Kernel 5.8 or later with BTF
  (`/sys/kernel/btf/vmlinux`).
- Helm 3.12 or later.
- A central Axera platform, and its Kafka reachable from **every node** (the agent uses the host network,
  so the brokers see node IPs).
- The central platform must reach this cluster's API server (port 6443 on k3s / RKE2 / kubeadm).
- Free host ports on every node: 2055/TCP and 28080/TCP, and 28081-28084/TCP on the node IP with
  `metrics.enabled` (the default). Where something on the nodes already holds 2055 (another flow
  collector), set `flow.collectorPort` to a free port; the rest of this item then applies to that
  port. **2055/TCP is the flow pipeline's plaintext, unauthenticated
  ingest**: only the agent on the same node uses it (127.0.0.1), but it listens on every node address,
  and NetworkPolicy does not cover host-network pods. Block it from other hosts in the node or network
  firewall (for example an nftables / iptables INPUT rule that accepts 2055/TCP only from 127.0.0.1),
  or anyone who reaches a node can inject flow records that Axera files as this cluster's traffic.
  28080 needs no remote access (the kubelet probes it on the node); open 28081-28084 only to your
  Prometheus scrapers.
- Namespace `axera` with Pod Security `privileged`. The chart refuses any other namespace (the Axera API
  finds the agent and the integration identity only there):

  ```bash
  kubectl create namespace axera
  kubectl label namespace axera \
    pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=privileged \
    pod-security.kubernetes.io/warn=privileged
  ```

  On Rancher-managed clusters with a restricted PSA template, add `axera` to the template's exemptions
  (or have a user with the `updatepsa` right apply the labels).
- Do not install this chart on a cluster where the Axera operator already runs an agent (`AxeraForce`):
  both would own DaemonSet `axera-agent`.

## Connect to an existing Axera platform (agent only)

### 1. Kafka topics and ACLs

The agent writes to these topics. **Create them before installing**: the flow pipeline never creates
a topic, and records to a missing one are dropped.

| Topic | Content | When |
|---|---|---|
| `<clusterName>` | east-west flows | always |
| `<clusterName>-process` | process events | always |
| `external-flows` | egress flows, shared by every cluster | always (usually exists already) |
| `<clusterName>-dns` | DNS records | `flow.dnsVisibility: true` |
| `ingress-flows` | north-south ingress (OpenShift only) | `flow.ingress.enabled: true` |
| `intercluster-flows` (`submariner.topic`) | cross-cluster flows | `submariner` set |
| `<clusterName>-gpu` | GPU readings | a GPU reader runs (see [GPU reader](#gpu-reader)) |

The platform's own defaults are 3 partitions for the flow topic and 1 for the others, 2 h retention.
Example with the Kafka CLI (`admin.properties` holds your admin client's SASL/TLS settings):

```bash
B=kafka.example.com:9093; C=my-k3s
kafka-topics.sh --bootstrap-server $B --command-config admin.properties --create --topic $C --partitions 3 --config retention.ms=7200000
kafka-topics.sh --bootstrap-server $B --command-config admin.properties --create --topic $C-process --partitions 1 --config retention.ms=7200000
```

ACLs: the agent's Kafka user needs **Write** and **Describe** on its topics. The platform's user needs
**Read**, **Describe** and **DescribeConfigs** on them (DescribeConfigs lets the platform check each
topic's retention), and **Read** on consumer groups `axera-radar` (flow, external-flows, ingress and
intercluster topics), `axera-process` (process topics) and `axera-dns` (DNS topics):

```bash
kafka-acls.sh --bootstrap-server $B --command-config admin.properties --add \
  --allow-principal User:<agent user> --operation Write --operation Describe \
  --topic $C --topic $C-process --topic external-flows
kafka-acls.sh --bootstrap-server $B --command-config admin.properties --add \
  --allow-principal User:<platform user> --operation Read --operation Describe --operation DescribeConfigs \
  --topic $C --topic $C-process --topic external-flows
kafka-acls.sh --bootstrap-server $B --command-config admin.properties --add \
  --allow-principal User:<platform user> --operation Read \
  --group axera-radar --group axera-process
```

With `flow.dnsVisibility` add `--topic $C-dns` to the two topic commands and `--group axera-dns` to
the group command; with `flow.ingress.enabled` add `--topic ingress-flows`, and with `submariner`
`--topic intercluster-flows` (or your `submariner.topic`), to the two topic commands.

A cluster with a GPU reader also needs its GPU topic, which takes larger messages (one message per node,
at most 4 MiB), `--topic $C-gpu` in the two topic commands and `--group axera-gpu` in the group command:

```bash
kafka-topics.sh --bootstrap-server $B --command-config admin.properties --create --topic $C-gpu --partitions 1 --config retention.ms=3600000 --config max.message.bytes=4259840
```

The SASL mechanism must be **SCRAM-SHA-512**, PLAIN or **GSSAPI** (Kerberos): the flow pipeline cannot
log in with SCRAM-SHA-256, and the chart refuses it.

### 2. Tell the central platform to consume them

Add the cluster to the platform's Kafka topic configuration: `kafka.clusters: [<clusterName>]` in the
platform chart's values, or `spec.kafka.clusters` in the Axera custom resource of an operator-managed
platform (Axera derives `<c>`, `<c>-process`, `<c>-dns` and `<c>-gpu` and adds the shared topics), or the explicit
lists (`kafka.topics`, `kafka.processTopics` with `clusterName`, `kafka.dnsTopics`). With an external
broker the platform verifies the topics and lists any missing one, with the command that creates it,
under Settings > Integrations > Kafka Topics. In this convention mode the platform also consumes
`<clusterName>-dns` and the shared `ingress-flows` and `intercluster-flows` topics, so that page lists
each of them that does not exist. Create them (1 partition, 2 h retention), or ignore those entries
until you use DNS visibility, the OpenShift ingress lane or Submariner.

### 3. Create the Kafka Secrets

With `kafka.createSecret: false` (the default) you create the credentials yourself; the names and keys
are fixed:

```bash
kubectl -n axera create secret generic kafka-ca --from-file=ca.crt=./kafka-ca.crt
read -rs KAFKA_PW    # type the SASL password; it is not echoed
kubectl -n axera create secret generic kafka-sasl \
  --from-literal=username=<kafka user> --from-literal=password="$KAFKA_PW"
unset KAFKA_PW
```

`kafka-ca` is needed for `Ssl` / `SaslSsl` (skip it with `kafka.systemTrustStore: true` when the broker
certificate chains to a public CA), `kafka-sasl` for `SaslPlaintext` / `SaslSsl`. The agent reads them
only at start. **After rotating either Secret, restart the agent**:

```bash
kubectl -n axera rollout restart daemonset/axera-agent
```

`helm upgrade` rolls the pods by itself only when it can read the Secrets; `helm template` and GitOps
renders cannot, so add the restart to your rotation procedure there.

**Kafka over Kerberos** (`kafka.saslMechanism: Gssapi` with `SaslPlaintext` / `SaslSsl`): no `kafka-sasl`.
Put the agent's keytab in a Secret of your own and give the chart its principal and the realm's
`krb5.conf`:

```bash
kubectl -n axera create secret generic kafka-keytab --from-file=krb5.keytab=./axera-agent.keytab
```

```yaml
kafka:
  saslMechanism: Gssapi
  kerberos:
    principal: axera-agent@EXAMPLE.COM
    keytabSecret: kafka-keytab
    krb5Conf: |
      [libdefaults]
        default_realm = EXAMPLE.COM
      [realms]
        EXAMPLE.COM = { kdc = kdc.example.com }
```

The flow pipeline cannot log in with Kerberos, so every flow lane goes over OTLP to the shipper on
`127.0.0.1` (ports `kafka.kerberos.relayBasePort` and up, one per lane, five at most; the agent runs on
the host network, so keep that range free on the nodes) and the shipper writes it to the same topic with
the keytab. Each lane holds up to 8 MB in the shipper's input buffer plus `relayQueueMaxKbytes` (4096 KiB)
in its Kafka queue. With Gssapi the shipper's memory limit is `shipperKerberos.memoryLimit` (384Mi) unless
`resources.shipper` is set: with the broker down and every lane full the shipper needs about 300 MiB, and
192Mi was OOMKilled. Raising `relayQueueMaxKbytes` needs a matching raise of that limit. After rotating the keytab,
change `kafka.kerberos.keytabVersion` and upgrade, or restart the agent.

The flow pipeline uses only the **first** entry of `kafka.bootstrapServers` and discovers the other
brokers from its metadata; the shipper uses the whole list. Every node must reach every broker the
metadata advertises.

### 4. Install

See [Install per distribution](#install-per-distribution).

If the cluster was prepared with Axera's static integration manifest
(`axera-sa.yaml`, supplied with the Axera platform), `axera/axera-integration-sa` and `axera/axera-sa-token`
already exist and their token may already be registered in Axera. **Do not delete them** (that mints a
new token and breaks the registration); adopt them into the release before installing, and the chart
keeps the token:

```bash
kubectl -n axera label serviceaccount/axera-integration-sa secret/axera-sa-token \
  app.kubernetes.io/managed-by=Helm --overwrite
kubectl -n axera annotate serviceaccount/axera-integration-sa secret/axera-sa-token \
  meta.helm.sh/release-name=axera-force meta.helm.sh/release-namespace=axera --overwrite
```

The chart refuses to install over them otherwise, and prints these commands. The manifest's
unsuffixed ClusterRoles and Role `axera-capture-exec` can stay (harmless duplicates) or be deleted.
Alternatively keep the identity outside the chart with `integration.create: false`.

### 5. Register the cluster in Axera

In Axera: Settings > Integrations > Connections > Kubernetes Clusters > Manage Clusters > Add Cluster.

- **Cluster Name**: `clusterName` (exactly; Axera maps the flow topic to it).
- **Token**: read it yourself and paste it into the UI (never send it by e-mail or chat):

  ```bash
  kubectl -n axera get secret axera-sa-token -o jsonpath='{.data.token}' | base64 -d; echo
  ```

  The cluster CA, if your Axera version asks for it:
  `kubectl -n axera get secret axera-sa-token -o jsonpath='{.data.ca\.crt}' | base64 -d`
- **API URL**: the cluster's **direct** API server, reachable from the central platform's pods and
  passing WebSocket / streaming traffic (packet capture runs `exec` over it):
  - k3s: `https://<server node IP or VIP>:6443`. Not `https://127.0.0.1:6443` from your kubeconfig: from
    the platform that is its own node. Add a VIP or DNS name to the server certificate with
    `--tls-san` if it is not already there.
  - RKE2: `https://<server node IP or VIP>:6443`, or Rancher's Authorized Cluster Endpoint. Not the Rancher
    server URL: its proxy acts as a Rancher user and closes `exec` streams.
  - Anthos: the user cluster's control-plane VIP (the kubeconfig `server:`), not the Connect gateway.
  - OpenShift: `https://api.<cluster domain>:6443`.
  - kubeadm: the API server address or load balancer in your kubeconfig `server:`.

## Install per distribution

Add the repository once:

```bash
helm repo add axera https://axerasecurity.github.io/helm-charts
helm repo update
```

Every install needs the namespace and the Kafka Secrets above, plus `clusterName` and
`kafka.bootstrapServers` (and `podCIDR` on Anthos, GKE, EKS, AKS, vanilla Kubernetes and every offline
render). The profiles ship inside the chart; `helm pull axera/axera-force --untar`
gives you `axera-force/profiles/` and `axera-force/examples/`. For a platform whose in-cluster Kafka
takes agents from other clusters (the axera chart's `kafka.remoteAccess`), start from
`axera-force/examples/values-remote-bundled-kafka.yaml`: it lists each step on both clusters.

### k3s

```bash
helm install axera-force axera/axera-force -n axera \
  --set global.distribution=k3s \
  --set clusterName=my-k3s \
  --set kafka.bootstrapServers=kafka.example.com:9093
```

or `-f my-agent.yaml`, an edited copy of `axera-force/examples/values-k3s-external-kafka.yaml`
(a later `helm pull --untar` overwrites edits made inside the chart). With `podCIDR` empty a
live install takes the k3s default 10.42.0.0/16 and refuses to install when a node's pod range
(`kubectl get nodes -o jsonpath='{.items[*].spec.podCIDR}'`) lies outside it. Set `podCIDR` /
`serviceCIDR` if the cluster was started with other `--cluster-cidr` / `--service-cidr` values, and
always for offline renders (`helm template`, GitOps). The same holds for RKE2.

### RKE2 / Rancher

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-rke2.yaml \
  --set clusterName=my-rke2 --set kafka.bootstrapServers=kafka.example.com:9093
```

With the CIS profile, label (or exempt) namespace `axera` first. Rancher's Apps catalog works too:
add the repository under Apps > Repositories and set the same values.

### Anthos (GKE on VMware / bare metal)

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-anthos.yaml \
  --set clusterName=my-anthos --set kafka.bootstrapServers=kafka.example.com:9093 \
  --set podCIDR=192.168.0.0/16 --set serviceCIDR=10.96.0.0/20 \
  --set localNetworkCIDR=10.0.0.0/8
```

`podCIDR` is required (read it from the user cluster configuration). The chart default
`localNetworkCIDR` (192.168.0.0/16) equals Anthos' usual pod CIDR and is refused: set your corporate
range. `flow.tcAttachMode` defaults to `tcx` on Anthos (the profile sets it too) so the flow agent
never touches Dataplane V2's TC programs, and `tc` / `any` are refused there, offline renders included;
nodes whose kernel has no TCX (older than 6.6) then capture no flows. The audit forwarder is not
supported on Anthos.

### GKE Standard

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-gke.yaml \
  --set clusterName=my-gke --set kafka.bootstrapServers=kafka.example.com:9093 \
  --set podCIDR=<clusterIpv4Cidr> --set serviceCIDR=<servicesIpv4Cidr>
```

Read both ranges with `gcloud container clusters describe <cluster> --location <location>`. With
Dataplane V2 (DaemonSet `kube-system/anetd`) `flow.tcAttachMode` is `tcx`, so the flow agent never
touches its TC programs, and `tc` / `any` are refused at install; nodes whose kernel has no TCX (older
than 6.6) then capture no flows. An offline render cannot see the cluster and also takes `tcx`; for a
cluster on the legacy dataplane set `flow.tcAttachMode: any`. NetworkPolicy is enforced only with
Dataplane V2 or network policy enforcement on. GKE Autopilot refuses the agent's privileged pods. The
audit forwarder is not supported on GKE.

### Amazon EKS

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-eks.yaml \
  --set clusterName=my-eks --set kafka.bootstrapServers=kafka.example.com:9093 \
  --set podCIDR=<pod subnets> --set serviceCIDR=<serviceIpv4Cidr>
```

With the Amazon VPC CNI pods take VPC addresses: set `podCIDR` (and `extraPodCIDRs`) to the subnets that
hold them. When the VPC CNI's network policy agent is on (`--enable-network-policy=true` in DaemonSet
`kube-system/aws-node`), the chart refuses `flow.tcAttachMode` `tc` and `any` at install, because legacy
TC mode would remove the agent's programs and NetworkPolicy would stop being enforced: set
`flow.tcAttachMode: tcx`. Fargate pods are not seen.

### Azure AKS

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-aks.yaml \
  --set clusterName=my-aks --set kafka.bootstrapServers=kafka.example.com:9093 \
  --set podCIDR=<podCidr> --set serviceCIDR=<serviceCidr>
```

Read both with `az aks show -g <group> -n <cluster> --query networkProfile`. With Azure CNI powered by
Cilium the chart refuses `tc` / `any` at install (it finds DaemonSet `kube-system/cilium`): set
`flow.tcAttachMode: tcx`. Windows node pools and virtual nodes get no agent pod.

### Vanilla Kubernetes (kubeadm)

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-vanilla.yaml \
  --set clusterName=my-cluster --set kafka.bootstrapServers=kafka.example.com:9093 \
  --set podCIDR=10.244.0.0/16 --set serviceCIDR=10.96.0.0/12
```

`podCIDR` is the kubeadm `--pod-network-cidr`. With Calico on 192.168.0.0/16, set `localNetworkCIDR` to
your corporate range. With an eBPF CNI that attaches TC programs, set `flow.tcAttachMode: tcx`.

### OpenShift

```bash
helm install axera-force axera/axera-force -n axera \
  -f axera-force/profiles/values-openshift.yaml \
  --set clusterName=my-ocp --set kafka.bootstrapServers=kafka.example.com:9093
```

The chart creates SecurityContextConstraints `axera-ebpf-axera`. A live install reads the pod and
Service networks from the Network object (`oc get network.config cluster -o yaml`); an offline render
(GitOps) must set `podCIDR` (and `serviceCIDR` when it is not 172.30.0.0/16).

"Apply from Axera" in Settings > Integrations > Ingress & Load Balancers needs an opt-in grant on the
IngressControllers: set `integration.ingressLoggingApply.enabled: true` (and list them in
`integration.ingressLoggingApply.ingressControllers`, default `[default]`). Without it Axera shows the
patch to copy and apply yourself.

## Main values

| Key | Default | Meaning |
|---|---|---|
| `global.distribution` | `auto` | `openshift`, `k3s`, `rke2`, `anthos`, `vanilla`; see the table above. |
| `clusterName` | `""` | **Required.** Registered cluster name and flow topic. |
| `podCIDR`, `serviceCIDR`, `extraPodCIDRs` | read or checked on a live install; required offline | In-cluster ranges (labelled ClusterSubnet). |
| `localNetworkCIDR`, `extraLocalNetworkCIDRs` | `192.168.0.0/16` | Corporate ranges (labelled LocalNetwork); must not lie inside an in-cluster range. |
| `kafka.bootstrapServers` | `""` | **Required.** `host:port` of the central Kafka. |
| `kafka.securityProtocol` / `saslMechanism` | `SaslSsl` / `ScramSha512` | `Plaintext`, `Ssl`, `SaslPlaintext`, `SaslSsl` / `ScramSha512`, `Plain`, `Gssapi`. |
| `kafka.kerberos.*` | `principal`, `keytabSecret`, `krb5Conf` empty; `serviceName: kafka`, `keytabKey: krb5.keytab`, `relayBasePort: 28110`, `relayQueueMaxKbytes: 4096` | Gssapi only: the agent's Kerberos identity and the shipper's flow-lane relay (see [3. Create the Kafka Secrets](#3-create-the-kafka-secrets)). |
| `kafka.createSecret` | `false` | `false`: you create `kafka-ca` and `kafka-sasl`. |
| `kafka.systemTrustStore` | `false` | Trust the broker through the images' public CA bundle (no `kafka-ca`). |
| `flow.collectorPort` | `2055` | Node port the flow pipeline receives the flow agent's records on (127.0.0.1). Move it where 2055 is taken on the nodes; not 28080 or a `metrics` port. |
| `flow.cacheMaxFlows` | `50000` | Flows the agent's kernel table holds on a node (1000 to 1000000). It is emptied every 5 seconds, so the default is about 10,000 flow records a second per node; a TCP connection is normally two. A full table never touches the traffic: new flows are left out of that interval and counted in `ebpf_agent_dropped_flows_total` (reason `CannotCreateFlowsHashMap`). Raise it on clusters where that counter grows. It takes memory only for the flows it holds. |
| `flow.tcAttachMode` | `""` (`tcx` on Anthos, `any` elsewhere) | `any`, `tcx`, `tc`. Use `tcx` with an eBPF CNI (see below). |
| `flow.dnsVisibility`, `flow.udp`, `flow.enablePktDrops` | `false`, `true`, `false` | Flow lanes. |
| `flow.connectionNames` | `false` | Name each new TCP connection from its first payload: TLS server name, a proxy's CONNECT host, the AI path class of a plain-HTTP request, JA3/JA4 (never the bytes). Needs `flowAgentFix` and `flowPipelineFix`'s images: on, the default images swap; another `images.flowAgent` or `images.flowPipeline` is refused unless it is that build from a mirror. |
| `process.observe.*`, `process.execExport` | application namespaces, `false` | What the process sensor ships. |
| `process.aiSignals` | `false` | Report which processes open GPU devices, model files and credential files: a second policy (`axera-force-files-<namespace>`, one file-open hook, at most one event per process and file every five minutes) and the shipper's file branch; the file's kind and name only, never its contents. Needs `process.installTracingPolicy`. Off, the chart renders exactly what 2.4.0 renders. |
| `gpu.enabled`, `gpu.namespace` | `false`, `""` | Install the GPU reader, and the namespace of the DCGM exporters it reads (see [GPU reader](#gpu-reader)). |
| `gpu.intervalSeconds`, `gpu.exporter.*`, `gpu.resources` | `30`; `scheme: http`, `port: 9400`, `path: /metrics`, `selector: app=nvidia-dcgm-exporter`; small | How the exporters are read (`https` with `caConfigMap` or `skipTLS`), and the reader's resources. |
| `images.*` | pinned by digest | `flowAgent`, `flowPipeline`, `processSensor`, `shipper`, `capture`, `gpuReader`, `auditForwarder`. |
| `flowAgentFix.*`, `flowPipelineFix.*` | the fixed images | With `flow.enableDnsTracking` or `flow.connectionNames` on, the default `images.flowAgent` runs as this rebuild (whole DNS names), and the default `images.flowPipeline` follows it. |
| `sensorPolicyFilterFix.*` | the fix image | With a CRI socket hint in effect, the default `images.processSensor` runs as this rebuild instead (see 2.1.1 to 2.2.0). |
| `shipperKerberos.*` | the Kerberos shipper image | With `kafka.saslMechanism: Gssapi`, the default `images.shipper` runs as this build (fluent-bit plus the GSSAPI plugin) instead (see 2.2.0 to 2.3.0). |
| `consoleLink.url` | `""` | OpenShift only: "Axera Console" in this cluster's console application menu (section "Axera"), opening the central console at this https address. Empty: no link. |
| `imagePullSecrets` | `[]` | For a private mirror. |
| `requireAmd64` | `true` | Schedule on amd64 nodes only. A `kubernetes.io/arch` in `nodeSelector` wins. |
| `capture.enabled`, `capture.integrationNamespaces` | `true`, `[]` | Packet capture and who may exec. |
| `integration.create`, `integration.leastPrivilege` | `true`, `false` | The integration identity and its optional grants (see [Security](#security)). |
| `integration.ingressLoggingApply.enabled` | `false` | OpenShift: let Axera patch the router access logging. |
| `integration.monitoringView.enabled` | `true` | OpenShift: bind the read-only `cluster-monitoring-view`, for GPU metrics. |
| `updateStrategy` | `{}` | `type: OnDelete`, or `maxUnavailable` (integer, or a percentage such as `"10%"`). |
| `createSCC` | `auto` | OpenShift SCC. |
| `metrics.enabled` | `true` | Prometheus endpoints (PodMonitor when the Prometheus Operator is present). |
| `resources.*`, `resourceDefaults.*` | small requests | Per container: `flowAgent`, `flowPipeline`, `processSensor`, `btfCheck`, `shipper`, `capture`. |
| `auditForwarder.*` | disabled | See below. |

`values.yaml` documents every key; `values.schema.json` validates them.

**`flow.tcAttachMode`.** `tcx` (kernel 6.6+) attaches beside any other TC program. `tc`, and `any` on a
kernel without TCX, use the legacy clsact qdisc, which **replaces an existing clsact qdisc and removes
the TC programs a CNI attached there**. Flannel (k3s), Canal (RKE2 default), plain Calico,
OVN-Kubernetes and OpenShiftSDN attach none, so `any` is safe there. With an eBPF CNI (Anthos Dataplane
V2, Calico in eBPF mode and similar) use `tcx`. What the chart detects and refuses `tc` / `any` for:

- in every render, offline included: `global.distribution: anthos`, and an API server that serves
  `cilium.io/v2` (Argo CD passes the cluster's API versions to its renders);
- at `helm install` / `helm upgrade` only: DaemonSet `anetd` or `cilium` in `kube-system` (or `cilium`
  in namespace `cilium`), an OpenShift `networkType` of that eBPF CNI, and Calico's eBPF dataplane
  (Installation `default` with `linuxDataplane: BPF`, or FelixConfiguration `default` with
  `bpfEnabled: true`).

Nothing else is detected: with another eBPF CNI, or an offline render of one the list above does not
cover, set `flow.tcAttachMode: tcx` yourself.

## Security

What the registered integration token (Secret `axera-sa-token`, long-lived, stored in the central
platform's database) can do with the defaults:

- **Root on every node.** Role `axera-capture-exec-agent` lets it exec into any pod in namespace `axera`
  (RBAC cannot narrow exec to the capture sidecar), and the agent pod's process sensor container runs
  as root with `SYS_ADMIN` and `SYS_PTRACE` in the host PID namespace. `capture.enabled: false` removes
  the grant (and packet capture).
- **ClusterRole `axera-integration-extended`**: service-mesh routing writes, cluster-wide `pods/log`,
  update and delete of any Namespace.
- **ClusterRole `axera-integration-agent-deploy`**: lets Axera install another agent from its UI
  (DaemonSet, RBAC and SCC create), which is also root on a node. Not needed with this chart.

`integration.leastPrivilege: true` leaves out the last two (pod logs are then read only through Roles in
`integration.podLogsNamespaces`); together with `capture.enabled: false` it is the minimum. The agent's
own ServiceAccount (`axera-agent`) is read-only and has no exec grant. Keep the collector port
(`flow.collectorPort`, 2055/TCP by default) firewalled (see Prerequisites). In the full shape the platform chart grants the same exec on its own (Role
`axera-capture-exec-<platform namespace>` in `axera`, see below), so `capture.enabled: false` here
does not remove it: also set `integration.namespacedRoles: never` on the platform.

The GPU reader has its own ServiceAccount (`axera-gpu-reader`), which may only list the pods of the GPU
Operator's namespace.

The [audit forwarder](#audit-forwarder-optional), where enabled, has its own ServiceAccount
(`axera-audit-forwarder`). It does not call the Kubernetes API: no ServiceAccount token is mounted in its pod, and on
OpenShift the only right of that account is the use of its SCC. What it sends with, the shared internal token or this
cluster's audit-ingest token, comes from a Secret. It runs as root, because the
API server keeps its audit log as root's own file, but not privileged: one host directory mounted read-only, no
host namespace, a read-only root filesystem, the runtime's default seccomp profile, and no capability on
OpenShift (`DAC_OVERRIDE` elsewhere, where the log may belong to another user). On OpenShift it has its own SCC,
`axera-audit-forwarder-<namespace>`; with `createSCC: false` it is bound to the built-in privileged SCC, as
before 2.7.0.

## Full shape: the platform runs on this same cluster

The platform already created its own `axera-integration-sa` in its namespace and registers that one.
Do not create a second identity; grant capture to the platform's:

```yaml
integration:
  create: false
capture:
  integrationNamespaces: [<platform namespace>]
```

With the platform's in-cluster Kafka (`kafka.bootstrapServers: kafka.<platform namespace>.svc.cluster.local:9092`,
`kafka.securityProtocol: Plaintext`) skip the topic, ACL and Secret steps above: that broker has no
users or ACLs, and the platform creates the agent's topics there from its `kafka.clusters`, which
must include `clusterName`. The install notes treat a broker as the platform's own only with all of
these together: plaintext, a `kafka.<namespace>` address, `integration.create: false` and that
namespace in `capture.integrationNamespaces`. A plaintext broker of your own, even a Service called
`kafka`, is not the platform's: create its topics first, as above.

When namespace `axera` existed at the platform's install (or upgrade), the platform chart has already
rendered Role `axera-capture-exec-<platform namespace>` there with the same grant, so
`capture.integrationNamespaces` only duplicates it; it matters when the platform runs with
`integration.namespacedRoles: never`. Revoking capture on this shape needs both: `capture.enabled:
false` here and `integration.namespacedRoles: never` on the platform.

With a GPU reader, set `networkPolicies.kafkaClients.gpuReaderNamespaces: [axera]` on the platform: the
reader does not use the host network as the agent does, so the platform's Kafka admits it only by that list.

## GPU reader

Off by default. On a cluster with NVIDIA GPUs, `gpu.enabled: true` installs one small Deployment,
`axera-gpu-reader`. It reads the DCGM exporter of every node over HTTP and writes the cards' counters (utilisation, memory, temperature, power, errors), and which
pod holds each card, to `<clusterName>-gpu`. It never sees a workload's data. It may list the pods of the GPU
Operator's namespace and nothing else on the cluster.

- **Where it runs.** With `gpu.enabled: true`, `helm install` and `helm upgrade` look for the GPU Operator's `ClusterPolicy`
  (`nvidia.com/v1`) and take the namespace it names. With nothing to read from, Helm refuses the install or upgrade
  and says why: install the GPU Operator first, or leave `gpu.enabled` false. A DCGM exporter without the GPU
  Operator: set `gpu.namespace` (and `gpu.exporter.selector` where its pods have other labels).
- **The installing user** needs `list` on `clusterpolicies.nvidia.com` where the GPU Operator is installed
  (cluster-admin has it); without it Helm refuses the install or upgrade and names that resource. Setting
  `gpu.namespace` makes the lookup unnecessary.
- **GitOps and `helm template`** cannot look: they need `gpu.namespace` too, and refuse to render without it.
- **Kafka.** Create the topic and the ACLs first (see [1. Kafka topics and ACLs](#1-kafka-topics-and-acls)).
  The reader logs in with the agent's own Secrets.
- **Exporters over HTTPS**: `gpu.exporter.scheme: https` with `gpu.exporter.caConfigMap` (a ConfigMap in
  namespace `axera` with the CA under key `ca.crt`), or `gpu.exporter.skipTLS: true`.

`kubectl -n axera get deployment axera-gpu-reader` shows it ready once its messages reach Kafka, so
`helm upgrade --wait` waits for that too.

## Audit forwarder (optional)

`auditForwarder.enabled: true` runs a DaemonSet on the control-plane nodes that reads the API server's
`audit.log`, keeps only policy changes (NetworkPolicy, AdminNetworkPolicy, mesh security policies), RBAC
binding writes, `exec` / `attach` into pods, secret listing and anonymous access, and posts them to the
central platform. Where it posts decides the credential (2.2.0; the central Axera must be 19.10.0 or
newer):

- **Central Axera on another cluster:** `https://<central host>/api/ingest/audit`, with THIS cluster's
  own audit-ingest token. The platform's internal token never leaves its cluster: any other off-cluster
  target renders no forwarder (the release notes say why).
- **Central Axera on this cluster:** its `api` Service in-cluster,
  `http://api.<platform namespace>.svc:8080/api/Internal/Audit`, with the platform's internal token
  (`internalToken`). The platform's `networkPolicies.apiClients.namespaces` must list `axera`.

```yaml
auditForwarder:
  enabled: true
  targetUri: https://<central host>/api/ingest/audit
  ingestToken:
    secretName: axera-audit-ingest-token         # key: token (default)
  logDir: /var/lib/rancher/k3s/server/logs     # k3s; RKE2: /var/lib/rancher/rke2/server/logs
  caCert: ""                                   # PEM of the central host's CA, if private
```

The token: register this cluster in the central Axera first, then mint its token as a user who may edit
cluster registrations, `POST /api/SetupThirdParty/<registration id>/audit-ingest-token` on the central
API (the answer shows the `axai_…` token once; the console has no screen for it yet). Every event the
token posts is filed under that registration. Put it in a Secret of this namespace before the install:

```bash
kubectl -n axera create secret generic axera-audit-ingest-token --from-literal=token=<axai_… token>
```

A new mint stops the previous token at once; after replacing the Secret's value, run
`kubectl -n axera rollout restart ds/axera-audit-forwarder` (the forwarder reads it only at start).

The central host's `/api/ingest/audit`:

- Central from the `axera` chart on OpenShift: set `routes.api.enabled: true` and `routes.api.host`
  there (a Route for that one path), then use `https://<routes.api.host>/api/ingest/audit`.
- Operator-installed central (operator 3.0.0+): `spec.routes.api` publishes the same path; use
  `https://<that Route's host>/api/ingest/audit`.
- Central from the `axera` chart behind an Ingress or Istio: set `expose.auditIngest.enabled: true`
  there (one exact-path rule on the UI host, and the matching NetworkPolicy), then use
  `https://<expose.frontend.host>/api/ingest/audit`.
- Any other central behind an Ingress: expose only the path `/api/ingest/audit` to Service `api`,
  port 8080, in the platform namespace, and let the ingress controller reach the `api` pods on 8080.
  A minimal Ingress:

  ```yaml
  apiVersion: networking.k8s.io/v1
  kind: Ingress
  metadata:
    name: axera-audit-ingest
    namespace: <platform namespace>
  spec:
    rules:
      - host: <audit host>
        http:
          paths:
            - path: /api/ingest/audit
              pathType: Exact
              backend:
                service: { name: api, port: { number: 8080 } }
    tls:
      - hosts: [<audit host>]
  ```

The release notes print how to read the HTTP answers the forwarder gets.

The API server must write `audit.log` into `logDir` on the control-plane nodes, with a policy that logs
the kept resources. Policy and binding writes need level **RequestResponse** (the bodies show what
changed); `exec`, `attach` and secrets need only Metadata (never log Secret bodies; the forwarder never
forwards them). Merge these rules into your policy, above its catch-all rule:

```yaml
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages: ["RequestReceived"]
rules:
  - level: RequestResponse
    verbs: ["create", "update", "patch", "delete"]
    resources:
      - group: networking.k8s.io
        resources: ["networkpolicies"]
      - group: policy.networking.k8s.io
        resources: ["adminnetworkpolicies", "baselineadminnetworkpolicies"]
      - group: security.istio.io
        resources: ["authorizationpolicies", "peerauthentications", "requestauthentications"]
      - group: rbac.authorization.k8s.io
        resources: ["clusterrolebindings", "rolebindings"]
  - level: Metadata
    resources:
      - group: ""
        resources: ["pods/exec", "pods/attach", "secrets"]
      - group: rbac.authorization.k8s.io
        resources: ["clusterroles", "roles", "clusterrolebindings", "rolebindings"]
  - level: None
```

**k3s** does not audit by default. On every server node, save the policy as
`/var/lib/rancher/k3s/server/audit.yaml`, then:

```bash
sudo mkdir -p -m 700 /var/lib/rancher/k3s/server/logs
sudo tee -a /etc/rancher/k3s/config.yaml >/dev/null <<'EOF'
kube-apiserver-arg:
  - audit-log-path=/var/lib/rancher/k3s/server/logs/audit.log
  - audit-policy-file=/var/lib/rancher/k3s/server/audit.yaml
  - audit-log-maxage=7
  - audit-log-maxbackup=5
  - audit-log-maxsize=100
EOF
sudo systemctl restart k3s
```

(If `config.yaml` already has `kube-apiserver-arg`, add the lines to that list instead.)

**RKE2** writes `/var/lib/rancher/rke2/server/logs/audit.log` only with `profile: cis` or
`audit-policy-file` set, and its default policy logs nothing: set `audit-policy-file` in
`/etc/rancher/rke2/config.yaml` to a policy with the rules above and restart `rke2-server`.

**kubeadm**: set `--audit-policy-file` and `--audit-log-path=<dir>/audit.log` on the API server (mount
both into its static pod) and set `auditForwarder.logDir: <dir>`. The file must be named `audit.log`.

## Upgrade

Keep your settings in a values file and pass it on every upgrade:

```bash
helm upgrade axera-force axera/axera-force -n axera -f my-values.yaml
```

**Do not use `--reuse-values`**: it keeps the previous chart's defaults, including its image digests,
so the agent is not upgraded (or runs old images under new configuration). With Helm 3.14 or later,
`--reset-then-reuse-values` is the safe alternative.

Helm never upgrades or deletes `crds/`. When a chart release moves to a newer process sensor, apply its
CRDs first (Helm created them, so their fields belong to the `helm` field manager):

```bash
helm pull axera/axera-force --version <new version> --untar
kubectl apply --server-side --force-conflicts -f axera-force/crds/
```

Renders without cluster access (GitOps) must carry `global.distribution` and `podCIDR`, and
`--include-crds` for the CRDs.

### 2.7.0 to 2.8.0

- Released with Axera 19.19.0. Upgrade the platform first, then the agents.
- The agent pods restart once, node after node: the settings of the flow agent, the flow pipeline and the shipper change. The
  images and the CRDs stay as they are, so there is no CRD step.
- What waits on a node while Kafka is away is now bounded in flows, whatever the size of the node: 200 messages of at most
  500 flows, then 12 more readings of the flow table, about a minute. Past that the agent leaves out whole readings and
  counts them in `ebpf_agent_dropped_flows_total`. It never touches the traffic itself.
- The audit forwarder, where enabled, keeps its batch while the API restarts, instead of dropping it after five tries: 500
  tries at most 30 seconds apart, two to four hours. Its pods restart once.
- Axera now tells a container's own programs from those that a person's session or a health check starts, also for the program
  the container began with. A program that was started by a probe no longer hides the application's own start of the same
  program.

### 2.6.0 to 2.7.0

- Released with Axera 19.18.0.
- The connections inside the cluster of Jobs, CronJobs, DeploymentConfigs, ReplicationControllers and pods of
  their own reach Axera too, from and to them; before, only those of Deployments, StatefulSets and DaemonSets did
  (connections that leave the cluster were always kept for every pod). The flow pipeline's configuration changes, so
  the upgrade restarts the agent pods once. The other agent images and the CRDs do not change, so there is no CRD step.
- The flow agent's kernel table holds 50,000 flows per node instead of 5,000 (`flow.cacheMaxFlows`), so a busy node leaves
  out fewer new connections: none as long as it has under 50,000 flows in five seconds. The agent takes more memory only
  where there are more flows; to keep the old size set `flow.cacheMaxFlows: 5000`.
- OpenShift with Kafka over Kerberos (`kafka.saslMechanism: Gssapi`): the chart's SCC now allows the `emptyDir` volume that
  holds the shipper's ticket cache. Before, OpenShift refused the agent pods with this chart's own SCC. With an SCC you
  created yourself, add `emptyDir` to its `volumes`.
- The audit forwarder, where enabled, no longer runs privileged (see [Security](#security)). On OpenShift the
  upgrade creates the SCC `axera-audit-forwarder-<namespace>` with its Role and RoleBinding and removes the
  ClusterRoleBinding `<namespace>-audit-forwarder-scc` to the built-in privileged SCC. Its pods restart once. Helm 3
  reports success even when it could not remove an object, so check that
  `kubectl get clusterrolebinding <namespace>-audit-forwarder-scc` answers `NotFound`, and delete the binding if it is
  still there. With `createSCC: false` that binding stays.
- The agent stays off nodes that run no DaemonSet pod: AWS Fargate and virtual-kubelet nodes. Before, its pods
  waited there as Pending for ever. An `affinity` of your own stays and gets this rule too.
- New distribution `gke` (GKE Standard), detected from the nodes (a `-gke.` kubelet on Compute Engine). A GKE cluster that 2.6.0 detected as
  `anthos` is now `gke`: its `flow.tcAttachMode` stays `tcx` under Dataplane V2 and becomes `any` on the legacy
  dataplane; an explicit `global.distribution: anthos` keeps the old behaviour.
- New profiles for GKE, EKS and AKS. At install, `flow.tcAttachMode` `tc` and `any` are now also refused where the
  Amazon VPC CNI network policy agent is on.
- New, off by default: the [GPU reader](#gpu-reader). The upgrade installs nothing of it. To use it on a cluster with a
  GPU Operator, first create the topic `<clusterName>-gpu` and give the agent's Kafka user Write and Describe on it
  (see [1. Kafka topics and ACLs](#1-kafka-topics-and-acls)); on the platform's own Kafka the platform creates
  the topic (with `kafka.topicProvisioning.mode: Create`, its default there). When the platform runs on this same cluster, upgrade it first with
  `networkPolicies.kafkaClients.gpuReaderNamespaces: [axera]`. Then set `gpu.enabled: true`. A CI account with narrow
  rights also needs `list` on `clusterpolicies.nvidia.com` for it, or `gpu.namespace` set: then `get` on that one
  namespace is enough.
- The integration identity gets two reads for GPU metrics on OpenShift: `get` on
  `ingresses.config.openshift.io`, and the ClusterRoleBinding `axera-integration-monitoring-view-<namespace>`
  to OpenShift's own `cluster-monitoring-view`. `integration.monitoringView.enabled: false` leaves the binding
  out. The upgrade adds them; nothing has to be registered again.
- The restart of the agent pods restarts the process sensor too. Once the platform runs 19.18.0, Axera recognises
  programs that keep running by the names it already has, as far as its records allow: upgrade the platform first. With
  `updateStrategy.type: OnDelete` the pods keep the old configuration until you delete them.
- What a process policy of Axera reported or stopped always reaches the platform now. Before, the report could be left out when
  another policy matched the same connection first, above all after a restart of the agent. Upgrade the agent on every node
  before you set a binary-block to Enforce: Axera 19.18.0 holds Enforce as long as a node runs an older agent.
- The integration role gets the platform chart's reads: `inferencepools`, `inferencemodels` and `rayclusters`, and the seven kinds a
  virtual patch reads (`replicationcontrollers`, `endpointslices`, `runtimeclasses`, the two webhook configurations, `apiservices`,
  `deploymentconfigs`).
- New: `images.gpuReader`, for a mirror: the full reference with its digest. The platform chart's registry settings don't
  reach this chart. It is the one new image, used only with `gpu.enabled: true`; the others are those of 2.6.0.
- With Kerberos the reader's pod holds a second container that relays to Kafka (requests 10m CPU and 48Mi, limit 128Mi
  memory), beside the reader's own 20m CPU and 64Mi (limit 256Mi).

### 2.5.0 to 2.6.0

- Released with Axera 19.17.0. The agent images and the CRDs do not change, so there is no CRD step.
  With the defaults no pod changes: the agent pods do not restart.
- New, off by default: `integration.routeWrite.enabled` lets the platform's virtual patches write an
  OpenShift Route's source allowlist on this cluster: ClusterRole and ClusterRoleBinding
  `axera-integration-route-write-<namespace>`, `patch` on routes for the integration account. Off, the
  integration RBAC renders as in 2.5.0.
- Agents can reach a platform's Kafka through an OpenShift Route on 443 (`examples/values-remote-bundled-kafka.yaml`).

### 2.4.0 to 2.5.0

- Released with Axera 19.16.0. The agent images and the CRDs do not change, so there is no CRD step.
  With `process.aiSignals` off (the default) no pod changes: the agent pods do not restart.
- New, off by default: `process.aiSignals` reports which processes open GPU devices, model files and
  credential files (see "Main values"); it needs `process.installTracingPolicy`. On, it adds the
  policy `axera-force-files-<namespace>` and the shipper's file branch, so the agent pods restart
  once.

### 2.3.0 to 2.4.0

- Whole DNS names: with `flow.enableDnsTracking` on (the default) and the default `images.flowAgent`,
  the flow agent runs `quay.io/axera/flow-agent:v1.11.3-axera2` (`flowAgentFix`), the same upstream
  release, patched: DNS names reach Axera whole instead of cut at 31 bytes, and a DNS answer keeps its
  name. The flow pipeline follows the agent: with the default `images.flowPipeline` it runs
  `quay.io/axera/axera-flowlogs-pipeline:v1.11.5-axera2` (`flowPipelineFix`), rebuilt to keep the
  whole names when it decodes them. Mirror both for air-gapped installs.
- A custom `images.flowAgent`, a mirror of the stock image included, is kept as given, and so is the
  flow pipeline beside it: DNS names stay cut. From a private mirror, point `images.flowAgent` and
  `images.flowPipeline` at your copies of the two images above, or keep them on your copies of the
  stock images and set `replaces` in `flowAgentFix` and `flowPipelineFix` to those same references and
  `image` to your copies of the fixed ones.
- New optional `flow.connectionNames` (default `false`): the flow agent also reads the first payload of
  each new TCP connection and keeps only names, never the bytes. The TLS server name, a proxy's CONNECT
  host and the AI path class of a plain-HTTP request reach Axera on the east-west and egress lanes, the
  JA3/JA4 fingerprints on the egress lane. Calls through an HTTP proxy or made without a DNS lookup are
  then named. On, the stock images swap to the two above even with DNS tracking off, and any other
  `images.flowAgent` or `images.flowPipeline` fails the render unless it is that build from a mirror
  (the same last path segment and tag, or the same digest). Turning it on restarts the agent pods once.
  Off, the chart renders none of it.
- The process sensor's events now carry each process's start time (`process.start_time`), so Axera
  judges a process that was already running when the sensor started by its own start time.
- A container runtime's per-container monitor (CRI-O, Podman), whose cgroup carries the ID of the
  container it monitors, is no longer taken for a process of that container. The shipper now checks
  each new process the sensor names a pod for against the process's own cgroup. When that cgroup is no
  container's (such a monitor, or the host's), every event of the process says so, and Axera leaves
  the process out of the workload's processes. A cgroup the check cannot place leaves the sensor's
  answer as it was.
- The upgrade restarts the agent pods once on every cluster: the process sensor's export list and the
  shipper's configuration change, and with DNS tracking on and the default images, so do the flow
  agent and pipeline images. No other agent image changes: the process sensor's image stays the same,
  so there is no CRD step. The audit forwarder, where enabled, does not restart.
- Upgrade the platform to axera 3.5.0 first: Axera 19.15.0 is the version that reads the connection
  names and the process start times.

### 2.2.0 to 2.3.0

- Kafka over Kerberos: `kafka.saslMechanism: Gssapi` with `kafka.kerberos.*` (see
  [3. Create the Kafka Secrets](#3-create-the-kafka-secrets)). The flow lanes then reach Kafka through
  the shipper, whose memory limit defaults to `shipperKerberos.memoryLimit` (384Mi) unless
  `resources.shipper` is set; raise it together with `relayQueueMaxKbytes`. Other mechanisms render
  exactly as in 2.2.0 (shipper limit 192Mi), so the upgrade restarts no agent pod.
- With Gssapi and the default `images.shipper`, the shipper runs `quay.io/axera/fluent-bit:4.2.8-axera-krb1`
  (`shipperKerberos`): the same fluent-bit with only the GSSAPI plugin, which the stock image lacks. Mirror
  it for air-gapped installs. A custom `images.shipper` is kept as given and must carry the plugin.
- OpenShift: `consoleLink.url` (empty by default) adds "Axera Console" to the console's application menu,
  opening the central console. The installing user needs permission to create ConsoleLinks.

### 2.1.1 to 2.2.0

- Audit forwarder (Axera 19.10.0 or newer on the central side): a target on another cluster must be
  `https://<central host>/api/ingest/audit`, with this cluster's own audit-ingest token in a Secret
  (`auditForwarder.ingestToken.secretName`); the platform's internal token is rendered only for a target
  on this cluster (a bare Service name, `*.svc` or `*.svc.cluster.local`). A 2.1 configuration that posts
  the internal token to another cluster's `/api/Internal/Audit` renders no forwarder: the upgrade removes
  it and its Secret and prints why. To restore it, mint the token on the central Axera, create the
  Secret and upgrade with the new `targetUri` (see [Audit forwarder](#audit-forwarder-optional)).
  Forwarders that post in-cluster keep working as before.
- Process sensor: where the sensor's cgroup id map is on (a CRI socket hint in effect: k3s, RKE2 and
  Anthos by default, or `process.criSocket`) and `images.processSensor` is the chart's default, the
  agent runs `quay.io/axera/process-sensor:v1.7.1-axera-pf1` (`sensorPolicyFilterFix`): the same
  upstream v1.7.1 with only its BPF objects rebuilt, so podSelector policies (process enforcement, NDR
  containment) fire on nodes whose runtime puts a container's processes in a child cgroup. Mirror it
  for air-gapped installs. A custom `images.processSensor` is kept as given.
- With the chart's own SCC (`createSCC`) or off OpenShift the process sensor adds `IPC_LOCK` (its
  per-CPU perf rings on nodes with many CPUs), and the SCC allows it.
- The agent pods restart once where the sensor image or its capabilities change (above). On OpenShift
  with an SCC you created yourself and no CRI socket hint, nothing in them changes and they keep running.

### 2.1.0 to 2.1.1

- The flow pipeline's egress lane carries the packet-translation fields (`xlat_src_addr`,
  `xlat_src_port`, `xlat_dst_addr`, `xlat_dst_port`). With `flow.enablePktTranslation: true` (the
  default), the console can show the address and port each external connection left the cluster with
  (an EgressIP or the node's own address) and, when the destination was translated, where it went.
  Axera 19.9.0 or later reads them (the destination from 19.11.0). Connections from before the
  upgrade stay "not recorded".
- No value, image or RBAC changes. The flow pipeline's configuration changes, so the upgrade restarts
  the agent pods once.

### 2.0.0 to 2.1.0

- New optional `flow.collectorPort` (default 2055, as before).
- The integration ClusterRole may create, update and delete OVN `egressfirewalls`, for the console's
  Egress Rules > Apply (it still keeps rules it did not write). `integration.create: false` installs are
  not affected.
- The images and the configuration of the agent are unchanged, so the upgrade restarts no agent pod.

### Upgrading from the 1.1.1 package

Chart 2.0.0 renamed or removed several keys of the 1.1.1 package (`global.platform` is now
`global.distribution`; the image keys, the per-container `resources` keys, `capture.image`,
`auditForwarder.image` and `podSecurityContext` changed), so the old values do not pass this chart's
schema. Do not carry them over: start a new values file from `profiles/values-<distribution>.yaml`
and `values.yaml` with your `clusterName`, `podCIDR`, `localNetworkCIDR`, Kafka and audit forwarder
settings (`helm get values axera-force -n axera -o yaml` shows the old ones), leave the images at the
chart's pinned defaults (or set the new `images.*` keys for a mirror), then upgrade with `-f`.

## Uninstall

```bash
helm uninstall axera-force -n axera
```

Kept on purpose: the CRDs (`tracingpolicies`, `tracingpoliciesnamespaced`, `podinfo` in `cilium.io`),
and ServiceAccount `axera-integration-sa` with Secret `axera-sa-token`. Your Secrets `kafka-ca` and
`kafka-sasl` stay too. On each node the process sensor's export directory (the `export-logs` hostPath
of DaemonSet `axera-agent`, under `/var/run`) keeps its last events until the node reboots or you
delete it. The integration ClusterRoles, their bindings and the capture Role are removed, so the
registered token has no permissions until you reinstall. A reinstall with the same release name
(`axera-force`) in namespace `axera` adopts the kept objects and the token stays registered in Axera. To reinstall under another release name, first run
`kubectl -n axera annotate serviceaccount/axera-integration-sa secret/axera-sa-token
meta.helm.sh/release-name=<new name> --overwrite` (the chart refuses otherwise and prints the commands).
To remove everything, after removing the cluster from Axera:

```bash
kubectl -n axera delete secret axera-sa-token kafka-ca kafka-sasl --ignore-not-found
kubectl -n axera delete serviceaccount axera-integration-sa --ignore-not-found
kubectl delete namespace axera
# only if nothing else on the cluster uses these CRDs:
kubectl delete crd tracingpolicies.cilium.io tracingpoliciesnamespaced.cilium.io podinfo.cilium.io
```

## Troubleshooting

The agent pods stay `Running` and ready when the broker refuses them (TLS, login, ACL, missing topic):
those errors show only in the logs of the flow pipeline container (flows) and the `shipper` container
(process events); see [Container names](#axera-force).

| Symptom | Cause and fix |
|---|---|
| Pods stay `Init:0/1` (`ContainerCreating`), events `MountVolume.SetUp failed ... secret "kafka-ca" not found` | `kafka-ca` or `kafka-sasl` is missing: `kubectl -n axera describe pod -l app=axera-agent`. The pods start by themselves once the Secrets exist. |
| `rollout status` succeeds but no agent pod exists (`DESIRED 0`) | No node matches the agent's node selector. With `requireAmd64: true` the nodes must be amd64: `kubectl get nodes -L kubernetes.io/arch`. |
| `shipper` in `CreateContainerConfigError` (`couldn't find key username in Secret axera/kafka-sasl`), the flow pipeline container crash-looping (`open /etc/kafka-sasl/username: no such file or directory`) | `kafka-sasl` lacks the key `username` (or `password`). A user Secret copied from a Kafka operator often holds only `password`: create `kafka-sasl` with both keys. |
| Flow pipeline logs `x509: certificate signed by unknown authority`, shipper logs `SSL handshake failed ... certificate verify failed` | `kafka-ca` does not hold the CA that signed the broker certificate. Put the issuing CA (with an intermediate CA, the chain up to the root) in `ca.crt`, or set `kafka.systemTrustStore: true` when a public CA signed it. `x509: certificate is valid for ..., not ...`: `kafka.bootstrapServers` and the brokers' advertised names must be names in the broker certificate. |
| `violates PodSecurity` | Label namespace `axera` privileged (Prerequisites). |
| No agent pod on some nodes | `requireAmd64` keeps it off non-amd64 nodes; check `nodeSelector` / `tolerations`. |
| `exec format error`, `no match for platform in manifest` | An amd64-only image on an arm64 node: keep `requireAmd64: true`. |
| `ebpf-agent` fails with `/var/run/netns ... is not a shared or slave mount` | The node's `/var/run` is not a shared mount (nodes running inside containers, such as k3d). Set `flow.podNetnsAttach: false`. |
| Flow pipeline logs `Unknown Topic Or Partition`, shipper logs `Unknown partition` / `Unknown topic` | Create the topics. The agent resumes by itself once they exist. |
| Shipper logs `SASL authentication error: Authentication failed ... invalid credentials` | Wrong user or password, a user without a SCRAM-SHA-512 credential, or a trailing newline in `kafka-sasl`. A trailing newline fails only the shipper (the flow pipeline trims it), so flows arrive and process events do not. Re-create the Secret with `--from-literal`. |
| No flows on a node | `kubectl -n axera logs ds/axera-agent -c ebpf-agent` (flow agent) and `-c flowlogs-pipeline` (flow pipeline). With `tcAttachMode: tcx` the node needs kernel 6.6+. |
| No process events | `kubectl -n axera logs ds/axera-agent -c tetragon` (process sensor) and `-c shipper`. |
| Packet capture answers 403 | The registered identity has no exec grant: `capture.integrationNamespaces` (full shape) or `integration.create`. |
| `axera-gpu-reader` runs but is not ready | Nothing it wrote reached Kafka within three intervals: `kubectl -n axera logs deploy/axera-gpu-reader`. A missing `<clusterName>-gpu` topic, a missing ACL, a topic with a smaller `max.message.bytes`, or, with the platform on this cluster, `networkPolicies.kafkaClients.gpuReaderNamespaces` without `axera`. |
| Install fails with a namespace message | The chart installs only into `axera`. |
| `helm template` asks for `podCIDR` or renders for vanilla | Set `global.distribution` and `podCIDR` (offline renders cannot read the cluster). |
| Install refuses: a node's pod range lies outside the pod CIDR | The k3s / RKE2 cluster was started with another `--cluster-cidr`: set `podCIDR` (and `serviceCIDR`). |
| Install refuses: `axera-integration-sa` / `axera-sa-token` belong to no release | Adopt them with the printed commands (see [Install](#4-install)); never delete them. |
| `btf-check` logs `ERROR: /sys/kernel/btf/vmlinux not found` | The node's kernel has no BTF (`CONFIG_DEBUG_INFO_BTF=y`, kernel 5.8+): the flow agent and the process sensor cannot start there. |
| Render fails: `images.flowPipeline ... is the legacy Axera flow pipeline build` | That mirrored image cannot read this chart's configuration: mirror the chart's default `images.flowPipeline`. |
| Audit forwarder answers HTTP 404 or 503 (the series whose name ends in `http_client_responses_total`, with `status="404"`, on its metrics port 9598) | `targetUri` does not reach the audit ingest path: point it at the api Route / Ingress for `/api/ingest/audit` (see [Audit forwarder](#audit-forwarder-optional)). |
| Audit forwarder answers HTTP 401 | Off-cluster target: the token in `auditForwarder.ingestToken` is not this cluster's, or was rotated or revoked (mint a new one, update the Secret, restart the DaemonSet). In-cluster target: wrong `auditForwarder.internalToken`. |
| `helm upgrade` printed "NO audit forwarder was rendered" | `auditForwarder.targetUri` is off this cluster but not `https://<host>/api/ingest/audit`, or `auditForwarder.ingestToken.secretName` is empty (see [Audit forwarder](#audit-forwarder-optional)). |

## Licensing

Axera counts a cluster's licensed nodes by the label `node-role.kubernetes.io/worker`. OpenShift sets
it; k3s, RKE2, Anthos and kubeadm nodes do not carry it by default. Label the nodes that run your
workloads:

```bash
kubectl label node <node> node-role.kubernetes.io/worker=
```
