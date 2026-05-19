# Code Slice — Slice B: Metering + Rate-Limit Middleware

## Which slice and why

Never built rate limiting from scratch — always inherited something or bought a gateway. Curious what the algorithm choices actually feel like in code. Picked this one.

## Where the implementation lives

The implementation extends the existing mock server directly — no separate directory. The assignment spec says *"The mock should still pass its existing smoke tests after your changes — you can extend, you shouldn't break"*, which confirms in-place extension is the expected approach.

Changed/added files:

| File | What changed |
|------|-------------|
| `backend/mock-server/rate_limit.py` | **New.** Token bucket + Valkey client + Lua script |
| `backend/mock-server/routes/me.py` | **New.** `GET /v1/me/usage` endpoint |
| `backend/mock-server/routes/chat.py` | Rate limit check + spend cap check + `_update_spend()` |
| `backend/mock-server/auth.py` | +1 line: `request.state.token = token` after validation |
| `backend/mock-server/store.py` | +`get_api_key_by_token()` — reverse-maps PSK token to stored key |
| `backend/mock-server/main.py` | Registers `me` router |
| `backend/mock-server/requirements.txt` | Added `redis==5.2.1` |
| `docker-compose.yml` | Added Valkey service + `VALKEY_URL`/`RATE_LIMIT_RPM` env vars |

---

## How to run locally

```bash
# Run from the repo root (where docker-compose.yml lives)
docker compose up -d --build
```

Starts Valkey and the mock server together. Server is healthy at **http://localhost:3001** once both containers pass their healthchecks (~5s).  
Interactive Swagger UI: **http://localhost:3001/docs**

```bash
docker compose down   # stop everything
```

**Environment variables** (all optional, set in `.env` or shell):

| Variable | Default | Purpose |
|---|---|---|
| `RATE_LIMIT_RPM` | `10` | Per-key request limit per minute. Low default makes it easy to trigger in manual testing. |
| `VALKEY_URL` | `redis://valkey:6379` | Valkey connection string. Override for an external instance. |

---

## How to test Slice B

Run the smoke-test script from the repo root (server must be running first):

```bash
bash code-slice/test_slice_b.sh
```

The script generates a unique token per run so it always starts with a fresh Valkey bucket — no need to flush state between runs.

### What the script checks

| # | Test | Passes when… |
|---|------|--------------|
| 1 | Server reachable | `GET /healthz` returns 200 |
| 2 | Headroom endpoint (initial state) | Returns 200; JSON shows `tokens_remaining = RATE_LIMIT_RPM`, `requests_this_minute = 0` |
| 3 | Bucket drains correctly | 20 rapid requests — first 10 return 200, remaining return 429; shows each status code |
| 4 | 429 shape | `Retry-After` header is a numeric integer; body contains `rate_limit_exceeded`; prints JSON |
| 5 | Headroom after exhaustion | `tokens_remaining = 0`, `requests_this_minute = 10`; prints JSON |
| 6 | Bucket refills | Waits `Retry-After + 1` seconds; headroom shows `tokens_remaining ≥ 1`; next request returns 200 |
| 7 | Spend cap enforcement | Creates a key with tiny cap via `POST /v1/api-keys`; fires completions; 429 fires with `spend_limit_exceeded`; raising cap via `PATCH` unblocks the key; prints JSON at cap hit and after raise |

### Manual spot-checks

```bash
TOKEN="psk-testkey-testsecret"
PAYLOAD='{"model":"parasail-llama-3.1-8b-instruct","messages":[{"role":"user","content":"hi"}]}'

# Check current headroom
curl -s -H "Authorization: Bearer $TOKEN" http://localhost:3001/v1/me/usage | jq .

# Fire 15 requests to a 10-RPM limit → expect 429 on request 11
for i in $(seq 1 15); do
  curl -s -o /dev/null -w "%{http_code}\n" \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD" \
    -X POST http://localhost:3001/v1/chat/completions
done

# Inspect 429 headers
curl -v \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD" \
  -X POST http://localhost:3001/v1/chat/completions 2>&1 \
  | grep -iE "HTTP/|retry-after|rate_limit"
```

---

## Architecture

### Request wiring

Rate limiting applies only to `POST /v1/chat/completions` (inference endpoint). Other endpoints — key management, deployments, usage — are not rate limited.

```
Incoming request
    │
    ▼
auth_middleware          (auth.py)
    • validates psk-{accesskey}-{secretkey} format
    • sets request.state.token = token
    │
    ▼
simulate_latency_and_errors  (main.py)
    │
    ▼
chat_completions handler  (routes/chat.py)
    • token = request.state.token
    │
    ├─ consume_token(token) → Valkey Lua script
    │       denied → 429 + Retry-After (type: rate_limit_exceeded)
    │
    ├─ store.get_api_key_by_token(token)
    │       spend_used_usd >= spend_limit_usd → 429 (type: spend_limit_exceeded)
    │
    └─ allowed →
          non-streaming: build response → _update_spend() → return
          streaming:     return StreamingResponse(_stream(..., token))
                             └─ yield chunks...
                                yield [DONE]
                                await _update_spend()  ← token count known; update spend
```

### Token bucket algorithm

Each API key (token string) has a bucket in Valkey:

```
Key:    rl:{token_string}
Fields: tokens       float  — current tokens available (0..RATE_LIMIT_RPM)
        last_refill  float  — unix timestamp of last refill calculation
TTL:    300s (refreshed on every request; idle keys expire automatically)
```

Refill is **lazy** — tokens accumulate silently and are applied on the next request, not on a timer. One atomic Lua script per request handles read + refill + consume, serialising all operations for that key.

```lua
-- KEYS[1]  = "rl:{token}"
-- ARGV[1]  = max_tokens   (RATE_LIMIT_RPM)
-- ARGV[2]  = refill_rate  (RATE_LIMIT_RPM / 60, tokens/second)
-- ARGV[3]  = now          (unix timestamp float)
-- ARGV[4]  = ttl          (300)
--
-- Returns: {1, tokens_remaining}  → allowed
--          {0, retry_after_secs}  → denied

local data = redis.call("HMGET", KEYS[1], "tokens", "last_refill")
local tokens, last_refill = tonumber(data[1]), tonumber(data[2])

if tokens == nil then
    -- First request: bucket starts full, consume one.
    tokens = tonumber(ARGV[1]) - 1
    redis.call("HMSET", KEYS[1], "tokens", tokens, "last_refill", ARGV[3])
    redis.call("EXPIRE", KEYS[1], ARGV[4])
    return {1, math.floor(tokens)}
end

local elapsed  = math.max(0, tonumber(ARGV[3]) - last_refill)
local refilled = math.min(tonumber(ARGV[1]), tokens + elapsed * tonumber(ARGV[2]))
local new_tokens = refilled - 1

if new_tokens < 0 then
    local wait = math.ceil((1 - refilled) / tonumber(ARGV[2]))
    return {0, wait}
end

redis.call("HMSET", KEYS[1], "tokens", new_tokens, "last_refill", ARGV[3])
redis.call("EXPIRE", KEYS[1], ARGV[4])
return {1, math.floor(new_tokens)}
```

The script is registered via `SCRIPT LOAD` at startup and called via `EVALSHA` on every request — one Valkey round-trip, no re-sending the script body.

### Spend tracking

`_update_spend()` fires after each successful completion:

1. Look up model pricing from `store.models()` by `model_id`
2. `cost = (prompt_tokens / 1_000_000 × input_price) + (completion_tokens / 1_000_000 × output_price)`
3. Look up the API key record via `store.get_api_key_by_token(token)` — reverse-maps `psk-{accesskey}-{secretkey}` to the stored key using `prefix` + `last_four`
4. `store.update_api_key(key_id, {"spend_used_usd": current + cost})`

If the token doesn't match any stored key (e.g. the test fixture token `psk-testkey-testsecret`), spend tracking silently no-ops. Rate limiting still works — Valkey buckets are keyed by the full token string, independent of the store.

### `GET /v1/me/usage` response schema

```json
{
  "object": "rate_limit_status",
  "requests_this_minute": 3,
  "requests_limit": 10,
  "tokens_remaining": 7,
  "monthly_spend_usd": 312.47,
  "monthly_limit_usd": 500.0
}
```

`requests_this_minute` = `RATE_LIMIT_RPM − tokens_remaining` (approximation; token bucket tracks remaining capacity, not a discrete per-minute counter). `monthly_limit_usd` is `null` if the key has no spend cap configured.

---

## Tradeoffs

- **Token bucket, not fixed window.** Fixed window (`INCR`+`EXPIRE` per minute) is the simpler Redis pattern but has a known burst exploit: a client can send 2× the limit in one second by straddling the window boundary — widely considered inappropriate for public-facing APIs. Sliding window counter (Cloudflare's approach) is a reasonable middle ground. We use token bucket because Anthropic publicly documents using it. One Lua script call per request, one Valkey round-trip.

- **Valkey, fail-open on unavailability.** Valkey is an open-source Redis fork (BSD-3 license); the `redis` Python client connects to both without changes. If Valkey is unreachable, `consume_token()` returns `(True, -1)` — requests pass through without rate limiting rather than returning 503. A rate limiter outage should degrade gracefully. In a full production system, spend tracking would live in Postgres (durable, queryable for billing audit) while the per-minute bucket stays in Valkey (low-latency, ephemeral by design).

- **Spend cap accepts one-request overage.** The monthly spend cap is enforced by checking `spend_used_usd < spend_limit_usd` before the request, then adding actual cost after the response. Because output token count is unknown until the model responds, the last passing request may push spend slightly over the cap. This is the same approach used by OpenAI and Anthropic — both enforce spend caps post-request on last known balance. The alternative (`tokenize: true` pre-estimation, as agentgateway implements) eliminates the overage but adds pre-request latency and requires a per-model tokenizer.

---

## What's NOT done (would do next)

- **Per-key rate limits.** `RATE_LIMIT_RPM` is a global config applied identically to every key. Production would need per-tier or per-key limits — store the limit alongside `spend_limit_usd` in the key record and read it at enforcement time.

- **Monthly spend auto-reset.** `spend_used_usd` accumulates indefinitely; there's no background job to zero it at the start of each calendar month. In the mock, restarting the server reloads seed data. Production needs a scheduled reset (cron or event-driven at billing period rollover).

- **Bucket invalidation on key revocation.** When a key is revoked via `DELETE /v1/api-keys/:id`, its Valkey rate-limit bucket (`rl:{token}`) persists until the 300s TTL expires. A production system would `DEL` the bucket at revocation time so requests with a revoked key fail auth immediately, not on the next refill.

- **Rate limiting on non-inference endpoints.** Key management, deployments, and usage endpoints are currently unmetered. For a production API you'd want at least a coarser global request rate limit across all surfaces, separate from the per-model inference limit.

- **Minor: `get_api_key_by_token()` called twice per request.** The spend cap check (pre-request) and `_update_spend()` (post-request) both call `store.get_api_key_by_token()`, two O(n) scans of the key list. The key record from the pre-check could be threaded through to `_update_spend()` to halve the lookups.
