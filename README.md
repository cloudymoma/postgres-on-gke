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
  `STABLE` release channel with Dataplane V2 (eBPF) and Shielded Nodes:
  - **Isolated system node pool** (`e2-standard-2`, 1/zone): runs `kube-system`,
    `cert-manager`, CNPG operator, Barman controller, PgBouncer, and `pgstress`.
  - **Dedicated PostgreSQL node pool** (`pg-nodes`, `c4-highmem-4`, 1/zone,
    tainted `dedicated=postgres:NoSchedule`, labeled `workload=postgres`):
    5th Gen Intel Xeon Emerald Rapids + Titanium I/O engine, gVNIC, kubelet
    `cpuManagerPolicy=static`, 7 GiB pre-allocated 2 MiB HugePages, THP
    disabled, and tuned `vm.dirty_*` / `net.core.somaxconn` sysctls.
  - **Storage**: dedicated `hyperdisk-pg-data` (20,000 IOPS / 250 MiB/s) and
    `hyperdisk-pg-wal` (15,000 IOPS / 150 MiB/s, 64 GiB WAL volume)
    StorageClasses with `reclaimPolicy: Retain` and `mountOptions: [noatime]`.
  - **PostgreSQL 18**: 1 primary + 2 streaming replicas (Guaranteed QoS with
    3 pinned vCPUs + 7 GiB `hugepages-2Mi` + `pg-high-priority` PriorityClass),
    strict 1-per-node and 1-per-zone placement, quorum synchronous replication
    (`method: any, number: 1, dataDurability: preferred`), short
    `smartShutdownTimeout: 15` (prevents idle pooled connections from stalling
    failover), builtin `C.UTF-8` locale, PG 18 AIO workers, `zstd` WAL
    compression, `pg_stat_statements`, and TCP keepalives tuned below GCP ILB's
    600s idle timeout.
  - **Backups**: continuous parallel `zstd` WAL archiving + daily `lz4` base
    backups to GCS via Workload Identity (`objectAdmin` + `legacyBucketReader`,
    Public Access Prevention + Object Versioning + optional bucket retention).
  - **Networking**: regional internal TCP load balancers (`l4-regional-internal`
    with L4 ILB subsetting, `externalTrafficPolicy: Local`, and RFC 1918
    `loadBalancerSourceRanges`) for read-write and read-only traffic, plus
    hardened PgBouncer with PDB, prepared-statement support, and `verify-full`
    TLS SANs on the server certificate.
  - **Maintenance**: GKE node auto-upgrades confined to a daily >=4h window
    (default 02:00–06:00 UTC, `MAINTENANCE_START` / `MAINTENANCE_END` in
    `config.sh`), with `max_surge=1, max_unavailable=0`.

The operator creates three ClusterIP services automatically:
`<cluster>-rw` (primary), `<cluster>-ro` (replicas), `<cluster>-r` (any).

## Prerequisites

- `gcloud`, `kubectl`, `envsubst` (part of gettext), `curl`, `make`
- A GCP project with the GKE API enabled and quota for two `e2-standard-2` VMs
  (demo) or three `e2-standard-2` + three `c4-highmem-4` VMs plus Hyperdisk
  Balanced (production)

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
./bin/gke.sh create           # regional GKE cluster (system pool + pg-nodes, L4 ILB subsetting)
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
./bin/pg.sh pooler            # PgBouncer (transaction pooling) at <cluster>-pooler-rw:5432
```

Two PgBouncer pods run on the isolated system pool with explicit CPU/memory
requests and limits, a `PodDisruptionBudget` (`minAvailable: 1`), zone spread,
`max_prepared_statements: "200"`, `max_db_connections: "80"`, and TCP keepalives.
`templates/pg.prod.yml` adds `<cluster>-pooler-rw*` to
`spec.certificates.serverAltDNSNames`, so clients can connect through PgBouncer
with `sslmode=verify-full` against the `<cluster>-ca` secret. (If you add or
change `serverAltDNSNames` on an existing cluster, delete `secret/<cluster>-server`
to regenerate the certificate and run `kubectl -n pg rollout restart deploy/<cluster>-pooler-rw`
so PgBouncer loads the updated cert.) Transaction pooling still means session
state (`SET`, session advisory locks, `LISTEN`) is not reliable across transactions.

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
(`:9127`), and creates ten cluster-scoped Cloud Monitoring alert policies
(`templates/alerts/`):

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
| PgBouncer clients waiting | warning | clients queued in PgBouncer for > 5 min |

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
./bin/lb.sh delete             # remove internal LBs and wait for GCP rules to clear
./bin/monitoring.sh clean      # delete this cluster's 10 alert policies + PodMonitoring
./bin/pg.sh destroy            # delete Cluster (also delete Pooler if deployed)
# Manually delete retained PVs and underlying GCE Hyperdisk disks if unneeded
make clean_prod                # delete GKE cluster (system + pg-nodes pools)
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
   - *Network*: nodes get public IPs on the default VPC. Consider private
     nodes (`--enable-private-nodes`, plus Cloud NAT for image pulls) on a
     dedicated VPC.
   - *Node identity*: nodes use the Compute Engine default service account
     with the `cloud-platform` scope. Use a dedicated least-privilege one.
   - *Who can connect*: Dataplane V2 is enabled, so you can apply Kubernetes
     `NetworkPolicy` resources immediately to restrict `<cluster>-rw:5432` to
     your app namespaces (remembering to allow `cnpg-system` and peer Postgres pods).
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
`./bin/gcs_backup.sh setup` (regional GKE cluster with Dataplane V2, L4 ILB
subsetting, Shielded Nodes, `STABLE` channel, `system-pool` + tuned/tainted
`pg-nodes`, hardened backup bucket with PAP/Versioning/optional retention, GSA
with `objectAdmin` + `legacyBucketReader`, and Workload Identity binding). Keep
its variables aligned with `config.sh` (`region`, `node_locations`,
`cluster_name`, `release_channel`, `machine_type`, `boot_disk_type`,
`nodes_per_zone`, `pg_hugepage_size_2m`, `system_machine_type`,
`system_nodes_per_zone`, `backup_bucket_location`, `backup_retention_days`,
`pg_namespace`, `pg_cluster_name`, `maintenance_start/end`). Then continue with
the scripts:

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
  gke.sh               # GKE cluster create (dual pool) / credentials / scale / maintenance / status / delete
  cnpg.sh              # operator (2x HA) + backup plugin (1 replica) install (SSA, optional SHA-256)
  pg.sh                # deploy / status / password / psql / scale / backup / pooler / destroy
  gcs_backup.sh        # GCS bucket (PAP + Versioning + optional retention) + Workload Identity setup
  lb.sh                # regional internal TCP LBs (Local traffic policy, RFC 1918 source ranges)
  monitoring.sh        # Managed Prometheus scraping + cluster-scoped Cloud Monitoring alert policies
templates/
  gke-pg-node-config.yaml    # GKE kubelet static CPU manager + 2MiB HugePages + THP/sysctl tuning
  pg.demo.yml                # 1-instance Cluster
  pg.prod.yml                # 3-instance HA Cluster, Guaranteed QoS + HugePages + PG 18 tuning + sync repl
  storageclass.hyperdisk.yml # Separate Hyperdisk Balanced StorageClasses for data and WAL (Retain + noatime)
  backup.yml                 # ObjectStore (GCS, parallel zstd WAL + lz4 data, bounded sidecar) + daily ScheduledBackup
  pg.restore.yml             # PITR: new cluster bootstrapped from GCS + its own ScheduledBackup
  pooler.yml                 # PgBouncer (bounded resources, PDB, zone spread, prepared statements)
  lb.yml                     # regional internal TCP LBs (rw + ro, Local policy, RFC 1918 source ranges)
  monitoring.yml             # PodMonitoring (Managed Prometheus) for instance + PgBouncer pods
  alerts/                    # 10 cluster-scoped Cloud Monitoring alert policies (PromQL)
terraform/gcp/               # optional IaC path matching the dual-pool GKE + GCS setup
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
