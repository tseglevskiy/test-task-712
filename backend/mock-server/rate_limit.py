"""Token-bucket rate limiter backed by Valkey (Redis-compatible).

Rate limiting is applied per API key (token string) on inference endpoints.
The bucket refills continuously at RATE_LIMIT_RPM / 60 tokens per second.

Valkey key schema:
    Key:    rl:{token_string}
    Fields: tokens       float  — current tokens in bucket (0..RATE_LIMIT_RPM)
            last_refill  float  — unix timestamp of last refill calculation
    TTL:    BUCKET_TTL seconds (refreshed on every request)

Algorithm: Anthropic uses token bucket for their API rate limits. Fixed window
(INCR+EXPIRE) is simpler but allows 2× the limit at window boundaries — widely
considered inappropriate for public-facing APIs. Sliding window counter is a
reasonable middle ground but token bucket matches established provider behaviour.

Fail-open: if Valkey is unreachable, consume_token() returns (True, -1) so a
store outage does not take the API down.
"""
from __future__ import annotations

import os
import time

import redis

# ── Configuration ─────────────────────────────────────────────────────────────

VALKEY_URL: str = os.getenv("VALKEY_URL", "redis://localhost:6379")

# Default 10 RPM — low enough to trigger in manual testing without waiting.
# Set RATE_LIMIT_RPM env var to override (e.g. 60 for production-like behaviour).
RATE_LIMIT_RPM: int = int(os.getenv("RATE_LIMIT_RPM", "10"))

# Refill rate: tokens per second.
REFILL_RATE: float = RATE_LIMIT_RPM / 60.0

# Bucket TTL: expire idle keys after 5 minutes.
BUCKET_TTL: int = 300

# ── Lua script ────────────────────────────────────────────────────────────────
# Atomic token bucket consume. Registered as EVALSHA on first use.
#
# KEYS[1]  = bucket key, e.g. "rl:psk-abc-def"
# ARGV[1]  = max_tokens  (int,   RATE_LIMIT_RPM)
# ARGV[2]  = refill_rate (float, tokens/second)
# ARGV[3]  = now         (float, unix timestamp)
# ARGV[4]  = ttl         (int,   BUCKET_TTL)
#
# Returns: {allowed, value}
#   allowed=1, value=floor(tokens_remaining) → request permitted
#   allowed=0, value=retry_after_seconds     → rate limit hit

_LUA_SCRIPT = """
local key         = KEYS[1]
local max_tokens  = tonumber(ARGV[1])
local refill_rate = tonumber(ARGV[2])
local now         = tonumber(ARGV[3])
local ttl         = tonumber(ARGV[4])

local data        = redis.call("HMGET", key, "tokens", "last_refill")
local tokens      = tonumber(data[1])
local last_refill = tonumber(data[2])

if tokens == nil then
    -- First request for this token: bucket starts full, consume one immediately.
    tokens = max_tokens - 1
    redis.call("HMSET", key, "tokens", tokens, "last_refill", now)
    redis.call("EXPIRE", key, ttl)
    return {1, math.floor(tokens)}
end

-- Lazy refill: add tokens proportional to time elapsed since last request.
local elapsed  = math.max(0, now - last_refill)
local refilled = math.min(max_tokens, tokens + elapsed * refill_rate)
local new_tokens = refilled - 1  -- consume one token

if new_tokens < 0 then
    -- Bucket empty. Return seconds until one token refills.
    local wait = math.ceil((1 - refilled) / refill_rate)
    return {0, wait}
end

redis.call("HMSET", key, "tokens", new_tokens, "last_refill", now)
redis.call("EXPIRE", key, ttl)
return {1, math.floor(new_tokens)}
"""

# ── Redis client (module-level singleton) ─────────────────────────────────────

_redis_client: redis.Redis | None = None
_script_sha: str | None = None


def _get_redis() -> redis.Redis:
    global _redis_client
    if _redis_client is None:
        _redis_client = redis.from_url(VALKEY_URL, decode_responses=False)
    return _redis_client


def _get_script_sha() -> str:
    """Register the Lua script on first use; return its SHA for EVALSHA."""
    global _script_sha
    if _script_sha is None:
        r = _get_redis()
        _script_sha = r.script_load(_LUA_SCRIPT)
    return _script_sha


# ── Public API ────────────────────────────────────────────────────────────────

def consume_token(token: str) -> tuple[bool, int]:
    """Try to consume one token from the bucket for the given API key.

    Returns:
        (True,  tokens_remaining)    — request allowed
        (False, retry_after_seconds) — rate limit hit
        (True,  -1)                  — Valkey unreachable; fail open
    """
    try:
        r = _get_redis()
        sha = _get_script_sha()
        key = f"rl:{token}"
        result = r.evalsha(
            sha,
            1,              # numkeys
            key,            # KEYS[1]
            RATE_LIMIT_RPM, # ARGV[1]
            REFILL_RATE,    # ARGV[2]
            time.time(),    # ARGV[3]
            BUCKET_TTL,     # ARGV[4]
        )
        allowed = int(result[0])
        value = int(result[1])
        return (bool(allowed), value)
    except redis.RedisError:
        # Fail open: a Valkey outage should not take the API down.
        return (True, -1)


def get_bucket_status(token: str) -> dict:
    """Read the current bucket state without consuming a token.

    Returns a dict suitable for inclusion in GET /v1/me/usage.
    Falls back to a full bucket if the key doesn't exist or Valkey is down.
    """
    try:
        r = _get_redis()
        key = f"rl:{token}"
        data = r.hmget(key, "tokens", "last_refill")
        raw_tokens = data[0]

        if raw_tokens is None:
            # Key doesn't exist yet — bucket is full.
            tokens_remaining = RATE_LIMIT_RPM
        else:
            # Apply any pending refill so the status reflects current state.
            stored = float(raw_tokens)
            last_refill_raw = data[1]
            if last_refill_raw is not None:
                elapsed = max(0.0, time.time() - float(last_refill_raw))
                tokens_remaining = min(RATE_LIMIT_RPM, stored + elapsed * REFILL_RATE)
            else:
                tokens_remaining = stored

        requests_this_minute = max(0, RATE_LIMIT_RPM - int(tokens_remaining))
        return {
            "tokens_remaining": int(tokens_remaining),
            "requests_this_minute": requests_this_minute,
            "requests_limit": RATE_LIMIT_RPM,
        }
    except redis.RedisError:
        return {
            "tokens_remaining": RATE_LIMIT_RPM,
            "requests_this_minute": 0,
            "requests_limit": RATE_LIMIT_RPM,
        }
