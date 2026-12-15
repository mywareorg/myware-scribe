# Working agreement

## Branches

- Work on `main`. `dev` is retired.
- **No merge requests.** The owner's words, verbatim: "why are we having Merge
  requests? don't have merge requests we own the damn thing". One developer owns
  this repository outright; an MR is a review nobody performs. Push to `main`
  directly and say what changed.
- A tag marks what is releasable, not a branch -- the same agreement
  myware-voice's AGENTS.md carries.
- This replaces an earlier rule ("do the work on `dev`", "ask before merging").
  It was followed once and produced merge request !2, which was closed without
  being merged. Recorded so the old rule is not reinstated from memory.

## Commits

- Imperative subject, no prefix, no trailing period, under ~72 characters.
- The body says what changed and why; call out known gaps explicitly rather
  than letting the commit imply more than it delivers.

## Checks

- `cargo lint` runs clippy over every target, including the tests. Run it before
  committing. `cargo lint-strict` is the same command with `-D warnings`, which
  this crate does not pass yet: there is a backlog from the years it was not
  part of the routine.
- A filtered `cargo test <filter>` is a false pass without `-p`: this workspace
  sets `default-members = ["gui"]`, so a bare run executes 0 tests and exits 0.
  Pass `-p myware-scribe-core` to reach the core tests.

- **A green `package-msix.ps1` can still hand you an uninstallable MSIX.** With
  no Azure Trusted Signing variables it falls back to `Write-Warn "UNSIGNED
  MSIX: ..."` and exits 0. This repo already asserts the signature afterwards
  (`throw "sign-azure.ps1 returned but $msix is not signed"`), so trust that
  throw rather than the job colour. Before writing copy about how the package
  installs, read the real signature off the bytes: `unzip -l <msix> | grep
  AppxSignature.p7x`, and `Get-AuthenticodeSignature` for the subject and
  chain. Whether it is self-signed or CA-issued decides what the download page
  may promise.
