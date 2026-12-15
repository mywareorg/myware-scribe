# Scribe packaging

There are two Windows packages. They are different builds and must never be
confused.

| package | identity | signing | what the app shows |
|---|---|---|---|
| **sideload** — `scribe-windows-x64.msix`, the artefact on the download page | `packaging/identity.sideload.json` | self-signed (no CA certificate) | **Use a token**, so a token bought at myware.org can be pasted in |
| **Microsoft Store** — submitted to Partner Center | `packaging/identity.json` | re-signed by Microsoft | **Buy Pro / Restore purchase** |

The download page tells buyers to choose **Use a token**, so the MSIX served
there must be the sideload build. A Store-signed package buys through the
Microsoft Store instead. Keep the two identity files and the two sections
below separate.

## Sideload MSIX (what `download.astro` serves)

Build it with the sideload identity; signing happens on CI (the shared
myware-ci engine -- see `docs/decisions/0004-windows-signing-shared-ci.md`),
so a local run builds and packs only:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1 `
    -SkipTests -Release -Sideload
```

The self-signed `make-test-cert.ps1` flow is gone: a signed package must carry
the Azure certificate profile's subject (`packaging/identity.sideload.json`
is pinned to it) or Windows refuses the install. A local `.pfx` escape hatch
still exists as `-Sign -CertificatePath ...`; the group contract keeps all
release signing on CI.

`-Sideload` selects `packaging/identity.sideload.json`, implies `-Msix`, and
refuses to build without `MYWARE_SCRIBE_LICENCE_PUBKEY` (pass `-LicencePubkey`
or set the environment variable; `-AllowUnkeyed` is for a local smoke test
only). The output is `dist\scribe-windows-x64.msix` plus
`dist\scribe-windows-x64.msix.sha256`. The same run writes
`dist\scribe-windows-x64.zip`; pass `-NoZip` when only the MSIX is wanted. The
models are not bundled in either artefact unless `-BundleModels` is passed (an
offline install only).

The manifest identity is `SeanWu.MyWareScribe.Sideload` with publisher
`CN=MyWare Scribe Sideload`. Windows refuses a package whose manifest publisher
does not match the signing certificate subject exactly, so create the
certificate from the same identity file (the script's default).

Keep the `.pfx` and its password. Reusing the same certificate means buyers who
have already trusted it install updates without repeating the step; a new
certificate means everyone trusts it again.

### What the buyer sees on first install

The package is signed with a **self-signed** certificate. MyWare Scribe has no
CA-issued code-signing certificate, and Windows has never seen this one, so the
first double-click does not install. That is expected, and it is not a corrupt
download. Windows shows one of these:

- App Installer: *"This app package is not signed with a trusted certificate.
  Contact your system administrator or the app developer to obtain a new
  certificate or app package with a trusted certificate."* (0x800B0109)
- PowerShell `Add-AppxPackage`: *"A certificate chain processed, but terminated
  in a root certificate which is not trusted by the trust provider."*

To trust the certificate, do this **once**. Open an **Administrator**
PowerShell in the folder that holds the downloaded `.msix` and run:

```powershell
$sig = Get-AuthenticodeSignature .\scribe-windows-x64.msix
Export-Certificate -Cert $sig.SignerCertificate -FilePath .\myware-scribe-sideload.cer
Import-Certificate -FilePath .\myware-scribe-sideload.cer `
    -CertStoreLocation Cert:\LocalMachine\TrustedPeople
```

Then double-click `scribe-windows-x64.msix` again and choose **Install**. The
same certificate can be viewed without PowerShell: right-click the `.msix` →
**Properties** → **Digital Signatures** → select the signature → **Details** →
**View Certificate** → **Install Certificate** → **Local Machine** → **Place
all certificates in the following store** → **Trusted People**.

Before trusting it, check what you are trusting:

```powershell
$sig.SignerCertificate.Subject     # CN=MyWare Scribe Sideload
$sig.SignerCertificate.Thumbprint
```

`TrustedPeople` trusts this one certificate for app packages; it does not make
it a general-purpose root. Developer Mode is not required. If Windows reports
that sideloading is blocked, enable **Settings → Update & Security → For
developers → Sideload apps**. The package targets Windows 10 1809 or later. A
package signed by a different certificate fails the same way: the publisher in
the manifest and the signing certificate must match.

The package does not carry the models. On first run the app shows a download
card, fetches the set the current preset needs from the pinned mirrors, resumes
an interrupted download, and verifies each file's SHA-256. After that the app
works offline; the files live in the package's private data, which removing the
package deletes. `scripts\install-msix.ps1` re-launches itself through UAC,
imports a `.cer` into the machine store, and installs the newest package; pass
`-Fresh` to delete that private data first.

When a package will not install and the status is not `Valid`,
`scripts/check-msix.ps1` prints the manifest publisher, the certificate that
actually signed the file, whether that certificate is trusted, and the exact
command that fixes it:

    .\scripts\check-msix.ps1

## Microsoft Store submission — a different build

`scripts/build-windows.ps1 -Msix` renders `AppxManifest.xml.template` with the
values in `packaging/identity.json`, then packs the executable and its runtime
DLLs. Do **not** pass `-Sideload` for this build. Its files are named
`myware-scribe-<version>-windows-x64-store.msix` (and `.zip`), so they cannot be
confused with the download-page `scribe-windows-x64.msix`.

### Before the first submission

1. In Partner Center open **Apps and games → MyWare Scribe → Product
   identity** (the draft submission must exist).
2. Copy the three values into `packaging/identity.json`, replacing the
   placeholders:
   - `Package/Identity/Name` → `packageName`
   - `Package/Identity/Publisher` → `publisher`
   - `Package/Properties/PublisherDisplayName` → `publisherDisplayName`
3. Pass `-Version` for every submission, for example `-Version 1.0.0`. The
   manifest needs four parts; the script appends `.0` to a three-part version.
   The version in the Cargo manifests is what the app reports in About, so keep
   the two in step.

The Store rejects any package whose identity does not match the reservation
character for character, so these values are not optional.

Then work through the `Before submitting` checklist in `store-listing.md`. It
carries the copy, the screenshot set and the two texts Partner Center asks for:
the `runFullTrust` justification and the certification notes.

### Testing a Store build locally

The Store re-signs submitted packages, so no certificate is needed to upload.
To install a build on your own machine first, sign it with the self-signed
certificate created above:

    .\scripts\build-windows.ps1 -SkipTests -SkipModels -NoZip -Msix -Sign `
        -CertificatePath C:\keys\myware-test.pfx -CertificatePassword myware-test

To sign a package that already exists (for example one a build left unsigned),
run the signing step on its own:

    .\scripts\sign-msix.ps1 -Msix dist\myware-scribe-1.0.0-windows-x64-store.msix

Installing needs the certificate in the machine store, because
`Add-AppxPackage` validates in the deployment service rather than the caller's
profile. `scripts/install-msix.ps1` does that import and installs the newest
package:

    .\scripts\install-msix.ps1 -Msix dist\myware-scribe-1.0.0-windows-x64-store.msix -CerPath C:\keys\myware-test.cer

Packing lives in `scripts/make-msix.ps1` and runs as its own process, so
manifest and makeappx errors can be reproduced without compiling anything:

    .\scripts\diagnose-msix.ps1 -Keep

## Vulkan builds

ggml's Vulkan shader generator is a nested CMake project, and it is where a
Vulkan build usually fails. `scripts/probe-shaders.ps1` replays only that
configure against the tree the last build produced — seconds instead of a full
compile — and writes the complete output to `dist\probe-shaders.txt`:

    .\scripts\probe-shaders.ps1

`build-windows.ps1 -Probe` does the same after setting up the compiler and
generator exactly as the build does, which is the form to trust:

    .\scripts\build-windows.ps1 -Probe

Needs one real build to have run far enough to unpack whisper.cpp first.

A successful compile is not a successful GPU path. Nothing in this repo has run
the Vulkan backend on real hardware yet, so treat `-Gpu` packages as unverified
until someone transcribes on a machine with a discrete GPU and the log reports
`ASR backend: vulkan` rather than a CPU fallback. The CPU-only build needs no
such caveat.

## Assets

`assets/` is generated — do not hand-edit. Regenerate after changing the
artwork:

    python3 scripts/make-store-assets.py
    python3 scripts/make-app-icons.py

Sources with transparent corners are used as-is and left transparent on square
assets; wide and splash tiles fill their rectangle with the identity background
colour (`#C1CAD0`). Opaque-corner artwork is still masked to its round badge.
