
import http from 'k6/http';
import { check } from 'k6';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://127.0.0.1:8080';

const created = new Counter('booking_created');
const soldOut = new Counter('booking_sold_out');
const unexpected = new Counter('booking_unexpected');

const bookingStatuses = http.expectedStatuses(201, 409);

export const options = {
    scenarios: {
        reads: {
            executor: 'constant-arrival-rate',
            rate: 10000,
            timeUnit: '1s',
            duration: '30s',
            preAllocatedVUs: 600,
            maxVUs: 1000,
            exec: 'readTickets',
        },

        bookings: {
            executor: 'constant-arrival-rate',
            rate: 500,
            timeUnit: '1s',
            duration: '30s',
            preAllocatedVUs: 50,
            maxVUs: 200,
            exec: 'bookTicket',
        },
    },

    thresholds: {
        'http_req_duration{scenario:reads}': ['p(95)<200'],
        'http_req_duration{scenario:bookings}': ['p(95)<500'],
        'http_req_duration{scenario:bookings,status:201}': ['p(95)<500'],

        checks: ['rate==1'],
        http_req_failed: ['rate==0'],
        dropped_iterations: ['count==0'],

        booking_created: ['count>=15000'],
        booking_sold_out: ['count==0'],
        booking_unexpected: ['count==0'],
    },

    summaryTrendStats: [
        'avg', 'min', 'med', 'max', 'p(95)', 'p(99)'
    ],
};

export function readTickets() {
    const response = http.get(`${BASE_URL}/tickets`);

    check(response, {
        'valid inventory': (r) => {
            try {
                const data = r.json();

                return r.status === 200 &&
                    data.capacity === 20000 &&
                    data.available >= 0 &&
                    data.booked >= 0 &&
                    data.available + data.booked === data.capacity;
            } catch (_) {
                return false;
            }
        },
    });
}

export function bookTicket() {
    const response = http.post(
        `${BASE_URL}/bookings`,
        null,
        { responseCallback: bookingStatuses }
    );

    created.add(response.status === 201 ? 1 : 0);
    soldOut.add(response.status === 409 ? 1 : 0);

    unexpected.add(
        response.status !== 201 &&
        response.status !== 409 ? 1 : 0
    );

    check(response, {
        'valid booking response': (r) => {
            try {
                const data = r.json();

                if (r.status === 201) {
                    return data.booking_id > 0 &&
                        data.available >= 0;
                }

                return r.status === 409 &&
                    data.error === 'sold out';
            } catch (_) {
                return false;
            }
        },
    });
}
