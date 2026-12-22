// Copyright 2026 Google LLC
// SPDX-License-Identifier: Apache-2.0

// Package sampler polls pg_stat_* views on the primary while a run is active.
package sampler

import (
	"context"
	"errors"
	"strconv"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/cloudymoma/postgres-on-gke/stress/internal/metrics"
)

// dbConn is the minimal subset of *pgx.Conn used by Sampler, allowing unit
// tests to exercise rate math and partial-failure handling directly.
type dbConn interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
	IsClosed() bool
	Close(ctx context.Context) error
}

type dbStats struct {
	at                                   time.Time
	commit, rollback, blksRead, blksHit  int64
	tupReturned, tupFetched, tupModified int64
	tempBytes, deadlocks                 int64
}

type walStats struct {
	at       time.Time
	walBytes float64
}

// Sampler collects server-side samples at a fixed interval over a dedicated connection.
type Sampler struct {
	conn       dbConn
	connCfg    *pgx.ConnConfig
	interval   time.Duration
	infoLoaded bool
	seeded     bool

	mu      sync.Mutex
	samples []metrics.ServerSample
	errs    map[string]string
	info    metrics.ServerInfo
	skip    map[string]bool
	prevDB  *dbStats
	prevWAL *walStats
}

// New creates a sampler that polls using conn (and reconnects with connCfg if closed).
func New(conn *pgx.Conn, connCfg *pgx.ConnConfig, interval time.Duration) *Sampler {
	var c dbConn
	if conn != nil {
		c = conn
	}
	return newWithConn(c, connCfg, interval)
}

func newWithConn(conn dbConn, connCfg *pgx.ConnConfig, interval time.Duration) *Sampler {
	return &Sampler{
		conn:     conn,
		connCfg:  connCfg,
		interval: interval,
		errs:     map[string]string{},
		skip:     map[string]bool{},
	}
}

// Run polls until ctx is cancelled. The first poll seeds counters only.
func (s *Sampler) Run(ctx context.Context, start time.Time) {
	defer func() {
		if s.conn != nil && !s.conn.IsClosed() {
			cctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = s.conn.Close(cctx)
			cancel()
		}
	}()
	s.collectInfo(ctx)
	s.poll(ctx, start)
	t := time.NewTicker(s.interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			s.poll(ctx, start)
		}
	}
}

func (s *Sampler) ensureConn(ctx context.Context) bool {
	if s.conn != nil && !s.conn.IsClosed() {
		return true
	}
	if s.connCfg == nil || ctx.Err() != nil {
		return false
	}
	cctx, cancel := context.WithTimeout(ctx, 2*s.interval+10*time.Second)
	defer cancel()
	conn, err := pgx.ConnectConfig(cctx, s.connCfg.Copy())
	if err != nil {
		s.fail(ctx, "connect", err)
		return false
	}
	s.conn = conn
	return true
}

// Results returns everything collected so far.
func (s *Sampler) Results() ([]metrics.ServerSample, map[string]string, metrics.ServerInfo) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]metrics.ServerSample, len(s.samples))
	copy(out, s.samples)
	errs := make(map[string]string, len(s.errs))
	for k, v := range s.errs {
		errs[k] = v
	}
	return out, errs, s.info
}

func (s *Sampler) fail(ctx context.Context, view string, err error) {
	if ctx.Err() != nil {
		return // cancelled mid-poll on shutdown: not a real failure
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, seen := s.errs[view]; !seen {
		s.errs[view] = err.Error()
	}
	// Only give up permanently on causes that cannot resolve themselves.
	// Connection exhaustion, recovery transitions (55000), and poll timeouts
	// are transient conditions we must keep observing.
	var pe *pgconn.PgError
	if errors.As(err, &pe) {
		switch pe.Code {
		case "42501", "42P01", "42883": // insufficient_privilege, undefined_table, undefined_function
			s.skip[view] = true
		}
	}
}

func (s *Sampler) collectInfo(ctx context.Context) {
	if !s.ensureConn(ctx) {
		return
	}
	cctx, cancel := context.WithTimeout(ctx, 2*s.interval+10*time.Second)
	defer cancel()
	var info metrics.ServerInfo
	if err := s.conn.QueryRow(cctx, "SHOW server_version").Scan(&info.Version); err != nil {
		s.fail(ctx, "server_version", err)
		return
	}
	var mc string
	if err := s.conn.QueryRow(cctx, "SHOW max_connections").Scan(&mc); err == nil {
		info.MaxConnections, _ = strconv.Atoi(mc)
	}
	_ = s.conn.QueryRow(cctx, "SELECT current_database()").Scan(&info.Database)
	var monitor bool
	if err := s.conn.QueryRow(cctx, "SELECT pg_has_role(current_user, 'pg_monitor', 'member')").Scan(&monitor); err == nil && !monitor {
		s.mu.Lock()
		s.errs["privileges"] = "current user is not a member of pg_monitor; activity and replication views are partial. Fix: GRANT pg_monitor TO <user>;"
		s.mu.Unlock()
	}
	s.mu.Lock()
	if s.info.Instances > info.Instances {
		info.Instances = s.info.Instances
	}
	s.info = info
	s.mu.Unlock()
	s.infoLoaded = true
}

func (s *Sampler) poll(ctx context.Context, start time.Time) {
	if !s.ensureConn(ctx) {
		return
	}
	if !s.infoLoaded {
		s.collectInfo(ctx)
		if ctx.Err() != nil {
			return
		}
	}
	// Safety net for network stalls; the per-statement limit is enforced
	// server-side via RuntimeParams["statement_timeout"] = SampleInterval.
	cctx, cancel := context.WithTimeout(ctx, 2*s.interval+10*time.Second)
	defer cancel()
	now := time.Now()

	var (
		dbCur                           dbStats
		walCur                          walStats
		active, idle, idleInTx, waiting int
		replicas                        []metrics.ReplicaSample
		dbOK, actOK, walOK, repOK       bool
	)

	if !s.skip["pg_stat_database"] {
		dbCur.at = now
		err := s.conn.QueryRow(cctx, `SELECT xact_commit, xact_rollback, blks_read, blks_hit,
			tup_returned, tup_fetched, tup_inserted + tup_updated + tup_deleted, temp_bytes, deadlocks
			FROM pg_stat_database WHERE datname = current_database()`).Scan(
			&dbCur.commit, &dbCur.rollback, &dbCur.blksRead, &dbCur.blksHit,
			&dbCur.tupReturned, &dbCur.tupFetched, &dbCur.tupModified, &dbCur.tempBytes, &dbCur.deadlocks)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			s.fail(ctx, "pg_stat_database", err)
		} else {
			dbOK = true
		}
	}
	if !s.skip["pg_stat_activity"] {
		err := s.conn.QueryRow(cctx, `SELECT
			count(*) FILTER (WHERE state = 'active'),
			count(*) FILTER (WHERE state = 'idle'),
			count(*) FILTER (WHERE state LIKE 'idle in transaction%'),
			count(*) FILTER (WHERE state = 'active' AND wait_event_type IS NOT NULL)
			FROM pg_stat_activity WHERE backend_type = 'client backend'`).Scan(
			&active, &idle, &idleInTx, &waiting)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			s.fail(ctx, "pg_stat_activity", err)
		} else {
			actOK = true
		}
	}
	if !s.skip["wal"] {
		walCur.at = now
		if err := s.conn.QueryRow(cctx, "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '0/0')::float8").Scan(&walCur.walBytes); err != nil {
			if ctx.Err() != nil {
				return
			}
			s.fail(ctx, "wal", err)
		} else {
			walOK = true
		}
	}
	if !s.skip["pg_stat_replication"] {
		rows, err := s.conn.Query(cctx, `SELECT application_name,
			COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), 0)::float8,
			COALESCE(EXTRACT(EPOCH FROM replay_lag) * 1000, 0)::float8
			FROM pg_stat_replication ORDER BY application_name`)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			s.fail(ctx, "pg_stat_replication", err)
		} else {
			scanOK := true
			for rows.Next() {
				var rep metrics.ReplicaSample
				if err := rows.Scan(&rep.Name, &rep.LagBytes, &rep.LagMs); err != nil {
					if ctx.Err() != nil {
						rows.Close()
						return
					}
					s.fail(ctx, "pg_stat_replication", err)
					scanOK = false
					break
				}
				replicas = append(replicas, rep)
			}
			rows.Close()
			if scanOK {
				if err := rows.Err(); err != nil {
					if ctx.Err() != nil {
						return
					}
					s.fail(ctx, "pg_stat_replication", err)
				} else {
					repOK = true
				}
			}
		}
	}

	// Emit partial samples whenever at least one view succeeded so a single
	// transient view error (e.g. pg_current_wal_lsn() during failover recovery)
	// does not discard healthy pg_stat_database or pg_stat_activity metrics.
	if !dbOK && !actOK && !walOK && !repOK {
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if repOK && (s.info.Instances == 0 || len(replicas)+1 > s.info.Instances) {
		s.info.Instances = len(replicas) + 1
	}

	// The very first successful poll seeds cumulative counters without emitting
	// a sample, avoiding a misleading zero-delta point at t=0.
	if !s.seeded {
		if dbOK {
			c := dbCur
			s.prevDB = &c
		}
		if walOK {
			w := walCur
			s.prevWAL = &w
		}
		s.seeded = true
		return
	}

	smp := metrics.ServerSample{T: int(now.Sub(start).Seconds())}
	if dbOK {
		if s.prevDB != nil {
			dt := dbCur.at.Sub(s.prevDB.at).Seconds()
			if dt > 0 {
				// Counters reset on pg_stat_reset() and on failover; never report negative rates.
				rate := func(a, b int64) float64 {
					if a < b {
						return 0
					}
					return float64(a-b) / dt
				}
				p := s.prevDB
				smp.CommitsPerSec = rate(dbCur.commit, p.commit)
				smp.RollbacksPerSec = rate(dbCur.rollback, p.rollback)
				smp.TupReturnedPerSec = rate(dbCur.tupReturned, p.tupReturned)
				smp.TupModifiedPerSec = rate(dbCur.tupModified, p.tupModified)
				smp.TempBytesPerSec = rate(dbCur.tempBytes, p.tempBytes)
				smp.Deadlocks = rate(dbCur.deadlocks, p.deadlocks)
				dHit := dbCur.blksHit - p.blksHit
				dRead := dbCur.blksRead - p.blksRead
				if dHit >= 0 && dRead >= 0 && dHit+dRead > 0 {
					ratio := float64(dHit) / float64(dHit+dRead)
					smp.CacheHitRatio = &ratio
				}
			}
		}
		c := dbCur
		s.prevDB = &c
	}
	if walOK {
		if s.prevWAL != nil {
			dt := walCur.at.Sub(s.prevWAL.at).Seconds()
			if dt > 0 && walCur.walBytes > s.prevWAL.walBytes {
				smp.WALBytesPerSec = (walCur.walBytes - s.prevWAL.walBytes) / dt
			}
		}
		w := walCur
		s.prevWAL = &w
	}
	if actOK {
		smp.Active = active
		smp.Idle = idle
		smp.IdleInTx = idleInTx
		smp.Waiting = waiting
	}
	if repOK {
		smp.Replicas = replicas
	}
	s.samples = append(s.samples, smp)
}
