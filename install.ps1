# =============================================================================
# Copiet Single-Command Windows Installer (PowerShell 5.1+ / 7+)
# Usage:
#   irm https://get.copiet.com/install.ps1 | iex
# =============================================================================
param(
    [string]$Mode = "",
    [string]$Domain = "",
    [string]$RoutingMode = "",
    [string]$WithWebsite = "",
    [string]$WebsiteUpstream = "",
    [string]$LicenseKey = "",
    [string]$PrimaryUrl = "https://copiet.innoveloper.com",
    [string]$RegistryUrl = "docker.jdbarad.duckdns.org",
    [string]$RegistryUser = "",
    [string]$RegistryPassword = "",
    [string]$VersionTag = "release",
    [string]$InstallDir = "$env:USERPROFILE\copiet",
    [string]$BaseUrl = "https://get.copiet.com",
    [switch]$AutoBackup,
    [switch]$SkipLicenseCheck,
    [switch]$Yes,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

function Write-Log($Msg)  { Write-Host "[copiet] " -ForegroundColor Blue -NoNewline; Write-Host $Msg }
function Write-Ok($Msg)   { Write-Host "[  ok  ] " -ForegroundColor Green -NoNewline; Write-Host $Msg }
function Write-Warn($Msg) { Write-Host "[ warn ] " -ForegroundColor Yellow -NoNewline; Write-Host $Msg }
function Write-Step($Num, $Msg) { Write-Host "`n==> [$Num] $Msg" -ForegroundColor Cyan }

function Show-Banner {
    Write-Host "`n╭──────────────────────────────────────────────────────────╮" -ForegroundColor Cyan
    Write-Host "│  " -ForegroundColor Cyan -NoNewline
    Write-Host "Copiet CLI" -ForegroundColor White -NoNewline
    Write-Host "  — Server Setup & Deployment                " -ForegroundColor Gray -NoNewline
    Write-Host "│" -ForegroundColor Cyan
    Write-Host "│  Target: $InstallDir" -ForegroundColor DarkGray
    Write-Host "╰──────────────────────────────────────────────────────────╯" -ForegroundColor Cyan
}

function Read-Menu($Title, [int]$DefaultIndex, [array]$Options) {
    if ($Yes) { return $Options[$DefaultIndex - 1].Value }
    $selected = $DefaultIndex - 1
    Write-Host "`n? " -ForegroundColor Cyan -NoNewline
    Write-Host "$Title " -ForegroundColor White -NoNewline
    Write-Host "(Use ↑/↓ arrows, Enter to confirm)" -ForegroundColor DarkGray

    function Draw-Options {
        for ($i = 0; $i -lt $Options.Count; $i++) {
            if ($i -eq $selected) {
                Write-Host "  ❯ $($Options[$i].Label)" -ForegroundColor Cyan
            } else {
                Write-Host "    $($Options[$i].Label)" -ForegroundColor DarkGray
            }
        }
    }

    Draw-Options
    while ($true) {
        $key = [Console]::ReadKey($true)
        if ($key.Key -eq [ConsoleKey]::UpArrow) {
            $selected = ($selected - 1 + $Options.Count) % $Options.Count
        } elseif ($key.Key -eq [ConsoleKey]::DownArrow) {
            $selected = ($selected + 1) % $Options.Count
        } elseif ($key.Key -eq [ConsoleKey]::Enter) {
            return $Options[$selected].Value
        } else {
            continue
        }
        [Console]::SetCursorPosition(0, [Console]::CursorTop - $Options.Count)
        Draw-Options
    }
}

function Read-Prompt($Text, $Default = "") {
    if ($Yes) { return $Default }
    $suffix = if ($Default) { " [$Default]" } else { "" }
    $val = Read-Host "$Text$suffix"
    if ([string]::IsNullOrWhiteSpace($val)) { return $Default }
    return $val.Trim()
}

function Test-PortInUse([int]$Port) {
    $conns = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    return ($null -ne $conns -and $conns.Count -gt 0)
}

function Resolve-FreePort([string]$Label, [int]$Desired) {
    if ($DryRun) { return $Desired }
    if (Test-PortInUse $Desired) {
        $candidate = $Desired + 1
        while (Test-PortInUse $candidate) { $candidate++ }
        Write-Warn "Port $Desired ($Label) is already in use."
        return [int](Read-Prompt "Use free port for $Label" "$candidate")
    }
    return $Desired
}

function New-RandomHex([int]$Bytes = 24) {
    $buf = New-Object byte[] $Bytes
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($buf)
    return ([System.BitConverter]::ToString($buf) -replace '-', '').ToLowerInvariant()
}

function New-RsaJwtKeys {
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $privBytes = $rsa.ExportPkcs8PrivateKey()
        $pubBytes = $rsa.ExportSubjectPublicKeyInfo()
        return @{
            Private = [Convert]::ToBase64String($privBytes)
            Public  = [Convert]::ToBase64String($pubBytes)
        }
    } finally {
        $rsa.Dispose()
    }
}

function Get-HostFingerprint {
    $guid = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Cryptography" -Name MachineGuid -ErrorAction SilentlyContinue).MachineGuid
    if (-not $guid) { $guid = $env:COMPUTERNAME }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes("host:$guid")
    return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
}

Show-Banner
Write-Step "1/5" "Checking Docker & prerequisites"
if (-not $DryRun) {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        if (Get-Command winget -ErrorAction SilentlyContinue) {
            Write-Log "Docker not found. Installing Docker Desktop via winget..."
            winget install --id Docker.DockerDesktop -e --accept-package-agreements --accept-source-agreements
        } else {
            throw "Docker Desktop is required. Install it from https://www.docker.com/products/docker-desktop/ and re-run."
        }
    }
}

Write-Step "2/5" "Selecting deployment mode & license"
if (-not $Mode) {
    $Mode = Read-Menu "Deployment Mode" 1 @(
        @{ Value = "enterprise"; Label = "Copiet Enterprise (Self-hosted single store + license key)" },
        @{ Value = "cloud";      Label = "Copiet Cloud (Multi-tenant SaaS + Super Admin)" }
    )
}
$Mode = $Mode.ToLowerInvariant()
if ($Mode -notin @("cloud", "enterprise")) { throw "Invalid mode '$Mode'. Use 'cloud' or 'enterprise'." }

if ($Mode -eq "enterprise") {
    if (-not $LicenseKey) { $LicenseKey = Read-Prompt "Enter Enterprise License Key (e.g. COPIET-ENT-...)" "" }
    if (-not $LicenseKey) { throw "Enterprise license key is required." }
    $PrimaryUrl = Read-Prompt "Primary Cloud URL for license sync" $PrimaryUrl
    if (-not $SkipLicenseCheck -and -not $DryRun) {
        $fp = Get-HostFingerprint
        Write-Log "Verifying Enterprise license key against $PrimaryUrl..."
        $body = @{ licenseKey = $LicenseKey; hardwareFingerprint = $fp } | ConvertTo-Json
        Invoke-RestMethod -Uri "$($PrimaryUrl.TrimEnd('/'))/api/v1/licenses/verify" -Method Post -ContentType "application/json" -Body $body | Out-Null
        Write-Log "Enterprise license verified successfully."
    }
}

Write-Step "3/5" "Configuring domain, routing & marketing website"
$defaultDomain     = if ($Mode -eq "cloud") { "copiet.innoveloper.com" } else { ":80" }
$defaultRoutingIdx = if ($Mode -eq "cloud") { 1 } else { 2 }
$defaultWebIdx     = if ($Mode -eq "cloud") { 1 } else { 2 }

if (-not $Domain) { $Domain = Read-Prompt "Domain (or ':80' for IP/LAN-only HTTP)" $defaultDomain }
if (-not $RoutingMode) {
    $RoutingMode = Read-Menu "URL Routing Mode" $defaultRoutingIdx @(
        @{ Value = "subdomain"; Label = "Subdomain mode (*.domain.com: app., store., admin., api.)" },
        @{ Value = "path";      Label = "Single-domain path mode (domain.com/app, /store, /admin)" }
    )
}
if (-not $WithWebsite) {
    $WithWebsite = Read-Menu "Marketing Website" $defaultWebIdx @(
        @{ Value = "true";  Label = "Enabled (serve marketing website at root /)" },
        @{ Value = "false"; Label = "Disabled (serve Customer Portal directly at root /)" }
    )
}
if ($WithWebsite -eq "true" -and $Mode -eq "enterprise" -and -not $WebsiteUpstream) {
    $WebsiteUpstream = Read-Prompt "Marketing website upstream (e.g. https://site.example.com or web:80)" "web:80"
}

$hostCaddyPresent = ($null -ne (Get-Service -Name "caddy" -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Running" }))
$httpPort     = if ($hostCaddyPresent) { 80 } else { Resolve-FreePort "HTTP" 80 }
$httpsPort    = if ($hostCaddyPresent) { 443 } else { Resolve-FreePort "HTTPS" 443 }
$serverPort   = Resolve-FreePort "API Server" 7001
$webPort      = Resolve-FreePort "Customer Web" 7000
$storeWebPort = Resolve-FreePort "Store Web" 7003
$waPort       = Resolve-FreePort "WhatsApp Daemon" 7002
$adminWebPort = Resolve-FreePort "Admin Web" 7004
$websitePort  = Resolve-FreePort "Marketing Website" 7005

New-Item -ItemType Directory -Force -Path $InstallDir, "$InstallDir\deploy\caddy", "$InstallDir\scripts" | Out-Null

if (-not $DryRun) {
    Write-Log "Downloading deploy manifests from $BaseUrl..."
    $files = @(
        @("$Mode/docker-compose.yaml", "$InstallDir\docker-compose.yaml"),
        @("$Mode/example.env", "$InstallDir\example.env"),
        @("$Mode/deploy/Caddyfile", "$InstallDir\deploy\Caddyfile"),
        @("$Mode/deploy/caddy/mode-subdomain-website-true.caddy", "$InstallDir\deploy\caddy\mode-subdomain-website-true.caddy"),
        @("$Mode/deploy/caddy/mode-subdomain-website-false.caddy", "$InstallDir\deploy\caddy\mode-subdomain-website-false.caddy"),
        @("$Mode/deploy/caddy/mode-path-website-true.caddy", "$InstallDir\deploy\caddy\mode-path-website-true.caddy"),
        @("$Mode/deploy/caddy/mode-path-website-false.caddy", "$InstallDir\deploy\caddy\mode-path-website-false.caddy")
    )
    foreach ($pair in $files) {
        Invoke-WebRequest -Uri "$($BaseUrl.TrimEnd('/'))/$($pair[0])" -OutFile $pair[1] -UseBasicParsing
    }
}

$jwt = New-RsaJwtKeys
$pgPass = New-RandomHex 16
$waSecret = New-RandomHex 24
$updaterSecret = New-RandomHex 24
$caddyAskSecret = New-RandomHex 24
$publicBase = if ($Domain -eq ":80") { "http://localhost" } else { "https://$Domain" }

if ($Mode -eq "enterprise") {
@"
COPIET_REGISTRY=$RegistryUrl
COPIET_VERSION=$VersionTag
COPIET_API_BIND_HOST=127.0.0.1
COPIET_SERVER_PORT=$serverPort
COPIET_WEB_BIND_HOST=127.0.0.1
COPIET_WEB_PORT=$webPort
COPIET_STORE_WEB_BIND_HOST=127.0.0.1
COPIET_STORE_WEB_PORT=$storeWebPort
COPIET_ENTERPRISE_SITE=$Domain
COPIET_ROUTING_MODE=$RoutingMode
COPIET_ENABLE_WEBSITE=$WithWebsite
COPIET_WEBSITE_UPSTREAM=$(if ($WebsiteUpstream) { $WebsiteUpstream } else { "web:80" })
COPIET_PUBLIC_BASE_URL=$publicBase
POSTGRES_DB=copiet_enterprise
POSTGRES_USER=copiet
POSTGRES_PASSWORD=$pgPass
DB_URL=jdbc:postgresql://database:5432/copiet_enterprise
DB_USER=copiet
DB_PASSWORD=$pgPass
PORT=8080
JWT_PRIVATE_KEY=$($jwt.Private)
JWT_PUBLIC_KEY=$($jwt.Public)
COPIET_LICENSE_KEY=$LicenseKey
COPIET_PRIMARY_URL=$PrimaryUrl
WHATSAPP_PORT=8081
WHATSAPP_DAEMON_URL=http://whatsapp:8081
WHATSAPP_DAEMON_SECRET=$waSecret
WHATSAPP_WEBHOOK_URL=http://server:8080/webhook/v1/whatsapp
COPIET_UPDATER_URL=http://updater:8090
COPIET_UPDATER_SECRET=$updaterSecret
"@ | Set-Content -Path "$InstallDir\.env" -Encoding UTF8
} else {
@"
COPIET_REGISTRY=$RegistryUrl
COPIET_VERSION=$VersionTag
COPIET_DOMAIN=$Domain
COPIET_ROUTING_MODE=$RoutingMode
COPIET_ENABLE_WEBSITE=$WithWebsite
COPIET_HTTP_PORT=$httpPort
COPIET_HTTPS_PORT=$httpsPort
COPIET_SERVER_PORT=$serverPort
COPIET_WEB_PORT=$webPort
COPIET_STORE_WEB_PORT=$storeWebPort
COPIET_ADMIN_WEB_PORT=$adminWebPort
COPIET_WEBSITE_PORT=$websitePort
COPIET_WHATSAPP_PORT=$waPort
POSTGRES_DB=printify
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$pgPass
DB_URL=jdbc:postgresql://database:5432/printify
DB_USER=postgres
DB_PASSWORD=$pgPass
PORT=7001
JWT_PRIVATE_KEY=$($jwt.Private)
JWT_PUBLIC_KEY=$($jwt.Public)
COPIET_CADDY_ASK_SECRET=$caddyAskSecret
WHATSAPP_PORT=8081
WHATSAPP_DAEMON_URL=http://whatsapp:8081
WHATSAPP_DAEMON_SECRET=$waSecret
WHATSAPP_WEBHOOK_URL=http://server:8080/webhook/v1/whatsapp
"@ | Set-Content -Path "$InstallDir\.env" -Encoding UTF8
}

if ($RegistryUser -and $RegistryPassword -and -not $DryRun) {
    $RegistryPassword | docker login $RegistryUrl -u $RegistryUser --password-stdin
}

if (-not $DryRun) {
    Push-Location $InstallDir
    try {
        $composeArgs = @("--env-file", ".env", "-f", "docker-compose.yaml")
        if ($AutoBackup) { $composeArgs += @("--profile", "auto-backup") }
        Write-Log "Pulling Copiet Docker images..."
        & docker compose @composeArgs pull
        Write-Log "Starting Copiet services..."
        & docker compose @composeArgs up -d
    } finally {
        Pop-Location
    }
}

Write-Host "`n╭──────────────────────────────────────────────────────────╮" -ForegroundColor Green
Write-Host "│  ✔ Copiet ($Mode) is ready!" -ForegroundColor Green
Write-Host "│  Install Dir: $InstallDir" -ForegroundColor Gray
Write-Host "│  Routing:     $RoutingMode (website=$WithWebsite)" -ForegroundColor Gray
Write-Host "│  Domain:      $Domain" -ForegroundColor Gray
Write-Host "╰──────────────────────────────────────────────────────────╯" -ForegroundColor Green
