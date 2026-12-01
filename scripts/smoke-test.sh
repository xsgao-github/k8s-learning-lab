#!/usr/bin/env bash
#
# Smoke-tests the coffee platform through the Ingress. CI runs this after the
# Helm release is deployed; it can also run against the local kind cluster.
#
# Requires curl. BASE_URL defaults to http://localhost. HOST_HEADER optionally
# sets a Host header, for an environment whose Ingress uses a hostname.

set -euo pipefail

BASE_URL="${BASE_URL:-http://localhost}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-120}"
USER_ID="ci-$(date +%s)-${RANDOM}"

CURL_HEADERS=()
if [ -n "${HOST_HEADER:-}" ]; then
    CURL_HEADERS=(-H "Host: $HOST_HEADER")
fi

# Prints the first value of a JSON string field, e.g. json_string id.
json_string() {
    grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" |
        head -n 1 |
        sed 's/.*"\([^"]*\)"$/\1/' || true
}

deadline=$((SECONDS + TIMEOUT_SECONDS))
echo "Waiting for $BASE_URL/api/products ..."
while :; do
    if body=$(curl -fsS "${CURL_HEADERS[@]}" "$BASE_URL/api/products" 2>/dev/null); then
        products=$(printf '%s' "$body" | grep -o '"id"' | wc -l | tr -d ' ')
        if [ "$products" -eq 5 ]; then
            break
        fi
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
        echo "FAIL: the platform did not return 5 products within ${TIMEOUT_SECONDS}s." >&2
        exit 1
    fi
    sleep 2
done
echo "PASS: platform reachable ($products products)"

curl -fsS "${CURL_HEADERS[@]}" -X POST "$BASE_URL/api/carts/$USER_ID/items" \
    -H 'Content-Type: application/json' \
    -d '{"productId":1,"quantity":2}' >/dev/null

order=$(curl -fsS "${CURL_HEADERS[@]}" -X POST "$BASE_URL/api/orders" \
    -H 'Content-Type: application/json' \
    -d "{\"userId\":\"$USER_ID\"}")
order_id=$(printf '%s' "$order" | json_string id)
if [ -z "$order_id" ]; then
    echo "FAIL: the order response contained no id: $order" >&2
    exit 1
fi
echo "PASS: placed order $order_id"

deadline=$((SECONDS + TIMEOUT_SECONDS))
status=""
while [ "$SECONDS" -lt "$deadline" ]; do
    if body=$(curl -fsS "${CURL_HEADERS[@]}" "$BASE_URL/api/orders/$order_id" 2>/dev/null); then
        status=$(printf '%s' "$body" | json_string status)
        if [ "$status" = "PRINTED" ]; then
            break
        fi
    fi
    sleep 1
done

if [ "$status" != "PRINTED" ]; then
    echo "FAIL: order $order_id ended in '$status' instead of PRINTED." >&2
    exit 1
fi
echo "PASS: order $order_id reached PRINTED"
