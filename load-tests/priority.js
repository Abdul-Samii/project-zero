import http from 'k6/http';
import { check } from 'k6';
import exec from 'k6/execution';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://127.0.0.1:8080';
const snapshotMode = __ENV.EXPECT_SNAPSHOT === '1';
const created = new Counter('booking_created');
const unexpected = new Counter('booking_unexpected');
const readOK = new Counter('read_success');
const readShed = new Counter('read_shed');
const readUnexpected = new Counter('read_unexpected');
const readStatuses = http.expectedStatuses(200, 503);
const phaseThresholds = {};
for (const phase of ['before', 'spike', 'recovery']) {
    phaseThresholds[`http_req_duration{scenario:reads,phase:${phase},status:200}`] = ['p(95)<200'];
    // Each phase offers nominally 300,000 reads; require at least 90% useful responses.
    phaseThresholds[`read_success{phase:${phase}}`] = ['count>=270000'];
    phaseThresholds[`read_shed{phase:${phase}}`] = ['count>=0'];
}

export const options = {
    scenarios: {
        reads: {
            executor: 'constant-arrival-rate', rate: 10000,
            timeUnit: '1s', duration: '90s', preAllocatedVUs: 600,
            maxVUs: 1000, exec: 'readTickets',
        },
        bookings: {
            executor: 'constant-arrival-rate', startTime: '30s', rate: 500,
            timeUnit: '1s', duration: '30s', preAllocatedVUs: 50,
            maxVUs: 200, exec: 'bookTicket',
        },
    },
    thresholds: {
        ...phaseThresholds,
        'http_req_duration{scenario:bookings,status:201}': ['p(95)<500'],
        'checks{scenario:reads}': ['rate==1'],
        'checks{scenario:bookings}': ['rate==1'],
        'dropped_iterations{scenario:reads}': ['count==0'],
        'dropped_iterations{scenario:bookings}': ['count==0'],
        http_req_failed: ['rate==0'],
        dropped_iterations: ['count==0'],
        booking_created: ['count>=15000'],
        booking_unexpected: ['count==0'],
        read_unexpected: ['count==0'],
    },
    summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(95)', 'p(99)'],
};

export function readTickets() {
    const elapsed = exec.instance.currentTestRunDuration;
    const phase = elapsed < 30000 ? 'before' : elapsed < 60000 ? 'spike' : 'recovery';
    const tags = { phase };
    const r = http.get(`${BASE_URL}/tickets`, {
        tags, responseCallback: readStatuses,
    });

    let validRead = false;
    let validShed = false;
    try {
        const d = r.json();
        validRead = r.status === 200 && d.capacity === 20000 &&
            Number.isInteger(d.available) && Number.isInteger(d.booked) &&
            d.available >= 0 && d.booked >= 0 &&
            d.available + d.booked === d.capacity;
        if (snapshotMode && validRead) {
            const age = r.headers['X-Snapshot-Age-Ms'];
            validRead = typeof age === 'string' && /^\d+$/.test(age) && Number(age) <= 250;
        }
        validShed = r.status === 503 && d.error === 'read overload' &&
            (!snapshotMode || r.headers['X-Overload-Reason'] === 'snapshot-expired');
    } catch (_) {}

    check(r, {
        'valid inventory or explicit overload response': () => validRead || validShed,
    }, tags);
    readOK.add(validRead ? 1 : 0, tags);
    readShed.add(validShed ? 1 : 0, tags);
    readUnexpected.add(validRead || validShed ? 0 : 1, tags);
}

export function bookTicket() {
    const r = http.post(`${BASE_URL}/bookings`, null);
    created.add(r.status === 201 ? 1 : 0);
    unexpected.add(r.status === 201 ? 0 : 1);
    check(r, {
        'valid booking': (r) => {
            try {
                const d = r.json();
                return r.status === 201 && d.booking_id > 0 && d.available >= 0 && d.available < 20000;
            } catch (_) { return false; }
        },
    });
}
