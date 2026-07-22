import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Trend } from 'k6/metrics';

// Each iteration: POST /hit -> wait 5s -> GET /fetch?key=...
// The value lives for 10s, so a fetch at 5s must always hit. Anything else
// means the cache dropped it early (eviction, restart, connection churn).
const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';
const FETCH_DELAY = Number(__ENV.FETCH_DELAY || 5);
const EXPECTED_BYTES = 2048;

const cacheHits = new Counter('cache_hits');
const cacheMisses = new Counter('cache_misses');
const fetchAge = new Trend('fetch_age_seconds');

export const options = {
  scenarios: {
    hit_then_fetch: {
      executor: 'constant-arrival-rate',
      rate: 10000,
      timeUnit: '1s',
      duration: __ENV.DURATION || '1m',
      // Each iteration parks for FETCH_DELAY seconds, so VUs must cover
      // rate * delay concurrent iterations plus headroom.
      preAllocatedVUs: 1000,
      maxVUs: 300000,
    },
  },
  thresholds: {
    // A fetch inside the TTL window must never miss.
    cache_misses: ['count==0'],
    checks: ['rate==1.0'],
    'http_req_failed{expected_response:true}': ['rate<0.01'],
    'http_req_duration{scenario:hit_then_fetch}': ['p(95)<200'],
  },
};

export default function () {
  const hitRes = http.post(`${BASE_URL}/hit`, null, {
    tags: { endpoint: 'hit' },
  });

  const hitOk = check(hitRes, {
    'hit returned 200': (r) => r.status === 200,
    'hit returned a key': (r) => !!r.json('key'),
    'hit stored 2KB': (r) => r.json('bytes') === EXPECTED_BYTES,
  });
  if (!hitOk) {
    return;
  }

  const key = hitRes.json('key');
  const storedAt = Date.now();

  sleep(FETCH_DELAY);

  const fetchRes = http.get(`${BASE_URL}/fetch?key=${key}`, {
    tags: { endpoint: 'fetch' },
  });

  fetchAge.add((Date.now() - storedAt) / 1000);

  if (fetchRes.status === 200) {
    cacheHits.add(1);
  } else if (fetchRes.status === 404) {
    cacheMisses.add(1);
  }

  check(fetchRes, {
    'fetch hit the cache': (r) => r.status === 200 && r.json('hit') === true,
    'fetch returned 2KB': (r) => r.json('bytes') === EXPECTED_BYTES,
  });
}
