# NOTES

## Total time spent

~X hours, split:

- Reading [ARCHITECTURE.md](ARCHITECTURE.md) and orienting: ~30 min
- Recommendations doc: ~3–4 hours
- Code slice (Slice B): ~1-2 hours
- Reflection / write-up: ~30 min

## Optional code slice

**Slice B — Metering + Rate-Limit Middleware.** Start at `code-slice/README.md` for architecture, tradeoffs, and how to run. Implementation is in-place extension of the mock server (`backend/mock-server/`).

Picked Slice B because I've never built rate limiting from scratch — always inherited something or bought a gateway. Wanted to understand what the algorithm choices actually feel like in code. Token bucket over fixed window, Valkey (Redis-compatible), atomic Lua script, fail-open on Valkey unavailability, spend cap enforcement post-request with documented overage tolerance.

## Stack used for the code slice

Python / FastAPI (extending the existing mock server), Valkey (Redis-compatible open-source fork), Docker Compose, atomic Lua scripting for token bucket operations.

## AI tools used

**Cline** — for everything. I'm a former Cline (the company) employee; it's my natural working environment.

**Recommendations doc:** I drove all content — every lived experience, every opinion, every correction. Cline structured the prose, suggested framing, and asked clarifying questions when I was vague. I pushed back and rewrote framing multiple times when the register or reasoning was wrong. The lived-experience entries are entirely mine — Cline had no way to invent those. Cline was the editor and structuring partner; the content and judgment are mine.

**Code slice:** Cline wrote the code. I drove the implementation through specs — I defined what to build, directed the implementation choices, tested the result, and iterated with specific feedback. The algorithm selection (token bucket over fixed window), the tradeoff choices (fail-open, post-request spend enforcement with documented overage tolerance), and the "what's NOT done" list all reflect decisions I made and can defend. I did not type the Python, but I can explain every line of it.

**Where I accepted AI output verbatim vs. directed it:** In the recommendations doc, I accepted prose structure and rewrote framing multiple times. In the code, I accepted generated implementation and directed revisions based on test results and review. Neither document nor code was rubber-stamped.

## The three things from my recommendations I most want to discuss

1. **SLO / error budget definition** — In a Team Lead Infra role, I led the process of defining SLIs and SLOs: got to a first hypothesis and started measuring, but we never completed management buy-in on the error budget. The lesson: an SLO without management agreement on the error budget is just an engineering hypothesis — the question "how much degradation is acceptable?" is a business decision, not an engineering one. I want to talk about what that cross-functional conversation looks like and what breaks when it doesn't happen.

2. **Real-time spend controls** — At Cline, we couldn't enforce hard caps precisely in real time: token count is only known post-generation in streaming flows, and agent loops spike before enforcement fires. We absorbed overages ourselves. I want to walk through what we tried, what failed, and why "soft limits + post-hoc alerts + accept a small overage tolerance" is a deliberate product decision — not an engineering failure.

3. **SOC 2 / security staffing as the real bottleneck** — We used Datadog at Cline for cloud security and compliance. The bottleneck wasn't the tool — it was finding a good security engineer. We tried multiple times, couldn't hire, and sent the minimum required for SOC compliance to Datadog and stopped. I want to discuss that tradeoff: when is "buy the most turnkey option and don't over-invest" the right call, and when does it become a liability?

## What I'd ask for in my first 30 days

If I got the seat:

- **The first 1:1 I'd book:** The most senior engineer who's been on the team the longest — not to talk about plans, but to ask "what's the one thing you'd change if you could, and what's stopped you?"
- **The metric I'd want a dashboard for:** The obvious answer is chat/completions latency — but I'm confident that's already measured. The first dashboard I'd actually want is whatever comes out of the listen tour: the thing engineers say is currently a blind spot or unreliable. If there are no SLOs, that becomes the first metrics project — because you need some agreed definition of "good service" before any other improvement conversation is grounded.
- **The conversation with another team I'd schedule:** Product — to understand who our customers actually are, what product we're delivering, and what we're paid for. Before I can prioritize anything, I need to understand the business context from the people who own it.
- **The thing I'd say "not yet" to:** Any new feature request until I've completed the listen tour and have a clear picture of where the system is fragile. Shipping new features on top of unknown technical risk is how you build invisible debt.

## Feedback on the take-home (optional)

The lived-experience appendix is the best part of this format. Forcing candidates to label every recommendation as Lived or Proposed immediately separates people who've shipped these systems from people who've read about them. I'd keep that.

The phased rollout section ("be opinionated about what gets deferred") is also well-designed — it forces prioritization rather than just listing everything. The "explicitly deferred" block with reasoning is where I felt most like myself.

The code slice was the best part of the take-home. The mock backend came fully configured — no time lost on environment setup, all of it on the actual problem. That's respect for the candidate's time. The choice of slice is a different kind of signal: it makes the experience feel human rather than functional. I enjoyed it and would have done more given the time.
