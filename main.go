package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

func respond(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)

	if err := json.NewEncoder(w).Encode(value); err != nil {
		log.Printf("response: %v", err)
	}
}

// Local demonstration counters. These count handler outcomes, not client acknowledgements.
type demoResponse struct {
	http.ResponseWriter
	status int
}

func (w *demoResponse) WriteHeader(status int) {
	if w.status != 0 {
		return
	}
	w.status = status
	w.ResponseWriter.WriteHeader(status)
}
func (w *demoResponse) Write(b []byte) (int, error) {
	if w.status == 0 {
		w.WriteHeader(http.StatusOK)
	}
	return w.ResponseWriter.Write(b)
}
func (w *demoResponse) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func main() {

	ctx := context.Background()

	// ==============================
	// DATABASE CONFIGURATION
	// ==============================

	config, err := pgxpool.ParseConfig(os.Getenv("DATABASE_URL"))
	if err != nil {
		log.Fatal(err)
	}

	config.MaxConns = 4

	if value := os.Getenv("DB_MAX_CONNS"); value != "" {
		n, err := strconv.ParseInt(value, 10, 32)

		if err != nil || n < 1 {
			log.Fatal("Invalid DB_MAX_CONNS")
		}

		config.MaxConns = int32(n)
	}

	// DB_MAX_CONNS remains the total budget, not the per-pool limit.
	totalConns := config.MaxConns
	splitPool := false
	switch os.Getenv("SNAPSHOT_RESERVED_CONN") {
	case "", "0":
	case "1":
		if totalConns < 2 {
			log.Fatal("SNAPSHOT_RESERVED_CONN requires DB_MAX_CONNS >= 2")
		}
		splitPool = true
		config.MaxConns--
	default:
		log.Fatal("Invalid SNAPSHOT_RESERVED_CONN")
	}
	log.Printf("Database pool: MaxConns=%d total=%d reserved_snapshot=%t", config.MaxConns, totalConns, splitPool)

	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		log.Fatal(err)
	}

	defer pool.Close()
	snapshotPool := pool
	if splitPool {
		readConfig := config.Copy()
		readConfig.MaxConns = 1
		snapshotPool, err = pgxpool.NewWithConfig(ctx, readConfig)
		if err != nil {
			log.Fatal(err)
		}
		defer snapshotPool.Close()
	}

	startup, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	if err := pool.Ping(startup); err != nil {
		log.Fatal(err)
	}

	// ==============================
	// CACHE CONFIGURATION
	// ==============================

	cacheTTL := time.Duration(0)

	if value := os.Getenv("TICKET_CACHE_TTL"); value != "" {
		duration, err := time.ParseDuration(value)

		if err != nil || duration < 0 {
			log.Fatal("Invalid TICKET_CACHE_TTL")
		}

		cacheTTL = duration
	}

	log.Printf("Ticket cache TTL: %s", cacheTTL)

	var cacheMu sync.Mutex
	var cachedTickets []byte
	var cacheExpires time.Time

	// ==============================
	// DATABASE QUERY
	// ==============================

	type ticketQuerier interface {
		QueryRow(context.Context, string, ...any) pgx.Row
	}
	queryTicketsWith := func(ctx context.Context, q ticketQuerier) (map[string]int, error) {

		var capacity, available, booked int

		err := q.QueryRow(ctx, `
			SELECT capacity, available,
			       capacity - available AS booked
			FROM events WHERE id = 1
		`).Scan(&capacity, &available, &booked)

		if err != nil {
			return nil, err
		}

		return map[string]int{
			"capacity":  capacity,
			"available": available,
			"booked":    booked,
		}, nil
	}

	queryTickets := func(ctx context.Context) (map[string]int, error) {
		return queryTicketsWith(ctx, pool)
	}

	// Optional read snapshot mode. Inventory is advisory; the DB remains authoritative.
	snapshotInterval := time.Duration(0)
	if value := os.Getenv("TICKET_SNAPSHOT_INTERVAL"); value != "" {
		d, err := time.ParseDuration(value)
		if err != nil || d < 0 || (d > 0 && (d < time.Millisecond || d > 250*time.Millisecond)) {
			log.Fatal("Invalid TICKET_SNAPSHOT_INTERVAL")
		}
		snapshotInterval = d
	}
	if splitPool && snapshotInterval == 0 {
		log.Fatal("SNAPSHOT_RESERVED_CONN requires snapshot mode")
	}
	const maxSnapshotAge = 250 * time.Millisecond
	type ticketSnapshot struct {
		payload    []byte
		observedAt time.Time
	}
	var snapshot atomic.Pointer[ticketSnapshot]
	// These counters are owned by the single refresh goroutine (after startup).
	type refreshWindow struct {
		attempts, acquired, success, acquireFail, queryFail, encodeFail int
		acquireTotal, acquireMax, queryTotal, queryMax                  time.Duration
	}
	var window refreshWindow
	refreshSnapshot := func(timeout time.Duration) error {
		refreshCtx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		observedAt := time.Now()
		window.attempts++
		conn, err := snapshotPool.Acquire(refreshCtx)
		waited := time.Since(observedAt)
		window.acquireTotal += waited
		if waited > window.acquireMax {
			window.acquireMax = waited
		}
		if err != nil {
			window.acquireFail++
			return err
		}
		window.acquired++
		queryStart := time.Now()
		data, err := queryTicketsWith(refreshCtx, conn)
		queryTime := time.Since(queryStart)
		conn.Release()
		window.queryTotal += queryTime
		if queryTime > window.queryMax {
			window.queryMax = queryTime
		}
		if err != nil {
			window.queryFail++
			return err
		}
		payload, err := json.Marshal(data)
		if err != nil {
			window.encodeFail++
			return err
		}
		snapshot.Store(&ticketSnapshot{payload: payload, observedAt: observedAt})
		window.success++
		return nil
	}
	log.Printf("Ticket snapshot interval: %s", snapshotInterval)
	if snapshotInterval > 0 {
		if err := refreshSnapshot(2 * time.Second); err != nil {
			log.Fatal(err)
		}
		go func() {
			ticker := time.NewTicker(snapshotInterval)
			defer ticker.Stop()
			lastReport := time.Now()
			// Exclude the successful startup refresh from timed windows.
			window = refreshWindow{}
			for range ticker.C {
				// Only one refresh can run; on failure keep the old snapshot until it expires.
				_ = refreshSnapshot(100 * time.Millisecond)
				now := time.Now()
				if now.Sub(lastReport) >= time.Second {
					age := int64(-1)
					if cur := snapshot.Load(); cur != nil {
						age = time.Since(cur.observedAt).Milliseconds()
					}
					bookingStat := pool.Stat()
					readStat := snapshotPool.Stat()
					log.Printf("snapshot_metrics window_ms=%d attempts=%d acquired=%d success=%d acquire_fail=%d query_fail=%d encode_fail=%d acquire_total_us=%d acquire_max_us=%d query_total_us=%d query_max_us=%d snapshot_age_ms=%d booking_pool_in_use=%d refresh_pool_in_use=%d",
						now.Sub(lastReport).Milliseconds(), window.attempts, window.acquired, window.success, window.acquireFail, window.queryFail, window.encodeFail,
						window.acquireTotal.Microseconds(), window.acquireMax.Microseconds(), window.queryTotal.Microseconds(), window.queryMax.Microseconds(), age,
						bookingStat.AcquiredConns(), readStat.AcquiredConns())
					lastReport = now
					window = refreshWindow{}
				}
			}
		}()
	}

	// ==============================
	// CACHE + REQUEST COALESCING
	// ==============================

	getTickets := func(ctx context.Context) ([]byte, error) {

		if cacheTTL == 0 {
			data, err := queryTickets(ctx)
			if err != nil {
				return nil, err
			}

			return json.Marshal(data)
		}

		cacheMu.Lock()
		defer cacheMu.Unlock()

		now := time.Now()

		if cachedTickets != nil && now.Before(cacheExpires) {
			return cachedTickets, nil
		}

		data, err := queryTickets(ctx)
		if err != nil {
			return nil, err
		}

		payload, err := json.Marshal(data)
		if err != nil {
			return nil, err
		}

		cachedTickets = payload
		cacheExpires = now.Add(cacheTTL)

		return cachedTickets, nil
	}

	// ==============================
	// CACHE INVALIDATION
	// ==============================

	invalidateCache := func() {

		if snapshotInterval > 0 || cacheTTL == 0 {
			return
		}

		cacheMu.Lock()

		cachedTickets = nil
		cacheExpires = time.Time{}

		cacheMu.Unlock()
	}

	// ==============================
	// HTTP ROUTES
	// ==============================

	mux := http.NewServeMux()

	// Health check.
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {

		if err := pool.Ping(r.Context()); err != nil {
			respond(w, 503, map[string]string{
				"status": "unavailable",
			})
			return
		}

		respond(w, 200, map[string]string{
			"status": "ok",
		})
	})

	// Bounded read admission. Zero preserves the original control behavior.
	var readSlots chan struct{}
	if value := os.Getenv("READ_MAX_INFLIGHT"); value != "" {
		n, err := strconv.Atoi(value)
		if err != nil || n < 0 || n > 10000 {
			log.Fatal("Invalid READ_MAX_INFLIGHT")
		}
		if n > 0 {
			readSlots = make(chan struct{}, n)
		}
	}
	log.Printf("Read admission limit: %d", cap(readSlots))

	// Get ticket availability.

	mux.HandleFunc("GET /tickets", func(w http.ResponseWriter, r *http.Request) {
		if readSlots != nil {
			select {
			case readSlots <- struct{}{}:
				defer func() { <-readSlots }()
			default:
				w.Header().Set("Retry-After", "1")
				respond(w, http.StatusServiceUnavailable, map[string]string{
					"error": "read overload",
				})
				return
			}
		}

		if snapshotInterval > 0 {
			current := snapshot.Load()
			if current == nil {
				w.Header().Set("Retry-After", "1")
				w.Header().Set("X-Overload-Reason", "snapshot-expired")
				respond(w, http.StatusServiceUnavailable, map[string]string{"error": "read overload"})
				return
			}
			age := time.Since(current.observedAt)
			if age > maxSnapshotAge {
				w.Header().Set("Retry-After", "1")
				w.Header().Set("X-Overload-Reason", "snapshot-expired")
				respond(w, http.StatusServiceUnavailable, map[string]string{"error": "read overload"})
				return
			}
			w.Header().Set("X-Snapshot-Age-Ms", strconv.FormatInt(age.Milliseconds(), 10))
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			if _, err := w.Write(current.payload); err != nil {
				log.Printf("response: %v", err)
			}
			return
		}

		data, err := getTickets(r.Context())

		if err != nil {
			log.Print(err)

			respond(w, 500, map[string]string{
				"error": "database error",
			})
			return
		}

		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)

		if _, err := w.Write(data); err != nil {
			log.Printf("response: %v", err)
		}
	})

	// The explicit transaction remains the default control.
	bookingSQLMode := os.Getenv("BOOKING_SQL_MODE")
	switch bookingSQLMode {
	case "", "transaction":
		bookingSQLMode = "transaction"
	case "cte":
	default:
		log.Fatal("Invalid BOOKING_SQL_MODE")
	}
	log.Printf("Booking SQL mode: %s", bookingSQLMode)

	// The event and operation are fixed in this demo. Keyed requests serialize
	// per key, and the unique index is a second line of defense.
	validKey := func(key string) bool {
		if len(key) < 1 || len(key) > 128 {
			return false
		}
		for _, c := range key {
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {
				return false
			}
		}
		return true
	}
	bookIdempotent := func(w http.ResponseWriter, r *http.Request, key string) {
		ctx := r.Context()
		fail := func(err error) {
			log.Printf("keyed booking: %v", err)
			invalidateCache()
			respond(w, 500, map[string]string{"error": "database error"})
		}
		tx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
		if err != nil {
			fail(err)
			return
		}
		defer func() {
			rollbackCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			_ = tx.Rollback(rollbackCtx)
		}()
		// Use separate statements at READ COMMITTED: the lookup after locking
		// sees the previous committed booking, even if we waited for its lock.
		if _, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('zero:booking:1:' || $1::text, 0))`, key); err != nil {
			fail(err)
			return
		}
		var bookingID int64
		var available int
		err = tx.QueryRow(ctx, `SELECT id, available_after FROM bookings WHERE event_id=1 AND idempotency_key=$1`, key).Scan(&bookingID, &available)
		if err == nil {
			if err = tx.Commit(ctx); err != nil {
				fail(err)
				return
			}
			w.Header().Set("Idempotency-Replayed", "true")
			respond(w, 200, map[string]any{"booking_id": bookingID, "available": available})
			return
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			fail(err)
			return
		}
		err = tx.QueryRow(ctx, `
			WITH reserved AS (
				UPDATE events SET available=available-1
				WHERE id=1 AND available>0 RETURNING id, available
			), created AS (
				INSERT INTO bookings(event_id,idempotency_key,available_after)
				SELECT id,$1,available FROM reserved
				RETURNING id,available_after
			)
			SELECT id,available_after FROM created
		`, key).Scan(&bookingID, &available)
		if errors.Is(err, pgx.ErrNoRows) {
			respond(w, 409, map[string]string{"error": "sold out"})
			return
		}
		if err != nil {
			fail(err)
			return
		}
		if err = tx.Commit(ctx); err != nil {
			// The client must retry with the SAME key if the commit is ambiguous.
			fail(err)
			return
		}
		invalidateCache()
		w.Header().Set("Idempotency-Replayed", "false")
		respond(w, 201, map[string]any{"booking_id": bookingID, "available": available})
	}

	// Create booking.
	mux.HandleFunc("POST /bookings", func(w http.ResponseWriter, r *http.Request) {

		ctx := r.Context()

		if keys := r.Header.Values("Idempotency-Key"); len(keys) > 0 {
			if len(keys) != 1 || !validKey(keys[0]) {
				respond(w, 400, map[string]string{"error": "invalid idempotency key"})
				return
			}
			bookIdempotent(w, r, keys[0])
			return
		}

		if bookingSQLMode == "cte" {
			var bookingID int64
			var available int
			err := pool.QueryRow(ctx, `
				WITH reserved AS (
					UPDATE events
					SET available = available - 1
					WHERE id = 1 AND available > 0
					RETURNING id, available
				), created AS (
					INSERT INTO bookings(event_id)
					SELECT id FROM reserved
					RETURNING id, event_id
				)
				SELECT created.id, reserved.available
				FROM created
				JOIN reserved ON created.event_id = reserved.id
			`).Scan(&bookingID, &available)
			if errors.Is(err, pgx.ErrNoRows) {
				respond(w, 409, map[string]string{"error": "sold out"})
				return
			}
			if err != nil {
				log.Print(err)
				// A connection error can leave the outcome ambiguous.
				invalidateCache()
				respond(w, 500, map[string]string{"error": "database error"})
				return
			}
			invalidateCache()
			respond(w, 201, map[string]any{
				"booking_id": bookingID,
				"available":  available,
			})
			return
		}

		tx, err := pool.Begin(ctx)

		if err != nil {
			log.Print(err)

			respond(w, 500, map[string]string{
				"error": "database error",
			})
			return
		}

		defer tx.Rollback(context.Background())

		var available int

		err = tx.QueryRow(ctx, `
			UPDATE events
			SET available = available - 1
			WHERE id = 1 AND available > 0
			RETURNING available
		`).Scan(&available)

		if errors.Is(err, pgx.ErrNoRows) {
			respond(w, 409, map[string]string{
				"error": "sold out",
			})
			return
		}

		if err != nil {
			log.Print(err)

			respond(w, 500, map[string]string{
				"error": "database error",
			})
			return
		}

		var bookingID int64

		err = tx.QueryRow(ctx, `
			INSERT INTO bookings(event_id)
			VALUES (1)
			RETURNING id
		`).Scan(&bookingID)

		if err != nil {
			log.Print(err)

			respond(w, 500, map[string]string{
				"error": "database error",
			})
			return
		}

		if err := tx.Commit(ctx); err != nil {
			log.Print(err)

			// Commit outcome can be uncertain on connection failure.
			invalidateCache()

			respond(w, 500, map[string]string{
				"error": "commit failed",
			})
			return
		}

		// Successful booking changes the inventory.
		invalidateCache()

		respond(w, 201, map[string]any{
			"booking_id": bookingID,
			"available":  available,
		})
	})

	// ==============================
	// HTTP SERVER
	// ==============================

	var readOK, readShed, bookingCreated, bookingReplay, soldOut, other atomic.Uint64
	started := time.Now()
	var handler http.Handler = mux
	if os.Getenv("LIVE_METRICS") == "1" {
		mux.HandleFunc("GET /demo/metrics", func(w http.ResponseWriter, r *http.Request) {
			age := int64(-1)
			if cur := snapshot.Load(); cur != nil {
				age = time.Since(cur.observedAt).Milliseconds()
			}
			respond(w, 200, map[string]any{
				"instance": started.UnixNano(), "uptime_s": time.Since(started).Seconds(),
				"read_ok": readOK.Load(), "read_shed": readShed.Load(),
				"booking_created": bookingCreated.Load(), "booking_replay": bookingReplay.Load(),
				"sold_out": soldOut.Load(), "other": other.Load(), "snapshot_age_ms": age,
			})
		})
		handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			read := r.Method == "GET" && r.URL.Path == "/tickets"
			book := r.Method == "POST" && r.URL.Path == "/bookings"
			if !read && !book {
				mux.ServeHTTP(w, r)
				return
			}
			rw := &demoResponse{ResponseWriter: w}
			mux.ServeHTTP(rw, r)
			switch {
			case read && rw.status == 200:
				readOK.Add(1)
			case read && rw.status == 503:
				readShed.Add(1)
			case book && rw.status == 201:
				bookingCreated.Add(1)
			case book && rw.status == 200 && rw.Header().Get("Idempotency-Replayed") == "true":
				bookingReplay.Add(1)
			case book && rw.status == 409:
				soldOut.Add(1)
			default:
				other.Add(1)
			}
		})
	}

	server := &http.Server{
		Addr:              ":8080",
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
	}

	log.Println("PROJECT ZERO listening on :8080")

	log.Fatal(server.ListenAndServe())
}
