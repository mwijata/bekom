# Script sends sample attacks and shows what the firewall logged
param(
    [string]$BaseUrl = "https://localhost:8443",
    [string]$Distro = "Ubuntu",
    [string]$StackName = "bekom"
)

$ErrorActionPreference = "Stop"
$results = New-Object System.Collections.Generic.List[object]

# Self-signed certificate: skip validation for these test requests only.
# TLS 1.3 from Windows PowerShell 5.1 needs Windows 11 / Server 2022.
$tlsArgs = @{}
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $tlsArgs.SkipCertificateCheck = $true
} else {
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls13
}

function Send-Request {
    param([string]$Method, [string]$Path, [hashtable]$Body)
    $req = @{ Uri = "$BaseUrl$Path"; Method = $Method; UseBasicParsing = $true; TimeoutSec = 10 }
    if ($Body) { $req.Body = ($Body | ConvertTo-Json -Compress); $req.ContentType = "application/json" }
    try { return [int](Invoke-WebRequest @req @tlsArgs).StatusCode }
    catch {
        if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
        throw
    }
}

function Test-Case([string]$Name, [int[]]$Expect, [int]$Got) {
    $results.Add([pscustomobject]@{
        Test     = $Name
        Expected = ($Expect -join "/")
        Got      = $Got
        Result   = $(if ($Expect -contains $Got) { "PASS" } else { "FAIL" })
    })
}

Write-Host "1) SQL injection in POST: should pass through (401 from app) and be logged" -ForegroundColor Cyan
Test-Case "SQLi ' ORDER BY 1-- in login"  @(401) (Send-Request POST "/api/auth/login" @{ username = "admin' ORDER BY 1--"; password = "x" })
Test-Case "SQLi UNION SELECT in login"     @(401) (Send-Request POST "/api/auth/login" @{ username = "x' UNION SELECT 1,2--"; password = "x" })

Write-Host "2) XSS in GET: should be blocked with 403" -ForegroundColor Cyan
$xss1 = [uri]::EscapeDataString("<script>alert(1)</script>")
$xss2 = [uri]::EscapeDataString([uri]::EscapeDataString("<img src=x onerror=alert(document.cookie)>"))
$xss3 = [uri]::EscapeDataString("javascript:alert(1)")
Test-Case "XSS <script> in query"           @(403) (Send-Request GET "/api/users?q=$xss1")
Test-Case "XSS double-encoded <img onerror>" @(403) (Send-Request GET "/api/users?q=$xss2")
Test-Case "XSS javascript: URI"             @(403) (Send-Request GET "/api/users?q=$xss3")
Test-Case "Benign GET (reaches app, 401)"   @(401) (Send-Request GET "/api/users?q=alice")

Write-Host "3) Brute force: should pass through (401/429) and be logged" -ForegroundColor Cyan
$codes = 1..7 | ForEach-Object { Send-Request POST "/api/auth/login" @{ username = "bf-victim"; password = "wrong-$_" } }
Test-Case "7 failed logins on one account" @(401, 429) ($codes | Select-Object -Last 1)
$codes = 1..6 | ForEach-Object { Send-Request POST "/api/auth/login" @{ username = "spray-user-$_"; password = "Winter2026!" } }
Test-Case "Password spraying (6 accounts)" @(401) ($codes | Select-Object -Last 1)

$results | Format-Table -AutoSize

Write-Host "Firewall events (last 25):" -ForegroundColor Cyan
& wsl.exe -d $Distro -u root -e docker service logs --raw --tail 25 "${StackName}_firewall"