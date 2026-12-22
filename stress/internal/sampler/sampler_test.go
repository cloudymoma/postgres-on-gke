// Copyright 2026 Google LLC
// SPDX-License-Identifier: Apache-2.0

package sampler

import (
	"context"
	"errors"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

type stubRow struct {
	vals []any
	err  error
}

func (r stubRow) Scan(dest ...any) error {
	if r.err != nil {
		return r.err
	}
	for i := range dest {
		switch d := dest[i].(type) {
		case *string:
			*d = r.vals[i].(string)
		case *bool:
			*d = r.vals[i].(bool)
		case *int:
			*d = r.vals[i].(int)
		case *int64:
			*d = r.vals[i].(int64)
		case *float64:
			*d = r.vals[i].(float64)
		default:
			return errors.New("unsupported dest type in test")
		}
	}
	return nil
}

type stubRows struct {
	rows [][]any
	idx  int
	err  error
}

func (r *stubRows) Close()                                       {}
func (r *stubRows) Err() error                                   { return r.err }
func (r *stubRows) CommandTag() pgconn.CommandTag                { return pgconn.CommandTag{} }
func (r *stubRows) FieldDescriptions() []pgconn.FieldDescription { return nil }
func (r *stubRows) Next() bool {
	if r.idx >= len(r.rows) {
		return false
	}
	r.idx++
	return true
}
func (r *stubRows) Scan(dest ...any) error {
	return (stubRow{vals: r.rows[r.idx-1]}).Scan(dest...)
}
func (r *stubRows) Values() ([]any, error) { return r.rows[r.idx-1], nil }
func (r *stubRows) RawValues() [][]byte    { return nil }
func (r *stubRows) Conn() *pgx.Conn        { return nil }

type stubConn struct {
	queryRow func(sql string) pgx.Row
	query    func(sql string) (pgx.Rows, error)
	closed   bool
}

func (c *stubConn) QueryRow(_ context.Context, sql string, _ ...any) pgx.Row {
	return c.queryRow(sql)
}
func (c *stubConn) Query(_ context.Context, sql string, _ ...any) (pgx.Rows, error) {
	return c.query(sql)
}
func (c *stubConn) IsClosed() bool              { return c.closed }
func (c *stubConn) Close(context.Context) error { c.closed = true; return nil }

func TestSamplerPartialFailurePreservesOtherViews(t *testing.T) {
	step := 0
	conn := &stubConn{
		queryRow: func(sql string) pgx.Row {
			switch {
			case strings.Contains(sql, "pg_stat_database"):
				if step == 0 {
					return stubRow{vals: []any{int64(100), int64(0), int64(10), int64(90), int64(0), int64(0), int64(0), int64(0), int64(0)}}
				}
				return stubRow{vals: []any{int64(200), int64(10), int64(20), int64(180), int64(500), int64(0), int64(50), int64(0), int64(1)}}
			case strings.Contains(sql, "pg_stat_activity"):
				return stubRow{vals: []any{12, 4, 1, 2}}
			case strings.Contains(sql, "pg_current_wal_lsn"):
				if step == 1 {
					// Simulate transient recovery state during failover.
					return stubRow{err: &pgconn.PgError{Code: "55000", Message: "recovery is in progress"}}
				}
				return stubRow{vals: []any{float64(1024 * 1024)}}
			default:
				return stubRow{err: errors.New("unexpected query: " + sql)}
			}
		},
		query: func(sql string) (pgx.Rows, error) {
			return &stubRows{rows: [][]any{{"pg-main-2", float64(0), float64(2.5)}}}, nil
		},
	}

	s := newWithConn(conn, nil, time.Second)
	s.infoLoaded = true
	start := time.Now()

	// First poll seeds counters.
	s.poll(context.Background(), start)
	step = 1
	time.Sleep(20 * time.Millisecond)
	// Second poll: WAL query fails transiently, but DB + activity + replication must still emit.
	s.poll(context.Background(), start)

	samples, errs, info := s.Results()
	if len(samples) != 1 {
		t.Fatalf("expected 1 sample despite WAL error, got %d (errs=%v)", len(samples), errs)
	}
	if _, ok := errs["wal"]; !ok {
		t.Fatalf("expected recorded wal error, got %v", errs)
	}
	if s.skip["wal"] {
		t.Fatal("transient SQLSTATE 55000 must not permanently skip wal view")
	}
	if samples[0].CommitsPerSec <= 0 || samples[0].Active != 12 || len(samples[0].Replicas) != 1 {
		t.Fatalf("healthy view fields lost on partial error: %+v", samples[0])
	}
	if samples[0].CacheHitRatio == nil || math.Abs(*samples[0].CacheHitRatio-0.9) > 1e-9 {
		t.Fatalf("unexpected cache hit ratio: %v", samples[0].CacheHitRatio)
	}
	if info.Instances != 2 {
		t.Fatalf("expected 2 instances (1 primary + 1 replica), got %d", info.Instances)
	}
}

func TestSamplerPermanentSkipAndCounterReset(t *testing.T) {
	conn := &stubConn{
		queryRow: func(sql string) pgx.Row {
			switch {
			case strings.Contains(sql, "pg_stat_database"):
				// Decreasing counters simulate failover / pg_stat_reset().
				return stubRow{vals: []any{int64(10), int64(0), int64(1), int64(9), int64(0), int64(0), int64(0), int64(0), int64(0)}}
			case strings.Contains(sql, "pg_stat_activity"):
				return stubRow{err: &pgconn.PgError{Code: "42501", Message: "permission denied"}}
			case strings.Contains(sql, "pg_current_wal_lsn"):
				return stubRow{vals: []any{float64(500)}}
			default:
				return stubRow{err: errors.New("unexpected")}
			}
		},
		query: func(sql string) (pgx.Rows, error) {
			return &stubRows{}, nil
		},
	}

	s := newWithConn(conn, nil, time.Second)
	s.infoLoaded = true
	s.seeded = true
	s.prevDB = &dbStats{at: time.Now().Add(-time.Second), commit: 500, blksHit: 500, blksRead: 50}
	s.prevWAL = &walStats{at: time.Now().Add(-time.Second), walBytes: 1000}

	s.poll(context.Background(), time.Now().Add(-2*time.Second))
	samples, _, _ := s.Results()
	if len(samples) != 1 {
		t.Fatalf("expected 1 sample, got %d", len(samples))
	}
	if samples[0].CommitsPerSec != 0 || samples[0].WALBytesPerSec != 0 || samples[0].CacheHitRatio != nil {
		t.Fatalf("counter reset must clamp negative rates to 0/nil, got %+v", samples[0])
	}
	if !s.skip["pg_stat_activity"] {
		t.Fatal("SQLSTATE 42501 must permanently skip pg_stat_activity")
	}
}
