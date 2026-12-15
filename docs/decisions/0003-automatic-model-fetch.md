# 0003 — Automatic model fetch on first run

**Date:** 2026-12-15
**Status:** Implemented on `dev` (merging to `main` awaits the user's approval
per AGENTS.md)
**Affects:** `gui/src/app.rs`, `README.md`, `scripts/ci-windows-bootstrap.ps1`;
companion to myware-voice's `docs/decisions/0003-windows-store-test.md`
amendment of the same date (the shared contract lives there)

## Contract — user wording, verbatim

> from an end user standpoint. what does the model install experience look
> like/behave as? Do they download the .msix, double click, and it installs the
> models in the application? The reason I ask is that here we are using
> commandline commands to install the model. I want to make sure the end user
> experience is "clean"

> Auto-download on first run with a status bar indicating download progress

> This should also be the behavior for scribe. The user should not have to
> interact with the app additionally by pressing a button to install

## Decision

First run fetches the missing models automatically — zero user interaction —
and shows progress in the GUI status area. A retry button may exist beside the
happy path but is never REQUIRED of the user.

Implementation (commit `29ddd7d` on `dev`):

- `App::boot` calls `auto_download_models()`. `startup_download_ids()` plans
  the fetch from the selected preset's required files (no-op when they are
  present or already fetching), and the existing `core/src/download.rs` does
  the work: Range-resume from `<name>.part`, SHA-256 and size verify, mirror
  fallback (primary `MIRROR_BASE` = the GitLab generic package, pinned
  upstream mirrors after; `MYWARE_SCRIBE_MODEL_MIRROR` prepends). URLs,
  hashes and sizes come from the compiled-in `models.lock.json`
  (`models::manifest()`).
- Progress reuses the existing cross-thread channel: `DownloadEvent` into
  `model_events`, drained on `Tick` into `ModelDownload { label, done, total
  }`. The status line and the bar read the same state, so they cannot
  disagree. Label: `Downloading models -- 42%` (bytes when the total is
  unknown).
- Failure keeps `model_error` ("Could not download models") with the Retry
  button as a secondary affordance; the next launch resumes the `.part`.
- `README.md`'s install story now says the fetch starts at launch with no
  press, retry is secondary, and the next launch resumes.

## Validation (2026-12-15, the Linux editing desk)

- `cargo lint` (clippy, workspace, all targets): exit 0 — pre-existing
  warnings only, none from the new code.
- `cargo build --workspace` (includes `myware-scribe-gui`): exit 0.
- `grep -lP '[^\x00-\x7F]' scripts/*.ps1`: no output. The pure-ASCII rule from
  myware-voice's AGENTS.md (Windows PowerShell 5.1 reads no-BOM UTF-8 as ANSI
  and a smart quote inside a string breaks the parse) applied here too;
  `ci-windows-bootstrap.ps1`'s em-dashes were purged in the same commit.
- Tests were not run (not requested). Windows/macOS runtime behavior is
  unproven from this desk.

## Known gaps

- The startup fetch covers only the selected preset's files: not the briefing
  model and not a later preset switch. Those keep their existing flows.
- Cosmetic: on a first run the model card and the status bar both show
  progress; the card also carries Cancel, so both surfaces were kept. Open to
  review.
- Landed on `dev`; merging to `main` needs the user's approval per AGENTS.md.
