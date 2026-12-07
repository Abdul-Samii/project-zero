package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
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
	config, err := pgxpool.ParseConfig(os.Getenv("DATABASE_URL"))
	if err != nil {
		log.Fatal(err)
	}
	config.MaxConns = 10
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

	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		if err := pool.Ping(r.Context()); err != nil {
			respond(w, 503, map[string]string{"status": "unavailable"})
			return
		}
		respond(w, 200, map[string]string{"status": "ok"})
	})
	mux.HandleFunc("GET /tickets", func(w http.ResponseWriter, r *http.Request) {
		var capacity, available, booked int
		err := pool.QueryRow(r.Context(), `SELECT capacity, available,
            (SELECT count(*) FROM bookings WHERE event_id = 1)
            FROM events WHERE id = 1`).Scan(&capacity, &available, &booked)
		if err != nil {
			log.Print(err)
			respond(w, 500, map[string]string{"error": "database error"})
			return
		}
		respond(w, 200, map[string]int{"capacity": capacity, "available": available, "booked": booked})
	})
	mux.HandleFunc("POST /bookings", func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()
		tx, err := pool.Begin(ctx)
		if err != nil {
			log.Print(err)
			respond(w, 500, map[string]string{"error": "database error"})
			return
		}
		defer tx.Rollback(context.Background())
		var available int
		err = tx.QueryRow(ctx, `UPDATE events SET available = available - 1
            WHERE id = 1 AND available > 0 RETURNING available`).Scan(&available)
		if errors.Is(err, pgx.ErrNoRows) {
			respond(w, 409, map[string]string{"error": "sold out"})
			return
		}
		if err != nil {
			log.Print(err)
			respond(w, 500, map[string]string{"error": "database error"})
			return
		}
		var bookingID int64
		err = tx.QueryRow(ctx, `INSERT INTO bookings(event_id) VALUES (1) RETURNING id`).Scan(&bookingID)
		if err != nil {
			log.Print(err)
			respond(w, 500, map[string]string{"error": "database error"})
			return
		}
		if err := tx.Commit(ctx); err != nil {
			log.Print(err)
			respond(w, 500, map[string]string{"error": "commit failed"})
			return
		}
		respond(w, 201, map[string]any{"booking_id": bookingID, "available": available})
	})
	server := &http.Server{Addr: ":8080", Handler: mux, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second}
	log.Println("PROJECT ZERO baseline listening on :8080")
	log.Fatal(server.ListenAndServe())
}
