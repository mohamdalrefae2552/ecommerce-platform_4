#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

require_tools docker
: "${COMPOSE:?Run through make demo-r6}"
prometheus="${PROMETHEUS_URL:-http://localhost:9090}"

query() {
  curl -fsS --max-time 5 --get --data-urlencode "query=$1" "$prometheus/api/v1/query" |
    jq -er '.data.result[0].value[1]'
}

wait_until() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    (( SECONDS < deadline )) || return 1
    sleep 2
  done
}

compose() { $COMPOSE "$@"; }

inventory_up() { [[ "$(query ecommerce_inventory_up)" == 1 ]]; }

restore_inventory() {
  if [[ -n "${restore_needed:-}" ]]; then
    compose start inventory >/dev/null
    wait_until 60 inventory_up
  fi
}
on_exit restore_inventory
trap 'exit 130' INT
trap 'exit 143' TERM
section "R6 — Grafana and Prometheus"
curl -fsS --max-time 5 http://localhost:3000/api/health >/dev/null || die "Start the monitoring stack with make monitor-up"
[[ "$(query 'up{job="edge-metrics"}')" == 1 ]] || die "The HTTP metrics exporter is unavailable"
[[ "$(query 'up{job="rabbitmq"}')" == 1 ]] || die "RabbitMQ metrics are unavailable"
has_load() {
  query 'sum(increase(ecommerce_api_replica_requests_total[2m]))' | jq -e '. | tonumber | . > 0' >/dev/null
}
wait_until 25 has_load || die "Prometheus did not observe the load test"
expect_eq "Prometheus recorded traffic by API replica" yes yes
note "Grafana: http://localhost:3000/d/ecommerce-r6"

section "R6 — one order, one request ID"
# The proof account uses a synthetic email. Leave external email untouched.
[[ "$(compose exec -T worker-mail printenv MAIL_HOST | tr -d '\r')" == mailpit ]] ||
  die "Use Mailpit for the proof order (see docs/12-monitoring.md)"
login_admin
admin="$TOKEN"
login_customer 1
customer="$TOKEN"
request GET '/products?per_page=50' -H "Authorization: Bearer $customer"
product="$(jq -er '[.data[] | select(.stock.status == "in_stock")][0].id' <<<"$BODY")" ||
  die "An in-stock product is required in the first 50 catalogue entries"
trace="r6-$(uuid)"
order_id=""
cancel_proof_order() {
  [[ -n "$order_id" ]] || return 0
  request_json PATCH "/orders/$order_id/status" '{"status":"cancelled"}' -H "Authorization: Bearer $admin" >/dev/null
}
on_exit cancel_proof_order
request_json POST /orders "$(jq -nc --arg p "$product" '{items: [{product_id: $p, quantity: 1}]}')" \
  -H "Authorization: Bearer $customer" -H "Idempotency-Key: $(uuid)" -H "X-Request-Id: $trace"
expect_status "proof order creation" 201
order_id="$(jq -er '.data.id' <<<"$BODY")" || die "No proof order ID received"

trace_log() {
  compose logs --no-log-prefix --since 5m "$1" |
    jq -Rc --arg id "$trace" --arg event "$2" 'fromjson? | select(.request_id == $id and (.message // "" | contains($event)))' |
    awk 'NR==1 {print} END {if (NR==0) exit 1}'
}

for component in 'api|request completed' 'inventory|inventory RPC completed method=ReserveStock' \
  'scheduler|outbox message published' 'worker-mail|message handled'; do
  service="${component%%|*}"
  event="${component#*|}"
  # schedule:work starts its first schedule:run on the next minute boundary.
  # After a fresh deploy the relay may therefore need a full minute to start.
  if wait_until 75 trace_log "$service" "$event" >"$_tmp/trace"; then
    expect_eq "$service logged $trace" 1 "$(wc -l <"$_tmp/trace" | tr -d ' ')"
    cat "$_tmp/trace"
  else
    expect_eq "$service logged $trace" found missing
  fi
done

section "R6 — stop inventory and observe the alert"
inventory_firing() { [[ "$(query 'ALERTS{alertname="InventoryUnavailable",alertstate="firing"}')" == 1 ]]; }
inventory_up || die "Inventory must be healthy before this experiment"
restore_needed=1
compose stop inventory
if wait_until 35 inventory_firing; then
  expect_eq "InventoryUnavailable is firing" firing firing
  note "Prometheus: $prometheus/alerts"
else
  expect_eq "InventoryUnavailable is firing" firing missing
fi
restore_inventory || die "Inventory did not recover"
restore_needed=""
expect_eq "Inventory probe recovered" 1 "$(query ecommerce_inventory_up)"
finish
