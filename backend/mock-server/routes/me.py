"""GET /v1/me/usage — rate-limit headroom and monthly spend for the current key."""
from __future__ import annotations

from fastapi import APIRouter, Request

from rate_limit import get_bucket_status
from store import store

router = APIRouter(prefix="/v1", tags=["me"])


@router.get("/me/usage")
async def get_me_usage(request: Request) -> dict:
    """Return rate-limit headroom and monthly spend for the caller's API key.

    Response fields:
        object               — always "rate_limit_status"
        requests_this_minute — approximate consumed tokens in current window
                               (RATE_LIMIT_RPM - tokens_remaining)
        requests_limit       — configured RATE_LIMIT_RPM
        tokens_remaining     — tokens left in the bucket right now
        monthly_spend_usd    — cumulative spend this month (from store)
        monthly_limit_usd    — per-key spend cap, or null if unlimited
    """
    token: str = getattr(request.state, "token", "")

    bucket = get_bucket_status(token)

    key_rec = store.get_api_key_by_token(token)
    monthly_spend_usd = key_rec.get("spend_used_usd", 0.0) if key_rec else 0.0
    monthly_limit_usd = key_rec.get("spend_limit_usd") if key_rec else None

    return {
        "object": "rate_limit_status",
        "requests_this_minute": bucket["requests_this_minute"],
        "requests_limit": bucket["requests_limit"],
        "tokens_remaining": bucket["tokens_remaining"],
        "monthly_spend_usd": monthly_spend_usd,
        "monthly_limit_usd": monthly_limit_usd,
    }
