#Requires -Version 5.1
<#
.SYNOPSIS
Build MyWare Scribe for Windows, stage a release folder, and optionally zip it
or package it as an MSIX. Use -Sideload for the self-signed package on the
download page; the Microsoft Store package is a different build.

.DESCRIPTION
Enters the Visual Studio developer environment (so cl.exe, rc.exe, the Windows
SDK, and CMake are on PATH), builds the release binary, stages the sherpa-onnx
and Visual C++ runtime DLLs beside it, stages deploy.bat/undeploy.bat/README/LICENSE
plus the sample audio, and writes a zip with a SHA-256 checksum.

The portable zip is written as dist\scribe-windows-x64.zip with its .sha256
sidecar. With -Msix the staged binary is also packed into an MSIX: the manifest
is rendered from packaging/AppxManifest.xml.template and packaging/identity.json,
and only the executable plus its runtime DLLs are included. Pass -Sideload for
the download-page package: it uses packaging/identity.sideload.json and must be
signed with Azure Trusted Signing (there is no self-signed fallback). -Release refuses to build without
MYWARE_SCRIBE_LICENCE_PUBKEY, so a release always names the key it bakes
instead of falling back to the committed default. deploy.bat, the sample audio
and the models stay out; the app downloads models on first run. Pass
-BundleModels to pack the models in anyway: that makes the package several
hundred megabytes larger, and every update re-ships them.

The app loads sherpa-onnx and ONNX Runtime from the shipped DLLs at runtime, so
only whisper.cpp is compiled locally. Tests run in release mode because the
debug profile links msvcrtd on Windows.

Every cargo command is teed to build-windows.log in the repository root. If a
build fails, the failing command line and the tail of that log are printed.

CI splits this into two jobs: windows-build compiles and stages with
-NoSign -NoZip, then windows-sign runs this script again with -StageOnly, which
reuses the stage and signs, zips and (with -Sideload) packages it. A retried
signing job therefore never recompiles. There is no self-signed test
certificate: the hosted runner denies key-container creation (NTE_PERM), so an
MSIX is signed by Azure Trusted Signing or not at all.

Requires:
  - Visual Studio 2022 Build Tools with "Desktop development with C++"
  - Rust stable MSVC (rustup default stable-x86_64-pc-windows-msvc)
  - LLVM (winget install LLVM.LLVM) unless -SkipBindgen is used
  - CMake (included with the VS C++ workload, or winget install Kitware.CMake)
  - Windows 10/11 SDK for -Msix (makeappx), -Sign (signtool) and -Wack (appcert)

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1

.EXAMPLE
# CI windows-build: compile and stage only, no signature and no zip.
.\scripts\build-windows.ps1 -NoSign -NoZip

.EXAMPLE
# CI windows-sign: sign and zip the stage windows-build produced, no recompile.
.\scripts\build-windows.ps1 -StageOnly

.EXAMPLE
.\scripts\build-windows.ps1 -SkipTests -Version 0.2.0 -OutDir C:\builds

.EXAMPLE
.\scripts\build-windows.ps1 -SkipTests -Msix -Sign -CertificatePath C:\keys\myware-test.pfx -CertificatePassword hunter2

.EXAMPLE
# The artefact on the download page: sideload identity, no models. Emits
# dist\scribe-windows-x64.msix (and the zip unless -NoZip), signed by Azure
# Trusted Signing when the six AZURE_* variables are set.
.\scripts\build-windows.ps1 -SkipTests -Release -Sideload

.EXAMPLE
# The portable zip: dist\scribe-windows-x64.zip, models left out.
.\scripts\build-windows.ps1 -SkipTests -Release

.EXAMPLE
# The always-Pro edition for direct download: Pro is compiled in, so the app
# needs no Store listing or purchase. Never publish this to the Store.
.\scripts\build-windows.ps1 -SkipTests -Gpu -Unlocked

.EXAMPLE
# Iterate on the step a Vulkan build usually fails in, without compiling.
.\scripts\build-windows.ps1 -Probe
#>
# No positional binding. PowerShell treats a double-dash argument as a bare
# string, so `--SkipTests` used to land in the first free position, `-TargetDir`,
# leaving the switch false: the build ran the tests anyway and pushed
# CARGO_TARGET_DIR to <repo>\--SkipTests. That path is long enough to overflow
# MAX_PATH inside ggml's nested Vulkan shader configure, which cl reports as
# "C1041: cannot open program database ... vc140.pdb" even with /FS. Every
# parameter is named at every call site, so dropping the positions makes a
# mistyped switch fail with "A positional parameter cannot be found" instead.
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$OutDir = "dist",
    [string]$Version,
    [string]$TargetDir,
    [switch]$SkipTests,
    [switch]$SkipBindgen,
    [switch]$Diagnose,
    [switch]$Clean,
    [switch]$NoZip,
    # CI split: windows-build compiles and stages with -NoSign -NoZip, then
    # windows-sign runs this script with -StageOnly to sign and package the
    # restored stage. -StageOnly skips the toolchain checks, the compile and the
    # stage copy, and points at the stage windows-build already produced.
    [switch]$NoSign,
    [switch]$StageOnly,
    # Retained for callers from when models were bundled by default. Models are
    # now opt-in with -BundleModels, so this is a no-op.
    [switch]$SkipModels,
    # A published artefact. Refuses to build without
    # MYWARE_SCRIBE_LICENCE_PUBKEY, so the build names the key it bakes rather
    # than silently taking the committed default and shipping a stale one after
    # a rotation. Use it for the zip and the sideload MSIX.
    [switch]$Release,
    # Pack the models into the MSIX. Off by default: the Store build fetches
    # them once on first run, which keeps the package and its updates small.
    [switch]$BundleModels,
    # Keep the persisted queue from earlier runs. By default the build clears
    # it so the freshly compiled app starts empty.
    [switch]$KeepQueue,
    # Microsoft Store packaging. Off by default so the portable zip build is
    # unchanged.
    [switch]$Msix,
    # Sideload packaging: the self-signed MSIX on the download page, using
    # packaging/identity.sideload.json. Implies -Msix. It is not the Store
    # package and must not be submitted there.
    [switch]$Sideload,
    # Identity to render into the manifest. Defaults to
    # packaging/identity.json, or packaging/identity.sideload.json with
    # -Sideload.
    [string]$IdentityPath,
    # Public key baked into the binary at compile time. core/src/license.rs
    # reads MYWARE_SCRIBE_LICENCE_PUBKEY with option_env! and falls back to the
    # committed default, so it must be set before cargo runs to override that.
    # Prefer the environment variable; this is for scripts.
    [string]$LicencePubkey,
    # With -Sideload, accept the committed default licence key instead of
    # refusing. For a local smoke test only: the result verifies documents
    # signed by the committed key and by nothing else.
    [switch]$AllowUnkeyed,
    # Sign the MSIX with a code-signing certificate. Required before
    # Add-AppxPackage or the certification kit will accept the package.
    [switch]$Sign,
    [string]$CertificatePath,
    [string]$CertificatePassword,
    # Run the Windows App Certification Kit against the finished package.
    [switch]$Wack,
    # Keep the unpacked MSIX layout under dist for inspection.
    [switch]$KeepLayout,
    # Vulkan + OpenMP acceleration. Enabled automatically whenever the Vulkan
    # SDK is installed; -Gpu requires the SDK and fails without it, -Cpu forces
    # the CPU-only build even on a machine that has the SDK.
    [switch]$Gpu,
    [switch]$Cpu,
    # The always-Pro edition for direct download: the tier is compiled in
    # (--features pro) instead of coming from a Store receipt, so the app runs as
    # Pro on a machine with no store and no purchase. The Store
    # package must never set this. Named -Unlocked because -Pro would collide
    # with -Probe.
    [switch]$Unlocked,
    # Replay only ggml's nested Vulkan shader configure and exit. No cargo, no
    # compiler work: the step the build usually fails in, in a few seconds.
    [switch]$Probe
)

$ErrorActionPreference = "Stop"

Set-StrictMode -Version Latest

# A bare throw only prints the message, which hides which statement failed.
# Print the position and the offending command line instead.
trap {
    Write-Host ""
    Write-Host "Build failed:" -ForegroundColor Red
    Write-Host $_.InvocationInfo.PositionMessage
    Write-Host ("  Message: " + $_.Exception.Message)
    Write-Host ("  Stack:   " + ($_.ScriptStackTrace -replace "`r?`n", " | "))

    # Also append to the build log, so the failure can be read from a file when
    # the console is not copyable (a VM console, for instance).
    try {
        $logPath = Join-Path (Split-Path -Parent $PSScriptRoot) "dist\build-failure.txt"
        New-Item -ItemType Directory -Path (Split-Path -Parent $logPath) -Force | Out-Null
        $detail = @(
            ("=== Build failed " + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " ==="),
            $_.InvocationInfo.PositionMessage,
            ("Message: " + $_.Exception.Message),
            ("Stack:   " + $_.ScriptStackTrace)
        ) -join "`r`n"
        Set-Content -Path $logPath -Value $detail -Encoding UTF8

        # Attach the build's own explanation. A failed GPU build names the
        # generator it used, the compiler CMake detected, and the MSBuild or CMake
        # error, all of which are otherwise buried thousands of lines deep.
        $repo = Split-Path -Parent $PSScriptRoot
        $buildLog = Join-Path $repo "build-windows.log"
        if (Test-Path $buildLog) {
            $pattern = "CMake Error|CMake Warning|No CMAKE_|CMAKE_C_COMPILER|CMAKE_CXX_COMPILER|CMAKE_GENERATOR|error MSB|error C[0-9]|Generator|compilerid|vulkan-shaders|ninja"
            $extract = @("", "=== build-windows.log ===")
            $hits = Select-String -Path $buildLog -Pattern $pattern -ErrorAction SilentlyContinue
            foreach ($hit in ($hits | Select-Object -First 80)) {
                $extract += ("{0}: {1}" -f $hit.LineNumber, $hit.Line.Trim())
            }
            $extract += @("", "=== last 40 lines ===")
            $extract += (Get-Content -Path $buildLog -Tail 40 -ErrorAction SilentlyContinue)
            # The merged log puts one stream before the other. Cargo's progress
            # is stderr and libtest's results are stdout, so include both tails:
            # a failing test's name lives only in the stdout tail.
            foreach ($stream in @("out", "err")) {
                $streamLog = Join-Path $repo "build-windows.$stream.log"
                if (Test-Path $streamLog) {
                    $extract += @("", "=== last 40 lines of build-windows.$stream.log ===")
                    $extract += (Get-Content -Path $streamLog -Tail 40 -ErrorAction SilentlyContinue)
                }
            }
            Add-Content -Path $logPath -Value ($extract -join "`r`n") -Encoding UTF8
        }

        # The step names matter as much as the error: they show which stage ran.
        # CMake's own warnings explain most configure failures and sit far earlier
        # in the log than the error does, so keep the log with the report.
        $logCopy = Join-Path $repo "dist\build-windows.log"
        if (Test-Path $buildLog) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $logCopy) -Force | Out-Null
            Copy-Item -Path $buildLog -Destination $logCopy -Force
        }

        $console = Join-Path $repo "build-console.txt"
        if (Test-Path $console) {
            $consoleTail = @("", "=== console ===")
            $consoleTail += (Get-Content -Path $console -Tail 80 -ErrorAction SilentlyContinue)
            Add-Content -Path $logPath -Value ($consoleTail -join "`r`n") -Encoding UTF8
        }

        $reportTarget = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { Join-Path $repo "target" }
        $configured = Get-ChildItem -Path (Join-Path $reportTarget "release\build") -Recurse -Filter "CMakeCache.txt" -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match "whisper-rs-sys" }
        if ($configured) {
            $cacheLines = @("", "=== configure state ===")
            foreach ($cache in $configured) {
                $generator = Get-Content -Path $cache.FullName -ErrorAction SilentlyContinue |
                    Where-Object { $_ -like "CMAKE_GENERATOR:*" } |
                    Select-Object -First 1
                $cacheLines += ("{0}`r`n    {1}" -f $cache.FullName, $generator)
            }
            Add-Content -Path $logPath -Value ($cacheLines -join "`r`n") -Encoding UTF8
        }

        Write-Host ("  Logged to: " + $logPath) -ForegroundColor DarkGray
    } catch {
        Write-Host "  (could not write the build log)"
    }
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

# PowerShell 7.3+ can turn native stderr into a terminating error. We check
# $LASTEXITCODE ourselves, so keep that behavior off when the switch exists.
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
    $PSNativeCommandUseErrorActionPreference = $false
}

. (Join-Path $PSScriptRoot "windows-env.ps1")

# Signing goes through myware-ci's shared engine (scripts/sign-azure.ps1), which
# CI fetches into scripts/ at job time (.myware-ci-fetch). It signs PE files with
# SafeSign and MSIX/AppX with psign-tool, both over the Artifact Signing REST
# :sign API; the signtool/dlib bridge this repo used to dot-source fails with
# "Access is denied." on the hosted Windows fleet. The shared file is a script
# with -Files/-Description, not a function library, so these thin wrappers keep
# this file's call sites and its all-six-or-none rule.
$azureSigningVariables = @(
    "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET",
    "AZURE_CODESIGN_ENDPOINT", "AZURE_CODESIGN_ACCOUNT", "AZURE_CODESIGN_PROFILE"
)

function Get-MissingAzureSigningVariable {
    # The leading comma is load-bearing. PowerShell unrolls a collection written
    # to the output stream, so `return @(...)` reaches the caller as $null
    # whenever the pipeline yields NOTHING -- and "nothing is missing" is exactly
    # that case. The caller then evaluates $null.Count, which Set-StrictMode
    # rejects with "The property 'Count' cannot be found on this object". That
    # is why this threw precisely when all six variables were set and the build
    # was correctly configured. The unary comma wraps the array so the pipeline
    # unwraps one level and hands back the array itself, empty or not.
    return , @($azureSigningVariables | Where-Object {
            [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, "Process"))
        })
}

function Test-AzureSigningConfigured {
    # Re-wrapped here as well as at the source. Both halves are one line and the
    # failure this guards is silent until a release is already half built.
    return ((@(Get-MissingAzureSigningVariable)).Count -eq 0)
}

function Write-AzureSigningFallbackNotice {
    Write-Step "Azure Trusted Signing is not configured; the artefacts stay unsigned"
}

function Invoke-AzureSigning {
    param(
        [Parameter(Mandatory = $true)][string[]]$Files,
        [Parameter(Mandatory = $true)][string]$Description
    )

    $engine = Join-Path $PSScriptRoot "sign-azure.ps1"
    if (-not (Test-Path -LiteralPath $engine)) {
        throw "The shared signing engine was not found at $engine. CI fetches it from myware-ci into scripts/; for a local Azure sign, copy sign-azure.ps1 and windows-sdk.ps1 from myware-ci/scripts."
    }
    # The engine throws on a failed sign or verify and returns early when every
    # file already verifies, so its own exit is the only signal needed here.
    & $engine -Files $Files -Description $Description
}

# The gpu feature compiles whisper against Vulkan. The SDK is only needed to
# compile: at run time ggml loads vulkan-1.dll from the graphics driver and
# falls back to the CPU when no Vulkan device exists.
#
# Acceleration is opt-in. An installed SDK does not turn it on: the accelerated
# build has never been exercised on real hardware, and a build that changes
# backend because of what happens to be installed is not reproducible.
$gpuExplicit = $PSBoundParameters.ContainsKey("Gpu")
$cpuExplicit = $PSBoundParameters.ContainsKey("Cpu")
if ($gpuExplicit -and $cpuExplicit) {
    throw "-Gpu and -Cpu cannot be combined."
}
if ($SkipModels -and $BundleModels) {
    throw "-SkipModels and -BundleModels cannot be combined."
}

$useGpu = $false
if ($cpuExplicit) {
    Write-Step "Building the CPU-only backend (-Cpu)"
} elseif ($gpuExplicit) {
    $vulkanSdk = Resolve-VulkanSdk
    if (-not $vulkanSdk) {
        throw "-Gpu needs the Vulkan SDK (VULKAN_SDK). Install it from LunarG, or drop -Gpu for a CPU-only build."
    }
    $env:VULKAN_SDK = $vulkanSdk
    $useGpu = $true
    Write-Step "Vulkan SDK at $vulkanSdk"
} else {
    Write-Step "Building the CPU-only backend (pass -Gpu for the Vulkan build)"
}
if ($useGpu -and ($Msix -or $Sideload)) {
    Write-Step "Packaging with Vulkan; machines without a Vulkan driver fall back to the CPU"
}
$featureArgs = if ($useGpu -or $Unlocked) {
    $features = @()
    if ($useGpu) { $features += "gpu" }
    if ($Unlocked) { $features += "pro" }
    @("--features") + ($features -join ",")
} else { @() }
if ($Unlocked) {
    Write-Step "Compiling the always-Pro edition (-Unlocked); this package is not for the Store"
}


function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @()
    )

    $commandLine = (@($FilePath) + $Arguments) -join " "
    Write-Host "    $commandLine" -ForegroundColor DarkGray

    # Every native command is teed to one log so a failure leaves the real
    # cargo/rustc error behind instead of only the rethrown exit code.
    #
    # PowerShell 5.1 turns a native command's stderr into an ErrorRecord as soon
    # as it is merged with 2>&1, and with $ErrorActionPreference = "Stop" that
    # aborts the script even when the tool succeeded. cargo reports progress on
    # stderr, so capture both streams through files instead of the pipeline.
    $log = Join-Path $root "build-windows.log"
    $stdoutFile = Join-Path $root "build-windows.out.log"
    $stderrFile = Join-Path $root "build-windows.err.log"
    Remove-Item $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue

    $startArgs = @{
        FilePath               = $FilePath
        NoNewWindow            = $true
        Wait                   = $true
        PassThru               = $true
        RedirectStandardOutput = $stdoutFile
        RedirectStandardError  = $stderrFile
    }
    if ($Arguments.Count -gt 0) {
        # Start-Process joins an ArgumentList array with single spaces and does
        # not quote entries. Quote paths/values that contain whitespace so
        # staged directories with spaces survive the handoff.
        $startArgs.ArgumentList = @($Arguments | ForEach-Object {
            $argument = [string]$_
            if ($argument -match '[\s"]') {
                '"' + ($argument -replace '"', '\"') + '"'
            } else {
                $argument
            }
        })
    }

    $process = Start-Process @startArgs
    $exitCode = $process.ExitCode

    foreach ($file in @($stdoutFile, $stderrFile)) {
        if (Test-Path $file) {
            Get-Content -Path $file | Tee-Object -FilePath $log -Append | Out-Host
        }
    }

    if ($exitCode -ne 0) {
        # Tail each captured stream separately. Cargo writes progress to stderr
        # and libtest writes its results to stdout, so a failing test's name is
        # only ever in the stdout tail while compiler errors are in the stderr
        # tail. Tailing the merged log alone hides whichever stream was
        # appended first.
        foreach ($file in @($stdoutFile, $stderrFile)) {
            if (Test-Path $file) {
                $tail = @(Get-Content -Path $file -Tail 40 -ErrorAction SilentlyContinue)
                if ($tail.Count -gt 0) {
                    Write-Host ""
                    Write-Host "Last lines of ${file}:" -ForegroundColor Yellow
                    foreach ($line in $tail) {
                        Write-Host "    $line"
                    }
                }
            }
        }
        Write-Host ""
        throw "$commandLine failed with exit code $exitCode (full output in $log)"
    }
}

# Environment helpers live in windows-env.ps1.

function Get-CargoMetadata {
    $json = (& cargo metadata --no-deps --format-version 1) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "cargo metadata failed with exit code $LASTEXITCODE"
    }
    return ($json | ConvertFrom-Json)
}

function Invoke-MsixSigning {
    param(
        [Parameter(Mandatory = $true)][string]$Msix,
        [Parameter(Mandatory = $true)][string]$Certificate,
        [string]$Password
    )

    $signtool = Resolve-SdkTool -Name "signtool.exe"
    if (-not $signtool) {
        throw "signtool.exe was not found. Install the Windows 10/11 SDK."
    }
    if (-not (Test-Path $Certificate)) {
        throw "Certificate not found: $Certificate"
    }

    $arguments = @("sign", "/fd", "SHA256", "/f", $Certificate)
    if ($Password) { $arguments += @("/p", $Password) }
    $arguments += $Msix

    Write-Step "Signing the package"
    & $signtool @arguments | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "signtool failed with exit code $LASTEXITCODE"
    }

    # signtool can exit 0 and still leave the package untrusted when the
    # certificate is not in a trusted store; the Store needs a valid chain.
    $signature = Get-AuthenticodeSignature -FilePath $Msix
    if ($signature.Status -ne "Valid") {
        Write-Warn "The package is signed but its chain is not trusted ($($signature.Status)). Add the certificate to TrustedPeople, or use a real code-signing certificate."
    }
}

function Invoke-Wack {
    param(
        [Parameter(Mandatory = $true)][string]$Msix,
        [Parameter(Mandatory = $true)][string]$ReportPath
    )

    $appcert = Resolve-SdkTool -Name "appcert.exe"
    if (-not $appcert) {
        throw "appcert.exe (Windows App Certification Kit) was not found. Add the 'Windows App Certification Kit' component to the Windows 10/11 SDK in the Visual Studio installer, or install the standalone SDK."
    }

    # AppXSvc installs the package from appcert, and it only trusts machine-wide
    # certificates, so a cert trusted for the user alone fails inside appcert.
    $thumbprint = (Get-AuthenticodeSignature -FilePath $Msix).SignerCertificate.Thumbprint
    if ($thumbprint) {
        $machineTrust = Get-ChildItem "Cert:\LocalMachine\TrustedPeople" -ErrorAction SilentlyContinue |
            Where-Object { $_.Thumbprint -eq $thumbprint } |
            Select-Object -First 1
        if (-not $machineTrust) {
            Write-Warn "The signing certificate is only trusted for this user, so appcert cannot install the package. From an elevated prompt: Import-Certificate -FilePath <signing.cer> -CertStoreLocation Cert:\LocalMachine\TrustedPeople"
        }
    }

    Write-Step "Running the Windows App Certification Kit"

    # appcert.exe is the one SDK tool that refuses to run unelevated, and it
    # also installs the package, which AppXSvc only allows for a certificate in
    # the machine store. Elevate just this step so the build stays unprivileged.
    if (-not (Test-Elevated)) {
        $helper = Join-Path $PSScriptRoot "wack-elevated.ps1"
        if (-not (Test-Path $helper)) { throw "Missing helper script: $helper" }
        $logPath = [System.IO.Path]::ChangeExtension($ReportPath, ".log")
        $arguments = @(
            "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", "`"$helper`"",
            "-Appcert", "`"$appcert`"",
            "-Msix", "`"$Msix`"",
            "-ReportPath", "`"$ReportPath`"",
            "-LogPath", "`"$logPath`""
        ) -join " "
        Write-Host "  appcert.exe needs administrator rights; approve the UAC prompt"
        Write-Verbose "powershell $arguments"
        try {
            $elevated = Start-Process -FilePath "powershell" -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        } catch {
            throw "Could not elevate for appcert.exe ($($_.Exception.Message)). Run the build from an elevated prompt, or drop -Wack."
        }
        if ($elevated) { $elevated.Refresh() }
        if (Test-Path $logPath) {
            Get-Content -Path $logPath | Out-Host
        } else {
            Write-Warn "appcert wrote nothing to $logPath, so the elevated run never started. Run this from an elevated prompt to see why:"
            Write-Host "    powershell $arguments"
        }
        # -PassThru can report a null exit code; treat only a real failure as one.
        $code = if ($elevated -and $null -ne $elevated.ExitCode) { $elevated.ExitCode } else { 0 }
        if ($code -ne 0) {
            $report = if (Test-Path $ReportPath) { "report: $ReportPath" } else { "no report written" }
            throw "appcert failed with exit code $code ($report)"
        }
        if (-not (Test-Path $ReportPath)) {
            throw "appcert exited 0 but wrote no report to $ReportPath"
        }
        Write-Host "  WACK report: $ReportPath"
        return
    }

    & $appcert reset | Out-Null
    # appcert installs the package, then removes it again. The package must be
    # signed by a certificate this machine trusts.
    & $appcert test -appxpackagepath $Msix -reportoutputpath $ReportPath | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "appcert failed with exit code $LASTEXITCODE (report: $ReportPath)"
    }
    if (-not (Test-Path $ReportPath)) {
        throw "appcert exited 0 but wrote no report to $ReportPath"
    }
    Write-Host "  WACK report: $ReportPath"
}

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$root = Split-Path -Parent $scriptDir

# Azure Trusted Signing is opt-in: it is on only when all six variables are set.
# Deciding once here lets the -Sideload and -Wack guards accept an Azure-signed
# build, which has no local .pfx to point -CertificatePath at.
$azureSigning = Test-AzureSigningConfigured

# The sideload package is the one buyers install from the download page. It
# asks for a token, so the licence key must be baked in or Unlock Pro cannot
# verify anything.
if ($Sideload) { $Msix = $true }
if ($Sideload -and -not $CertificatePath -and -not $azureSigning) {
    throw "-Sideload needs a signature: pass -Sign -CertificatePath with a real code-signing .pfx, or configure Azure Trusted Signing. An unsigned MSIX cannot be installed, and this is the download-page package. There is no self-signed test-certificate fallback: the hosted runner denies key-container creation (NTE_PERM)."
}
if ($LicencePubkey) { $env:MYWARE_SCRIBE_LICENCE_PUBKEY = $LicencePubkey }
$licenceKey = $env:MYWARE_SCRIBE_LICENCE_PUBKEY
# The key core/src/license.rs falls back to when the variable is unset. Named
# here only so the messages can print which key is baked; the constant in the
# binary is the authority.
$licenceDefaultKey = "11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6"
if ($licenceKey -and -not $licenceKey.Trim()) {
    # Set-but-blank is a mistake, not a request for the default: baking it
    # would produce a binary that verifies nothing. core/src/license.rs refuses
    # the same value with a const panic.
    throw "MYWARE_SCRIBE_LICENCE_PUBKEY is set but blank; unset it to use the committed default, or set it to the hex public key."
}
if ($licenceKey -and $licenceKey -cnotmatch '\A[0-9a-fA-F]{64}\z') {
    # Anchored with \A and \z: PowerShell's `$` also matches before a trailing
    # newline, so `^..$` would let a stray newline through.
    throw "MYWARE_SCRIBE_LICENCE_PUBKEY is not 64 hex characters (a 32-byte Ed25519 public key); it starts with $($licenceKey.Substring(0, [Math]::Min(8, $licenceKey.Length)))."
}
$licenceKeyPrefix = if ($licenceKey -and $licenceKey.Length -ge 8) { $licenceKey.Substring(0, 8) } else { $licenceKey }
$licenceDefaultPrefix = $licenceDefaultKey.Substring(0, 8)
if ($licenceKey) {
    Write-Step "Baking MYWARE_SCRIBE_LICENCE_PUBKEY from the environment ($licenceKeyPrefix...)"
} elseif (($Sideload -or $Release) -and -not $AllowUnkeyed) {
    throw "-Sideload/-Release needs MYWARE_SCRIBE_LICENCE_PUBKEY (or -LicencePubkey). Without it the build bakes the committed default key ($licenceDefaultPrefix...), which is only right if that key is current: a rotated key would be signed for but not verified. Set the variable, or pass -AllowUnkeyed to accept the committed default for a local smoke test."
} else {
    Write-Step "Baking the committed default licence public key ($licenceDefaultPrefix...); MYWARE_SCRIBE_LICENCE_PUBKEY is not set"
}
if ($Unlocked -and $Sideload) {
    throw "-Unlocked and -Sideload cannot be combined: the always-Pro edition has nothing to unlock."
}

# The Windows VM cannot copy out of its console, so keep a transcript that the
# failure file can quote and that can be pushed when a run goes wrong.
$transcriptPath = Join-Path $root "build-console.txt"
try { Start-Transcript -Path $transcriptPath -Force | Out-Null } catch { }

if ($useGpu) {
    # ggml is configured with CMake, and its Vulkan shader generator is a nested
    # ExternalProject that inherits the parent generator. Under a Visual Studio
    # generator the parent has no CMAKE_C_COMPILER at configure time, so the nested
    # configure fails with "No CMAKE_C_COMPILER could be found." Ninja sets the
    # compiler explicitly, and is the configuration ggml is tested against.
    if (-not (Get-Command ninja.exe -ErrorAction SilentlyContinue)) {
        throw "Ninja is required for the Vulkan build; it ships with Visual Studio under CommonExtensions\Microsoft\CMake\Ninja."
    }
    Write-Step "Configuring CMake with Ninja for the Vulkan build"
    $env:CMAKE_GENERATOR = "Ninja"
    Write-Host "  CMAKE_GENERATOR=$env:CMAKE_GENERATOR" -ForegroundColor DarkGray

    # ggml builds its Vulkan shader generator with ExternalProject_Add, so it is
    # configured by a second cmake process that only inherits the environment.
    # whisper-rs-sys turns every CMAKE_* variable into -D for the parent, which
    # means flags cannot be injected that way; the toolchain has to be one that
    # ggml works with. Prefer the CMake that ships with Visual Studio, next to the
    # Ninja that ships with it, over a standalone install on PATH.
    $vsCmake = Join-Path (Get-VsInstallPath) "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
    if (Test-Path (Join-Path $vsCmake "cmake.exe")) {
        $env:PATH = $vsCmake + ";" + $env:PATH
        Write-Host "  Using the Visual Studio CMake at $vsCmake" -ForegroundColor DarkGray
    } else {
        Write-Warn "No CMake under the Visual Studio install; using the one on PATH."
    }

    # ggml's shader project writes its object files about 180 characters deep in
    # a default checkout, and cmake refuses to place them past CMAKE_OBJECT_PATH_MAX
    # (250): "cannot be safely placed under this directory". cl.exe then fails with
    # "Cannot open compiler generated file: ''". A target directory near the profile
    # root keeps the nested path clear of the limit.
    $resolvedTarget = Resolve-TargetRoot -Root $root -TargetDir $TargetDir
    Write-Step "Building in $resolvedTarget so the ggml paths stay under MAX_PATH"
    Reset-CmakeGenerator -Root $root -Generator "Ninja" -TargetRoot $resolvedTarget
}

Push-Location $root
try {
    Remove-Item (Join-Path $root "build-windows.log") -Force -ErrorAction SilentlyContinue

    # CI split: windows-build compiles and stages (-NoSign -NoZip); windows-sign
    # runs this same file with -StageOnly to sign and package the restored stage
    # without recompiling. Everything from the toolchain checks to the stage copy
    # is the build half, so -StageOnly skips it wholesale and the signing/zip/MSIX
    # tail below runs for both paths.
    if (-not $StageOnly) {

    # A Ninja build trusts whichever cl.exe is first on PATH, and a Developer
    # PowerShell may have been opened for x86. Only re-enter the environment when
    # the current compiler is missing or hosted on the wrong architecture;
    # VsDevCmd.bat is slow and fails for reasons of its own.
    #
    # Strict mode throws on a missing property, so never read .Source from a
    # command that Get-Command may not have returned.
    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
    $clPath = if ($cl) { $cl.Source } else { $null }
    if (-not $clPath -or $clPath -notmatch 'Host(X64|ARM64)\\x64') {
        Enter-DevEnvironment
        $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
        $clPath = if ($cl) { $cl.Source } else { $null }
    }
    if (-not $clPath) {
        throw "cl.exe is not on PATH; install the Visual Studio C++ workload or run this from a Developer PowerShell."
    }
    if ($clPath -notmatch 'Host(X64|ARM64)\\x64') {
        throw "cl.exe resolves to $clPath; this build needs the x64-hosted compiler under HostX64\x64 or HostARM64\x64."
    }
    Add-CMakeIfNeeded

    # The probe runs before the main build, so set the target root here as well;
    # probe-shaders.ps1 resolves the same root to find cargo's unpacked whisper.cpp.
    $targetRoot = Resolve-TargetRoot -Root $root -TargetDir $TargetDir
    $env:CARGO_TARGET_DIR = $targetRoot

    # ggml's Vulkan shader generator is an ExternalProject, and the deepest file
    # it writes is
    #   <root>\release\build\whisper-rs-sys-<hash>\out\build\ggml\src\
    #   ggml-vulkan\vulkan-shaders-gen-prefix\src\vulkan-shaders-gen-build\
    #   CMakeFiles\CMakeScratch\TryCompile-<rand>\CMakeFiles\<target>.dir\vc140.pdb
    # which measured 209-211 characters below the build root. Past MAX_PATH (260)
    # cl cannot create that PDB and the nested configure dies with "C1041: cannot
    # open program database ... vc140.pdb, if multiple CL.EXE write to the same
    # .PDB file, please use /FS". The /FS advice is wrong: the flag is already on
    # the command line, and the path is what does not fit.
    if ($useGpu -and ($targetRoot.Length + 216) -gt 255) {
        throw "The build directory '$targetRoot' is $($targetRoot.Length) characters long; ggml's Vulkan shader project needs about 216 more and MAX_PATH is 260. Pass a short -TargetDir such as -TargetDir C:\hb, or set CARGO_TARGET_DIR to one."
    }

    foreach ($command in @("cl.exe", "rc.exe", "cmake.exe", "cargo.exe", "rustc.exe")) {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
            throw "$command was not found. Use a machine with the Visual Studio C++ workload and the Rust MSVC toolchain."
        }
    }

    if ($Probe) {
        # The environment above is exactly what the build hands to ggml, so run
        # the nested shader configure in it and stop. Iterating on that step
        # otherwise costs a full cargo build per attempt.
        Write-Step "Probing the nested shader configure (-Probe)"
        $probeScript = Join-Path $PSScriptRoot "probe-shaders.ps1"
        & $probeScript -NoSetup
        exit $LASTEXITCODE
    }
    Write-Host ("  cl: " + $clPath) -ForegroundColor DarkGray
    Write-Host ("  cmake: " + (Get-Command cmake.exe).Source + " " + ((& cmake --version) | Select-Object -First 1)) -ForegroundColor DarkGray

    $hostLine = (& rustc -vV) | Where-Object { $_ -like "host:*" } | Select-Object -First 1
    if ($hostLine -notmatch "windows-msvc") {
        throw "The active Rust toolchain is not MSVC ($hostLine). Run: rustup default stable-x86_64-pc-windows-msvc"
    }

    if ($SkipBindgen) {
        $env:WHISPER_DONT_GENERATE_BINDINGS = "1"
    } else {
        $libClang = Resolve-LibClang
        if ($libClang) {
            $env:LIBCLANG_PATH = $libClang
            Write-Step "Using libclang at $libClang"
        } else {
            Write-Warn "LLVM was not found; using the bundled whisper bindings."
            $env:WHISPER_DONT_GENERATE_BINDINGS = "1"
        }
    }

    # Both halves of the link use the DLL CRT, which is CMake's default and the
    # Rust default. Do not ask for the static CRT: whisper-rs-sys builds
    # whisper.cpp and ggml with CMake, and the two runtimes cannot be mixed
    # (LNK2019 __imp_* followed by LNK1120). The C++ runtime DLLs are staged
    # beside the executable instead, so nothing has to be installed first.
    Write-Step "Using cargo target directory $targetRoot"

    if ($env:RUSTFLAGS -match '(^|\s)\+crt-static(\s|$)') {
        throw "RUSTFLAGS requests +crt-static, but whisper.cpp/ggml are built with the DLL CRT. Remove +crt-static."
    }
    $cargoConfig = Join-Path $root ".cargo\config.toml"
    if ((Test-Path -LiteralPath $cargoConfig) -and
        (Select-String -LiteralPath $cargoConfig -Pattern '\+crt-static' -Quiet)) {
        throw "The cargo config requests +crt-static, but whisper.cpp/ggml are built with the DLL CRT. Remove +crt-static."
    }

    # Force CMake's DLL runtime for new configurations as well as discarding
    # stale /MT caches from earlier attempts.
    $env:CMAKE_MSVC_RUNTIME_LIBRARY = "MultiThreadedDLL"
    Reset-CmakeRuntime -Root $root -Runtime "MultiThreadedDLL" -TargetRoot $targetRoot

    if ($Clean) {
        Write-Step "Cleaning previous build output"
        Invoke-Native cargo @("clean")
    }

    if (-not $SkipTests) {
        Write-Step "Running tests (release)"
        # debug-assertions=true for the TESTS ONLY. core/src/license.rs decides
        # how strictly to verify a licence with
        #   TRUST_CACHED_RECORD = cfg!(debug_assertions) || cfg!(test)
        # and that constant is evaluated inside myware-scribe-core, where
        # cfg!(test) is FALSE when core is built as a dependency of the gui test
        # binary. So the switch collapses to debug_assertions alone, and in this
        # release profile pro_app() cannot construct a Pro app: the strict
        # resolver demands a corroborated store receipt (GetCurrentPackageFullName
        # succeeds), which a plain test process has never got -- so every
        # Pro-gated feature returns early and 61 UI tests fail at their self.can()
        # gate. Measured: 233 passed / 61 failed without this flag, 294 / 0 with.
        #
        # It is deliberately NOT applied to the build below. cargo keys the unit
        # fingerprint on these profile settings, so this line and the next compile
        # the dependency tree twice -- that is the price, roughly 30 minutes on the
        # hosted runner's 2 vCPU -- but it is what keeps debug-assertions (and
        # therefore lenient licence verification) OUT of the shipped binary.
        Invoke-Native cargo (@("test", "--workspace", "--release", "--config", "profile.release.debug-assertions=true") + $featureArgs)
    }

    if ($Diagnose) {
        Write-Step "Building with verbose output (diagnose)"
        $log = Join-Path $root "build-windows.log"
        try {
            Invoke-Native cargo (@("build", "--workspace", "--release", "--locked", "--config", "profile.release.debug-assertions=false", "-vv") + $featureArgs)
        } catch {
            Select-String -Path $log -Pattern 'LNK2005|LNK2019|LNK1169|LNK2038|LNK1104' -ErrorAction SilentlyContinue |
                ForEach-Object { Write-Host $_.Line -ForegroundColor Yellow }
            throw
        }
    } else {
        Write-Step "Building release binary"
        # debug-assertions=false, spelled out on purpose: the test line above
        # flips it on, and the shipped binary must not carry that. If this is ever
        # removed and the two share a profile, a release build could verify
        # licences leniently -- TRUST_CACHED_RECORD would be true in production.
        Invoke-Native cargo (@("build", "--workspace", "--release", "--locked", "--config", "profile.release.debug-assertions=false") + $featureArgs)
    }

    $metadata = Get-CargoMetadata
    $package = $metadata.packages | Where-Object { $_.name -eq "myware-scribe-gui" } | Select-Object -First 1
    if ($Version) {
        $releaseVersion = $Version
    } elseif ($package) {
        $releaseVersion = $package.version
    } else {
        $releaseVersion = "dev"
    }

    $binary = Join-Path $metadata.target_directory "release\myware-scribe.exe"
    if (-not (Test-Path $binary)) {
        $fallback = Join-Path $metadata.target_directory "release\myware-scribe-gui.exe"
        if (Test-Path $fallback) {
            $binary = $fallback
        } else {
            throw "Release binary not found under $($metadata.target_directory)\release"
        }
    }
    Assert-DllCrtArtifact -Binary $binary

    # The message above says which key was asked for; this proves which key is
    # in the binary. A cargo run that ignored the variable, or an exe left over
    # from a keyless build, would otherwise ship a Pro gate that cannot verify.
    $bakedKey = if ($licenceKey) { $licenceKey } else { $licenceDefaultKey }
    $bakedPrefix = $bakedKey.Substring(0, 8)
    # Latin-1 maps every byte to one char, so a plain substring test is an
    # exact byte search without decoding the image as text.
    $image = [System.Text.Encoding]::GetEncoding(28591).GetString([System.IO.File]::ReadAllBytes($binary))
    if (-not $image.Contains($bakedKey)) {
        throw "$binary does not contain the licence public key ($bakedPrefix...); it was not baked into the binary. Rebuild with -Clean."
    }
    Write-Step "Verified the licence public key ($bakedPrefix...) is in the binary"

    # The C++ runtime DLLs are staged below; sherpa-onnx/ONNX Runtime are
    # loaded through libloading, so no load-time dependency is missing.

    $outRoot = if ([System.IO.Path]::IsPathRooted($OutDir)) {
        $OutDir
    } else {
        Join-Path $root $OutDir
    }
    New-Item -ItemType Directory -Path $outRoot -Force | Out-Null

    # The publish names are the contract with download.astro and the store's
    # releases.ts: no version and no suffix, character for character. The
    # version stays inside the archive, in the staged folder's name; the app
    # reports it from its own manifest.
    #
    # Only the sideload path may emit the publish name. A Microsoft Store
    # identity build gets "-store" in the file name so it can never overwrite
    # or be uploaded as the download-page package.
    # -Sign/-Wack/-CertificatePath also pack a package, so they count when
    # deciding whether this is the Store identity or the download-page one.
    $packingMsix = $Msix -or $Sign -or $Wack -or [bool]$CertificatePath
    $artifactName = if ($packingMsix -and -not $Sideload) {
        "myware-scribe-$releaseVersion-windows-x64-store"
    } else {
        "scribe-windows-x64"
    }
    # A Pro build must not be mistakable for the published package: same code,
    # but the tier is compiled in, so the artefact says so. It is deliberately
    # not one of the publish names.
    if ($Unlocked) { $artifactName = "scribe-windows-x64-pro" }
    $stageName = "myware-scribe-$releaseVersion-windows-x64"
    $stage = Join-Path $outRoot $stageName
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    New-Item -ItemType Directory -Path $stage -Force | Out-Null

    Copy-Item $binary (Join-Path $stage "myware-scribe.exe")
    $summarizer = Join-Path (Split-Path $binary) "myware-summarize.exe"
    if (-not (Test-Path $summarizer)) {
        throw "Briefing helper not found: $summarizer"
    }
    Copy-Item $summarizer (Join-Path $stage "myware-summarize.exe")
    $sherpaLib = Ensure-SherpaDlls
    foreach ($dll in @("sherpa-onnx-c-api.dll", "onnxruntime.dll")) {
        $source = Join-Path $sherpaLib $dll
        if (-not (Test-Path $source)) {
            throw "$dll was not found in $sherpaLib"
        }
        Copy-Item $source (Join-Path $stage $dll)
    }
    $vcRuntime = Resolve-VcRuntime
    foreach ($dll in @("vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")) {
        if (-not $vcRuntime) {
            Write-Warn "Skipping $dll; the Visual C++ runtime was not found."
            continue
        }
        $source = Join-Path $vcRuntime $dll
        if (-not (Test-Path $source)) {
            Write-Warn "$dll was not found in $vcRuntime; skipping it."
            continue
        }
        Copy-Item $source (Join-Path $stage $dll)
    }
    if ($useGpu) {
        $openMpRuntime = Resolve-VcOpenMp -VcRuntime $vcRuntime
        if ($openMpRuntime) {
            $source = Join-Path $openMpRuntime "vcomp140.dll"
            if (Test-Path -LiteralPath $source) {
                Copy-Item $source (Join-Path $stage "vcomp140.dll")
            } else {
                Write-Warn "vcomp140.dll was not found in $openMpRuntime; the GPU build may need the OpenMP runtime."
            }
        } else {
            Write-Warn "vcomp140.dll was not found; the GPU build may need the Visual C++ OpenMP runtime."
        }
    }

    foreach ($file in @("deploy.bat", "undeploy.bat", "README.md", "PRIVACY.md", "LICENSE", "LICENSES.md")) {
        $source = Join-Path $root $file
        if (Test-Path $source) {
            Copy-Item $source (Join-Path $stage $file)
        }
    }
    $sample = Join-Path $root "audio\sample-short.mp3"
    if (Test-Path $sample) {
        Copy-Item $sample (Join-Path $stage "sample-short.mp3")
    }

    # The model set is ~1.95 GB and deliberately external: the app fetches it
    # on first run from models.lock.json. Bundling is opt-in, for an offline
    # install only, so no published artefact grows by a gigabyte by accident.
    if ($BundleModels) {
        Write-Step "Staging bundled models (models.lock.json)"
        try {
            & (Join-Path $PSScriptRoot "fetch-models.ps1") -Dest (Join-Path $stage "models")
        } catch {
            # A build machine may be offline even when the release machine is
            # not. Keep the artifact usable: the app downloads missing models
            # on first launch, so a staging failure must not discard a good
            # compile.
            Write-Warn "Models could not be staged: $($_.Exception.Message)"
            Write-Warn "The app will download missing models on first launch."
        }
    }

    } else {
        # -StageOnly: the stage came from windows-build's artefacts. Recover the
        # release version from gui/Cargo.toml (the package cargo metadata reads
        # for a normal build) or from -Version, point at the existing stage, and
        # let the tail below sign, zip and optionally pack it.
        $outRoot = if ([System.IO.Path]::IsPathRooted($OutDir)) {
            $OutDir
        } else {
            Join-Path $root $OutDir
        }
        $releaseVersion = if ($Version) {
            $Version
        } else {
            $manifest = Get-Content -Path (Join-Path $root "gui\Cargo.toml") -Raw
            if ($manifest -notmatch '(?m)^version = "([^"]+)"') {
                throw "cannot read the version from gui\Cargo.toml"
            }
            $Matches[1]
        }
        $packingMsix = $Msix -or $Sign -or $Wack -or [bool]$CertificatePath
        $artifactName = if ($packingMsix -and -not $Sideload) {
            "myware-scribe-$releaseVersion-windows-x64-store"
        } else {
            "scribe-windows-x64"
        }
        if ($Unlocked) { $artifactName = "scribe-windows-x64-pro" }
        $stage = Join-Path $outRoot "myware-scribe-$releaseVersion-windows-x64"
        if (-not (Test-Path -LiteralPath $stage)) {
            throw "No stage at $stage. Run without -StageOnly to build one, or restore the windows-build artefacts."
        }
        $binary = $null
        Write-Step "Signing and packaging the existing stage at $stage"
    }

    if (-not $StageOnly -and -not $KeepQueue -and $env:APPDATA) {
        foreach ($queueFile in @(
            (Join-Path $env:APPDATA "myware-scribe\queue.json"),
            (Join-Path $env:APPDATA "transiel\queue.json")
        )) {
            if (Test-Path -LiteralPath $queueFile) {
                Remove-Item -LiteralPath $queueFile -Force
                Write-Step "Cleared persisted queue $queueFile"
            }
        }
    }

    # Azure Trusted Signing signs the executables while they are loose in the
    # staging folder. signtool rewrites the file, so signing after the zip would
    # describe bytes that are no longer inside it. With the six variables unset
    # this branch never runs and the build is the unsigned local one as before;
    # the notice says so once, without making an unconfigured signer look wrong.
    if ($NoSign) {
        Write-Step "Signing skipped (-NoSign); the staged executables are unsigned"
    } elseif ($azureSigning) {
        Invoke-AzureSigning -Files @(
            (Join-Path $stage "myware-scribe.exe"),
            (Join-Path $stage "myware-summarize.exe")
        ) -Description "MyWare Scribe $releaseVersion"
    } else {
        Write-AzureSigningFallbackNotice
    }

    $zip = Join-Path $outRoot "$artifactName.zip"
    if (-not $NoZip) {
        Write-Step "Writing $zip"
        if (Test-Path $zip) { Remove-Item $zip -Force }
        Compress-Archive -Path $stage -DestinationPath $zip -CompressionLevel Optimal
        $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $(Split-Path $zip -Leaf)" | Set-Content "$zip.sha256" -Encoding ASCII
    }

    $msixPath = $null
    if ($Msix -or $Sign -or $Wack -or $CertificatePath) {
        $identityFile = if ($IdentityPath) {
            if ([System.IO.Path]::IsPathRooted($IdentityPath)) {
                $IdentityPath
            } else {
                Join-Path $root $IdentityPath
            }
        } elseif ($Sideload) {
            Join-Path $root "packaging\identity.sideload.json"
        } else {
            Join-Path $root "packaging\identity.json"
        }

        if (-not $Sideload) {
            Write-Warn "Building with the Microsoft Store identity (packaging\identity.json). This is not the download-page package; use -Sideload for scribe-windows-x64.msix."
        }

        # Packing runs in its own process. Windows PowerShell 5.1 fails to bind
        # the in-script helper here with a spurious SwitchParameter error, while
        # the identical call works from a fresh runspace.
        $packer = Join-Path $PSScriptRoot "make-msix.ps1"
        $msixPath = Join-Path $outRoot "$artifactName.msix"
        if (Test-Path $msixPath) { Remove-Item $msixPath -Force }
        $packArgs = @(
            "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", $packer,
            "-Stage", $stage,
            "-OutDir", $outRoot,
            "-Name", $artifactName,
            "-Version", $releaseVersion,
            "-IdentityPath", $identityFile
        )
        if ($KeepLayout) { $packArgs += "-KeepLayout" }
        if (-not $BundleModels) { $packArgs += "-NoModels" }
        Invoke-Native powershell $packArgs
        if (-not (Test-Path $msixPath)) {
            throw "Packing returned without producing $msixPath"
        }

        if ($azureSigning) {
            # Azure signs the finished package, not the layout: the dlib signs
            # the file signtool is handed, and the package is a new artefact.
            # No publisher check here; the certificate profile's validated
            # identity is the operator's contract, not this script's.
            Invoke-AzureSigning -Files @($msixPath) -Description "MyWare Scribe $releaseVersion"
        } elseif ($Sign -or $CertificatePath) {
            if (-not $CertificatePath) {
                throw "-Sign needs -CertificatePath pointing at a .pfx"
            }
            $certificate = if ([System.IO.Path]::IsPathRooted($CertificatePath)) {
                $CertificatePath
            } else {
                Join-Path $root $CertificatePath
            }
            Invoke-MsixSigning -Msix $msixPath -Certificate $certificate -Password $CertificatePassword

            if ($Sideload) {
                # A package whose Publisher does not match the signing
                # certificate's subject installs nowhere, with an error that
                # names neither. Catch it here, on the release machine.
                $identityPublisher = (Get-Content -Path $identityFile -Raw | ConvertFrom-Json).publisher
                $signer = (Get-AuthenticodeSignature -FilePath $msixPath).SignerCertificate
                if (-not $signer) {
                    throw "The package is not signed; signtool returned no signer certificate."
                }
                if ($signer.Subject -ne $identityPublisher) {
                    throw "The signing certificate subject '$($signer.Subject)' does not match the manifest Publisher '$identityPublisher'. Windows would refuse the package with 0x800B0109; recreate the certificate from packaging\identity.sideload.json."
                }
            }
        }

        if ($Wack) {
            if (-not $CertificatePath -and -not $azureSigning) {
                throw "-Wack needs a signed package; pass -Sign -CertificatePath, or configure Azure Trusted Signing"
            }
            Invoke-Wack -Msix $msixPath -ReportPath (Join-Path $outRoot "$artifactName-wack.xml")
        }

        # make-msix.ps1 writes the sidecar before the package is signed, which
        # describes the wrong bytes once signtool has touched it. The sidecar
        # published beside the download must describe the file that is served.
        $hash = (Get-FileHash $msixPath -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $(Split-Path $msixPath -Leaf)" | Set-Content "$msixPath.sha256" -Encoding ASCII
    }

    Write-Host ""
    Write-Host "Build complete" -ForegroundColor Green
    if ($binary) { Write-Host "  Binary: $binary" }
    Write-Host "  Stage:  $stage"
    if (-not $NoZip) { Write-Host "  Zip:    $zip" }
    if ($msixPath) { Write-Host "  MSIX:   $msixPath" }
    if (-not $NoZip) { Write-Host "  SHA256: $zip.sha256" }
    if ($msixPath) { Write-Host "  SHA256: $msixPath.sha256" }
}
finally {
    Pop-Location
    try { Stop-Transcript | Out-Null } catch { }
}
