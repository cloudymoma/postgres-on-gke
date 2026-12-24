# postgres-on-gke

Deploy, manage, and scale a production-grade, highly-available PostgreSQL
cluster on Google Kubernetes Engine, using the
[CloudNativePG](https://cloudnative-pg.io) operator. Modeled after
[elasticsearch-cn/elastic-on-gke](https://github.com/elasticsearch-cn/elastic-on-gke):
the operator does the hard stateful lifecycle work, while this repo wraps it
with hardened GKE provisioning, topology presets, storage tuning, backups,
load balancing, alerting, and load testing.

**Stack** (pinned in `config.sh`):

| Component | Version |
|---|---|
| CloudNativePG operator | 1.30.0 (2 HA replicas) |
| Barman Cloud plugin (backups) | 0.14.0 |
| cert-manager (plugin prerequisite) | v1.21.1 |
| PostgreSQL image | `ghcr.io/cloudnative-pg/postgresql:18.6` |

## Architecture

- **Demo**: zonal GKE cluster, 1 Postgres instance, no backups. For kicking tires.
- **Production**: regional GKE cluster in `us-central1` across 3 zones on the
  `STABLE` release channel with Dataplane V2 (eBPF), Shielded Nodes, a
  **dedicated custom VPC (`MTU 8896` jumbo frames) + Private GKE Nodes + Cloud
  NAT** (zero public IPs on worker nodes, Private Google Access, TCP
  `9443`/`10250` control-plane webhook firewall, optional
  `MASTER_AUTHORIZED_CIDRS`), and a **dedicated least-privilege node service
  account** (`roles/container.defaultNodeServiceAccount` +
  `roles/artifactregistry.reader`):
  - **Isolated system node pool** (`e2-standard-2`, 1/zone, gVNIC + tuned TCP
    sysctls): runs `kube-system`, `cert-manager`, CNPG operator, Barman
    controller, PgBouncer (`rw` / `ro`), and `pgstress`.
  - **Dedicated PostgreSQL node pool** (`pg-nodes`, `c4-highmem-4`, 1/zone,
    tainted `dedicated=postgres:NoSchedule`, labeled `workload=postgres`):
    5th Gen Intel Xeon Emerald Rapids + Titanium I/O engine, gVNIC, kubelet
    `cpuManagerPolicy=static`, 7 GiB pre-allocated 2 MiB HugePages, THP
    disabled, and tuned `vm.dirty_*` / TCP buffer & backlog sysctls.
  - **Storage**: dedicated `hyperdisk-pg-data` (20,000 IOPS / 250 MiB/s) and
    `hyperdisk-pg-wal` (15,000 IOPS / 150 MiB/s, 64 GiB WAL volume)
    StorageClasses with `reclaimPolicy: Retain`, `mountOptions: [noatime]`, and
    optional CMEK (`DISK_KMS_KEY`).
  - **PostgreSQL 18**: 1 primary + 2 streaming replicas (Guaranteed QoS with
    3 pinned vCPUs + 7 GiB `hugepages-2Mi` + `pg-high-priority` PriorityClass),
    strict 1-per-node and 1-per-zone placement, quorum synchronous replication
    (`method: any, number: 1, dataDurability: preferred`), short
    `smartShutdownTimeout: 15` (prevents idle pooled connections from stalling
    failover), builtin `C.UTF-8` locale, PG 18 AIO workers with `256kB`/`1MB`
    I/O combining, proactive `bgwriter`, `zstd` WAL compression,
    `pg_stat_statements`, and TCP keepalives tuned below GCP ILB's 600s idle
    timeout.
  - **Backups**: continuous parallel `zstd` WAL archiving + daily `lz4` base
    backups to GCS via Workload Identity (`objectAdmin` + `legacyBucketReader`,
    Public Access Prevention + Object Versioning + optional bucket retention &
    `GCS_KMS_KEY` CMEK).
  - **Networking**: regional internal TCP load balancers (`l4-regional-internal`
    with L4 ILB subsetting, `externalTrafficPolicy: Local`, and RFC 1918
    `loadBalancerSourceRanges`) for read-write and read-only traffic, hardened
    PgBouncer (`rw` and optional `ro`) with PDB, prepared-statement support,
    and `verify-full` TLS SANs, plus optional Dataplane V2 Ingress
    `NetworkPolicy` (`./bin/pg.sh netpol`).
  - **Maintenance**: GKE node auto-upgrades confined to a daily >=4h window
    (default 02:00–06:00 UTC, `MAINTENANCE_START` / `MAINTENANCE_END` in
    `config.sh`), with `max_surge=1, max_unavailable=0`.

The operator creates three ClusterIP services automatically:
`<cluster>-rw` (primary), `<cluster>-ro` (replicas), `<cluster>-r` (any).

## Prerequisites

- `gcloud`, `kubectl`, `envsubst` (part of gettext), `curl`, `make`
- A GCP project with the GKE, Compute Engine, IAM, Cloud Storage, and Cloud
  Monitoring APIs enabled, IAM permission to create a VPC/NAT/firewall and node
  service account (`pg-gke-nodes`), and quota for two `e2-standard-2` VMs (demo)
  or three `e2-standard-2` + three `c4-highmem-4` VMs plus Hyperdisk Balanced
  (production)

## Quickstart (demo)

```bash
gcloud config set project <your-project>
make init_demo            # ≈ ./bin/demo.sh up  (takes ~10 min)
./bin/pg.sh psql          # interactive psql on the primary
./bin/demo.sh clean       # tear down
```

## Production walkthrough

> Production DB nodes boot from `BOOT_DISK_TYPE` (default `hyperdisk-balanced`;
> C4 cannot boot from PD). If you change `MACHINE_TYPE` to a family without
> Hyperdisk (N2, E2), set `BOOT_DISK_TYPE=pd-balanced` **and** change
> `storageClass` in `templates/pg.prod.yml` / `pg.restore.yml` (e.g. to
> `standard-rwo`): the data and WAL disks are Hyperdisk too. To pin three
> specific zones (e.g. to steer around a zonal C4 stockout), set
> `NODE_LOCATIONS=us-central1-a,us-central1-b,us-central1-c` (or
> `node_locations` in `terraform/gcp/`).

Edit `config.sh` (or export overrides), then:

```bash
make init_prod
```

which is equivalent to:

```bash
./bin/gke.sh create           # dedicated VPC/NAT + least-privilege Node SA + Private GKE (system + pg-nodes)
./bin/cnpg.sh install         # cert-manager + CNPG operator (2x HA) + Barman plugin (1 replica)
./bin/gcs_backup.sh setup     # GCS bucket (PAP + Versioning) + GSA + Workload Identity
./bin/pg.sh deploy prod       # Hyperdisk StorageClasses + ObjectStore + 3-instance Cluster
./bin/lb.sh deploy            # regional internal LBs (Local policy, RFC 1918 source ranges)
./bin/monitoring.sh setup     # Managed Prometheus scraping + Cloud Monitoring alerts
```

Get credentials for the auto-created `app` database:

```bash
./bin/pg.sh password
```

## Day-2 operations

### Scale reads (horizontal)

```bash
./bin/pg.sh scale 5           # adds streaming replicas; -ro service spreads reads
```

Note: `templates/pg.prod.yml` pins Postgres pods to `workload=postgres` nodes,
enforces host anti-affinity (`kubernetes.io/hostname: required`), and requires
balanced zone spread (`whenUnsatisfiable: DoNotSchedule` across `cnpg.io/podRole: instance`).
To scale beyond 3 instances, scale the `pg-nodes` pool first (`./bin/gke.sh scale 2` = 6 DB nodes)
so new instances land on dedicated nodes; `pg.sh scale` checks Ready DB nodes
and refuses otherwise. Scaling down prompts for cluster-name confirmation
(override with `FORCE_SCALE=1` in non-interactive automation).

### Scale up (vertical)

Edit `resources`/`storage` in `templates/pg.prod.yml` and re-apply
(`./bin/pg.sh deploy prod`). The operator restarts replicas first, then
switches over to an updated replica (`primaryUpdateMethod: switchover`) —
writes pause for a few seconds. Don't change `PG_IMAGE` and
`postgresql.parameters` in the same apply; the operator rejects that. The
rollout starts after `deploy` returns; follow it with `./bin/pg.sh status`.
Storage can only grow, and online only if the storage class allows volume
expansion (`hyperdisk-pg-data` and `hyperdisk-pg-wal` both do). When growing
`shared_buffers`, increase `hugepage_size2m` in `templates/gke-pg-node-config.yaml`
(and Terraform) alongside `hugepages-2Mi` in `templates/pg.prod.yml`.

### Scale GKE DB nodes

```bash
./bin/gke.sh scale 2          # DB nodes per zone (targets PG_NODE_POOL=pg-nodes)
```

Works identically for clusters created via `bin/gke.sh` or `terraform/gcp/`.

### Connection pooling

```bash
./bin/pg.sh pooler            # read-write PgBouncer at <cluster>-pooler-rw:5432
./bin/pg.sh pooler ro         # optional read-only PgBouncer at <cluster>-pooler-ro:5432
./bin/pg.sh pooler all        # deploy both rw and ro poolers
```

Each pooler runs 2 PgBouncer pods on the isolated system pool (gVNIC + tuned
TCP sysctls) with explicit CPU/memory requests and limits, a
`PodDisruptionBudget` (`minAvailable: 1`), zone spread,
`max_prepared_statements: "200"`, `max_db_connections: "80"`, and TCP
keepalives. The read-only pooler (`templates/pooler-ro.yml`) uses a shorter
`server_lifetime: "300"` so connections rebalance quickly across newly scaled
replicas. `templates/pg.prod.yml` adds both `<cluster>-pooler-rw*` and
`<cluster>-pooler-ro*` to `spec.certificates.serverAltDNSNames`, so clients can
connect through either pooler with `sslmode=verify-full` against the
`<cluster>-ca` secret. (If you add or change `serverAltDNSNames` on an existing
cluster, delete `secret/<cluster>-server` to regenerate the certificate and run
`kubectl -n pg rollout restart deploy/<cluster>-pooler-rw` / `-ro` so PgBouncer
loads the updated cert.) Transaction pooling still means session state (`SET`,
session advisory locks, `LISTEN`) is not reliable across transactions.

> **Zone-local read routing tip (multi-zone cost & latency optimization):**
> When application pods are evenly distributed across all 3 zones, you can
> reduce cross-zone read latency and inter-zone egress charges by enabling
> Kubernetes `trafficDistribution: PreferSameZone` (GKE 1.36+ GA; `PreferClose`
> on GKE 1.31–1.35) on a custom read-only Service, and L4 Internal LB Zonal
> Affinity (GKE 1.36+ GA) on `<cluster>-lb-ro`. Only enable this when client
> traffic is balanced across zones so a single zone's replica does not become a
> hotspot.

> **VPC MTU 8896 note:** `pg-gke-vpc` defaults to `VPC_MTU=8896` (jumbo frames)
> for lower CPU overhead on WAL replication and bulk reads. Changing VPC MTU
> later requires stopping/recreating all nodes, so if external clients connect
> over 1500-MTU links (Cloud VPN, Interconnect, or peered 1460-MTU VPCs),
> ensure firewalls do not drop ICMP Fragmentation Needed (PMTUD), or set
> `VPC_MTU=1460` (`vpc_mtu = 1460` in Terraform) before creating the cluster.

### Backups & point-in-time recovery

WAL archiving uses parallel `zstd` (`maxParallel: 4`) and base backups use
parallel `lz4` (`jobs: 4`); the first base backup is taken right after deploy
and then daily at 07:00 UTC, outside the maintenance window
(`templates/backup.yml`, 30-day retention). The bucket enforces Public Access
Prevention and keeps deleted objects for 35 more days (Object Versioning).
Set `GCS_LOCATION=NAM4` (or `US`) for dual-/multi-region DR and
`GCS_RETENTION_DAYS=7` to block premature deletion even by `objectAdmin`. On demand:

```bash
./bin/pg.sh backup
```

Restore creates a *new* 3-instance cluster from GCS (never in-place), next to
the original, complete with its own daily `ScheduledBackup`. Add DB nodes first
and verify `storage.size` in `templates/pg.restore.yml` is >= the source cluster:

```bash
./bin/gke.sh scale 2                                    # 6 DB nodes: room for both clusters
PG_CLUSTER=pg-main-restored ./bin/gcs_backup.sh setup   # WI binding for the new cluster
source ./config.sh && render templates/pg.restore.yml | kubectl apply -f -
```

Set `recoveryTarget.targetTime` in `templates/pg.restore.yml` for PITR.

### Upgrades

- **Postgres minor** (e.g. 18.6 → 18.7): bump the pinned tag in `PG_IMAGE`
  (`config.sh`), re-run `./bin/pg.sh deploy prod`. Rolling update, replicas
  first, then a switchover. Keep the tag pinned to a minor: a floating tag
  like `:18` lets rescheduled pods silently pull a newer minor.
- **Postgres major**: CloudNativePG supports offline in-place major upgrades
  (bump the image major version — read the release notes first), or
  blue/green via a new cluster bootstrapped from a backup.
- **Operator / backup plugin**: bump versions in `config.sh`, re-run
  `./bin/cnpg.sh install` (optionally setting `CERT_MANAGER_SHA256`,
  `CNPG_SHA256`, `BARMAN_PLUGIN_SHA256` for manifest digest verification).
  This triggers a rolling restart of every Postgres pod ending in a switchover
  (seconds of write downtime), so do it in a quiet period.

### Monitoring & alerts

`./bin/monitoring.sh setup` (part of `make init_prod`) makes Google Managed
Prometheus scrape both the CloudNativePG exporter (`:9187`) and PgBouncer
(`rw` & `ro`, `:9127`), and creates ten cluster-scoped Cloud Monitoring alert
policies (`templates/alerts/`):

| Alert | Severity | Fires when |
|---|---|---|
| cluster availability degraded | critical | healthy instance count `< PG_INSTANCES`, or all instance metrics absent for 2 min |
| WAL archiving failing | critical | the last archive attempt to GCS failed, for 5 min |
| WAL volume over 80% | critical | `pg_wal` exceeds 80% of actual `walStorage` capacity |
| XID wraparound risk | critical | any database `age(datfrozenxid)` > 1,000,000,000 |
| no base backup in 26h | error | the last successful base backup is older than 26h, or none exists |
| volume over 80% | error | any data/WAL volume of an instance is > 80% full |
| primary failover or switchover detected | warning | PostgreSQL `timeline_id` increments |
| connection pool near max_connections | warning | backends > 85% of `max_connections` for 5 min |
| replica lagging or not streaming | warning | lag > 5 min, or a replica has no WAL receiver |
| PgBouncer clients waiting | warning | clients queued in PgBouncer (`rw` or `ro`) for > 5 min |

Set `ALERT_EMAIL=you@example.com` before `setup` to create/reuse an email
channel and attach it to both new and already-existing policies. To update alert
expressions on existing policies, run `./bin/monitoring.sh clean` then `setup`.
Metrics show up in Metrics Explorer under the `cnpg_` prefix.

### Failover

Automatic. Test it:

```bash
primary=$(kubectl -n pg get cluster pg-main -o jsonpath='{.status.currentPrimary}')
kubectl -n pg delete pod "$primary"   # a replica is promoted in seconds
./bin/pg.sh status
```

### NetworkPolicy (optional)

Dataplane V2 is enabled by default. Apply Ingress-only `NetworkPolicy` rules
(`templates/networkpolicy.yml`) to restrict port `5432` while preserving CNPG
operator control (`:8000`), intra-cluster replication, PgBouncer, `pgstress`,
Google Managed Prometheus scraping (`gmp-system` `:9187`/`:9127`), and GCP LB
health checks:

```bash
# Default: only same-namespace peers/PgBouncer/pgstress + CNPG + GMP
./bin/pg.sh netpol

# Also allow specific app namespaces and/or external VPC client subnets (via ILB)
NETPOL_APP_NAMESPACES="app,orders" NETPOL_CLIENT_CIDRS="10.30.0.0/16" ./bin/pg.sh netpol

# Remove policies
./bin/pg.sh netpol delete
```

Set `ENABLE_NETPOL=1` to apply automatically during `./bin/pg.sh deploy prod`.
Avoid passing broad CIDRs like `10.0.0.0/8` in `NETPOL_CLIENT_CIDRS`, because
they overlap `PODS_CIDR` (`10.21.0.0/16`) and would allow pods from other
namespaces; use `NETPOL_APP_NAMESPACES` for in-cluster workloads.

### CMEK encryption (optional)

By default, disks and GCS use Google-managed AES-256 encryption. To enforce
Cloud KMS Customer-Managed Encryption Keys (CMEK), pre-create your regional KMS
key(s), grant `roles/cloudkms.cryptoKeyEncrypterDecrypter` to the required GCP
Service Agents, and pass the full key IDs before provisioning (this repo never
auto-creates KMS KeyRings because they cannot be deleted in GCP):

- **Node boot disks & Hyperdisk data/WAL** (`BOOT_DISK_KMS_KEY`, `DISK_KMS_KEY`,
  key location must match `REGION`): grant on the key to
  `service-<PROJECT_NUMBER>@compute-system.iam.gserviceaccount.com`.
- **GCS backups** (`GCS_KMS_KEY`, key location must match `GCS_LOCATION`):
  grant on the key to
  `service-<PROJECT_NUMBER>@gs-project-accounts.iam.gserviceaccount.com`.

```bash
export BOOT_DISK_KMS_KEY="projects/<p>/locations/us-central1/keyRings/<r>/cryptoKeys/<k>"
export DISK_KMS_KEY="$BOOT_DISK_KMS_KEY"
export GCS_KMS_KEY="projects/<p>/locations/us-central1/keyRings/<r>/cryptoKeys/<k>"
make init_prod
```

### Safe teardown

Production teardown commands (`./bin/pg.sh destroy`, `./bin/gke.sh delete` /
`make clean_prod`, and `./bin/gcs_backup.sh clean`) require typing the resource
name to confirm. `FORCE_DELETE=1` skips confirmation for `pg.sh destroy` and
`gke.sh delete` in non-interactive automation (`gcs_backup.sh clean` always
prompts to protect backups).

Because `hyperdisk-pg-data` and `hyperdisk-pg-wal` use `reclaimPolicy: Retain`,
deleting a `Cluster` or running `make clean_prod` alone leaves the underlying
Hyperdisk volumes, Cloud Monitoring alert policies, and GCS backups intact.
For a complete billing-clean teardown, run in order:

```bash
./bin/lb.sh delete             # remove internal LBs and wait for GCP rules on the VPC to clear
./bin/monitoring.sh clean      # delete this cluster's 10 alert policies + PodMonitoring
./bin/pg.sh netpol delete      # optional: remove NetworkPolicies if applied
./bin/pg.sh destroy            # delete Cluster (also delete rw/ro Poolers if deployed)
# Manually delete retained PVs and underlying GCE Hyperdisk disks if unneeded
make clean_prod                # delete GKE cluster, dedicated VPC/NAT/firewall, and managed node SA
./bin/gcs_backup.sh clean      # optional: permanently delete GCS bucket + backup GSA
```

## Before production

1. **Verify QoS & HugePages** after `make init_prod`: confirm every Postgres pod
   has `qosClass: Guaranteed` (`kubectl -n pg get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.qosClass}{"\n"}{end}'`)
   and `SHOW huge_pages_status;` reports `on`.
2. **Attach alerting email**: run `ALERT_EMAIL=you@example.com ./bin/monitoring.sh setup`,
   confirm `cnpg_collector_up` and `cnpg_pg_xid_age` have data in Metrics
   Explorer, and confirm the backup alert clears once the first base backup finishes.
3. **Decide what this repo leaves to you**:
   - *Control plane access*: worker nodes are private (`PRIVATE_NODES=1`) on a
     dedicated VPC with Cloud NAT and a least-privilege node SA. When
     `MASTER_AUTHORIZED_CIDRS` is unset, `bin/gke.sh` passes
     `--no-enable-master-authorized-networks` so authenticated `kubectl` works
     out of the box; in production, set `MASTER_AUTHORIZED_CIDRS` (or
     `master_authorized_cidr_blocks` / `enable_private_endpoint = true` in
     Terraform with a VPC bastion/VPN) to restrict control-plane reachability.
   - *In-cluster traffic isolation*: apply `./bin/pg.sh netpol` with your
     `NETPOL_APP_NAMESPACES` and `NETPOL_CLIENT_CIDRS` (or set `ENABLE_NETPOL=1`).
   - *CMEK*: set `DISK_KMS_KEY`, `BOOT_DISK_KMS_KEY`, and `GCS_KMS_KEY` (or
     Terraform `boot_disk_kms_key` / `backup_bucket_kms_key`) when compliance
     requires customer-managed keys.
   - *Synchronous durability trade-off*: `templates/pg.prod.yml` defaults to
     quorum sync with `dataDurability: preferred` (RPO=0 when healthy; degrades
     to async if all replicas fail so writes keep flowing). Change to `required`
     for strict RPO=0 at the cost of write availability, or remove `synchronous`
     for pure async lowest latency.
   - *Region loss & backup immutability*: set `GCS_LOCATION=NAM4` (or `US`) and
     `GCS_RETENTION_DAYS=7` (plus GCS Bucket Lock) when running `gcs_backup.sh setup`
     or via Terraform variables `backup_bucket_location` / `backup_retention_days`.

## Load / stress testing

`stress/` holds **pgstress**, a multi-threaded Go load generator that runs as
a Job on the isolated system pool (using `PGSSLMODE=verify-full` against CNPG's
cluster CA) and produces a self-contained HTML report (client throughput /
latency / errors plus `pg_stat_*` server metrics).

```bash
cd stress && ./run.sh build && ./run.sh grant
./run.sh run scenarios/tpcb.yaml            # scale 100 (~1.5 GB), CPU/WAL/sync benchmark
./run.sh run scenarios/tpcb-io-heavy.yaml   # scale 500 (~7.5 GB > shared_buffers), Hyperdisk I/O
../bin/gke.sh scale 2 && ../bin/pg.sh scale 5
./run.sh run scenarios/read-heavy.yaml
./run.sh report out/*/results.json          # overlay runs in one report
```

See `stress/README.md`.

## Terraform (optional)

`terraform/gcp/` creates the same GCP resources as `./bin/gke.sh create` +
`./bin/gcs_backup.sh setup` (dedicated custom VPC with `MTU 8896` + subnet with
Private Google Access + Cloud Router/NAT + CNPG/cert-manager webhook firewall,
least-privilege node SA, Private GKE cluster with Dataplane V2, L4 ILB
subsetting, Shielded Nodes, `STABLE` channel, tuned `system-pool` with gVNIC +
TCP sysctls + tuned/tainted `pg-nodes`, hardened backup bucket with
PAP/Versioning/optional retention & CMEK, GSA with `objectAdmin` +
`legacyBucketReader`, and Workload Identity binding). Keep its variables
aligned with `config.sh` (`region`, `node_locations`, `cluster_name`,
`vpc_mtu`, `subnet_cidr`, `pods_cidr`, `services_cidr`,
`master_ipv4_cidr_block`, `enable_private_endpoint`,
`master_authorized_cidr_blocks`, `release_channel`, `machine_type`,
`boot_disk_type`, `boot_disk_kms_key`, `nodes_per_zone`, `pg_hugepage_size_2m`,
`system_machine_type`, `system_nodes_per_zone`, `backup_bucket_location`,
`backup_retention_days`, `backup_bucket_kms_key`, `pg_namespace`,
`pg_cluster_name`, `maintenance_start/end`). Then continue with the scripts:

```bash
cd terraform/gcp && terraform init && terraform apply -var project_id=<your-project> && cd ../..
./bin/gke.sh credentials
./bin/cnpg.sh install
./bin/pg.sh deploy prod
./bin/lb.sh deploy
./bin/monitoring.sh setup
```

The cluster has `deletion_protection = true`: to tear it down, set it to
`false` and `terraform apply` before `terraform destroy`. The bucket has
`force_destroy = false`, so backups survive.

## Repo structure

```
config.sh              # single place for project, region, versions, pools, names
bin/
  demo.sh              # one-command PoC (up / status / clean)
  gke.sh               # Dedicated VPC/NAT + least-privilege Node SA + Private GKE create / scale / delete
  cnpg.sh              # operator (2x HA) + backup plugin (1 replica) install (SSA, optional SHA-256)
  pg.sh                # deploy / status / password / psql / scale / backup / pooler / netpol / destroy
  gcs_backup.sh        # GCS bucket (PAP + Versioning + optional retention/CMEK) + Workload Identity setup
  lb.sh                # regional internal TCP LBs (Local traffic policy, RFC 1918 source ranges)
  monitoring.sh        # Managed Prometheus scraping + cluster-scoped Cloud Monitoring alert policies
templates/
  gke-pg-node-config.yaml     # GKE DB-pool static CPU manager + 2MiB HugePages + THP/TCP/dirty-page sysctls
  gke-system-node-config.yaml # GKE system-pool TCP buffer/backlog/TIME_WAIT sysctls (PgBouncer & pgstress)
  pg.demo.yml                 # 1-instance Cluster
  pg.prod.yml                 # 3-instance HA Cluster, Guaranteed QoS + HugePages + PG 18 tuning + sync repl
  storageclass.hyperdisk.yml  # Separate Hyperdisk Balanced StorageClasses for data and WAL (Retain, noatime, opt-in CMEK)
  backup.yml                  # ObjectStore (GCS, parallel zstd WAL + lz4 data, bounded sidecar) + daily ScheduledBackup
  pg.restore.yml              # PITR: new cluster bootstrapped from GCS + its own ScheduledBackup
  pooler.yml                  # Read-write PgBouncer (bounded resources, PDB, zone spread, prepared statements)
  pooler-ro.yml               # Optional read-only PgBouncer for replicas (short server_lifetime, PDB, verify-full)
  lb.yml                      # regional internal TCP LBs (rw + ro, Local policy, RFC 1918 source ranges)
  networkpolicy.yml           # Optional Dataplane V2 Ingress NetworkPolicies for PG instances + PgBouncer (rw & ro)
  monitoring.yml              # PodMonitoring (Managed Prometheus) for instance + PgBouncer (rw & ro) pods
  alerts/                     # 10 cluster-scoped Cloud Monitoring alert policies (PromQL)
terraform/gcp/               # optional IaC path matching the Private VPC/NAT, Node SA, dual-pool GKE + GCS setup
stress/                      # pgstress load generator + HTML report (see stress/README.md)
Makefile                     # init_demo / init_prod presets, status, clean_demo / clean_prod
```

## Mapping from elastic-on-gke

| elastic-on-gke | here |
|---|---|
| ECK operator | CloudNativePG operator |
| `Elasticsearch` CRD, `nodeSets.count` | `Cluster` CRD, `instances` |
| GCS snapshot repository | Barman Cloud plugin → GCS (parallel `zstd` WAL archiving + PITR) |
| `bin/es.sh`, `bin/kbn.sh` | `bin/pg.sh` |
| `bin/upgrade_ECK.sh` | `bin/cnpg.sh install` (idempotent) |
| `make init_single` / `init_prod` | `make init_demo` / `init_prod` |
| GLB with HTTPS (HTTP protocol) | regional internal TCP LBs (`externalTrafficPolicy: Local`) |
| zone-aware shard allocation | dedicated tainted DB pool + required host anti-affinity + strict zone spread |

The key conceptual difference: Elasticsearch scales writes horizontally by
adding nodes; PostgreSQL is single-primary. Adding instances here scales
**reads** and **availability**. If you outgrow a single primary for writes,
that's a sharding conversation (e.g. Citus), not more replicas.

## License

Licensed under the Apache License, Version 2.0 (see [LICENSE](LICENSE) and
[NOTICE](NOTICE)). Vendored `Chart.js` in `stress/internal/report/assets/` is
licensed under the MIT License (see `stress/internal/report/assets/CHARTJS-LICENSE.md`).
