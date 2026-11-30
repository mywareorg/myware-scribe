# 0002 — Free-tier gating fails closed

Status: accepted (2026-11-30)

## User report (verbatim, binding)

> "The linux version of scribe is not appropriately gated.  It is shipping the entire pro version"

## Context

Reproduced against the published Linux artefact (`scribe-linux-x86_64.tar.gz`,
sha256 sidecar `b7891dcb…`):

- clean profile (`HOME` empty of config): `--cli license show` → `Tier: Free` — the binary is not a `pro`-feature build (`scripts/build-linux.sh:118` passes no `--features`; `license::UNLOCKED` is `cfg!(feature = "pro")`).
- forged one-line `~/.config/myware-scribe/license.json` (`{"pro":true}`): `--cli license show` → `Tier: Pro / Source: Microsoft Store`. The entire Pro tier unlocks.

Root cause: the persisted entitlement record is an unsigned JSON that
`access_for` (`core/src/license.rs:690`) trusts verbatim
(`pro_override.unwrap_or(record.pro)`). The signed Ed25519 document
(`licence.txt`) is verified only at acquisition and restore
(`installed()` `:501`, `install_document_inner` `:619`), never when the tier is
resolved. Aggravating factors: `Source::parse` maps unknown markers to
`Source::Store` (`:286`), and the 30-day store grace window rolls on
client-writable timestamps (`checked_unix`). `Message::ToggleTier`
(`gui/src/app.rs:6124`) persists `grant_pro` records from the UI, which
contradicts the README claim that no tier override exists in a shipped binary
unless it is debug-only. `core/src/cli.rs:146` (`--diarize-only`) bypasses the
Free-tier diarization gate.

## Decision

Pro is granted only on corroborated evidence, resolved in this order:

1. `license::UNLOCKED` (the compiled `pro` edition) → `Pro` / `Bundled`.
2. An explicit development override (`pro_override`).
3. `record.force_free` → `Free` (dev opt-out beats a purchased entitlement).
4. A saved key document that verifies offline against the compiled-in public
   key with tier `Pro` (`installed(now)`) → `Pro` / `Key`, independent of the
   cached record.
5. A store record (`source == "store"`) only when a Store authority exists —
   a packaged Windows build with a Store identity (`store_authority()`), and
   `checked_unix` is inside the 30-day grace window → `Pro` / `Store`.
6. Otherwise `Free`.

Additional rules:

- `Source::parse` maps an unknown marker to `Source::None`, never `Store`.
- The tier toggle is a development affordance only: it must not exist in
  release builds.
- `--diarize-only` requires Pro, like every other diarization path.
- In development builds (`debug_assertions`) and tests the previous
  record-trust behaviour is retained so the debug toggle and the test suite
  keep working; shipped release builds are always strict.

## Consequences

- A forged or legacy `license.json` no longer grants anything in release
  builds. This machine's `source: "store"` record written outside a Windows
  Store install stops granting Pro.
- Key holders must keep `licence.txt` beside their config; a record without
  the document falls to Free and can be restored by reinstalling the document
  (`license install --file`).
- Store customers keep the 30-day offline grace, but only on packaged Windows
  builds; the portable Windows build and the CLI outside a Store install treat
  store records as absent.
- Verification of the gate (forged record, clean profile, Pro paths) is
  deferred until explicitly requested; `cargo lint` and a compile are the
  pre-commit gate.
