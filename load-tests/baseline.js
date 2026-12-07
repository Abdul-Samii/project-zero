
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = 'http://127.0.0.1:8080';
const RATE = Number(__ENV.RATE || 100);

export const options = {
    scenarios: {
        baseline: {
            executor: 'constant-arrival-rate',
            rate: RATE,
            timeUnit: '1s',
            duration: '30s',
            preAllocatedVUs: 300,
            maxVUs: 1000,
        },
    },

    thresholds: {
        http_req_duration: ['p(95)<200'],
        http_req_failed: ['rate<0.01'],
        checks: ['rate>0.99'],
        dropped_iterations: ['count==0'],
    },

    summaryTrendStats: [
        'avg', 'min', 'med',
        'max', 'p(90)', 'p(95)', 'p(99)'
    ],
};

export default function () {
    const response = http.get(`${BASE_URL}/tickets`);

    check(response, {
        'status is 200': (r) => r.status === 200,
        'response is valid': (r) => {
            try {
                const data = r.json();

                return data.available >= 0 &&
                    data.available + data.booked === data.capacity;
            } catch (_) {
                return false;
            }
        },
    });
}
