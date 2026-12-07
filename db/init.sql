CREATE TABLE events (
    id integer PRIMARY KEY,
    capacity integer NOT NULL CHECK (capacity >= 0),
    available integer NOT NULL CHECK (available BETWEEN 0 AND capacity)
);
CREATE TABLE bookings (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id integer NOT NULL REFERENCES events(id),
    created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO events (id, capacity, available) VALUES (1, 1000, 1000);
