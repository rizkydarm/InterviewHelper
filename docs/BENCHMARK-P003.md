# P0-03 benchmark report · agy headless vs ACP

Executed 2026-12-30 on muse-vps (Linux) per CONTRACTS.md §5, model
`gemini-helium-medium`, prompt v1, fictional Japanese question lists.
Quota stop rule approved by user: max 5% of remaining weekly Google
AI Pro quota per block. Call ledger: 7 exploratory + 68 Stage 1 +
64 Stage 2 = **139 / 200**. Weekly quota remaining: 77% at start,
72% at end (headless blocks consumed nearly all of it; ACP blocks
moved the weekly figure by at most 1 point).

## Results (steady-state, n=30 per cell, nearest-rank percentiles)

| Route | Notes | p50 | p95 | max | >3 s | top-1 | top-3 | valid |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| headless `agy -p` | 60 | 9.77 s | 11.22 s | 11.65 s | 30/30 | 19/30 | 21/30 | 30/30 |
| ACP persistent | 30 | 2.15 s | 3.42 s | 3.53 s | 2/30 | 26/30 | 26/30 | 30/30 |
| ACP persistent | 60 | 2.14 s | 2.83 s | 3.62 s | 1/30 | 19/30 | 21/30 | 30/30 |
| ACP persistent | 100 | 2.43 s | 7.77 s | 14.79 s | 6/30 | 19/30 | 21/30 | 30/30 |

First-call samples: headless 9.7–9.9 s; ACP 3.1–3.7 s (session
initialization itself is fast, ~0.2 s; first prompt carries the
~23k-token system context).

## Gate verdict

Gate: steady p95 ≤ 3.000 s at each of 30/60/100 notes.

- Headless: **screened out** at Stage 1 (p95 11.22 s). Stage 2 skipped
  per protocol.
- ACP: passes at 60 (2.83 s), **fails at 30 (3.42 s) and 100
  (7.77 s)**. The 100-note failure is tail-driven: median is 2.43 s
  but outliers of 14.8, 7.8, 5.3 and 4.7 s occur. No response was
  invalid; every failure mode is latency, not format.

**No route passes the gate as written.** Per CONTRACTS §5.5 this
evidence goes to the user with options; Phase 1 entry needs a user
resolution. Accuracy figures use Muse's paraphrase set and are not
the held-out Phase 1 measurement.

## Options for user decision

1. **Accept ACP + mandatory fallback (recommended).** Median
   2.1–2.4 s is inside the comfortable band; the contract already
   shows local keyword top-3 at the 3 s deadline and discards late
   ACP results, so tail outliers degrade to local matching instead
   of a blank overlay. Full-agy decision stands, transport = ACP.
2. **Hybrid local-first.** Show local keyword result immediately,
   replace with ACP selection when it arrives. Changes the locked
   full-agy primary decision; needs REQUIREMENTS amendment.
3. **Shrink the outbound list.** Local prefilter sends top ~15
   candidates to ACP instead of all notes; likely cuts tail latency
   but agy can no longer pick outside the prefilter. Also changes
   the locked decision.
4. **Faster model tier.** Re-benchmark ACP with `gemini-helium-low`
   or Hydrogen within remaining call budget (61 calls left, not
   enough for a full 3-size protocol; a 60-note Stage 1 repeat is
   68 calls, slightly over remaining budget).

Mac re-measurement in early Phase 1 remains required either way.
Raw data: office registry copies of stage1/stage2 JSON + logs.
