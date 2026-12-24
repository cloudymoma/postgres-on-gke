# pgstress: load and stress testing for postgres-on-gke

A standalone, multi-threaded Go load generator that runs **inside the GKE
cluster** as a Kubernetes Job against the CloudNativePG cluster from the
parent repo, and produces a **self-contained HTML report** (client-side
throughput/latency/errors plus server-side `pg_stat_*` metrics).

Its purpose is to answer: *what happens to throughput and latency when I
scale this cluster?*

## How it works

```
run.sh run scenarios/tpcb.yaml
  │  1. ConfigMap with the scenario
  │  2. Job (k8s/job.yaml) → pod runs: pgstress run -prepare -cleanup -hold 15m
  │        ├─ connects with PGSSLMODE=verify-full using CNPG's <cluster>-ca secret
  │        ├─ creates pgstress schema (TPC-B tables with filler + VACUUM ANALYZE)
  │        ├─ N worker goroutines per stage, closed loop, weighted statements
  │        │    rw statements → <cluster>-rw   (primary)
  │        │    ro statements → <cluster>-ro   (only opened when scenario targets ro)
  │        ├─ aggregator goroutine: HDR histograms → per-second series
  │        ├─ sampler goroutine: pg_stat_database / activity / replication, WAL
  │        └─ writes /out/results.json + /out/report.html, prints PGSTRESS_DONE
  │  3. copies both files to ./out/<scenario>-<timestamp>/ on your machine
  └─ 4. deletes the Job and ConfigMap via EXIT trap
```

## Prerequisites

- The parent repo's cluster is up (`make init_prod` or `init_demo`) and
  `kubectl` points at it; `../config.sh` holds your project/region/names.
- `docker`, `go` ≥ 1.26 (only for `report` compare and tests), `envsubst`.
- Artifact Registry API enabled (`run.sh build` creates the `pgstress` repo).

## Quickstart

```bash
cd stress
./run.sh build                       # build + push image tagged with git short SHA
./run.sh grant                       # once: GRANT pg_monitor TO app -> full server stats
./run.sh run scenarios/tpcb.yaml     # scale 100 (~1.5 GB) TPC-B ramp
open out/tpcb-*/report.html
```

Then scale the database or run the disk-I/O-bound workload:

```bash
../bin/gke.sh scale 2                # 2 DB nodes/zone = 6 DB nodes (required host anti-affinity)
../bin/pg.sh scale 5                 # more replicas
./run.sh run scenarios/read-heavy.yaml
CPU=2 ./run.sh run scenarios/tpcb-io-heavy.yaml
./run.sh report out/read-heavy-*/results.json   # overlays every run in one report
```

Options: `CPU=2 MEMORY=2Gi ./run.sh run …` sizes the load-generator pod
(default `CPU=1` limit / `CPU_REQUEST=500m` request / `1Gi` RAM; lower
`CPU_REQUEST=100m` on tightly packed single-pool demo clusters). `KEEP=1`
leaves the Job and ConfigMap for inspection (clean them up later with
`./run.sh clean`). `IMAGE_TAG` defaults to the current git short SHA (or
`latest` outside git) for reproducible runs. The container runs as numeric
UID/GID `65532` (`distroless/static-debian12:nonroot`, `readOnlyRootFilesystem: true`)
to satisfy Kubernetes `runAsNonRoot` validation.

On production clusters, database nodes are tainted (`dedicated=postgres:NoSchedule`),
so `pgstress` runs cleanly on the isolated system pool without competing with
PostgreSQL for CPU. Private GKE nodes pull the image from Artifact Registry via
Private Google Access using the least-privilege node SA (`roles/artifactregistry.reader`),
and `templates/networkpolicy.yml` automatically allows `app: pgstress` pods in
the `pg` namespace when `NetworkPolicy` is enabled. If the report's
load-generator CPU panel sits near its limit (>80%), raise `CPU=` so the client
is not the bottleneck.

## Scenarios

| File | What it measures |
|---|---|
| `scenarios/tpcb.yaml` | pgbench-style TPC-B write transaction on the primary, `scale: 100` (~1.5 GB, 100 branches) to avoid artificial 10-row branch lock serialization, 10→150 worker ramp |
| `scenarios/tpcb-io-heavy.yaml` | 80/20 mixed OLTP at `scale: 500` (~7.5 GB+ > `shared_buffers: 6GB`), stressing Hyperdisk Balanced random I/O, PG 18 AIO, WAL compression, and checkpoints |
| `scenarios/read-heavy.yaml` | 90% point reads on `-ro` (replicas), 10% updates on `-rw`; shows replica scaling (`pgxpool` recycles connections every 5 min with jitter to rebalance across replicas) |
| `scenarios/custom-example.yaml` | Template for your own schema: `prepare: none`, choice args, multi-query transactions |

Scenario format:

```yaml
name: my-test
prepare: tpcb | none        # tpcb = create/drop pgstress.* tables at `scale` (100k accounts per unit)
scale: 100
sample_interval: 5s         # pg_stat_* poll interval
statement_timeout: 30s      # enforced server-side per statement (SQLSTATE 57014 -> "timeout")
stages:                     # a ramp; a single stage is a classic fixed-concurrency benchmark
  - {workers: 10, duration: 60s}
statements:
  - name: read
    weight: 80              # relative frequency
    target: ro              # rw (primary) | ro (replicas)
    sql: SELECT ... WHERE id = $1
    args:
      - {name: id, type: int, min: 1, max: 1000000}       # or max_per_scale: 100000
      - {name: kind, type: choice, choices: [a, b, c]}
  - name: txn               # several queries in one transaction
    args: [...]
    queries:
      - {sql: "UPDATE ... $1 ... $2", params: [delta, id]}
      - {sql: "INSERT ... $1",        params: [id]}
```

If `prepare: tpcb` and no `statements` are given, the built-in TPC-B
transaction is used (targeting `rw` only — works on 1-instance demo clusters
too without requiring `-ro` endpoints).

## Reading the report

- **Runs / Stages tables**: the stage where tx/s stops growing while p99
  keeps rising is your saturation point for that cluster size. Note that
  pgstress is a closed-loop generator (each worker waits for a response before
  issuing the next transaction), so under saturation tail latency can be lower
  than an open-loop constant-arrival-rate workload.
- **Throughput / Latency / Errors over time**: shaded bands mark stages
  (hidden automatically when comparing runs with different stage plans).
- **Per-statement p99**: which statement degrades first.
- **Server panels**: connections by state, commit/rollback rate, buffer
  cache hit ratio, replication lag per replica, WAL MiB/s. If the app user
  is not in `pg_monitor`, the report says so and some panels are partial.
  Transient single-view errors (e.g. WAL LSN queries during failover recovery)
  no longer drop the remaining server metrics for that poll.
- **Load generator CPU**: if this is above ~80%, the client, not the
  database, is the bottleneck. Raise `CPU=`.

Errors never abort a run; they are counted per statement by SQLSTATE.

pgstress connects straight to `<cluster>-rw` / `-ro`, not through the
PgBouncer pooler: it sets `statement_timeout` as a connection startup
parameter, which PgBouncer rejects.

## Development

```bash
make test           # unit tests with -race (no database needed)
make vet
docker run -d --rm -p 5432:5432 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:18
PGHOST=localhost PGUSER=postgres make integration
PGUSER=postgres go run ./cmd/pgstress run -scenario scenarios/tpcb.yaml -rw-host localhost -prepare -cleanup -out out/local
```

Layout:

```
cmd/pgstress/        CLI (prepare | run | cleanup | report | cat)
internal/config/     scenario YAML, defaults, validation
internal/workload/   TPC-B schema + data, statement compilation, weighted picker
internal/engine/     pools, stage controller, worker goroutines
internal/metrics/    HDR histograms, per-second series, summaries, results types
internal/sampler/    pg_stat_* poller (partial-failure resilient, unit tested)
internal/report/     results JSON -> HTML (Chart.js vendored, MIT)
k8s/job.yaml         Job template rendered by run.sh (verify-full TLS, numeric UID 65532)
scenarios/           built-in workload definitions (tpcb, tpcb-io-heavy, read-heavy, custom-example)
run.sh               build / grant / run / report / clean wrapper (FIFO log stream + EXIT cleanup)
Dockerfile           multi-stage Go 1.26 -> distroless nonroot (65532:65532) image
```
