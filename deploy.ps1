<#	Windows wrapper around deploy.sh (single-host test mode inside WSL Ubuntu).

.DESCRIPTION
    - verifies the WSL distro and Docker inside it (optionally installs Docker Engine)
    - starts dockerd if needed and keeps WSL alive (native engine)
    - runs ./deploy.sh as root inside WSL, which does the rest: single-node swarm, node labels,
      image build, secrets, TLS certificates, deploy, health check
    The two-VM deployment runs deploy.sh directly on vm-app, see DEPLOY-2VM.md.

.EXAMPLE
    .\deploy.ps1
.EXAMPLE
    .\deploy.ps1 -Distro Ubuntu-24.04 -Port 9090 -HttpsPort 9443 -InstallDocker
.EXAMPLE
    .\deploy.ps1 -Remove -Purge                                       # remove stack, data, secrets and configs
#>
[CmdletBinding()]
param(
    [string]$Distro = "Ubuntu",
    [string]$StackName = "bekom",
    [ValidateRange(1, 65535)][int]$Port = 8080,
    [ValidateRange(1, 65535)][int]$HttpsPort = 8443,
    [string]$AdminPassword = "",
    [switch]$InstallDocker,
    [switch]$SkipBuild,
    [switch]$NoKeepAlive,
    [switch]$Remove,
    [switch]$Purge
)

$ErrorActionPreference = "Stop"
$ProjectRoot = $PSScriptRoot

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }

# Runs a command inside WSL without a shell (-e), as root so the docker socket is always accessible.
function Invoke-Wsl {
    param(
        [Parameter(Mandatory)][string[]]$Command,
        [switch]$Capture,
        [switch]$AllowFail,
        [switch]$AsUser
    )
    $wslArgs = @("-d", $Distro)
    if (-not $AsUser) { $wslArgs += @("-u", "root") }
    $wslArgs += "-e"
    $wslArgs += $Command

    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"   # native stderr must not become terminating errors
    try {
        if ($Capture) {
            $out = & wsl.exe @wslArgs 2>$null
        } else {
            & wsl.exe @wslArgs 2>&1 | ForEach-Object { Write-Host "   $_" }
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0 -and -not $AllowFail) {
        throw "Command failed in WSL (exit $code): $($Command -join ' ')"
    }
    if ($Capture) { return (($out | Out-String).Trim()) }
}

function ConvertTo-WslPath([string]$WindowsPath) {
    $p = Invoke-Wsl @("wslpath", "-a", $WindowsPath) -Capture -AsUser
    if (-not $p) { throw "Could not convert '$WindowsPath' to a WSL path" }
    return $p
}

function Test-Docker {
    $null = Invoke-Wsl @("docker", "info", "--format", "{{.ServerVersion}}") -Capture -AllowFail
    return ($LASTEXITCODE -eq 0)
}

# ---------------------------------------------------------------- WSL distro
if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    throw "wsl.exe not found. Install WSL first (wsl --install)."
}
# 'wsl -l' emits UTF-16; strip NULs so names compare correctly
$distros = @((& wsl.exe -l -q) | ForEach-Object { ($_ -replace "`0", "").Trim() } | Where-Object { $_ })
if ($distros -notcontains $Distro) {
    throw "WSL distro '$Distro' not found. Installed: $($distros -join ', '). Use -Distro <name>."
}
Write-Step "Using WSL distro '$Distro'"

# ---------------------------------------------------------------- Docker
$dockerPath = Invoke-Wsl @("sh", "-c", "command -v docker") -Capture -AllowFail
if (-not $dockerPath) {
    if (-not $InstallDocker) {
        throw "Docker not found in '$Distro'. Re-run with -InstallDocker, or enable Docker Desktop WSL integration for this distro."
    }
    Write-Step "Installing Docker Engine (Ubuntu package docker.io)"
    Invoke-Wsl @("sh", "-c", "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io openssl")
}

if (-not (Test-Docker)) {
    Write-Step "Starting Docker daemon"
    Invoke-Wsl @("service", "docker", "start") -AllowFail
    $ok = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 2
        if (Test-Docker) { $ok = $true; break }
    }
    if (-not $ok) { throw "Docker daemon did not start. Start Docker Desktop, or run 'sudo service docker start' in WSL." }
}

# ---------------------------------------------------------------- keep WSL alive (native engine only)
$engineOs = Invoke-Wsl @("docker", "info", "--format", "{{.OperatingSystem}}") -Capture
if (-not $Remove -and -not $NoKeepAlive -and $engineOs -notmatch "Docker Desktop") {
    $alive = Get-CimInstance Win32_Process -Filter "Name = 'wsl.exe'" |
        Where-Object { $_.CommandLine -match "sleep infinity" -and $_.CommandLine -match [regex]::Escape($Distro) }
    if (-not $alive) {
        Write-Step "Starting hidden WSL keep-alive (stops WSL from shutting down dockerd when idle)"
        Start-Process -FilePath "wsl.exe" -ArgumentList @("-d", $Distro, "-e", "sleep", "infinity") -WindowStyle Hidden
    }
}

# ---------------------------------------------------------------- deploy.sh
$wslRoot = ConvertTo-WslPath $ProjectRoot
$deployArgs = @("bash", "$wslRoot/deploy.sh", "--stack", $StackName, "--port", "$Port", "--https-port", "$HttpsPort")
if ($SkipBuild) { $deployArgs += "--skip-build" }
if ($Remove) {
    $deployArgs += "--remove"
    if ($Purge) { $deployArgs += "--purge" }
}

# The admin password travels via WSLENV (environment), never on a command line.
$prevWslEnv = $env:WSLENV
try {
    if ($AdminPassword) {
        $env:BEKOM_ADMIN_PASSWORD = $AdminPassword
        $env:WSLENV = (@($prevWslEnv, "BEKOM_ADMIN_PASSWORD/u") | Where-Object { $_ }) -join ":"
    }
    Write-Step "Running deploy.sh in WSL"
    & wsl.exe -d $Distro -u root -e @deployArgs     # interactive: may ask for the admin password
    if ($LASTEXITCODE -ne 0) { throw "deploy.sh failed (exit $LASTEXITCODE)" }
} finally {
    Remove-Item Env:BEKOM_ADMIN_PASSWORD -ErrorAction SilentlyContinue
    $env:WSLENV = $prevWslEnv
}

if (-not $Remove) {
    Write-Host ""
    Write-Host "Open https://127.0.0.1:$HttpsPort  (self-signed certificate; http://127.0.0.1:$Port redirects there)" -ForegroundColor Green
    Write-Host "Tests:  wsl -d $Distro -u root -e bash $wslRoot/test-firewall.sh"
}
