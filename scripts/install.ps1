param(
    [switch]$CoreOnly
)

$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$InstallDir = if ($env:PLEROMA_INSTALL_DIR) { $env:PLEROMA_INSTALL_DIR } else { Join-Path $env:USERPROFILE ".local\bin" }

function Require-Tool($Name, $Hint) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        Write-Error "'$Name' is not on PATH. $Hint"
        exit 1
    }
}

Require-Tool "zig" "Install Zig 0.17.1 from https://ziglang.org/download/"
$zigVer = & zig version

if (-not $CoreOnly) {
    if (Get-Command bun -ErrorAction SilentlyContinue) {
        $bunVer = & bun --version
        Write-Host "==> Toolchains: zig $zigVer, bun $bunVer"
        Write-Host "==> Building optional reference UI (pleroma-ui)..."
        Push-Location (Join-Path $Root "ui")
        try {
            & bun install --frozen-lockfile
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            & bun run build
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        } finally {
            Pop-Location
        }
    } else {
        Write-Host "==> Bun not found - building Pleroma core only (zig $zigVer)."
        Write-Host "    Install Bun 1.4+ for the bundled OpenTUI, or plug in any UI with: pleroma ui set <cmd>"
        $CoreOnly = $true
    }
} else {
    Write-Host "==> Core-only install: zig $zigVer (skipping optional OpenTUI)"
}

Write-Host "==> Building pleroma core (ReleaseSafe)..."
Push-Location (Join-Path $Root "pleroma")
try {
    & zig build -Doptimize=ReleaseSafe
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}

Write-Host "==> Installing to $InstallDir..."
$built = Join-Path $Root "pleroma\zig-out\bin\pleroma.exe"
& $built install --to $InstallDir
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$installed = Join-Path $InstallDir "pleroma.exe"

if (Get-Command agy -ErrorAction SilentlyContinue) {
    Write-Host "==> Detected agy - installing Pleroma agy plugin..."
    & $installed agy-plugin --install
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "agy-plugin install failed; retry with: $installed agy-plugin --install"
    }
}

Write-Host "==> Running pleroma doctor..."
& $installed doctor

Write-Host ""
Write-Host "Done! Start Pleroma with: pleroma up"
Write-Host "Add harnesses in one line:  pleroma harness add copilot"
Write-Host "Plug in a custom UI:        pleroma ui set `"<cmd> {ui_url}`" --web-dir <dir>"
