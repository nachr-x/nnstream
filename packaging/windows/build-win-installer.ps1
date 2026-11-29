param(
    [string]$AppVersion = "0.2.2",
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path,
    [string]$HostExePath = "",
    [string]$DriversRoot = "",
    [string]$OutputDir = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($HostExePath)) {
    $HostExePath = Join-Path $RepoRoot "host-win\build\nnstream-host.exe"
}
if ([string]::IsNullOrWhiteSpace($DriversRoot)) {
    $DriversRoot = Join-Path $RepoRoot "third_party\drivers"
}
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $RepoRoot "dist"
}

$isccCandidates = @(
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
    "${env:LOCALAPPDATA}\Programs\Inno Setup 6\ISCC.exe"
)
$iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) {
    $cmd = Get-Command iscc.exe -ErrorAction SilentlyContinue
    if ($cmd) { $iscc = $cmd.Source }
}
if (-not $iscc) {
    throw "Inno Setup 6 (ISCC.exe) not found. Install via: winget install --id JRSoftware.InnoSetup -e"
}

$requiredFiles = @(
    $HostExePath,
    (Join-Path $DriversRoot "ZakoVDD\ZakoVDD.inf"),
    (Join-Path $DriversRoot "ZakoVDD\ZakoVDD.dll"),
    (Join-Path $DriversRoot "ZakoVDD\ZakoVDD.cat"),
    (Join-Path $DriversRoot "ZakoVDD-win10\ZakoVDD.inf"),
    (Join-Path $DriversRoot "ZakoVDD-win10\ZakoVDD.dll"),
    (Join-Path $DriversRoot "ZakoVDD-win10\ZakoVDD.cat"),
    (Join-Path $DriversRoot "ViGEmBus\ViGEmBus_1.22.0_x64_x86_arm64.exe")
)
foreach ($f in $requiredFiles) {
    if (-not (Test-Path $f)) {
        throw "Required packaging input missing: $f"
    }
}

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$issPath = Join-Path $PSScriptRoot "nnstream-host.iss"

Write-Host "Building nnStream Windows installer via $iscc ..."
& $iscc `
    "/DAppVersion=$AppVersion" `
    "/DHostExePath=$HostExePath" `
    "/DDriversRoot=$DriversRoot" `
    "/DOutputDir=$OutputDir" `
    "$issPath"

if ($LASTEXITCODE -ne 0) {
    throw "ISCC failed with exit code $LASTEXITCODE"
}

$outExe = Join-Path $OutputDir "nnStream-Host-Setup-$AppVersion-x64.exe"
$info = Get-Item $outExe
Write-Host ("SUCCESS: Built {0} ({1:N2} MB)" -f $info.FullName, ($info.Length / 1MB))
