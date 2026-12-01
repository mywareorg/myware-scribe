#Requires -Version 5.1
<#
.SYNOPSIS
Sign artefacts with Azure Trusted Signing (Microsoft "Artifact Signing").

.DESCRIPTION
This is an optional signer. It activates only when all six variables below are
present in the environment, and is otherwise a no-op that prints one notice, so
a local or merge-request build behaves exactly as it always did.

Azure Trusted Signing is a dlib that signtool loads: signtool hashes the file,
the dlib sends the digest to the Azure service, and the service returns the
signature. Nothing private lives on the build machine, which is why this can run
on a shared CI runner where a .pfx could not. The dlib consumes the service
principal from the standard AZURE_* credential chain, so the three AZURE_*
identity variables are all it needs for authentication.

Required (masked CI/CD variables on the Windows runner):
  AZURE_TENANT_ID         Entra tenant of the app registration
  AZURE_CLIENT_ID         app registration (client) id
  AZURE_CLIENT_SECRET     client secret for that registration
  AZURE_CODESIGN_ENDPOINT region metadata endpoint, for example
                          https://eus.codesigning.azure.net/
  AZURE_CODESIGN_ACCOUNT  CodeSigningAccountName
  AZURE_CODESIGN_PROFILE  CertificateProfileName
Optional:
  AZURE_CODESIGN_DLIB     path to the x64 Azure.CodeSigning.Dlib.dll; defaults
                          to the Artifact Signing Client Tools install location

Provisioning, once, before the variables exist:
  1. An Azure subscription with a Trusted Signing (Artifact Signing) account and
     a certificate profile. The profile's organisation identity must complete
     validation first, which takes days to weeks, so start it early.
  2. An Entra app registration with a client secret, granted the "Artifact
     Signing Certificate Profile Signer" role on the signing account.
  3. The Artifact Signing Client Tools on the runner:
     winget install -e --id Microsoft.Azure.ArtifactSigningClientTools
  4. The six variables above as masked CI/CD variables. Mark all six Protected,
     and protect main and the v* tag pattern: protected variables inject only on
     protected refs, so merge-request builds sign nothing and only main and tags
     get a production signature.

The signer is never allowed to fail the build merely because it is unconfigured:
a missing variable is the normal state. Once all six are set, however, a failed
sign or failed verify does fail the build, because a configured signer that
silently produces an unsigned artefact is worse than no signer at all.

.EXAMPLE
# Dot-sourced by build-windows.ps1 and sign-msix.ps1, which call the functions.
. .\scripts\sign-azure.ps1

.EXAMPLE
# On its own: sign paths explicitly. Prints the fallback notice and exits 0
# when the variables are absent.
.\scripts\sign-azure.ps1 -Files dist\scribe-windows-x64.msix
#>
[CmdletBinding()]
param(
    # Files to sign when this file runs as a script. Ignored when dot-sourced.
    [string[]]$Files,
    # Recorded in the signature's description field (/d).
    [string]$Description = "MyWare Scribe"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot "windows-env.ps1")

# Every one of these must be non-empty for signing to activate. Keeping the
# list here rather than in each caller means build-windows.ps1 and sign-msix.ps1
# cannot drift into disagreeing about when Azure is on.
$AzureRequiredVariables = @(
    "AZURE_TENANT_ID",
    "AZURE_CLIENT_ID",
    "AZURE_CLIENT_SECRET",
    "AZURE_CODESIGN_ENDPOINT",
    "AZURE_CODESIGN_ACCOUNT",
    "AZURE_CODESIGN_PROFILE"
)

# The Artifact Signing client tools install the dlib per user, under
# LOCALAPPDATA; the older Trusted Signing package left one shared copy under
# Public Documents. Both are probed, so either install satisfies the runner.
# AZURE_CODESIGN_DLIB exists only for a runner that put it somewhere else.
$AzureDlibCandidates = @(
    (Join-Path $env:LOCALAPPDATA "Microsoft\MicrosoftArtifactSigningClientTools\Azure.CodeSigning.Dlib.dll"),
    "C:\Users\Public\Documents\MicrosoftTrustedSigningClientTools\Azure.CodeSigning.Dlib.dll"
)

# Microsoft's public timestamp authority. A timestamp keeps signatures valid
# after the short-lived Azure certificate expires.
$AzureTimestampUrl = "http://timestamp.acs.microsoft.com"

function Get-MissingAzureSigningVariable {
    # GetEnvironmentVariable, not $env:NAME, so a variable set to an empty
    # string counts as missing rather than as an empty endpoint.
    return @($AzureRequiredVariables | Where-Object {
            -not [Environment]::GetEnvironmentVariable($_)
        })
}

function Test-AzureSigningConfigured {
    return ((Get-MissingAzureSigningVariable).Count -eq 0)
}

function Write-AzureSigningFallbackNotice {
    # Deliberately not a warning: an unconfigured signer is the normal state of
    # a local or pull-request build, and the artefact is what it always was.
    Write-Step "Azure Trusted Signing not configured, artefacts carry the existing self-signed/test signature"
}

function Invoke-Signtool {
    # Runs signtool with both streams captured to files. PowerShell 5.1 turns a
    # native command's stderr into a terminating error as soon as it is merged
    # into the pipeline, and signtool reports its diagnosis on stderr.
    param(
        [Parameter(Mandatory = $true)][string]$Signtool,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$LogStem
    )

    $stdoutFile = "$LogStem.out"
    $stderrFile = "$LogStem.err"
    Remove-Item $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue

    $startArgs = @{
        FilePath               = $Signtool
        NoNewWindow            = $true
        Wait                   = $true
        PassThru               = $true
        RedirectStandardOutput = $stdoutFile
        RedirectStandardError  = $stderrFile
        # Start-Process joins an ArgumentList array with single spaces and does
        # not quote entries, so quote anything that would split.
        ArgumentList           = @($Arguments | ForEach-Object {
                $argument = [string]$_
                if ($argument -match '[\s"]') {
                    '"' + ($argument -replace '"', '\"') + '"'
                } else {
                    $argument
                }
            })
    }
    $child = Start-Process @startArgs
    foreach ($file in @($stdoutFile, $stderrFile)) {
        if (Test-Path $file) { Get-Content -Path $file | Out-Host }
    }
    return $child.ExitCode
}

function Invoke-AzureSigning {
    param(
        [Parameter(Mandatory = $true)][string[]]$Files,
        [string]$Description = "MyWare Scribe"
    )

    $missing = Get-MissingAzureSigningVariable
    if ($missing.Count -gt 0) {
        # Half a configuration is a mistake, not a request to fall back: the
        # caller decided Azure was on, so name what it is missing.
        throw "Azure Trusted Signing is only partly configured; missing: $($missing -join ', '). Unset all six variables to fall back to the existing signing, or set them all."
    }

    $dlib = if ($env:AZURE_CODESIGN_DLIB) {
        $env:AZURE_CODESIGN_DLIB
    } else {
        @($AzureDlibCandidates | Where-Object { Test-Path -LiteralPath $_ }) |
            Select-Object -First 1
    }
    if (-not $dlib -or -not (Test-Path -LiteralPath $dlib)) {
        throw "The Azure Trusted Signing dlib was not found at $dlib. Install the client tools (winget install -e --id Microsoft.Azure.ArtifactSigningClientTools), or point AZURE_CODESIGN_DLIB at Azure.CodeSigning.Dlib.dll."
    }

    # The x64 dlib is loaded into the signtool process, so signtool must be the
    # x64 build. Resolve-SdkTool already prefers the SDK's x64 subdirectory.
    $signtool = Resolve-SdkTool -Name "signtool.exe"
    if (-not $signtool) {
        throw "signtool.exe was not found. Install the Windows 10/11 SDK."
    }

    # The dlib opens the metadata file by the path it is given and refuses a
    # path with spaces. Put it beside the first artefact, which is the staging
    # folder the build already controls, and refuse early rather than letting
    # signtool fail with a message that does not mention spacing.
    $metadataDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($Files[0]))
    if ($metadataDir -match '\s') {
        throw "Azure Trusted Signing needs a metadata path without spaces; '$metadataDir' contains one. Build into a path such as C:\build."
    }
    $metadataPath = Join-Path $metadataDir "azure-signing-metadata.json"
    $metadata = [ordered]@{
        Endpoint               = $env:AZURE_CODESIGN_ENDPOINT
        CodeSigningAccountName = $env:AZURE_CODESIGN_ACCOUNT
        CertificateProfileName = $env:AZURE_CODESIGN_PROFILE
    }
    # ASCII with no BOM: the dlib parses this file itself, and a BOM makes the
    # first key unreadable.
    ($metadata | ConvertTo-Json -Compress) | Set-Content -LiteralPath $metadataPath -Encoding ASCII

    $sign = @(
        "sign", "/v", "/debug", "/fd", "SHA256",
        "/tr", $AzureTimestampUrl, "/td", "SHA256",
        "/dlib", $dlib,
        "/dmdf", $metadataPath,
        "/d", $Description
    ) + $Files

    Write-Step "Signing $($Files.Count) file(s) with Azure Trusted Signing"
    $signLog = Join-Path $metadataDir "azure-sign.log"
    $code = Invoke-Signtool -Signtool $signtool -Arguments $sign -LogStem $signLog
    if ($code -ne 0) {
        throw "Azure Trusted Signing failed with exit code $code (output in $signLog)."
    }

    # signtool can exit 0 without a signature the machine accepts, so verify
    # rather than trusting the sign exit code.
    $verify = @("verify", "/pa", "/v") + $Files
    $verifyLog = Join-Path $metadataDir "azure-verify.log"
    $verifyCode = Invoke-Signtool -Signtool $signtool -Arguments $verify -LogStem $verifyLog
    if ($verifyCode -ne 0) {
        throw "signtool verify rejected the Azure Trusted Signing signature (exit code $verifyCode, output in $verifyLog)."
    }
}

# Dot-sourced by the build scripts, which call the functions above. Run on its
# own, it signs the paths given to -Files.
if ($MyInvocation.InvocationName -ne ".") {
    if (-not $Files) {
        throw "Nothing to sign. Pass -Files."
    }
    if (Test-AzureSigningConfigured) {
        Invoke-AzureSigning -Files $Files -Description $Description
    } else {
        Write-AzureSigningFallbackNotice
    }
}
