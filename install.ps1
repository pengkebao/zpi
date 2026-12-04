# zpi installer for Windows — https://zpi.yumakeji.cn
#
#   irm https://zpi.yumakeji.cn/install.ps1 | iex
#
# Downloads the prebuilt binary for this architecture, verifies SHA256,
# installs to %LOCALAPPDATA%\zpi\zpi.exe, adds that dir to the user PATH
# (current session + persisted; nothing else is modified).
#
# Options (pass via -CmdArgs style env or edit below):
#   $env:ZPI_VERSION = "0.1.0"     exact version (default: latest)
#   $env:ZPI_INSTALL_DIR = "..."   install dir (default %LOCALAPPDATA%\zpi)
#
# Works in Windows PowerShell 5.1 (conhost) and PowerShell 7+ (Windows
# Terminal). No admin rights needed: installs per-user, uses HttpClient.

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Version  = if ($env:ZPI_VERSION)     { $env:ZPI_VERSION }     else { "latest" }
$InstallDir = if ($env:ZPI_INSTALL_DIR) { $env:ZPI_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "zpi" }

function Fail($msg) { Write-Host ""; Write-Host "!! $msg" -ForegroundColor Red; exit 1 }
function Info($msg) { Write-Host "   $msg" }

# ---- platform ----------------------------------------------------------------
$arch = switch ($env:PROCESSOR_ARCHITEW6432 ?: $env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { "x64"; break }
    "ARM64" { "arm64"; break }
    "x86"   { Fail "32-bit Windows is not supported" }
    default { Fail "unsupported architecture: $_" }
}
$Asset = "zpi-windows-$arch.exe"
Write-Host "zpi -> Windows $arch"

# ---- download ----------------------------------------------------------------
# Primary zpi.yumakeji.cn (fast in CN); fallback GitHub Releases. Same bytes
# on both; SHA256SUMS is fetched from the same source as the binary.
$Yumakeji = "https://zpi.yumakeji.cn/dl/"
$Github   = "https://github.com/pengkebao/zpi/releases/download/v"
$client = New-Object Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(60)
$client.DefaultRequestHeaders.UserAgent.ParseAdd("zpi-install")

function Get-String($url) {
    try { $client.GetStringAsync($url).GetAwaiter().GetResult() }
    catch { return $null }
}
function Get-File($url, $dest) {
    try {
        $bytes = $client.GetByteArrayAsync($url).GetAwaiter().GetResult()
        [IO.File]::WriteAllBytes($dest, $bytes)
        return $true
    } catch { return $false }
}

function Get-LatestFromGithub {
    $json = Get-String "https://api.github.com/repos/pengkebao/zpi/releases/latest"
    if (-not $json) { return $null }
    try { return (($json | ConvertFrom-Json).tag_name -replace '^v', '') } catch { return $null }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("zpi-install-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmp | Out-Null
$bin = Join-Path $tmp "zpi.exe"
$ver = $null; $source = $null

foreach ($pair in @(@("yumakeji", $Yumakeji), @("github", $Github))) {
    $label = $pair[0]; $base = $pair[1]
    $v = $Version
    if ($v -eq "latest") {
        if ($label -eq "yumakeji") {
            $vt = Get-String "${base}latest/version.txt"
            if ($vt) { $v = ($vt -split '\s+')[0] }
        } else {
            $v = Get-LatestFromGithub
        }
    }
    if (-not $v -or $v -eq "latest") { continue }
    $sums = Get-String "${base}${v}/SHA256SUMS"
    if (-not $sums) { continue }
    Info "downloading $Asset ($v, from $label)"
    if (-not (Get-File "${base}${v}/$Asset" $bin)) { continue }
    $ver = $v; $source = $label
    $expected = ($sums -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape($Asset))$" } | Select-Object -First 1) -split '\s+' | Select-Object -First 1
    break
}
if (-not $source) { Fail "download failed from both zpi.yumakeji.cn and GitHub" }
if (-not $expected) { Fail "no checksum for $Asset in SHA256SUMS" }

# ---- verify ------------------------------------------------------------------
$actual = (Get-FileHash -Algorithm SHA256 $bin).Hash.ToLower()
if ($actual -ne $expected.ToLower()) {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Fail "checksum mismatch for $Asset`n     expected $expected`n     received $actual`n   corrupted download or tampered file - not installing."
}
Info "sha256 ok"

# ---- install -----------------------------------------------------------------
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
$dest = Join-Path $InstallDir "zpi.exe"
# Write beside the target and move over it: replacing a running exe fails,
# and this way a failed install never leaves a half-written zpi.exe.
Copy-Item $bin "$dest.new" -Force
Move-Item "$dest.new" $dest -Force
Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Info "installed -> $dest"

# ---- PATH --------------------------------------------------------------------
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (-not (($userPath -split ';') -contains $InstallDir)) {
    [Environment]::SetEnvironmentVariable("Path", "$userPath;$InstallDir", "User")
    Write-Host ""
    Write-Host "Added $InstallDir to your user PATH (new terminals will see it)."
}
$env:Path = "$InstallDir;$env:Path"

Write-Host ""
Write-Host "Run 'zpi' to start. First time: /login to add a provider (API key), then just talk."
& $dest --version
