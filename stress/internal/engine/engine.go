// Copyright 2026 Google LLC
// SPDX-License-Identifier: Apache-2.0

// Package engine runs the staged, multi-worker load loop.
package engine

import (
	"context"
	"errors"
	"fmt"
	"log"
	"math/rand/v2"
	"runtime"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/cloudymoma/postgres-on-gke/stress/internal/config"
	"github.com/cloudymoma/postgres-on-gke/stress/internal/metrics"
	"github.com/cloudymoma/postgres-on-gke/stress/internal/sampler"
	"github.com/cloudymoma/postgres-on-gke/stress/internal/workload"
)

// Engine drives one scenario against a pair of pools.
type Engine struct {
	sc     *config.Scenario
	stmts  []workload.Statement
	picker *workload.Picker
	rw, ro *pgxpool.Pool
	log    *log.Logger

	samples chan metrics.Sample
	agg     *metrics.Aggregator
}

// New compiles the scenario and prepares the engine. Pools stay owned by the caller.
func New(sc *config.Scenario, rw, ro *pgxpool.Pool, logger *log.Logger) (*Engine, error) {
	stmts, err := workload.Compile(sc)
	if err != nil {
		return nil, err
	}
	return &Engine{
		sc: sc, stmts: stmts, picker: workload.NewPicker(workload.Weights(stmts)),
		rw: rw, ro: ro, log: logger,
	}, nil
}

// Run executes every stage and returns the results. ctx cancellation ends
// the run early but still produces results for what completed.
func (e *Engine) Run(ctx context.Context) (*metrics.Results, error) {
	var ruStart syscall.Rusage
	_ = syscall.Getrusage(syscall.RUSAGE_SELF, &ruStart)
	start := time.Now()
	e.samples = make(chan metrics.Sample, 1<<16)
	e.agg = metrics.NewAggregator(workload.Names(e.stmts), e.samples, time.Second)
	go e.agg.Run(start)

	sctx, stopSampler := context.WithCancel(ctx)
	var samplerCfg *pgx.ConnConfig
	var samplerConn *pgx.Conn
	if e.rw != nil {
		samplerCfg = e.rw.Config().ConnConfig.Copy()
		if samplerCfg.RuntimeParams == nil {
			samplerCfg.RuntimeParams = map[string]string{}
		}
		samplerCfg.RuntimeParams["application_name"] = "pgstress-sampler"
		if e.sc.SampleInterval > 0 {
			samplerCfg.RuntimeParams["statement_timeout"] = strconv.FormatInt(max(1, e.sc.SampleInterval.Milliseconds()), 10)
		} else {
			delete(samplerCfg.RuntimeParams, "statement_timeout")
		}
		var err error
		samplerConn, err = pgx.ConnectConfig(sctx, samplerCfg.Copy())
		if err != nil {
			e.log.Printf("sampler connect: %v", err)
		}
	}
	smp := sampler.New(samplerConn, samplerCfg, e.sc.SampleInterval)
	var sampWG sync.WaitGroup
	sampWG.Add(1)
	go func() { defer sampWG.Done(); smp.Run(sctx, start) }()

	var (
		wg      sync.WaitGroup
		cancels []context.CancelFunc
	)
	setWorkers := func(n int) {
		for len(cancels) < n {
			wctx, cancel := context.WithCancel(ctx)
			cancels = append(cancels, cancel)
			wg.Add(1)
			go e.worker(wctx, &wg, len(cancels)-1)
		}
		for len(cancels) > n {
			cancels[len(cancels)-1]()
			cancels = cancels[:len(cancels)-1]
		}
	}

	var runErr error
stages:
	for i, st := range e.sc.Stages {
		e.log.Printf("stage %d/%d: %d workers for %s", i+1, len(e.sc.Stages), st.Workers, st.Duration)
		e.agg.SetStage(i, st.Workers)
		setWorkers(st.Workers)
		select {
		case <-time.After(st.Duration):
		case <-ctx.Done():
			runErr = ctx.Err()
			break stages
		}
	}
	setWorkers(0)
	wg.Wait()
	stopSampler()
	sampWG.Wait()
	close(e.samples)
	e.agg.Wait()
	end := time.Now()

	res := &metrics.Results{
		Scenario: e.sc.Name, StartedAt: start, FinishedAt: end, DurationSec: end.Sub(start).Seconds(),
	}
	for _, st := range e.sc.Stages {
		res.StagePlan = append(res.StagePlan, metrics.StagePlan{Workers: st.Workers, DurationSec: st.Duration.Seconds()})
	}
	res.Series, res.Statements, res.Stages, res.Overall = e.agg.Results(end.Sub(start))
	res.Samples, res.SamplerErrors, res.Server = smp.Results()
	res.Client = clientInfo(end.Sub(start), &ruStart)
	return res, runErr
}

func (e *Engine) worker(ctx context.Context, wg *sync.WaitGroup, id int) {
	defer wg.Done()
	rng := rand.New(rand.NewPCG(uint64(time.Now().UnixNano()), uint64(id)))
	backoff := 100 * time.Millisecond
	for ctx.Err() == nil {
		st := &e.stmts[e.picker.Pick(rng)]
		t0 := time.Now()
		err := e.exec(ctx, st, rng)
		lat := time.Since(t0)
		if err == nil {
			e.samples <- metrics.Sample{Stmt: st.Index, Latency: lat}
			backoff = 100 * time.Millisecond
			continue
		}
		if ctx.Err() != nil {
			return // cancelled mid-statement: not a real failure
		}
		code := classify(err)
		e.samples <- metrics.Sample{Stmt: st.Index, ErrCode: code}
		if code == "conn" {
			select {
			case <-time.After(backoff):
			case <-ctx.Done():
				return
			}
			if backoff < 2*time.Second {
				backoff *= 2
			}
		}
	}
}

func (e *Engine) exec(ctx context.Context, st *workload.Statement, rng *rand.Rand) error {
	pool := e.rw
	if st.Target == config.TargetRO {
		pool = e.ro
	}
	vals := make([]any, len(st.Args))
	for i, a := range st.Args {
		vals[i] = a.Gen(rng)
	}
	bind := func(q workload.Query) []any {
		p := make([]any, len(q.Params))
		for i, idx := range q.Params {
			p[i] = vals[idx]
		}
		return p
	}
	// Safety net for network stalls only; the real limit is server-side.
	qctx, cancel := context.WithTimeout(ctx, 10*e.sc.StatementTimeout+30*time.Second)
	defer cancel()

	if len(st.Queries) == 1 {
		_, err := pool.Exec(qctx, st.Queries[0].SQL, bind(st.Queries[0])...)
		return err
	}
	tx, err := pool.BeginTx(qctx, pgx.TxOptions{})
	if err != nil {
		return err
	}
	for _, q := range st.Queries {
		if _, err := tx.Exec(qctx, q.SQL, bind(q)...); err != nil {
			rbctx, rbcancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			_ = tx.Rollback(rbctx)
			rbcancel()
			return err
		}
	}
	return tx.Commit(qctx)
}

// classify maps an error to a short code for the report: SQLSTATE when
// Postgres produced it, "timeout" for statement timeouts, "conn" otherwise.
func classify(err error) string {
	var pe *pgconn.PgError
	if errors.As(err, &pe) {
		if pe.Code == "57014" { // query_canceled: the server-side statement timeout
			return "timeout"
		}
		return pe.Code
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return "timeout"
	}
	return "conn"
}

func rusageSec(ru *syscall.Rusage) float64 {
	return float64(ru.Utime.Sec) + float64(ru.Utime.Usec)/1e6 +
		float64(ru.Stime.Sec) + float64(ru.Stime.Usec)/1e6
}

func clientInfo(elapsed time.Duration, start *syscall.Rusage) metrics.ClientInfo {
	ci := metrics.ClientInfo{NumCPU: runtime.NumCPU(), GOMAXPROCS: runtime.GOMAXPROCS(0)}
	var ru syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &ru); err == nil {
		ci.CPUSeconds = max(0, rusageSec(&ru)-rusageSec(start))
		if elapsed > 0 {
			ci.CPUUtilization = ci.CPUSeconds / elapsed.Seconds() / float64(ci.GOMAXPROCS)
		}
	}
	return ci
}

// NewPool opens a pool for host using standard PG* environment variables
// for the remaining connection parameters.
func NewPool(ctx context.Context, host string, maxConns int, stmtTimeout time.Duration) (*pgxpool.Pool, error) {
	if maxConns < 1 || maxConns > 100_000 {
		return nil, fmt.Errorf("invalid maxConns %d", maxConns)
	}
	// Parse empty DSN so libpq PG* environment variables are loaded without
	// interpolating host into a connection string.
	cfg, err := pgxpool.ParseConfig("")
	if err != nil {
		return nil, err
	}
	cfg.ConnConfig.Host = host
	if cfg.ConnConfig.RuntimeParams == nil {
		cfg.ConnConfig.RuntimeParams = map[string]string{}
	}
	cfg.ConnConfig.RuntimeParams["application_name"] = "pgstress"
	cfg.MaxConns = int32(maxConns)
	// Recycle connections periodically with jitter so reads behind Kubernetes
	// ClusterIP Services (-ro) rebalance evenly across streaming replicas and
	// pick up newly scaled replicas rather than staying pinned for 1 hour.
	cfg.MaxConnLifetime = 5 * time.Minute
	cfg.MaxConnLifetimeJitter = 30 * time.Second
	cfg.ConnConfig.ConnectTimeout = 10 * time.Second
	// Enforce the statement timeout server-side. Cancelling a client context
	// mid-query makes pgx close the socket, destroying the pooled connection;
	// PostgreSQL instead returns 57014 and leaves the session usable.
	if stmtTimeout > 0 {
		cfg.ConnConfig.RuntimeParams["statement_timeout"] = strconv.FormatInt(max(1, stmtTimeout.Milliseconds()), 10)
	}
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, err
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, fmt.Errorf("connect to %s: %w", host, err)
	}
	return pool, nil
}
