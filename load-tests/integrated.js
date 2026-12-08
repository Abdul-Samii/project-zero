import http from 'k6/http';
import { check } from 'k6';
import exec from 'k6/execution';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://127.0.0.1:8080';
const snapshotMode = __ENV.EXPECT_SNAPSHOT === '1';
const created = new Counter('booking_created');
const replayAttempt = new Counter('replay_attempt');
const replayOK = new Counter('replay_success');
const replayMismatch = new Counter('replay_mismatch');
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
        replay_mismatch: ['count==0'],
        replay_success: ['count>=1500'],
        'http_req_duration{scenario:bookings,status:200}': ['p(95)<500'],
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
    // iterationInTest is unique within this scenario, independent of VU reuse.
    const index = exec.scenario.iterationInTest;
    const key = `integrated-${index}`;
    const params = {headers: {'Idempotency-Key': key}};
    const r = http.post(`${BASE_URL}/bookings`, null, params);
    let body;
    let valid = false;
    try {
        body = r.json();
        valid = r.status === 201 && Number.isInteger(body.booking_id) && body.booking_id > 0 &&
            Number.isInteger(body.available) && body.available >= 0 && body.available < 20000 &&
            r.headers['Idempotency-Replayed'] === 'false';
    } catch (_) {}
    created.add(valid ? 1 : 0);
    unexpected.add(valid ? 0 : 1);
    check(r, {'valid new keyed booking': () => valid});
    // Replay one in ten successfully completed logical operations. The extra
    // HTTP request is not counted as another booking or another iteration.
    const replay = valid && index % 10 === 0;
    replayAttempt.add(replay ? 1 : 0);
    let same = false;
    if (replay) {
        const again = http.post(`${BASE_URL}/bookings`, null, params);
        try {
            const d = again.json();
            same = again.status === 200 && again.headers['Idempotency-Replayed'] === 'true' &&
                d.booking_id === body.booking_id && d.available === body.available;
        } catch (_) {}
        check(again, {'replay returns identical booking': () => same});
    }
    replayOK.add(same ? 1 : 0);
    replayMismatch.add(replay && !same ? 1 : 0);
}

// Machine-readable metrics, without remote JS imports or a host-mounted volume.
export function handleSummary(data) {
    return {stdout: '\nPROJECT_ZERO_SUMMARY ' + JSON.stringify(data) + '\n'};
}
