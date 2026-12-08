// Load test for "scheduled-peaks": quiet -> opening evening -> quiet.
// docker run --rm -i -e URL=https://<alb> grafana/k6:1.4.0 run --insecure-skip-tls-verify - < load/peak.js
import http from "k6/http";
import { check } from "k6";

const peak = Number(__ENV.RATE || 300); // requests per second

export const options = {
  scenarios: {
    evening: {
      executor: "ramping-arrival-rate",
      startRate: 10,
      timeUnit: "1s",
      preAllocatedVUs: 100,
      maxVUs: 600,
      stages: [
        { target: 10, duration: "2m" }, // before the opening
        { target: peak, duration: "3m" }, // visitors arrive
        { target: peak, duration: "10m" }, // peak: more pods, then more nodes
        { target: 10, duration: "1m" }, // closing
        { target: 10, duration: "4m" }, // pods scale back in
      ],
    },
  },
  thresholds: {
    http_req_failed: ["rate<0.01"],
    http_req_duration: ["p(95)<1000"],
  },
};

export default function () {
  const res = http.get(`${__ENV.URL}/api/items?limit=100`);
  check(res, { "status is 200": (r) => r.status === 200 });
}
