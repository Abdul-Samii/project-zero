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

	log.Printf("Database pool: MaxConns=%d", config.MaxConns)

	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		log.Fatal(err)
	}

	defer pool.Close()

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

	queryTickets := func(ctx context.Context) (map[string]int, error) {

		var capacity, available, booked int

		err := pool.QueryRow(ctx, `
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

		if cacheTTL == 0 {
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

	// Create booking.
	mux.HandleFunc("POST /bookings", func(w http.ResponseWriter, r *http.Request) {

		ctx := r.Context()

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

	server := &http.Server{
		Addr:              ":8080",
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
	}

	log.Println("PROJECT ZERO listening on :8080")

	log.Fatal(server.ListenAndServe())
}
