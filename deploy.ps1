<#	Intended to be ran inside inside WSL Ubuntu.

.DESCRIPTION
    - verifies the WSL distro and Docker inside it (optionally installs Docker Engine)
    - starts dockerd if needed and initializes a single-node swarm
    - labels the node for the client/app/db tiers (single-host test mode)
    - builds images, creates swarm secrets, deploys the stack, waits for health

.EXAMPLE
    .\deploy.ps1
.EXAMPLE
    .\deploy.ps1 -Distro Ubuntu-24.04 -Port 9090 -InstallDocker
.EXAMPLE
    .\deploy.ps1 -Registry registry.lab.local:5000 -NoNodeLabels     # multi-host swarm
.EXAMPLE
    .\deploy.ps1 -Remove -Purge                                       # remove stack, data and secrets
#>
[CmdletBinding()]
param(
    [string]$Distro = "Ubuntu",
    [string]$StackName = "bekom",
    [ValidateRange(1, 65535)][int]$Port = 8080,
    [ValidateRange(1, 65535)][int]$HttpsPort = 8443,
    [string]$Registry = "",
    [string]$Tag = (Get-Date -Format "yyyyMMdd-HHmmss"),
    [string]$AdminPassword = "",
    [switch]$InstallDocker,
    [switch]$SkipBuild,
    [switch]$NoNodeLabels,
    [switch]$NoKeepAlive,
    [switch]$Remove,
    [switch]$Purge
)

$ErrorActionPreference = "Stop"
$ProjectRoot = $PSScriptRoot

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }

# Runs a command inside WSL without a shell (-e), as root by default so the
# docker socket is always accessible regardless of group membership.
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

function New-RandomSecret([int]$Bytes = 24) {
    $buf = New-Object byte[] $Bytes
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($buf)
    return ([Convert]::ToBase64String($buf) -replace '[+/=]', '')
}

# Creates a swarm secret if missing. Returns $true if it was created now.
function New-SwarmSecretIfMissing([string]$Name, [string]$Value) {
    $existing = Invoke-Wsl @("docker", "secret", "ls", "--format", "{{.Name}}") -Capture
    if (($existing -split "`r?`n") -contains $Name) { return $false }

    $tmp = Join-Path $ProjectRoot (".secret-" + [guid]::NewGuid().ToString("N") + ".tmp")
    try {
        # no trailing newline, no BOM
        [System.IO.File]::WriteAllText($tmp, $Value, (New-Object System.Text.UTF8Encoding($false)))
        Invoke-Wsl @("docker", "secret", "create", $Name, (ConvertTo-WslPath $tmp))
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    return $true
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
    Write-Step "Installing Docker Engine via get.docker.com"
    Invoke-Wsl @("sh", "-c", "curl -fsSL https://get.docker.com | sh")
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

# ---------------------------------------------------------------- remove mode
if ($Remove) {
    Write-Step "Removing stack '$StackName'"
    Invoke-Wsl @("docker", "stack", "rm", $StackName) -AllowFail
    if ($Purge) {
        Write-Step "Waiting for containers to stop"
        for ($i = 0; $i -lt 30; $i++) {
            $left = Invoke-Wsl @("docker", "ps", "-q", "--filter", "label=com.docker.stack.namespace=$StackName") -Capture -AllowFail
            if (-not $left) { break }
            Start-Sleep -Seconds 2
        }
        Start-Sleep -Seconds 3
        Write-Step "Removing volume and secrets"
        Invoke-Wsl @("docker", "volume", "rm", "${StackName}_db_data") -AllowFail
        Invoke-Wsl @("docker", "secret", "rm", "bekom_db_password", "bekom_admin_password", "bekom_tls_cert", "bekom_tls_key") -AllowFail
    }
    Write-Host "Done." -ForegroundColor Green
    return
}

# ---------------------------------------------------------------- keep WSL alive (native engine only)
$engineOs = Invoke-Wsl @("docker", "info", "--format", "{{.OperatingSystem}}") -Capture
if (-not $NoKeepAlive -and $engineOs -notmatch "Docker Desktop") {
    $alive = Get-CimInstance Win32_Process -Filter "Name = 'wsl.exe'" |
        Where-Object { $_.CommandLine -match "sleep infinity" -and $_.CommandLine -match [regex]::Escape($Distro) }
    if (-not $alive) {
        Write-Step "Starting hidden WSL keep-alive (stops WSL from shutting down dockerd when idle)"
        Start-Process -FilePath "wsl.exe" -ArgumentList @("-d", $Distro, "-e", "sleep", "infinity") -WindowStyle Hidden
    }
}

# ---------------------------------------------------------------- swarm
$swarmState = Invoke-Wsl @("docker", "info", "--format", "{{.Swarm.LocalNodeState}}") -Capture
if ($swarmState -ne "active") {
    Write-Step "Initializing single-node Docker Swarm"
    Invoke-Wsl @("docker", "swarm", "init") -AllowFail
    if ($LASTEXITCODE -ne 0) {
        $ip = ((Invoke-Wsl @("hostname", "-I") -Capture) -split '\s+')[0]
        Write-Step "Retrying swarm init with --advertise-addr $ip"
        Invoke-Wsl @("docker", "swarm", "init", "--advertise-addr", $ip)
    }
}
if ((Invoke-Wsl @("docker", "info", "--format", "{{.Swarm.ControlAvailable}}") -Capture) -ne "true") {
    throw "This node is not a swarm manager. Run the script on a manager node."
}

if (-not $NoNodeLabels) {
    $nodeId = Invoke-Wsl @("docker", "info", "--format", "{{.Swarm.NodeID}}") -Capture
    Write-Step "Labeling node $nodeId for client, app and db tiers (single-host mode)"
    Invoke-Wsl @("docker", "node", "update",
        "--label-add", "bekom.client=true",
        "--label-add", "bekom.app=true",
        "--label-add", "bekom.db=true",
        $nodeId)
}

# ---------------------------------------------------------------- images
if ($SkipBuild -and -not $PSBoundParameters.ContainsKey("Tag")) { $Tag = "latest" }
$prefix = if ($Registry) { "$($Registry.TrimEnd('/'))/" } else { "" }
$backendImage = "${prefix}bekom-backend:$Tag"
$frontendImage = "${prefix}bekom-frontend:$Tag"
$firewallImage = "${prefix}bekom-firewall:$Tag"
$wslRoot = ConvertTo-WslPath $ProjectRoot

if (-not $SkipBuild) {
    foreach ($svc in @(
            @{ Dir = "backend";  Image = $backendImage },
            @{ Dir = "firewall"; Image = $firewallImage },
            @{ Dir = "frontend"; Image = $frontendImage })) {
        $latest = $svc.Image -replace ':[^:/]+$', ':latest'
        Write-Step "Building $($svc.Image)"
        Invoke-Wsl @("docker", "build", "-t", $svc.Image, "-t", $latest, "$wslRoot/$($svc.Dir)")
        if ($Registry) {
            Write-Step "Pushing $($svc.Image)"
            Invoke-Wsl @("docker", "push", $svc.Image)
            Invoke-Wsl @("docker", "push", $latest)
        }
    }
}

# ---------------------------------------------------------------- secrets
Write-Step "Ensuring swarm secrets"
$null = New-SwarmSecretIfMissing "bekom_db_password" (New-RandomSecret)
$adminPwGenerated = $false
if (-not $AdminPassword) { $AdminPassword = New-RandomSecret 12; $adminPwGenerated = $true }
$adminSecretCreated = New-SwarmSecretIfMissing "bekom_admin_password" $AdminPassword

# Self-signed TLS certificate for nginx (TLS 1.3), generated inside WSL with openssl.
# The script goes through a temp file to avoid Windows command-line quoting issues.
$secretNames = (Invoke-Wsl @("docker", "secret", "ls", "--format", "{{.Name}}") -Capture) -split "`r?`n"
if (-not (($secretNames -contains "bekom_tls_cert") -and ($secretNames -contains "bekom_tls_key"))) {
    Write-Step "Generating self-signed TLS certificate (ECDSA P-256, valid 365 days)"
    $tlsScript = @'
set -e
d=$(mktemp -d); chmod 700 "$d"; trap 'rm -rf "$d"' EXIT
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
  -subj "/CN=bekom.local/O=BEKOM" \
  -addext "subjectAltName=DNS:localhost,DNS:bekom.local,IP:127.0.0.1" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=serverAuth" \
  -keyout "$d/key.pem" -out "$d/cert.pem" 2>/dev/null
docker secret rm bekom_tls_cert bekom_tls_key >/dev/null 2>&1 || true
docker secret create bekom_tls_cert "$d/cert.pem" >/dev/null
docker secret create bekom_tls_key "$d/key.pem" >/dev/null
mkdir -p "$1/tls" && install -m 644 "$d/cert.pem" "$1/tls/bekom.crt"
'@
    $tlsTmp = Join-Path $ProjectRoot (".tls-" + [guid]::NewGuid().ToString("N") + ".sh")
    try {
        [System.IO.File]::WriteAllText($tlsTmp, ($tlsScript -replace "`r", ""), (New-Object System.Text.UTF8Encoding($false)))
        Invoke-Wsl @("sh", (ConvertTo-WslPath $tlsTmp), $wslRoot)
    } finally {
        Remove-Item $tlsTmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- deploy
Write-Step "Deploying stack '$StackName'"
$deployArgs = @(
    "env",
    "BEKOM_BACKEND_IMAGE=$backendImage",
    "BEKOM_FRONTEND_IMAGE=$frontendImage",
	"BEKOM_FIREWALL_IMAGE=$firewallImage",
    "BEKOM_PORT=$Port",
    "BEKOM_HTTPS_PORT=$HttpsPort",
    "docker", "stack", "deploy", "--prune", "-c", "$wslRoot/docker-stack.yml"
)
if ($Registry) { $deployArgs += "--with-registry-auth" } else { $deployArgs += @("--resolve-image", "never") }
$deployArgs += $StackName
Invoke-Wsl $deployArgs

Write-Step "Waiting for services to converge"
$deadline = (Get-Date).AddMinutes(5)
while ($true) {
    $raw = Invoke-Wsl @("docker", "stack", "services", $StackName, "--format", "{{.Name}} {{.Replicas}}") -Capture -AllowFail
    $lines = @($raw -split "`r?`n" | Where-Object { $_.Trim() })
    $notReady = @($lines | Where-Object { $r = (($_ -split '\s+')[1]) -split '/'; $r[0] -ne $r[1] })
    if ($lines.Count -ge 4 -and $notReady.Count -eq 0) { break }
    if ((Get-Date) -gt $deadline) {
        Write-Warning "Services not ready after 5 minutes:`n$raw"
        Write-Warning "Inspect: wsl -d $Distro -u root docker service ps --no-trunc ${StackName}_app"
        break
    }
    Write-Host ("   " + ($lines -join "  |  "))
    Start-Sleep -Seconds 5
}

$url = "https://localhost:$HttpsPort"
# Self-signed certificate: skip validation for this local health probe only.
# TLS 1.3 from Windows PowerShell 5.1 needs Windows 11 / Server 2022.
$tlsArgs = @{}
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $tlsArgs.SkipCertificateCheck = $true
} else {
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls13
}
$healthy = $false
for ($i = 0; $i -lt 12 -and -not $healthy; $i++) {
    try {
        $h = Invoke-RestMethod -Uri "$url/api/health" -TimeoutSec 5 @tlsArgs
        Write-Host "   health: status=$($h.status) db=$($h.db) app_host=$($h.app_host)"
        $healthy = ($h.db -eq "ok")
    } catch { }
    if (-not $healthy) { Start-Sleep -Seconds 5 }
}

# ---------------------------------------------------------------- summary
Write-Host ""
if ($healthy) { Write-Host "bekom is running at $url" -ForegroundColor Green }
else { Write-Warning "Health check did not pass yet. Logs: wsl -d $Distro -u root docker service logs ${StackName}_app" }
Write-Host "API docs:  $url/api/docs"
if ($adminSecretCreated) {
    if ($adminPwGenerated) { Write-Host "Admin login: admin / $AdminPassword  (save this, it is shown only once)" -ForegroundColor Yellow }
    else { Write-Host "Admin login: admin / <the -AdminPassword you supplied>" }
} else {
    Write-Host "Admin password unchanged (secret 'bekom_admin_password' already existed; use -Remove -Purge to reset)."
}
Write-Host "Useful: wsl -d $Distro -u root docker stack ps $StackName"