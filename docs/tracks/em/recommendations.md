# Recommendations

## Headline

The headline move in the first 90 days is not to ship anything — it's to *understand*. I would talk to every engineer on the team and systematically extract what they know: not just what we have, but what's broken, where it hurts, and where the bottlenecks are. Engineers always know where the bodies are buried. A new leader who listens first and extracts that knowledge deliberately — rather than arriving with a plan — will make better decisions with everything that follows. Alongside that, I'd align with management on SLOs and error budgets, launch a handful of buy decisions that immediately free the team from infrastructure maintenance (SSO, secrets management, observability tooling), and establish a capacity planning relationship with the inference platform. None of the larger recommendations in this document make sense without first understanding the system as it actually is — not as it was designed to be.

## Top 3 risks at 10× platform load

For each: what breaks, what evidence in [ARCHITECTURE.md](ARCHITECTURE.md)
points to it, and what you'd do.

### 1. Upstream inference platform rate limits

**What breaks:** At 10×, our request volume may exceed the capacity agreements or rate limits we have with the inference platform. Since inference is the core product, any throttling or hard limit on the upstream layer immediately degrades service for all customers — and we can't fix it without coordination with a team we don't control.

**Evidence in the doc:** *"You do not own the inference engine, model serving layer, or GPU fleet. You depend on those systems, and your customers experience their failures through your product surface."* No mention of capacity agreements or headroom.

**What I'd do:** Week 1 — understand current rate limits and capacity agreement with the inference team. Is there headroom? Is there a process for requesting increases? Establish a joint capacity planning process — growth should be coordinated, not reactive. This also requires SLOs for inference-dependent endpoints: without them, you can't distinguish "our problem" from "their problem" during an incident.

### 2. Relational database write amplification

**What breaks:** Every API request potentially writes rows — usage events, audit records, billing records, rate-limit counters. At 10×, these tables grow rapidly, write lock contention increases, and queries that were fast at baseline become slow. Relational databases are optimized for consistency and reads, not horizontal write scale.

**Evidence in the doc:** A single "relational data store" backs the entire product layer. No mention of partitioning, read replicas, write queues, or separation of hot-write tables from transactional data — an intentional gap. We don't know how this is designed.

**What I'd do:** Week 1 — pain map interview with the team: *"If traffic 10x'd tomorrow, what's your first concern?"* Engineers almost always know the hot tables. Pull current table sizes, growth rates, slow query log, and connection pool utilization. If SLIs/SLOs exist, use them as baseline. If they don't, defining them is a mandatory prerequisite — but a real SLO requires management buy-in on the error budget ("how much degradation is acceptable?"), not just an engineering hypothesis. This is a cross-functional conversation. Followed by a planned load test with defined acceptance criteria: p99 latency, error rate, connection pool exhaustion.

### 3. Rate limiter and autoscaling misconfiguration under real load

**What breaks:** Rate limiters and autoscaling policies that behave correctly in dev and under normal load can fail in unexpected ways under sudden 10× traffic. The failure mode isn't "crash" — it's "wrong behavior": wrong customers get throttled, limits apply inconsistently, autoscaling triggers too late or not at all.

**Evidence in the doc:** The architecture identifies rate limiting as a core reliability and spend-control mechanism for service and agent traffic, but gives no detail on implementation or test coverage.

**What I'd do:** Load test the rate limiter explicitly — this is separate from general load testing. Rate limiter correctness under high concurrency is different from its behavior at normal load. At Cline, an unplanned load test during a promotional campaign (we forgot to warn the infra team) revealed a misconfigured rate limiter was the only real failure. Lesson: rate limiter behavior under load must be tested intentionally, not discovered accidentally. Also validate autoscaling: define max expected RPS, verify trigger thresholds, confirm stateless components can scale horizontally.

## Top 3 risks at 100× platform load

### 1. People and process become the bottleneck

**What breaks:** At 100×, any business process that requires human attention per customer — support tickets, billing disputes, enterprise onboarding steps, manual security reviews, account escalations — becomes existential. At 10× you can survive through effort. At 100× you cannot. The question isn't "where are we slow?" but "what have we never automated?"

**Evidence in the doc:** The architecture describes a product platform with humans, services, and agents as customers. Enterprise onboarding (SSO, SCIM, RBAC, audit requirements) is explicitly called out as a growing demand. These are high-touch, partially manual processes by default unless deliberately automated.

**What I'd do:** In the first 30 days, map every process that touches customers and requires human action. Categorize by: fully automated, partially manual, fully manual. At 100× scale, fully manual processes need to be eliminated or the team needs to grow proportionally — and that's a different kind of risk.

### 2. Architectural scaling ceilings that autoscaling cannot fix

**What breaks:** Autoscaling saves stateless components. At 100×, several systems hit hard architectural ceilings that require redesign, not configuration:

- The relational database may require sharding — this is a multi-month architectural project, not a dial to turn
- Distributed rate limiters with centralized state (Redis) can become bottlenecks themselves
- Any distributed consensus or coordination protocol (distributed locks, leader election) can fail to converge at 100× concurrency — the communication overhead grows non-linearly
- Kafka/ClickHouse metering pipelines may need repartitioning — a data architecture change, not an autoscaling event

**Evidence in the doc:** A single relational data store backs the entire product layer with no mention of sharding strategy. Rate limiting is described as critical but without implementation detail.

**What I'd do:** The 10× load test surfaces where we run out of headroom. The 100× scenario requires asking which components have linear scaling vs. superlinear coordination overhead. Before 100×, the relational DB must be evaluated for sharding readiness, and any stateful coordination must be identified and its concurrency model reviewed.

### 3. Superlinear resource requirements — and superlinear vendor costs

**What breaks:** Some systems don't just scale linearly with load — their resource requirements grow faster than the traffic. At 100×, these become both performance and cost problems:

- **Customer-facing usage queries**: aggregation queries ("total usage across all customers") scan O(all_events). At 100× customers and 100× events, without pre-aggregation or materialized views, queries that were fast become minute-long or fail entirely.
- **Observability cardinality explosion**: metrics tagged by `{customer_id, model, endpoint}` create a time series per combination. At 100× customers, the number of unique series grows as a product. Prometheus/Grafana hold this in memory — cardinality explosion can kill the observability system before it kills the service.
- **Billing join complexity**: queries joining usage_events × pricing_tiers × accounts × billing_periods grow quadratically without proper partitioning.

**Critically:** when bought services (Grafana Cloud, Datadog, Metronome) bill by data volume or event count, superlinear resource growth produces superlinear cost growth. The bill arrives a month after the traffic spike. This is a planning and budgeting risk, not just an engineering one.

**What I'd do:** Identify before 100× which queries and pipelines have superlinear growth characteristics. Add pre-aggregation, materialized views, or retention policies before they become urgent. For vendor contracts, review pricing models now — not when the invoice arrives.

## Customer mix

[ARCHITECTURE.md](ARCHITECTURE.md) calls out that the customer is
sometimes a human, sometimes a service, and sometimes an agent. Where
in your recommendations does that distinction *change the answer*? Two
or three concrete examples — places where you'd design for non-humans
differently than you'd design for humans.

- **Workload identity design changes entirely for non-humans.** If our only customers were humans, SSO + long-lived API keys would be sufficient. The moment agents and services enter the picture, we need short-lived tokens, scoped delegation, revocation without downtime, and BYOK for enterprise control. The entire "Workload / service / agent identity" block in my build-vs-buy table only exists because of non-humans.

- **Spend controls need a different product surface for agents than for humans.** A human who hits a spend limit sees an error, understands it, and stops. An agent doesn't stop — it retries, loops, and fanouts. But more importantly: the agent's *owner* is often not watching in real time. This means spend controls must be proactive, not reactive. The product surface changes: granular budget limits per agent or per task, budget *rate* limits (not just total), anomaly notifications before the limit is reached, configurable alerting thresholds. Humans rarely need sub-account budget controls. Agents require them as a first-class product feature.

- **Agent behavior can change simultaneously across all customers due to model updates.** When an upstream model provider (Anthropic, OpenAI) updates a model, agents that previously behaved correctly can suddenly produce unexpected tool calls, enter infinite loops, or consume significantly more tokens per task. This can happen to all customers at once — not a single tenant spike but a correlated spike across the entire platform. For human traffic, a model update might affect UX but doesn't cause coordinated resource explosions. For agent-heavy traffic, it's a capacity planning scenario that humans-only thinking would miss. This changes how we design headroom, autoscaling trigger points, and spend control sensitivity.

- **API contract quality is the UX for non-humans.** For a human, a bad error message is annoying. For a service or agent, a poorly structured error response — missing `Retry-After`, no machine-readable error code, ambiguous error semantics — is a broken UX that leads to incorrect retry behavior, amplified incidents, and hard-to-debug failures. The rate-limiting and error contract recommendations in this document are shaped by the need to serve non-humans correctly, not just humans gracefully.

- **Human-facing features can become agent-consumed features without warning — and at completely different volume.** GitHub's recent outages were partly driven by agents creating pull requests at scale: a workflow designed for one human per PR suddenly became a step that agents execute dozens of times as intermediate work, not as meaningful milestones. The feature didn't change; the consumer did. The same risk applies here: API key management, deployment endpoints, usage queries, billing APIs — all currently designed for human consumption — can suddenly be hit programmatically by agents at orders-of-magnitude higher volume. In the first 30 days, I would audit which endpoints are receiving machine-generated traffic that was designed for human interaction, and whether the rate limits, payload validation, and infrastructure assumptions still hold for that usage pattern.

## Build vs buy

| Capability | Build | Buy | Reason |
|---|---|---|---|
| Identity / SSO / SAML / SCIM (humans) |  | ✓ | SSO must support a large and growing number of identity providers (Okta, Azure AD, Google, etc.), and every new provider requires custom integration work, ongoing maintenance, and edge-case handling. Engineering effort grows roughly exponentially with the number of enterprise customers, not linearly — each new enterprise brings its own IdP quirks. Building this in-house pulls developers off core product work for diminishing returns. We bought WorkOS in a previous role and had our customers authenticate via their own Okta tenants; the integration surface was manageable and the ongoing maintenance burden stayed with the vendor, not us. |
| Workload / service / agent identity — short-lived tokens |  | ✓ | Issuing and validating short-lived credentials (JWTs, OIDC tokens) for agents and services is a complete infrastructure problem: JWKS endpoints, token signing, expiry, revocation lists, refresh flows. This is effectively an OAuth 2.0 Authorization Server. Building one correctly is a multi-month project with serious security exposure if done wrong. Buy — Auth0 M2M / client credentials flow, or Vault PKI for short-lived certificates. |
| Workload / service / agent identity — BYOK / customer-controlled issuance |  | ✓ | Enterprise customers increasingly want to issue and revoke tokens from their own IdP (Okta, Azure AD, AWS IAM), so they stay in control — if an employee leaves or a leak signal appears, they can revoke instantly without going through Speedboat support. This is federated machine identity: accept customer-issued OIDC JWTs, validate the issuer/audience/claims, map to an internal account context. Buy the OIDC verification layer; the account mapping is a thin product layer on top. |
| Customer API keys (psk-... long-lived) | ✓ |  | The product logic — which key belongs to which account, what permissions it carries, which rate limits apply, what billing context it maps to — is irreducibly ours. No vendor knows our data model. Build the issuance, storage (hashed + salted, never plaintext), and revocation. Use a secrets manager only for the signing keys used to generate them. |
| Infrastructure secrets (DB credentials, vendor API keys, internal service tokens) |  | ✓ | Rotation, audit trail, least-privilege access, and break-glass procedures are solved problems. AWS Secrets Manager or HashiCorp Vault. No reason to build this. |
| Billing — metering pipeline (event collection) | ✓ |  | Collecting raw usage events (tokens, latency, model, customer_id) per API call is primarily an infrastructure problem: Kafka for event streaming, OpenTelemetry for instrumentation, ClickHouse for high-volume analytical storage. The amount of custom code is small — most of the work is pipeline configuration and schema design. Tightly coupled to the inference layer (which we don't own), so this stays in-house by necessity. |
| Billing — rating (applying pricing logic to usage events) | ✓ |  | Rating logic — price per token per model, tiers, discounts, commitment levels — is business-critical and changes frequently as pricing strategy evolves. Buying a vendor's rating engine means conforming to their pricing model primitives. Building a thin rating service on top of the metering store gives full flexibility. The complexity is low; the business sensitivity is high. |
| Billing — invoicing | ✓ (thin) | ✓ (core) | Invoicing involves proration, credits, tax compliance across jurisdictions, and localization — none of which is our core business. Buy the invoicing engine (Metronome, Orb, or Stripe Billing) and feed it our rated line items. Build only the integration layer that maps our internal usage model to the vendor's API. **Caveat:** if the pricing model is simple (e.g., pure pass-through — customer pays exactly what inference costs), building invoicing on top of Stripe directly is entirely reasonable and avoids vendor complexity. The buy recommendation scales with pricing complexity. |
| Billing — payment collection |  | ✓ | Unambiguously buy — Stripe or equivalent. PCI compliance, card network integrations, ACH, fraud detection at the payment layer. No reason to build any of this. At Cline, we integrated Stripe directly with a simple pass-through model (customers pay exactly inference cost; all overages and metering errors are absorbed by us) — this worked well at our scale and pricing simplicity. |
| Billing — real-time spend controls (hard limits / budget enforcement) | ✓ |  | This is the hardest part. Enforcing a hard spend cap in real time is difficult: token counts are only known after generation (especially in streaming), agent loops can spike before any check fires, and pre-flight budget checks add latency on the hot path. We did not solve this well at Cline — the gap between when a limit is reached and when it is enforced meant absorbing overages ourselves. The honest answer: most platforms accept some overage exposure and use soft limits + post-hoc alerts as a first pass, then tighten over time. Build this incrementally; don't let perfect be the enemy of good. |
| Customer-facing observability (request logs, usage charts) | ✓ |  | This is core product value — customers pay in part for visibility into what their API calls did, how much they cost, and where failures happened. The data already flows through the metering pipeline. Build the query and presentation layer on top of it. No vendor can do this for you turnkey because the data model, the permission scoping (which tenant sees what), and the UX of surfacing inference-specific metrics are all product-specific. Start with a simple usage dashboard and request log search; extend based on what drives the most support tickets. |
| Internal observability (logs, metrics, traces, alerting) |  | ✓ | Buy — Grafana Cloud or equivalent. The open-source self-hosted Grafana stack is an option, but the total cost calculation is less clear than it appears: you still pay for storage at volume, and you lose integrated on-call rotations, alerting, and notification routing that comes built-in with the managed service. The managed service is expensive, but the vendor is negotiable — they will work with you on pricing if you approach it directly. Considered the self-hosted path at Cline and concluded the savings did not justify the operational overhead. |
| Audit logging (customer-facing) | ✓ |  | Customer-facing audit logs ("who did what, when") are product-specific by definition — what constitutes an auditable action is defined by your data model: key created, key rotated, member invited, deployment changed, etc. Build an append-only audit event table in the relational store, expose it through the API and portal. The schema is yours; no vendor models it for you. For enterprise, this is a hard requirement alongside SSO/SCIM. |
| API rate-limiting / spend-cap enforcement | ✓ (logic) | ✓ (edge) | Split: buy Cloudflare or AWS Shield for network/DDoS-level protection at the edge. Build account-level rate limiting and spend-cap enforcement in the product layer — this logic must understand account tiers, key-level limits, and billing state, which only your system knows. Use Redis token buckets for low-latency enforcement on the hot path. |
| Fraud / abuse detection — API layer (spend abuse, agent loops, credential stuffing) | ✓ |  | API abuse patterns are always product-specific: attackers exploit properties of your particular product to get free service, amplify traffic, or extract value. No vendor can model that attack surface for you. This is partly observability (detect the anomaly in usage patterns) and partly product features (decide what to do in those corner cases: block, throttle, alert, require verification). Build velocity checks, spend spike detection, and IP reputation lookups as a product layer on top of your metering data. Start simple; harden based on real attack patterns you observe. |
| Fraud / abuse detection — SOC 2 compliance / security event logging |  | ✓ | For cloud security posture and compliance logging (SOC 2), buy a managed SIEM — Datadog Security, Splunk, or Google Chronicle. The bottleneck here is almost never the tool; it's having a security engineer to configure it, triage alerts, and evolve detection rules. If you don't have that person, buy the most turnkey option, send the minimum required for compliance, and don't over-invest until you can hire. Datadog is expensive but fast to stand up. Google SCC is cheaper but needs someone to configure it properly — without that person, it's noise. |
| Status page |  | ✓ | Buy — Statuspage.io (Atlassian) or Instatus. Customers and automated services need a reliable out-of-band status signal that works even when your platform is degraded. A self-hosted status page defeats this purpose. |
| Email / transactional comms |  | ✓ | Buy — SendGrid, Postmark, or AWS SES. Deliverability, bounce handling, unsubscribe compliance, and template management are solved problems. The only build work is the triggering logic (when to send what to whom), which is product-layer code. |

## Phased rollout

What you'd ship in 30 days, 90 days, and 180 days. Be opinionated
about what gets *deferred* — that's where the value is.

### First 30 days

- **Listen tour — every engineer:** Structured 30-min conversations with each engineer, one core question: "What's broken, where does it hurt, and what would you fix first if you could?" This is the most important thing I do in month 1. Engineers always know where the bodies are buried.
- **Listen tour — management:** Understand business priorities, current SLOs (or lack thereof), and what success looks like at 12 months. Get alignment that defining error budgets is a prerequisite for everything else.
- **Listen tour — inference team:** Architecture walkthrough, current capacity agreement, headroom, and escalation process.
- **Quick win — status page:** Buy Statuspage.io or Instatus. Ships in a day, immediately improves customer self-service during incidents, costs almost nothing. Visible signal that the team is moving.
- **Kill or freeze:** Any in-progress home-built implementation of something we've agreed to buy — SSO, email infrastructure, observability tooling. Stop the bleeding on maintenance work that belongs to vendors.

### 30–90 days

- Conduct planned load test on rate limiter and DB hot paths — with pre-defined acceptance criteria (p99, error rate, connection pool). Use results to confirm or update the risk picture.
- Agree on SLOs with management and publish them internally. Start measuring error budgets.
- Launch first buy decisions: SSO via WorkOS, infrastructure secrets management (AWS Secrets Manager or Vault). Both free engineering time immediately.
- Audit which API endpoints are receiving machine-generated traffic at volumes they weren't designed for. Document and address the highest-risk cases.
- Map all customer-touching manual processes. Categorize: automated / partially manual / fully manual. Prioritize automation of highest-volume manual work.

### 90–180 days

- Ship agent-aware spend controls v1: granular budget limits per API key / agent, budget rate limits, anomaly notifications. This is a first-class product feature for agent customers.
- Ship enterprise onboarding pipeline v1: SSO integrated end-to-end, SCIM user provisioning, customer-facing audit log.
- DB scaling assessment complete: sharding readiness evaluation, decision made on whether rearchitecting is needed before 10× and on what timeline.
- Customer-facing usage dashboard v1: request logs, spend visibility, basic anomaly detection for customers to self-debug.

### Explicitly deferred

These are not deferred because they're unimportant — they're deferred because we don't yet have the understanding required to build them correctly. Each one will be unblocked by work happening in earlier phases.

- **BYOK / federated machine identity:** We need to understand the current identity architecture before designing a migration path. This understanding comes from the architecture walkthrough in the first 30 days and from shipping SSO/SCIM in 90-180 days. BYOK is the next step after that — not before.
- **DB sharding:** We don't yet know if sharding is needed or when. The load test in 30-90 days will produce the data to make this decision correctly. Sharding before that data exists is high-risk work solving a problem we may not have.
- **Observability cardinality optimization:** We don't know the current cardinality growth rate. Once we have internal observability in place and are measuring it, the trend will tell us whether and when to act. Acting before we can measure is guesswork.
- **Custom ML-based fraud detection:** ML models require real attack signal to train on. We'll accumulate that signal from the heuristic detection we ship first (velocity checks, spend spikes, IP reputation). Once real patterns are visible, we build ML on top of them — not before.

## Lived-experience appendix

| Recommendation | Lived / Proposed | Context (if Lived) or de-risk plan (if Proposed) |
|---|---|---|
| Buy Identity / SSO (WorkOS or equivalent) | Lived | Shipped SSO via WorkOS at a previous company for on-premise enterprise deployments; customers authenticated through their own Okta tenants. The main lesson: every enterprise IdP has unique SAML/SCIM quirks, and the support surface grows with each new customer — building this in-house would have consumed meaningful eng time indefinitely. |
| BYOK / customer-controlled token issuance | Lived | Architected BYOK for enterprise customers — the core driver was enterprise control: they needed to issue and revoke credentials from their own IdP without going through vendor support. Designed the federated identity model (customer IdP → OIDC JWT → internal account context mapping). |
| Buy infrastructure secrets management (Vault / AWS Secrets Manager) | Proposed | Haven't shipped this at this specific scale; proposing based on strong industry consensus. De-risk: audit what secrets are currently in env vars / config files in week 1; use that as the forcing function to adopt a managed secrets store before enterprise onboarding begins. |
| Real-time spend controls | Lived | At Cline, we could not enforce hard spend limits precisely in real time — token counts are only known post-generation in streaming flows, and agent loops can spike before enforcement kicks in. The result was absorbing overages ourselves. Lesson: start with soft limits and post-hoc alerts; accept a small overage tolerance as a product decision rather than an engineering failure; tighten the enforcement loop incrementally as you understand the traffic patterns. |
| Build rating engine in-house | Proposed | Haven't built a standalone rating service from scratch; proposing based on the observation that pricing logic changes frequently and vendor primitives constrain flexibility. De-risk: map out the current pricing tiers and discount rules in week 1 to understand actual complexity before committing to build vs. buy. |
| Buy payment collection (Stripe) + build invoicing when model is simple | Lived | At Cline we used Stripe directly with a single pass-through pricing model — customer pays exactly what the inference provider charges us. Built invoicing and billing in-house on top of Stripe. This worked well precisely because the pricing model was simple. Lesson: buy vs. build in billing is a function of pricing model complexity, not platform size. Simple model → build on Stripe; complex tiers/discounts/commitments → buy Metronome or Orb. |
| Buy internal observability (Grafana Cloud or equivalent) | Lived | Used Grafana Cloud at Cline. Expensive, but the all-in cost of self-hosting (open-source Grafana stack + storage at volume + operational overhead + missing features like on-call rotations and integrated alerting) was not significantly cheaper by our calculation. The vendor is negotiable on pricing — they will adjust if you engage them directly and make a credible case. |
| Buy SOC 2 / security event logging (Datadog Security); build API abuse detection | Lived | At Cline, used Datadog for security and abuse/fraud detection — cloud infrastructure protection and SOC compliance. Main lesson: the bottleneck was people, not tooling. We could not find a strong security engineer, so we sent the minimum required for SOC compliance to Datadog and did not go deeper. Datadog is expensive; Google SCC is cheaper but requires someone to configure and operate it — without that person, it generates noise. API-layer abuse detection (spend spikes, agent loops) must be built in-house because attack patterns are product-specific. |
| Buy email / transactional comms (SendGrid or equivalent) | Lived | Bought and migrated between email providers at Cline. Email deliverability is a discipline of its own: spam filters, DKIM/SPF/DMARC configuration, reputation management, bounce handling, unsubscribe compliance. Getting this wrong means your emails don't arrive. Getting it right from scratch requires research and ongoing maintenance that has nothing to do with your product. Buy it; switching vendors is manageable when needed. |

## What I'd want before committing to any of this

If you got hired and we said "go," what would you ask for *first*
before changing anything?

- **Show me your current SLOs and error budgets** — or tell me they don't exist. If they exist, they're my baseline. If they don't, agreeing on them with management is the first thing that needs to happen — not because I want to write documentation, but because every other conversation about reliability, performance, and acceptable risk depends on it. An SLO without management buy-in on the error budget is just an engineering hypothesis.
- **Show me the DB schema and the slow query log from the last 30 days.** I can't have a meaningful conversation about scaling risk without knowing which tables are hot, how fast they're growing, and what queries are already slow. Engineers usually know this; I want to see it rather than hear about it.
- **Walk me through the full architecture — not the diagram, the reasoning.** I want to understand every component: what it does, why it exists, where it's deployed, who owns it, and what decisions led to its current design. How many regions do we run in, and why? What was the rationale for the current DB choice? Why is the BFF layer structured the way it is? I'm not looking for a map — I'm looking for the answers to all the "why?" questions that produced the architecture we have. Without that, any recommendation I make is based on pattern-matching, not understanding.

## Open questions you'd ask the team

The questions you'd want answered before your first all-hands:

- **Which customer-facing processes today require a human to do something per customer?** I want to understand the full surface of manual work — onboarding steps, support escalations, billing adjustments, anything that doesn't complete automatically. At current scale it might be manageable. At 10× it becomes a bottleneck.
- **Which API endpoints are already receiving machine-generated traffic that they weren't designed for?** Agents and services are already using the product in ways we may not have anticipated. I want to know where this is happening before it causes an incident.
- **How does on-call work today — who gets paged, on what signals, and what happens to alerts that nobody fixes?** This tells me the operational maturity of the team: whether alerting reflects customer impact or just internal metrics, and whether there's a culture of closing the loop on recurring issues.
- **Where does cross-tenant isolation actually break down — and how?** The architecture document calls this out as a risk, but I deliberately won't speculate about the root cause. It could be process (manual support tooling that doesn't filter by tenant), human error (queries without tenant_id scoping), bad log filtering, pipeline duplication, or something else entirely. I believe it's likely distributed across multiple layers rather than a single fix. I refuse to propose a solution before understanding the problem. This goes on the list for the first 30 days of conversations with engineers — and potentially the load test will surface unexpected cross-tenant behaviors under concurrent traffic.
- **How are we handling dependency failures today — and what's the retry contract for machine clients?** The architecture calls out circuit breakers, graceful degradation, backpressure, and retry semantics as open questions. One thing I'm confident about from first principles: if the inference platform degrades, that should degrade our product surface with informative errors — not cause a cascading failure that takes down the portal. Beyond that, I can't say where circuit breakers belong, what the timeout values are, or whether retry amplification is a current risk — until I've heard from the engineers who have seen these dependencies fail and understand the actual dependency graph from them. This is a specific question for the architecture walkthrough.
