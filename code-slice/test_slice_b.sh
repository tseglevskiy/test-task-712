#!/usr/bin/env bash
# test_slice_b.sh — smoke tests for Slice B (metering + rate-limit middleware)
#
# Assumes the server is already running on localhost:3001.
# Run:  bash test_slice_b.sh
#
# Exit codes: 0 = all passed, 1 = one or more failed.

set -euo pipefail

BASE="http://localhost:3001"
# Unique token per run so we always start with a fresh Valkey bucket.
TOKEN="psk-test-$(date +%s)"
AUTH=(-H "Authorization: Bearer $TOKEN")
PAYLOAD='{"model":"parasail-llama-3.1-8b-instruct","messages":[{"role":"user","content":"hi"}]}'
CHAT_HEADERS=(-H "Content-Type: application/json")
PASS=0
FAIL=0

ok()   { echo "  ✅  $1"; ((PASS++)) || true; }
fail() { echo "  ❌  $1"; ((FAIL++)) || true; }
info() { echo ""; echo "▶ $1"; }

# ── 1. Server health ──────────────────────────────────────────────────────────

info "1. Server reachable"
code=$(curl -s -o /dev/null -w "%{http_code}" "$BASE/healthz")
if [[ "$code" == "200" ]]; then
  ok "GET /healthz → 200"
else
  fail "GET /healthz → $code (is the server running? cd repo-root && docker compose up -d --build)"
  exit 1
fi

# ── 2. Headroom endpoint ──────────────────────────────────────────────────────

info "2. GET /v1/me/usage — initial state (fresh token, full bucket)"
code=$(curl -s -o /dev/null -w "%{http_code}" "${AUTH[@]}" "$BASE/v1/me/usage")
if [[ "$code" == "200" ]]; then
  ok "GET /v1/me/usage → 200"
else
  fail "GET /v1/me/usage → $code  (endpoint not implemented)"
fi

usage=$(curl -s "${AUTH[@]}" "$BASE/v1/me/usage")
echo "  $usage" | python3 -m json.tool 2>/dev/null || echo "  $usage"

for field in requests_this_minute requests_limit monthly_spend_usd monthly_limit_usd; do
  if echo "$usage" | grep -q "\"$field\""; then
    ok "  response contains '$field'"
  else
    fail "  response missing '$field'"
  fi
done

# ── 3. Requests pass through until limit ──────────────────────────────────────

info "3. Firing requests — watching status codes as bucket drains"
hit_429=false
retry_after_header=""
total_200=0
total_429=0

for i in $(seq 1 20); do
  resp=$(curl -s -D - "${AUTH[@]}" "${CHAT_HEADERS[@]}" \
    -d "$PAYLOAD" -X POST "$BASE/v1/chat/completions")
  status=$(echo "$resp" | head -1 | awk '{print $2}')
  printf "  Request %2d: %s\n" "$i" "$status"
  if [[ "$status" == "200" ]]; then
    ((total_200++)) || true
  elif [[ "$status" == "429" ]]; then
    ((total_429++)) || true
    if ! $hit_429; then
      hit_429=true
      retry_after_header=$(echo "$resp" | grep -i "^retry-after:" | head -1 | awk '{print $2}' | tr -d '\r')
    fi
  fi
done

if [[ "$total_200" -gt 0 ]]; then
  ok "$total_200 requests passed (200) before limit"
else
  fail "No requests returned 200"
fi

if $hit_429; then
  ok "Rate limit fired after $total_200 requests (total 429s: $total_429)"
else
  fail "No 429 after 20 requests (rate limiting not enforced)"
fi

# ── 4. 429 response shape ─────────────────────────────────────────────────────

info "4. 429 response shape"
if $hit_429; then
  if [[ -n "$retry_after_header" ]] && [[ "$retry_after_header" =~ ^[0-9]+$ ]]; then
    ok "Retry-After: $retry_after_header (numeric seconds)"
  else
    fail "Retry-After header missing or not numeric (got: '${retry_after_header}')"
  fi

  resp_body=$(curl -s "${AUTH[@]}" "${CHAT_HEADERS[@]}" -d "$PAYLOAD" -X POST "$BASE/v1/chat/completions")
  echo "  $(echo "$resp_body" | python3 -m json.tool 2>/dev/null || echo "$resp_body")"
  if echo "$resp_body" | grep -q '"rate_limit_exceeded"'; then
    ok "429 body contains rate_limit_exceeded error type"
  else
    fail "429 body missing expected error type"
  fi
else
  fail "Skipped (no 429 observed)"
fi

# ── 5. Usage after exhaustion ─────────────────────────────────────────────────

info "5. GET /v1/me/usage — after bucket exhausted"
usage=$(curl -s "${AUTH[@]}" "$BASE/v1/me/usage")
echo "  $(echo "$usage" | python3 -m json.tool 2>/dev/null || echo "$usage")"
tokens_remaining=$(echo "$usage" | grep -o '"tokens_remaining":[0-9]*' | grep -o '[0-9]*$' || echo "?")
if [[ "$tokens_remaining" == "0" ]]; then
  ok "tokens_remaining = 0 (bucket empty)"
elif [[ "$tokens_remaining" =~ ^[0-9]+$ ]]; then
  ok "tokens_remaining = $tokens_remaining (bucket tracking)"
else
  fail "Could not read tokens_remaining"
fi

# ── 6. Wait for refill, confirm 200 returns ───────────────────────────────────

if $hit_429 && [[ "$retry_after_header" =~ ^[0-9]+$ ]]; then
  wait_secs=$(( retry_after_header + 1 ))
  info "6. Waiting ${wait_secs}s for bucket to refill (Retry-After was ${retry_after_header}s)..."
  sleep "$wait_secs"

  info "   GET /v1/me/usage — after refill"
  usage=$(curl -s "${AUTH[@]}" "$BASE/v1/me/usage")
  echo "  $(echo "$usage" | python3 -m json.tool 2>/dev/null || echo "$usage")"

  code=$(curl -s -o /dev/null -w "%{http_code}" "${AUTH[@]}" "${CHAT_HEADERS[@]}" \
    -d "$PAYLOAD" -X POST "$BASE/v1/chat/completions")
  echo "  Request after refill: $code"
  if [[ "$code" == "200" ]]; then
    ok "200 returned after bucket refill"
  else
    fail "Expected 200 after refill, got $code"
  fi
else
  info "6. Skipped (no 429 was observed, no refill to wait for)"
fi

# ── 7. Spend cap ──────────────────────────────────────────────────────────────
# Uses a real API key (created via POST /v1/api-keys) with a tiny spend cap so
# we can exhaust it in a few requests. The rate-limit test token is not in the
# store so spend tracking silently no-ops for it — we need a real key here.

info "7. Spend cap enforcement"

# Create a key with a $0.00005 cap (hit after ~5 completions at cheapest model)
CAP_KEY_RESP=$(curl -s -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"name":"spend-cap-test","spend_limit_usd":0.00005}' \
  -X POST "$BASE/v1/api-keys")
CAP_SECRET=$(echo "$CAP_KEY_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['secret'])" 2>/dev/null || echo "")
CAP_KEY_ID=$(echo "$CAP_KEY_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])" 2>/dev/null || echo "")

if [[ -z "$CAP_SECRET" ]]; then
  fail "Could not create API key for spend cap test"
else
  ok "Created key with \$0.00005 spend cap"

  # Check initial headroom
  initial_usage=$(curl -s -H "Authorization: Bearer $CAP_SECRET" "$BASE/v1/me/usage")
  echo "  Initial usage: $(echo "$initial_usage" | python3 -c 'import sys,json; d=json.load(sys.stdin); print("spend=" + str(d["monthly_spend_usd"]) + " / limit=" + str(d["monthly_limit_usd"]))')"

  # Fire completions until the cap blocks us
  cap_hit=false
  for i in $(seq 1 15); do
    code=$(curl -s -o /dev/null -w "%{http_code}" \
      -H "Authorization: Bearer $CAP_SECRET" \
      "${CHAT_HEADERS[@]}" -d "$PAYLOAD" -X POST "$BASE/v1/chat/completions")
    printf "  Spend-cap request %2d: %s\n" "$i" "$code"
    if [[ "$code" == "429" ]]; then
      cap_hit=true
      break
    fi
  done

  if $cap_hit; then
    ok "Spend cap hit — got 429"

    # Show usage at cap (full JSON)
    echo ""
    echo "  Usage at cap:"
    curl -s -H "Authorization: Bearer $CAP_SECRET" "$BASE/v1/me/usage" | python3 -m json.tool | sed 's/^/    /'

    # Check it's the right error type
    body=$(curl -s -H "Authorization: Bearer $CAP_SECRET" "${CHAT_HEADERS[@]}" \
      -d "$PAYLOAD" -X POST "$BASE/v1/chat/completions")
    echo "  429 body:"
    echo "$body" | python3 -m json.tool 2>/dev/null | sed 's/^/    /' || echo "    $body"
    if echo "$body" | grep -q '"spend_limit_exceeded"'; then
      ok "429 body contains spend_limit_exceeded error type"
    else
      fail "429 body missing spend_limit_exceeded error type"
    fi

    # Raise the cap and confirm 200 returns
    if [[ -n "$CAP_KEY_ID" ]]; then
      curl -s -H "Authorization: Bearer $CAP_SECRET" -H "Content-Type: application/json" \
        -d '{"spend_limit_usd":10.0}' -X PATCH "$BASE/v1/api-keys/$CAP_KEY_ID" > /dev/null
      ok "Raised spend cap to \$10.00 via PATCH"

      # Show usage after raising
      echo ""
      echo "  Usage after raising cap:"
      curl -s -H "Authorization: Bearer $CAP_SECRET" "$BASE/v1/me/usage" | python3 -m json.tool | sed 's/^/    /'

      code=$(curl -s -o /dev/null -w "%{http_code}" \
        -H "Authorization: Bearer $CAP_SECRET" "${CHAT_HEADERS[@]}" \
        -d "$PAYLOAD" -X POST "$BASE/v1/chat/completions")
      echo "  Request after raising cap: $code"
      if [[ "$code" == "200" ]]; then
        ok "200 returned after raising spend cap"
      else
        fail "Expected 200 after raising cap, got $code"
      fi
    fi
  else
    fail "Spend cap never fired after 15 requests (enforcement not working)"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────

echo ""
echo "  Token used: $TOKEN"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Results: $PASS passed, $FAIL failed"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
