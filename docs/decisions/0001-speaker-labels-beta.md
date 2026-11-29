# 0001 — Speaker labels ship as beta; quality bar for unqualified claims

**Date:** 2026-11-28
**Status:** Decided
**Affects:** Phase 3 copy (`packaging/store-listing.md`, `README.md`, `docs/brand.md`, UI strings), Phase 7 screenshots, `DIARIZATION_PLAN.md`

## Contract — user wording, verbatim

Prompt asked: *"What is the go/no-go call for speaker labels at first ship?"*
Offered option chosen verbatim:

> Go, with beta wording

with the option's stated meaning: *Ship on schedule; list speaker labels as beta
with honest wording; DIARIZATION_PLAN Phase 3 becomes post-ship work.*

Prompt asked: *"What objective DER threshold gates unqualified quality claims?"*
Offered option chosen verbatim:

> ≤15% / worst ≤25%

with the option's stated meaning: *Unqualified claim only if every file is under
DER@1.00 ≤ 15% and the worst under 25%.*

## Decision

1. **Ship on schedule.** Speaker labels are described as **beta** on every
   customer-facing surface (Store listing, README, UI, screenshots). No copy may
   promise diarization accuracy.
2. **Unqualified quality claims** are permitted only when the reference set in
   `tests/diarization/` measures DER@1.00 ≤ 15% on every file and ≤ 25% on the
   worst file, using the protocol documented in `tests/diarization/README.md`.
   The 2026-11-03 baseline (10–54% DER@0.25; worst file 48% DER@1.00) fails this
   bar, so beta wording ships at first release.
3. **`DIARIZATION_PLAN.md` Phase 3 continues after the ship.** If the threshold
   in (2) is later met and measured, the beta wording may be dropped by an
   ordinary copy change — no new decision needed.

## What this decides

Phase 3 authors all copy against (1) and (2). Phase 7's screenshot set must not
imply better speaker separation than the beta framing claims.
