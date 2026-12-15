#Requires -Version 5.1
<#
.SYNOPSIS
  Pack the staged Windows build into the download-page MSIX and sign it.

.DESCRIPTION
  CI's package_command. windows-build compiles and stages into
  dist\myware-scribe-<version>-windows-x64; windows-sign signs that stage with
  build-windows.ps1 -StageOnly and then runs this script with -SkipBuild to
  turn the same stage into the package.

  The steps, in the order the pieces depend on each other:

    1. take the stage windows-build produced (or, without -SkipBuild, ask
       build-windows.ps1 to make one first)
    2. make-msix.ps1 lays out the package with the sideload identity, indexes
       the assets, packs it and verifies its contents
    3. when the six Azure Trusted Signing variables are in the environment (a
       protected tag pipeline has them; a workstation usually does not), the
       shared myware-ci engine signs the packed package and the .sha256 sidecar
       is rewritten, because make-msix.ps1 hashed the package before a
       signature existed.

  There is no self-signed-certificate fallback: creating a key container is
  denied under the hosted runner's service account (NTE_PERM), so an unsigned
  package is the honest merge-request smoke. It will not install with
  Add-AppxPackage, and the script says so loudly.

  The manifest publisher must equal the signing certificate's subject exactly or
  Windows refuses the package (0x800B0109). Azure Trusted Signing's subject comes
  from the certificate profile, so packaging/identity.sideload.json must carry
  that validated subject; a mismatched package fails a tag build here rather
  than at a buyer's install.

.PARAMETER Install
  Install the package and start the app when packing finishes.

.PARAMETER SkipBuild
  Reuse the existing stage instead of rebuilding. CI passes this.

.PARAMETER NoCertificate
  Pack without signing, for inspecting the contents.

.PARAMETER RequireSignature
  Fail instead of producing an unsigned package. A tag pipeline sets this by
  implication: a tag is the release.

.PARAMETER Version
  Release version. Defaults to the version in gui\Cargo.toml.

.EXAMPLE
  .\scripts\package-msix.ps1 -SkipBuild

.EXAMPLE
  .\scripts\package-msix.ps1 -Install
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$SkipBuild,
    [switch]$NoCertificate,
    [switch]$RequireSignature,
    [string]$Version
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot "windows-env.ps1")
$root = Split-Path -Parent $PSScriptRoot
$outRoot = Join-Path $root "dist"

if (-not $Version) {
    $manifest = Get-Content -Path (Join-Path $root "gui\Cargo.toml") -Raw
    if ($manifest -notmatch '(?m)^version = "([^"]+)"') {
        throw "Could not read the version from gui\Cargo.toml"
    }
    $Version = $Matches[1]
}

# The publish name, exactly: download.astro and the store's releases.ts expect
# it. The version lives in the manifest and the stage folder, never here.
$name = "scribe-windows-x64"
$stage = Join-Path $outRoot "myware-scribe-$Version-windows-x64"
$identityFile = Join-Path $root "packaging\identity.sideload.json"
$msix = Join-Path $outRoot "$name.msix"

if (-not $SkipBuild) {
    Write-Step "building the Windows stage"
    # A PowerShell script reports failure by throwing; `exit` inside it ends this
    # process with its code. $LASTEXITCODE only speaks for native commands.
    & (Join-Path $PSScriptRoot "build-windows.ps1") -NoSign
}
if (-not (Test-Path -LiteralPath $stage)) {
    throw "No stage at $stage. Run without -SkipBuild, or restore the windows-build artefacts."
}

# Azure Trusted Signing (Artifact Signing) is opt-in through CI variables: a
# runner either has a service principal and a signing account or it does not, and
# the same script has to serve both. All six must be present, because a partial
# set would sign with whatever identity the machine happened to have.
$azureVars = @(
    "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET",
    "AZURE_CODESIGN_ENDPOINT", "AZURE_CODESIGN_ACCOUNT", "AZURE_CODESIGN_PROFILE"
)
$azureMissing = @($azureVars | Where-Object {
        [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, "Process"))
    })
$azureSigning = (-not $NoCertificate) -and $azureMissing.Count -eq 0
# A tag is the release: it may not ship an unsigned package. Merge requests and
# local runs may, as a packaging smoke.
$signatureRequired = $RequireSignature -or ((-not $NoCertificate) -and [bool]$env:CI_COMMIT_TAG)

$packArgs = @(
    "-Stage", $stage,
    "-OutDir", $outRoot,
    "-Name", $name,
    "-Version", $Version,
    "-IdentityPath", $identityFile,
    # The package downloads models on first run; bundling them makes it several
    # hundred megabytes larger and every update re-ships them.
    "-NoModels"
)

if ($NoCertificate) {
    Write-Step "packing without a signature (-NoCertificate)"
    & (Join-Path $PSScriptRoot "make-msix.ps1") @packArgs
} elseif ($azureSigning) {
    Write-Step "packing unsigned, for Azure Trusted Signing"
    # Pack first, sign after: make-msix.ps1's own signer only knows local .pfx
    # files, and the shared engine signs the finished package.
    & (Join-Path $PSScriptRoot "make-msix.ps1") @packArgs

    $engine = Join-Path $PSScriptRoot "sign-azure.ps1"
    if (-not (Test-Path -LiteralPath $engine)) {
        throw "The shared signing engine was not found at $engine. CI fetches it from myware-ci into scripts/; for a local Azure sign, copy sign-azure.ps1 and windows-sdk.ps1 from myware-ci/scripts."
    }
    & $engine -Files $msix -Description "myware-scribe $Version"

    # make-msix.ps1 hashed the package before a signature existed, so its sidecar
    # describes bytes nobody will ship. Left alone, every consumer of that hash
    # gets a mismatch.
    $hash = (Get-FileHash -LiteralPath $msix -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path $msix -Leaf)" | Set-Content -Path "$msix.sha256" -Encoding ASCII

    # A package whose Publisher does not match the signing certificate's subject
    # installs nowhere, with an error that names neither. Catch it here, on the
    # release machine.
    $signed = Get-AuthenticodeSignature -FilePath $msix
    if (-not $signed.SignerCertificate) {
        throw "sign-azure.ps1 returned but $msix is not signed"
    }
    $publisher = (Get-Content -Path $identityFile -Raw | ConvertFrom-Json).publisher
    if ($signed.SignerCertificate.Subject -ne $publisher) {
        $message = "MSIX publisher mismatch: the manifest says '$publisher' but the signing certificate is '$($signed.SignerCertificate.Subject)'. Windows refuses this package (0x800B0109); set packaging/identity.sideload.json's publisher to the certificate profile's validated subject."
        if ($signatureRequired) { throw $message }
        Write-Warn $message
    }
} else {
    if ($signatureRequired) {
        throw "signing is required but Azure Trusted Signing is not configured (missing: $($azureMissing -join ', ')). There is no self-signed fallback."
    }
    Write-Warn "UNSIGNED MSIX: no Azure Trusted Signing variables; this package is a packaging smoke and will not install"
    & (Join-Path $PSScriptRoot "make-msix.ps1") @packArgs
}

if ($Install) {
    Write-Step "installing $msix"
    Add-AppxPackage -Path $msix
    Write-Host "Installed. Start it from the Start menu and paste a token to unlock Pro."
}

Write-Host ""
Write-Host ("  Package: " + $msix) -ForegroundColor Green
Write-Host ("  Install: Add-AppxPackage -Path `"" + $msix + "`"")
