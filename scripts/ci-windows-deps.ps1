#Requires -Version 5.1
<#
.SYNOPSIS
  Add what myware-scribe's Windows build needs on top of the shared bootstrap,
  and log what it found.

.DESCRIPTION
  Run after myware-ci's ci-windows-bootstrap.ps1 (fetched by .myware-ci-fetch),
  which installs Rust and the VS Build Tools C++ workload but not LLVM. This app
  needs libclang: llama-cpp-sys-2 always runs bindgen and has no bundled
  fallback, while whisper-rs-sys can fall back to pregenerated bindings. This
  script prints an inventory and installs LLVM when libclang is absent, so the
  shared bootstrap can stay generic. The Rust and MSVC checks below are the
  originals kept idempotent: they find what the shared bootstrap already
  installed and install nothing twice.

  What scripts/build-windows.ps1 needs, and where it comes from here:
    - Rust stable MSVC (cargo, rustc, and link.exe from the VS toolchain):
      rustup-init, stable, minimal profile.
    - Visual Studio 2022 Build Tools, "Desktop development with C++": cl.exe,
      link.exe, the Windows SDK, and -- from the workload's recommended
      components -- the CMake and Ninja that whisper-rs-sys configures
      whisper.cpp/ggml with.
    - LLVM/libclang: llama-cpp-sys-2 always runs bindgen and has no bundled
      fallback, so this is required, not optional. whisper-rs-sys also uses
      bindgen unless WHISPER_DONT_GENERATE_BINDINGS is set, which the build only
      does when Resolve-LibClang comes back empty. The standalone LLVM install
      lands libclang.dll in C:\Program Files\LLVM\bin, the first path
      build-windows.ps1's Resolve-LibClang checks.
    - makeappx/makepri/signtool only when the build packs an MSIX (-Msix or
      -Sideload) or runs -Wack; the SDK component above carries them. The CI
      job builds the zip, not the MSIX.
    - The Artifact Signing Client Tools only when all six AZURE_* variables are
      set. They are operator-provisioned (winget may be absent here), not
      installed by this script.

  None of this persists and none of it needs to: the VM is thrown away after the
  job, which is also why every run pays the install cost again.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Say([string]$what) { Write-Host "[bootstrap] $what" }

function ToolState([string]$name) {
    if (Get-Command $name -ErrorAction SilentlyContinue) { "found" } else { "missing" }
}

function Find-VisualStudio {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { return $null }
    $path = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath |
        Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $path
}

function Find-LibClang {
    $programFiles = ${env:ProgramFiles}
    if (-not $programFiles) { $programFiles = "C:\Program Files" }
    $programW6432 = ${env:ProgramW6432}
    # LIBCLANG_PATH first, mirroring Resolve-LibClang in windows-env.ps1. CI sets
    # it to <repo>\llvm\bin so the install lands inside the project and GitLab can
    # cache it. Checked before the system locations or a leftover system LLVM
    # would shadow the cached copy and quietly cost those minutes back.
    if ($env:LIBCLANG_PATH -and (Test-Path (Join-Path $env:LIBCLANG_PATH "libclang.dll"))) {
        return $env:LIBCLANG_PATH
    }
    $candidates = @(
        (Join-Path $programFiles "LLVM\bin"),
        "C:\Program Files\LLVM\bin"
    )
    if ($programW6432) { $candidates += (Join-Path $programW6432 "LLVM\bin") }
    return $candidates |
        Where-Object { $_ -and (Test-Path (Join-Path $_ "libclang.dll")) } |
        Select-Object -First 1
}

# VsDevCmd puts the Visual Studio CMake on PATH, but only once
# build-windows.ps1 enters the developer environment. This finds it from a bare
# shell so a fresh image can be told apart from one that has no CMake at all.
function Find-VsCMake {
    $vs = Find-VisualStudio
    if (-not $vs) { return $null }
    $candidate = Join-Path $vs "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
    if (Test-Path (Join-Path $candidate "cmake.exe")) { return $candidate }
    return $null
}

$libClang = Find-LibClang
$libClangState = if ($libClang) { $libClang } else { "missing" }
Say "inventory: cargo=$(ToolState cargo) rustc=$(ToolState rustc) cl=$(ToolState cl.exe) link=$(ToolState link.exe) cmake=$(ToolState cmake) ninja=$(ToolState ninja) signtool=$(ToolState signtool) makeappx=$(ToolState makeappx) makepri=$(ToolState makepri) winget=$(ToolState winget) libclang=$libClangState"

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    Say "installing Rust (rustup, stable, minimal profile)"
    $init = Join-Path $env:TEMP 'rustup-init.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://win.rustup.rs/x86_64' -OutFile $init
    & $init -y --profile minimal --default-toolchain stable | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "rustup-init failed with exit code $LASTEXITCODE" }
}
$env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
Say "cargo: $(cargo --version)"

if (-not (Find-VisualStudio)) {
    Say "MSVC not found; installing the VS Build Tools C++ workload (multi-GB, slow on 2 vCPU)"
    $boot = Join-Path $env:TEMP 'vs_buildtools.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/vs/17/release/vs_buildtools.exe' -OutFile $boot
    # 3010 is "success, reboot required" -- the compiler works without the reboot.
    # --includeRecommended is what installs the CMake and Ninja components that
    # whisper.cpp/ggml are configured with, beside the compiler and SDK.
    & $boot --quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended | Out-Host
    if ($LASTEXITCODE -notin 0, 3010) { throw "VS Build Tools installer exited with $LASTEXITCODE" }
}

$vs = Find-VisualStudio
if (-not $vs) {
    throw "MSVC is still missing after the Build Tools install; this VM cannot build the Windows target."
}
Say "MSVC: $vs"

# cmake is required for every build (whisper-rs-sys configures whisper.cpp/ggml
# with it). "Missing" from a bare shell is expected when it only exists under
# the VS tree, so locate that path and let build-windows.ps1's VsDevCmd add it.
$cmake = Get-Command cmake.exe -ErrorAction SilentlyContinue
if ($cmake) {
    Say "cmake: $($cmake.Source)"
} else {
    $vsCmake = Find-VsCMake
    if (-not $vsCmake) {
        throw "cmake was not found on PATH or under the Visual Studio install; whisper-rs-sys cannot configure whisper.cpp. Install Kitware.CMake (winget install Kitware.CMake) or add the VS 'C++ CMake tools' component."
    }
    Say "cmake: $vsCmake (VsDevCmd adds it to PATH in build-windows.ps1)"
}

if (-not $libClang) {
    # llama-cpp-sys-2 generates its bindings with bindgen unconditionally, so
    # unlike whisper this cannot fall back to pregenerated bindings. Install to
    # the default location, which Resolve-LibClang already searches.
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Say "libclang not found; installing LLVM with winget"
        & winget install -e --id LLVM.LLVM --accept-source-agreements --accept-package-agreements --silent | Out-Host
    } else {
        # winget is absent on some hosted images. The standalone installer is
        # the same distribution and is the only reliable path without it.
        $llvmRoot = if ($env:LIBCLANG_PATH) { Split-Path $env:LIBCLANG_PATH -Parent } else { $null }
        if ($llvmRoot) {
            Say "libclang not found and winget is absent; installing LLVM into $llvmRoot so the CI cache can keep it (~300 MB)"
        } else {
            Say "libclang not found and winget is absent; installing LLVM from the Windows release installer (~300 MB)"
        }
        $exe = Join-Path $env:TEMP 'LLVM-win64.exe'
        Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/llvm/llvm-project/releases/download/llvmorg-18.1.8/LLVM-18.1.8-win64.exe' -OutFile $exe
        # /D= is NSIS's install directory. It must be the last argument and must
        # not be quoted, which is why it is concatenated rather than passed as its
        # own token. If a future installer ignores /D= the build still works: it
        # lands in Program Files and Find-LibClang finds it there -- the cost is
        # only that the install is not cached, and the line below says which.
        if ($llvmRoot) { & $exe /S /D=$llvmRoot | Out-Host } else { & $exe /S | Out-Host }
    }
    # The installers can return a non-zero code for a directory that is already
    # up to date, so prove the file is there rather than trusting the exit code.
    $libClang = Find-LibClang
    if (-not $libClang) {
        throw "libclang.dll is still missing after installing LLVM; llama-cpp-sys-2 cannot run bindgen without it."
    }
}
$cached = if ($env:LIBCLANG_PATH -and ($libClang -eq $env:LIBCLANG_PATH)) { "cached" } else { "system" }
Say "libclang: $libClang ($cached)"
