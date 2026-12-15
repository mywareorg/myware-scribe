# 0004 — Windows signing on the shared group CI (myware-ci)

**Date:** 2026-12-15
**Status:** Implemented on `dev` (merging to `main` awaits the user's approval
per AGENTS.md)
**Affects:** `.gitlab-ci.yml`, `scripts/*`, `packaging/identity.sideload.json`,
`packaging/README.md`

## Contract — user wording, verbatim

(from myware-voice `docs/decisions/0003-windows-store-test.md`, which holds the
shared contract)

> scribe also needs to implement the signing portion of the pipeline if it
> hasn't been done already. Is there a way we can generalize this for the group
> rather than application by application?

Option chosen there, verbatim: "A: shared repo + include (Recommended)".

## What it replaces (measured)

The pre-campaign vintage, which fails exactly as myware-voice's did before its
repair campaign: one monolithic `windows-build` job (so a signing retry
recompiles ~40 minutes), the signtool/dlib engine (broken on the hosted
Windows fleet -- "SignTool Error: Access is denied" while the REST :sign API
accepts the same identity), the `make-test-cert.ps1` fallback (impossible on
the fleet: `New-SelfSignedCertificate` dies NTE_PERM), and `dist/*.msix` never
listed in artifacts.

## What landed (9df5295, plus the follow-ups recorded below)

- `.gitlab-ci.yml` consumes `mywareorg/myware-ci@v1`
  (`templates/windows-ci.yml`, `ref: v1` + `scripts_ref: v1`): `windows-build`
  extends `.myware-ci-fetch` and builds/stages only
  (`build-windows.ps1 -StageOnly`, stage `dist/myware-scribe-<ver>-windows-x64`
  so `stage_glob: dist/*-windows-x64`); `windows-sign` extends
  `.windows-sign-steps` (`package_command: package-msix.ps1 -SkipBuild`); a
  gated `windows-sign-repair` extends `.windows-sign-repair`. `linux-build`,
  `publish-models`, `publish-briefing-model` and `pages` are preserved
  untouched.
- New `scripts/package-msix.ps1`: pack -> sign via the fetched shared engine
  -> sidecar rewrite, mirroring myware-voice's. `scripts/build-windows.ps1`
  gained `-NoSign`/`-StageOnly`. `scripts/sign-msix.ps1` keeps only its local
  `.pfx` branch (the dlib branch is gone).
- Retired: `scripts/sign-azure.ps1` (dlib engine), `scripts/make-test-cert.ps1`.
  `scripts/ci-windows-bootstrap.ps1` renamed to `scripts/ci-windows-deps.ps1`
  -- it now covers only scribe's APP dependencies and must not collide with the
  fetched shared bootstrap of the same name.
- `package-msix.ps1` fails a tag build when the manifest publisher does not
  match the certificate subject, rather than shipping a package Windows will
  refuse (0x800B0109).

## Follow-ups (this record's commit)

- `packaging/identity.sideload.json`'s publisher was the self-signed-era
  `CN=MyWare Scribe Sideload`; re-pinned byte-for-byte to the Azure certificate
  profile's subject, `CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc, C=US` --
  the six `AZURE_*` variables live at the mywareorg group level, so scribe
  signs with the same profile as myware-voice and the same subject. A signed
  sideload package with any other publisher would not install.
- `packaging/README.md` still documented the deleted `make-test-cert.ps1`
  flow; rewritten to the CI-side signing story.

## Validation (2026-12-15, the Linux editing desk)

- YAML multi-doc parse of `.gitlab-ci.yml`: 2 documents.
- `grep -lP '[^\x00-\x7F]' scripts/*.ps1`: no output.
- No Rust changes; no cargo work needed. No `pwsh` on this desk: the
  PowerShell edits are verified by read-back and the ASCII check only -- not
  parsed or executed here.

## Known gaps

- LLVM/libclang is a scribe BUILD dependency (`llama-cpp-2` runs bindgen with
  no bundled fallback, `summarizer/Cargo.toml`) that the shared bootstrap does
  not install. Compensated by running `scripts/ci-windows-deps.ps1` after the
  shared bootstrap in `windows-build`. If a third app needs its own build
  deps, the template deserves an `extra_deps_command` input; two apps do not
  yet justify it.
- The local `-Sideload` build's flag set was not re-verified against the
  rewritten `build-windows.ps1`; the documented local flow is build-and-pack
  only (signing is CI-side, per the group contract).
- Windows runtime is unproven from this desk; the first proof is a
  `windows-sign-repair` run against a scribe `windows-build` job id, exactly
  as myware-voice proved its side (that record: 0003's Run 9).
