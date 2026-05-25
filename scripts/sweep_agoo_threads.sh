#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
OUT_DIR=/tmp/sweep_results
mkdir -p "$OUT_DIR"

THREADS_SET=(2 4 8)

for t in "${THREADS_SET[@]}"; do
  echo "=== Running sweep for AGOO_THREADS=${t} ==="
  # write override compose file
  cat > docker-compose.override.yml <<EOF
version: '3.8'
services:
  api1:
    environment:
      - AGOO_THREADS=${t}
  api2:
    environment:
      - AGOO_THREADS=${t}
EOF

  docker compose up -d --build api1 api2

  # wait for both containers to report ready on their internal port
  for svc in rinha-api1 rinha-api2; do
    echo "Waiting for $svc to report /ready..."
    SECONDS=0
    until docker exec "$svc" bash -lc "curl -sfS http://127.0.0.1:3000/ready >/dev/null 2>&1"; do
      sleep 1
      if [ "$SECONDS" -gt 60 ]; then
        echo "Timeout waiting for $svc to be ready" >&2
        docker logs --tail 200 "$svc" >&2 || true
        exit 1
      fi
    done
    echo "$svc ready"
  done

  # capture logs while running k6
  docker logs --tail 200 rinha-nginx > "$OUT_DIR/nginx_${t}.log" || true
  docker logs --tail 200 rinha-api1 > "$OUT_DIR/api1_${t}.log" || true
  docker logs --tail 200 rinha-api2 > "$OUT_DIR/api2_${t}.log" || true

  echo "Running k6 for threads=${t}"
  docker run --rm --network host -v /tmp/step_ramp.js:/tests/step_ramp.js -w /tests grafana/k6:latest run step_ramp.js > "$OUT_DIR/k6_${t}.txt" 2>&1 || true

  # collect logs after run
  docker logs --tail 500 rinha-nginx >> "$OUT_DIR/nginx_${t}.log" || true
  docker logs --tail 500 rinha-api1 >> "$OUT_DIR/api1_${t}.log" || true
  docker logs --tail 500 rinha-api2 >> "$OUT_DIR/api2_${t}.log" || true

  echo "Sweep for ${t} complete. Results in $OUT_DIR"
done

echo "All sweeps complete. Files in $OUT_DIR"
