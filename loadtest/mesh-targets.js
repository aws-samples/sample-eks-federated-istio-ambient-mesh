// k6 load test for the federated ambient mesh demo (AWS Retail Store Sample App).
//
// This is the script used for the measurements in the README. Run it with
// Distributed Load Testing on AWS: DLT sets the virtual users, ramp-up and
// hold time from its traffic shape (the README run used 3 tasks x concurrency
// 10 = 30 VUs, 1 min ramp-up, 3 min hold), so this script defines no
// options.scenarios (k6 would then ignore the DLT settings).
//
// Each iteration walks a short shopper path. GET /catalog goes through the ui
// to the GLOBAL `catalog` service: when the local catalog is scaled to zero,
// those requests fail over across the east-west gateway to the other Region,
// and the `Catalog`-tagged http_req_duration series steps up to the
// cross-Region round trip. Requests are tagged by name (Home, Catalog, Cart)
// so loadtest/plot_failover.py can chart each one.
//
// Set TARGET_URL to the Region's ingress hostname printed by
// scripts/05-endpoints.sh, for example http://<ingress-hostname>.
import http from 'k6/http';
import { check, group, sleep } from 'k6';

if (!__ENV.TARGET_URL) {
  throw new Error('Set TARGET_URL to the ingress URL printed by scripts/05-endpoints.sh');
}
const BASE_URL = __ENV.TARGET_URL.replace(/\/$/, '');

export const options = {
  thresholds: {
    http_req_failed: ['rate<0.10'],
    http_req_duration: ['p(95)<3000'],
    checks: ['rate>0.90'],
  },
};

export default function () {
  group('Home', function () {
    const r = http.get(`${BASE_URL}/`, { tags: { name: 'Home' } });
    check(r, { 'home 200': (res) => res.status === 200 });
  });
  sleep(1);

  group('Browse catalog', function () {
    const r = http.get(`${BASE_URL}/catalog`, { tags: { name: 'Catalog' } });
    check(r, { 'catalog 200': (res) => res.status === 200 });
  });
  sleep(1);

  group('View cart', function () {
    const r = http.get(`${BASE_URL}/cart`, { tags: { name: 'Cart' } });
    check(r, { 'cart 200': (res) => res.status === 200 });
  });
  sleep(1);
}
