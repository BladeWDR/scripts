#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Downloads, installs, and configures Tailscale on Windows for unattended RMM deployment.

.DESCRIPTION
    Designed for headless execution via Datto RMM (PowerShell 5.1 running under SYSTEM context).
    Performs the following steps idempotently:
      1. Queries the official Tailscale stable release feed for the latest Windows MSI matching
         the system architecture (amd64, arm64, or x86) and installs or upgrades silently if needed.
      2. Ensures the Tailscale Windows service is running and ready.
      3. If subnet router mode is enabled, enables IP forwarding on the primary network interface
         and determines the CIDR routes to advertise (explicit or auto-detected from the primary
         network interface).
      4. Authenticates and configures Tailscale in unattended mode using the provided auth key,
         along with optional ACL tags, --accept-dns, --accept-routes, and --advertise-routes.

    Idempotency:
      - Skips download and installation if Tailscale is already installed at or above the latest
        stable version (unless -ForceInstall / TAILSCALE_FORCE_INSTALL is enabled).
      - Skips IP forwarding changes if forwarding is already enabled on the target interface.
      - Compares desired settings against current Tailscale status and preferences, applying
        changes only when needed.

.PARAMETER AuthKey
    Tailscale authentication key (e.g. tskey-auth-...). Required for initial authentication or
    when -ForceReauth is enabled. Defaults to $env:TAILSCALE_AUTH_KEY.

.PARAMETER AclTags
    Optional comma-separated ACL tags to advertise (e.g. "tag:server,tag:windows").
    The "tag:" prefix is added automatically if omitted. Defaults to $env:TAILSCALE_ACL_TAGS.

.PARAMETER AcceptDns
    Optional boolean string ("true"/"false", "1"/"0", "yes"/"no") controlling --accept-dns.
    If omitted or empty, Tailscale's existing/default setting is preserved.
    Defaults to $env:TAILSCALE_ACCEPT_DNS.

.PARAMETER AcceptRoutes
    Optional boolean string ("true"/"false", "1"/"0", "yes"/"no") controlling --accept-routes.
    If omitted or empty, Tailscale's existing/default setting is preserved.
    Defaults to $env:TAILSCALE_ACCEPT_ROUTES.

.PARAMETER SubnetRouter
    Optional boolean string ("true"/"false", "1"/"0", "yes"/"no") enabling subnet router mode.
    When enabled, IP forwarding is enabled on the primary network interface and routes are
    advertised via --advertise-routes. Defaults to $env:TAILSCALE_SUBNET_ROUTER.

.PARAMETER AdvertiseRoutes
    Optional comma-separated list of CIDR subnets to advertise (e.g. "192.168.1.0/24,10.0.0.0/24").
    Specifying this automatically enables subnet router mode unless SubnetRouter is explicitly false.
    If SubnetRouter is enabled and AdvertiseRoutes is empty, the primary network interface's
    IPv4 subnet(s) are auto-detected and advertised. Defaults to $env:TAILSCALE_ADVERTISE_ROUTES.

.PARAMETER InterfaceAlias
    Optional network interface alias override for IP forwarding and subnet auto-detection
    (e.g. "Ethernet"). If omitted, the primary active non-Tailscale interface is auto-detected.
    Defaults to $env:TAILSCALE_INTERFACE_ALIAS.

.PARAMETER Unattended
    Optional boolean string controlling Windows unattended mode (--unattended).
    Defaults to $env:TAILSCALE_UNATTENDED, or "true" if unset.

.PARAMETER ForceInstall
    Switch or $env:TAILSCALE_FORCE_INSTALL ("true"/"1"/"yes") to force reinstalling the MSI.

.PARAMETER ForceReauth
    Switch or $env:TAILSCALE_FORCE_REAUTH ("true"/"1"/"yes") to force re-authentication with AuthKey.

.NOTES
    Datto RMM Environment Variables:
        TAILSCALE_AUTH_KEY          - Tailscale auth key (required for initial login / re-auth)
        TAILSCALE_ACL_TAGS          - Optional comma-separated ACL tags (e.g. "tag:server,tag:prod")
        TAILSCALE_ACCEPT_DNS        - Optional "true" or "false" for --accept-dns
        TAILSCALE_ACCEPT_ROUTES     - Optional "true" or "false" for --accept-routes
        TAILSCALE_SUBNET_ROUTER     - Optional "true" or "false" to enable subnet router + IP forwarding
        TAILSCALE_ADVERTISE_ROUTES  - Optional comma-separated CIDRs to advertise (auto-detects LAN if empty)
        TAILSCALE_INTERFACE_ALIAS   - Optional adapter name override for primary network interface
        TAILSCALE_UNATTENDED        - Optional "true" or "false" for --unattended (default: true)
        TAILSCALE_FORCE_INSTALL     - Optional "true" to force MSI reinstall
        TAILSCALE_FORCE_REAUTH      - Optional "true" to force re-authentication

    Exit codes:
        0 - Success (installed/configured or already in desired state)
        1 - Error (invalid configuration, download/install failure, or Tailscale CLI failure)
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$AuthKey = $env:TAILSCALE_AUTH_KEY,

    [Parameter(Mandatory = $false)]
    [string]$AclTags = $env:TAILSCALE_ACL_TAGS,

    [Parameter(Mandatory = $false)]
    [string]$AcceptDns = $env:TAILSCALE_ACCEPT_DNS,

    [Parameter(Mandatory = $false)]
    [string]$AcceptRoutes = $env:TAILSCALE_ACCEPT_ROUTES,

    [Parameter(Mandatory = $false)]
    [string]$SubnetRouter = $env:TAILSCALE_SUBNET_ROUTER,

    [Parameter(Mandatory = $false)]
    [string]$AdvertiseRoutes = $env:TAILSCALE_ADVERTISE_ROUTES,

    [Parameter(Mandatory = $false)]
    [string]$InterfaceAlias = $env:TAILSCALE_INTERFACE_ALIAS,

    [Parameter(Mandatory = $false)]
    [string]$Unattended = $env:TAILSCALE_UNATTENDED,

    [Parameter(Mandatory = $false)]
    [switch]$ForceInstall,

    [Parameter(Mandatory = $false)]
    [switch]$ForceReauth
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Ensure TLS 1.2 is enabled for PowerShell 5.1 compatibility
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $logLine = "[$timestamp] [$Level] $Message"

    switch ($Level) {
        'ERROR' { Write-Error $logLine }
        'WARN'  { Write-Warning $logLine }
        default { Write-Host $logLine }
    }
}

function ConvertTo-NullableBool {
    param(
        [string]$Value,
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    $trimmed = $Value.Trim()
    if ($trimmed -match '(?i)^(true|1|yes)$') {
        return $true
    }
    if ($trimmed -match '(?i)^(false|0|no)$') {
        return $false
    }

    throw "Invalid boolean value '$Value' for $Name. Expected true/false, 1/0, or yes/no."
}

function Get-SystemArchitecture {
    # Check PROCESSOR_ARCHITEW6432 first to detect true OS architecture if running in 32-bit PowerShell on 64-bit Windows
    $rawArch = if (-not [string]::IsNullOrWhiteSpace($env:PROCESSOR_ARCHITEW6432)) {
        $env:PROCESSOR_ARCHITEW6432
    } else {
        $env:PROCESSOR_ARCHITECTURE
    }

    switch -Regex ($rawArch) {
        '(?i)^ARM64$' { return 'arm64' }
        '(?i)^(AMD64|IA64)$' { return 'amd64' }
        default {
            if ([Environment]::Is64BitOperatingSystem) {
                return 'amd64'
            }
            return 'x86'
        }
    }
}

function Get-LatestTailscaleMsiInfo {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('amd64', 'arm64', 'x86')]
        [string]$Architecture
    )

    $baseUrl = 'https://pkgs.tailscale.com/stable/'
    $jsonUrls = @(
        'https://pkgs.tailscale.com/stable/?mode=json&os=windows',
        'https://pkgs.tailscale.com/stable/?mode=json'
    )

    foreach ($url in $jsonUrls) {
        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30
            $data = $resp.Content | ConvertFrom-Json

            $version = $data.Version
            $msiFile = $null
            if ($data.MSIs -and ($data.MSIs.PSObject.Properties.Name -contains $Architecture)) {
                $msiFile = $data.MSIs.$Architecture
            } elseif (-not [string]::IsNullOrWhiteSpace($version)) {
                $msiFile = "tailscale-setup-$version-$Architecture.msi"
            }

            if (-not [string]::IsNullOrWhiteSpace($msiFile)) {
                $downloadUrl = if ($msiFile -match '^https?://') {
                    $msiFile
                } else {
                    "$baseUrl$($msiFile.TrimStart('/'))"
                }

                return [PSCustomObject]@{
                    Version     = $version
                    DownloadUrl = $downloadUrl
                }
            }
        } catch {
            Write-Log "Failed to query Tailscale release metadata from $url : $_" -Level WARN
        }
    }

    # Fallback: parse stable packages HTML index
    try {
        $resp = Invoke-WebRequest -Uri $baseUrl -UseBasicParsing -TimeoutSec 30
        $pattern = "tailscale-setup-([0-9]+\.[0-9]+\.[0-9]+)-$Architecture\.msi"
        $matchesFound = [regex]::Matches($resp.Content, $pattern)
        if ($matchesFound.Count -gt 0) {
            $best = $matchesFound | ForEach-Object {
                try {
                    [PSCustomObject]@{
                        ParsedVersion = [version]$_.Groups[1].Value
                        VersionString = $_.Groups[1].Value
                        FileName      = $_.Value
                    }
                } catch {
                    $null
                }
            } | Where-Object { $null -ne $_ } | Sort-Object ParsedVersion -Descending | Select-Object -First 1

            if ($best) {
                return [PSCustomObject]@{
                    Version     = $best.VersionString
                    DownloadUrl = "$baseUrl$($best.FileName)"
                }
            }
        }
    } catch {
        Write-Log "Failed to parse Tailscale stable directory listing: $_" -Level WARN
    }

    return $null
}

function Get-TailscaleExecutablePath {
    $candidates = @(
        (Join-Path -Path $env:ProgramFiles -ChildPath 'Tailscale\tailscale.exe')
    )
    if ($env:ProgramW6432) {
        $candidates += (Join-Path -Path $env:ProgramW6432 -ChildPath 'Tailscale\tailscale.exe')
    }
    if (${env:ProgramFiles(x86)}) {
        $candidates += (Join-Path -Path ${env:ProgramFiles(x86)} -ChildPath 'Tailscale\tailscale.exe')
    }

    foreach ($path in ($candidates | Select-Object -Unique)) {
        if (Test-Path -Path $path -PathType Leaf) {
            return $path
        }
    }

    $cmd = Get-Command -Name 'tailscale.exe' -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    return $null
}

function Get-InstalledTailscaleVersion {
    $uninstallKeys = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )

    $app = Get-ItemProperty -Path $uninstallKeys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.DisplayName -like 'Tailscale*' } |
        Select-Object -First 1

    if ($app -and -not [string]::IsNullOrWhiteSpace($app.DisplayVersion)) {
        return $app.DisplayVersion.Trim()
    }

    $exe = Get-TailscaleExecutablePath
    if ($exe) {
        try {
            $fileVer = (Get-Item -Path $exe).VersionInfo.ProductVersion
            if (-not [string]::IsNullOrWhiteSpace($fileVer)) {
                return $fileVer.Trim()
            }
        } catch {
            # Ignore and fall through
        }
    }

    return $null
}

function ConvertTo-ComparableVersion {
    param([string]$VersionString)

    if ([string]::IsNullOrWhiteSpace($VersionString)) {
        return $null
    }

    $match = [regex]::Match($VersionString, '([0-9]+\.[0-9]+(?:\.[0-9]+){0,2})')
    if ($match.Success) {
        try {
            return [version]$match.Groups[1].Value
        } catch {
            return $null
        }
    }

    return $null
}

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,
        [Parameter(Mandatory = $true)]
        [string]$OutputPath,
        [int]$MaxAttempts = 3
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            Write-Log "Downloading Tailscale installer (attempt $attempt/$MaxAttempts) from $Url..."
            Invoke-WebRequest -Uri $Url -OutFile $OutputPath -UseBasicParsing -TimeoutSec 180
            if ((Test-Path -Path $OutputPath -PathType Leaf) -and ((Get-Item -Path $OutputPath).Length -gt 0)) {
                Write-Log "Successfully downloaded installer to $OutputPath."
                return
            }
            throw "Downloaded file is missing or empty."
        } catch {
            Write-Log "Download attempt $attempt failed: $_" -Level WARN
            if ($attempt -eq $MaxAttempts) {
                throw "Failed to download Tailscale installer after $MaxAttempts attempts."
            }
            Start-Sleep -Seconds (3 * $attempt)
        }
    }
}

function Invoke-TailscaleCli {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TailscaleExe,
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $rawOutput = & $TailscaleExe @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }

    $textOutput = ($rawOutput | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output   = $textOutput.Trim()
    }
}

function Get-NetworkCidr {
    param(
        [Parameter(Mandatory = $true)]
        [string]$IPAddress,
        [Parameter(Mandatory = $true)]
        [ValidateRange(0, 128)]
        [int]$PrefixLength
    )

    $parsed = [System.Net.IPAddress]::Parse($IPAddress)
    $ipBytes = $parsed.GetAddressBytes()
    $maxPrefix = $ipBytes.Length * 8
    if ($PrefixLength -gt $maxPrefix) {
        throw "Prefix length $PrefixLength exceeds maximum ($maxPrefix) for IP address '$IPAddress'."
    }

    $netBytes = New-Object byte[] $ipBytes.Length
    $remainingBits = $PrefixLength

    for ($i = 0; $i -lt $ipBytes.Length; $i++) {
        if ($remainingBits -ge 8) {
            $mask = [byte]255
            $remainingBits -= 8
        } elseif ($remainingBits -gt 0) {
            $mask = [byte]((0xFF -shl (8 - $remainingBits)) -band 0xFF)
            $remainingBits = 0
        } else {
            $mask = [byte]0
        }
        $netBytes[$i] = [byte]($ipBytes[$i] -band $mask)
    }

    $networkAddress = (New-Object System.Net.IPAddress -ArgumentList @(,$netBytes)).IPAddressToString
    return "$networkAddress/$PrefixLength"
}

function Test-IsTailscaleAdapter {
    param($Adapter)

    if (-not $Adapter) {
        return $false
    }

    return ($Adapter.Name -like '*Tailscale*' -or $Adapter.InterfaceDescription -like '*Tailscale*')
}

function Get-PrimaryNetworkAdapter {
    # Prefer the non-Tailscale interface with the lowest-metric IPv4 default route (0.0.0.0/0)
    $ipv4Routes = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -ne '0.0.0.0' } |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric }

    foreach ($route in $ipv4Routes) {
        $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
        if ($adapter -and -not (Test-IsTailscaleAdapter -Adapter $adapter)) {
            return $adapter
        }
    }

    # Fallback: lowest-metric IPv6 default route (::/0) on a non-Tailscale interface
    $ipv6Routes = Get-NetRoute -DestinationPrefix '::/0' -AddressFamily IPv6 -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -ne '::' } |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric }

    foreach ($route in $ipv6Routes) {
        $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
        if ($adapter -and -not (Test-IsTailscaleAdapter -Adapter $adapter)) {
            return $adapter
        }
    }

    # Fallback: first active physical adapter
    $adapter = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' -and -not (Test-IsTailscaleAdapter -Adapter $_) } |
        Sort-Object InterfaceIndex |
        Select-Object -First 1

    if ($adapter) {
        return $adapter
    }

    # Final fallback: any active non-Tailscale adapter
    return Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' -and -not (Test-IsTailscaleAdapter -Adapter $_) } |
        Sort-Object InterfaceIndex |
        Select-Object -First 1
}

function Resolve-ValidatedCidrs {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RawRoutes
    )

    $entries = @($RawRoutes -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if ($entries.Count -eq 0) {
        throw "No valid CIDR routes found in '$RawRoutes'."
    }

    $normalized = New-Object 'System.Collections.Generic.List[string]'

    foreach ($entry in $entries) {
        $parts = $entry -split '/'
        if ($parts.Count -ne 2) {
            throw "Invalid CIDR route '$entry'. Expected format like '192.168.1.0/24'."
        }

        $parsedIp = $null
        if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$parsedIp)) {
            throw "Invalid IP address in CIDR route '$entry'."
        }

        $prefixLen = 0
        if (-not [int]::TryParse($parts[1], [ref]$prefixLen)) {
            throw "Invalid prefix length in CIDR route '$entry'."
        }

        if ($parsedIp.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            if ($prefixLen -lt 0 -or $prefixLen -gt 32) {
                throw "IPv4 prefix length out of range (0-32) in CIDR route '$entry'."
            }
            $canonical = Get-NetworkCidr -IPAddress $parsedIp.IPAddressToString -PrefixLength $prefixLen
            if ($canonical -ne "$($parsedIp.IPAddressToString)/$prefixLen") {
                Write-Log "Normalizing CIDR route '$entry' to network address '$canonical'." -Level WARN
            }
        } elseif ($parsedIp.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
            if ($prefixLen -lt 0 -or $prefixLen -gt 128) {
                throw "IPv6 prefix length out of range (0-128) in CIDR route '$entry'."
            }
            $canonical = Get-NetworkCidr -IPAddress $parsedIp.IPAddressToString -PrefixLength $prefixLen
            if ($canonical -ne "$($parsedIp.IPAddressToString)/$prefixLen") {
                Write-Log "Normalizing CIDR route '$entry' to network address '$canonical'." -Level WARN
            }
        } else {
            throw "Unsupported address family in CIDR route '$entry'."
        }

        if (-not $normalized.Contains($canonical)) {
            $normalized.Add($canonical)
        }
    }

    return @($normalized)
}

function Resolve-NormalizedAclTags {
    param([string]$RawTags)

    if ([string]::IsNullOrWhiteSpace($RawTags)) {
        return @()
    }

    $entries = @($RawTags -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    $normalized = New-Object 'System.Collections.Generic.List[string]'

    foreach ($entry in $entries) {
        $tag = if ($entry -match '(?i)^tag:') {
            'tag:' + $entry.Substring(4)
        } else {
            Write-Log "Prefixing ACL tag '$entry' with 'tag:'." -Level WARN
            "tag:$entry"
        }

        if ($tag -notmatch '^tag:[a-zA-Z][a-zA-Z0-9-]*$') {
            throw "Invalid Tailscale ACL tag '$entry'. Tags must match 'tag:<name>' using letters, digits, and hyphens."
        }

        if (-not $normalized.Contains($tag)) {
            $normalized.Add($tag)
        }
    }

    return @($normalized)
}

function Compare-StringSet {
    param(
        [string[]]$Left,
        [string[]]$Right
    )

    $leftSorted = @($Left | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    $rightSorted = @($Right | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)

    return (($leftSorted -join ',') -eq ($rightSorted -join ','))
}

function Enable-InterfaceIpForwarding {
    param(
        [Parameter(Mandatory = $true)]
        $Adapter,
        [bool]$IncludeIpv6 = $false
    )

    $families = @('IPv4')
    if ($IncludeIpv6) {
        $families += 'IPv6'
    }

    foreach ($family in $families) {
        $ipIf = Get-NetIPInterface -InterfaceIndex $Adapter.InterfaceIndex -AddressFamily $family -ErrorAction SilentlyContinue
        if (-not $ipIf) {
            Write-Log "$family interface object not found on adapter '$($Adapter.Name)' (Index: $($Adapter.InterfaceIndex))." -Level WARN
            continue
        }

        if ($ipIf.Forwarding -eq 'Enabled') {
            Write-Log "$family IP forwarding is already enabled on primary interface '$($Adapter.Name)' (Index: $($Adapter.InterfaceIndex))."
        } else {
            Write-Log "Enabling $family IP forwarding on primary interface '$($Adapter.Name)' (Index: $($Adapter.InterfaceIndex))..."
            Set-NetIPInterface -InterfaceIndex $Adapter.InterfaceIndex -AddressFamily $family -Forwarding Enabled -ErrorAction Stop

            $verifyIf = Get-NetIPInterface -InterfaceIndex $Adapter.InterfaceIndex -AddressFamily $family -ErrorAction Stop
            if ($verifyIf.Forwarding -ne 'Enabled') {
                throw "Failed to verify $family IP forwarding enabled on '$($Adapter.Name)'."
            }
            Write-Log "$family IP forwarding enabled on '$($Adapter.Name)'."
        }
    }
}

try {
    # -------------------------------------------------------------------------
    # 1. Parse and Validate Parameters / Environment Variables
    # -------------------------------------------------------------------------
    $acceptDnsOpt = ConvertTo-NullableBool -Value $AcceptDns -Name 'TAILSCALE_ACCEPT_DNS / -AcceptDns'
    $acceptRoutesOpt = ConvertTo-NullableBool -Value $AcceptRoutes -Name 'TAILSCALE_ACCEPT_ROUTES / -AcceptRoutes'
    $subnetRouterOpt = ConvertTo-NullableBool -Value $SubnetRouter -Name 'TAILSCALE_SUBNET_ROUTER / -SubnetRouter'
    $unattendedOpt = ConvertTo-NullableBool -Value $Unattended -Name 'TAILSCALE_UNATTENDED / -Unattended'
    $isUnattended = if ($null -eq $unattendedOpt) { $true } else { $unattendedOpt }

    $forceInstallEnv = ConvertTo-NullableBool -Value $env:TAILSCALE_FORCE_INSTALL -Name 'TAILSCALE_FORCE_INSTALL'
    $isForceInstall = $ForceInstall.IsPresent -or ($forceInstallEnv -eq $true)

    $forceReauthEnv = ConvertTo-NullableBool -Value $env:TAILSCALE_FORCE_REAUTH -Name 'TAILSCALE_FORCE_REAUTH'
    $isForceReauth = $ForceReauth.IsPresent -or ($forceReauthEnv -eq $true)

    $hasExplicitRoutes = -not [string]::IsNullOrWhiteSpace($AdvertiseRoutes)
    if ($subnetRouterOpt -eq $false -and $hasExplicitRoutes) {
        throw "Conflicting configuration: TAILSCALE_SUBNET_ROUTER is false, but TAILSCALE_ADVERTISE_ROUTES ('$AdvertiseRoutes') was provided."
    }
    $isSubnetRouter = ($subnetRouterOpt -eq $true) -or ($null -eq $subnetRouterOpt -and $hasExplicitRoutes)

    $desiredTags = @(Resolve-NormalizedAclTags -RawTags $AclTags)
    $desiredRoutes = @()
    if ($hasExplicitRoutes) {
        $desiredRoutes = @(Resolve-ValidatedCidrs -RawRoutes $AdvertiseRoutes)
    }

    # -------------------------------------------------------------------------
    # 2. Download and Install Tailscale (Idempotent)
    # -------------------------------------------------------------------------
    $arch = Get-SystemArchitecture
    Write-Log "Detected Windows architecture: $arch"

    $tailscaleExe = Get-TailscaleExecutablePath
    $installedVersionRaw = Get-InstalledTailscaleVersion
    $installedVersion = ConvertTo-ComparableVersion -VersionString $installedVersionRaw

    $latestInfo = Get-LatestTailscaleMsiInfo -Architecture $arch
    $targetVersion = if ($latestInfo) { ConvertTo-ComparableVersion -VersionString $latestInfo.Version } else { $null }

    $needsInstall = $false
    if (-not $tailscaleExe) {
        Write-Log "Tailscale is not currently installed."
        $needsInstall = $true
    } elseif ($isForceInstall) {
        Write-Log "ForceInstall enabled. Tailscale will be reinstalled."
        $needsInstall = $true
    } elseif ($installedVersion -and $targetVersion -and ($installedVersion -lt $targetVersion)) {
        Write-Log "Installed Tailscale version ($installedVersionRaw) is older than latest stable ($($latestInfo.Version)). Upgrading..."
        $needsInstall = $true
    } elseif (-not $latestInfo) {
        Write-Log "Could not determine latest Tailscale version online; keeping existing installation ($installedVersionRaw)." -Level WARN
    } else {
        Write-Log "Tailscale is already installed (Version: $installedVersionRaw) and up to date. Skipping installation."
    }

    if ($needsInstall) {
        if (-not $latestInfo -or [string]::IsNullOrWhiteSpace($latestInfo.DownloadUrl)) {
            throw "Unable to determine latest Tailscale MSI download URL for architecture '$arch'."
        }

        $versionTag = if ($latestInfo.Version) { $latestInfo.Version } else { 'latest' }
        $installerPath = Join-Path -Path $env:TEMP -ChildPath "tailscale-setup-$versionTag-$arch.msi"
        $installLogPath = Join-Path -Path $env:TEMP -ChildPath 'Tailscale_Install.log'

        try {
            Invoke-DownloadFile -Url $latestInfo.DownloadUrl -OutputPath $installerPath

            $msiArgs = @(
                '/i'
                "`"$installerPath`""
                '/qn'
                '/norestart'
                'TS_NOLAUNCH="true"'
                "/l*v `"$installLogPath`""
            )

            Write-Log "Installing Tailscale silently via msiexec..."
            $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList $msiArgs -Wait -PassThru -NoNewWindow

            if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 3010) {
                throw "Tailscale MSI installation failed with exit code $($proc.ExitCode). Review log at $installLogPath"
            }

            Write-Log "Tailscale MSI installation completed successfully (Exit Code: $($proc.ExitCode))."
        } finally {
            if (Test-Path -Path $installerPath) {
                Remove-Item -Path $installerPath -Force -ErrorAction SilentlyContinue
            }
        }

        $tailscaleExe = Get-TailscaleExecutablePath
        if (-not $tailscaleExe) {
            throw "Tailscale installation completed, but tailscale.exe could not be located."
        }
    }

    # -------------------------------------------------------------------------
    # 3. Ensure Tailscale Service is Running and IPC is Ready
    # -------------------------------------------------------------------------
    $service = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if (-not $service) {
        throw "Tailscale Windows service ('Tailscale') was not found."
    }

    if ($service.Status -ne 'Running') {
        Write-Log "Starting Tailscale Windows service..."
        Start-Service -Name 'Tailscale' -ErrorAction Stop
        $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
    }

    $statusObj = $null
    for ($i = 1; $i -le 15; $i++) {
        $statusResult = Invoke-TailscaleCli -TailscaleExe $tailscaleExe -Arguments @('status', '--json')
        if (-not [string]::IsNullOrWhiteSpace($statusResult.Output)) {
            try {
                $statusObj = $statusResult.Output | ConvertFrom-Json
                if ($statusObj -and $statusObj.BackendState) {
                    break
                }
            } catch {
                # Service may still be initializing
            }
        }
        Start-Sleep -Seconds 2
    }

    if (-not $statusObj) {
        throw "Timed out waiting for the Tailscale daemon to respond to status queries."
    }

    $backendState = $statusObj.BackendState
    Write-Log "Current Tailscale backend state: $backendState"

    # -------------------------------------------------------------------------
    # 4. Subnet Router Preparation & IP Forwarding on Primary Network Interface
    # -------------------------------------------------------------------------
    if ($isSubnetRouter) {
        $primaryAdapter = $null
        if (-not [string]::IsNullOrWhiteSpace($InterfaceAlias)) {
            Write-Log "Targeting primary network interface by alias: '$InterfaceAlias'"
            $primaryAdapter = Get-NetAdapter -Name $InterfaceAlias -ErrorAction SilentlyContinue
            if (-not $primaryAdapter) {
                throw "No network adapter found matching alias '$InterfaceAlias'."
            }
        } else {
            Write-Log "Auto-detecting primary network interface for subnet routing..."
            $primaryAdapter = Get-PrimaryNetworkAdapter
            if (-not $primaryAdapter) {
                throw "Unable to identify a primary network interface for subnet routing."
            }
        }

        Write-Log "Selected primary network interface: '$($primaryAdapter.Name)' (Index: $($primaryAdapter.InterfaceIndex), Status: $($primaryAdapter.Status))"

        if ($desiredRoutes.Count -eq 0) {
            $ipv4Addresses = Get-NetIPAddress -InterfaceIndex $primaryAdapter.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.IPAddress -notlike '127.*' -and
                    $_.IPAddress -notlike '169.254.*' -and
                    $_.PrefixLength -ge 1 -and
                    $_.PrefixLength -le 32
                }

            $detectedCidrs = New-Object 'System.Collections.Generic.List[string]'
            foreach ($addr in $ipv4Addresses) {
                $cidr = Get-NetworkCidr -IPAddress $addr.IPAddress -PrefixLength $addr.PrefixLength
                if (-not $detectedCidrs.Contains($cidr)) {
                    $detectedCidrs.Add($cidr)
                }
            }

            if ($detectedCidrs.Count -eq 0) {
                throw "Subnet router mode is enabled, but no explicit TAILSCALE_ADVERTISE_ROUTES were provided and no local IPv4 subnets could be detected on '$($primaryAdapter.Name)'."
            }

            $desiredRoutes = @($detectedCidrs)
            Write-Log "Auto-detected subnet route(s) from '$($primaryAdapter.Name)': $($desiredRoutes -join ', ')"
        } else {
            Write-Log "Configured subnet route(s) to advertise: $($desiredRoutes -join ', ')"
        }

        $hasIpv6Route = @($desiredRoutes | Where-Object { $_ -like '*:*' }).Count -gt 0
        Enable-InterfaceIpForwarding -Adapter $primaryAdapter -IncludeIpv6 $hasIpv6Route
    }

    # -------------------------------------------------------------------------
    # 5. Inspect Current Tailscale Preferences & Determine Needed Changes
    # -------------------------------------------------------------------------
    $prefsObj = $null
    $prefsResult = Invoke-TailscaleCli -TailscaleExe $tailscaleExe -Arguments @('debug', 'prefs')
    if ($prefsResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($prefsResult.Output)) {
        try {
            $prefsObj = $prefsResult.Output | ConvertFrom-Json
        } catch {
            Write-Log "Unable to parse 'tailscale debug prefs' output; will apply desired configuration." -Level WARN
        }
    }

    $currentForceDaemon = if ($prefsObj -and ($prefsObj.PSObject.Properties.Name -contains 'ForceDaemon')) { [bool]$prefsObj.ForceDaemon } else { $null }
    $currentCorpDns = if ($prefsObj -and ($prefsObj.PSObject.Properties.Name -contains 'CorpDNS')) { [bool]$prefsObj.CorpDNS } else { $null }
    $currentRouteAll = if ($prefsObj -and ($prefsObj.PSObject.Properties.Name -contains 'RouteAll')) { [bool]$prefsObj.RouteAll } else { $null }
    $currentAdvertiseRoutes = if ($prefsObj -and $prefsObj.AdvertiseRoutes) { @($prefsObj.AdvertiseRoutes) } else { @() }
    $currentAdvertiseTags = if ($prefsObj -and $prefsObj.AdvertiseTags) {
        @($prefsObj.AdvertiseTags)
    } elseif ($statusObj.Self -and $statusObj.Self.Tags) {
        @($statusObj.Self.Tags)
    } else {
        @()
    }

    $isAlreadyRunning = ($backendState -eq 'Running')
    $tagsMismatch = ($desiredTags.Count -gt 0) -and (-not (Compare-StringSet -Left $desiredTags -Right $currentAdvertiseTags))
    $unattendedMismatch = ($null -ne $currentForceDaemon) -and ($currentForceDaemon -ne $isUnattended)
    $dnsMismatch = ($null -ne $acceptDnsOpt) -and ($currentCorpDns -ne $acceptDnsOpt)
    $acceptRoutesMismatch = ($null -ne $acceptRoutesOpt) -and ($currentRouteAll -ne $acceptRoutesOpt)
    $clearAdvertiseRoutes = ($subnetRouterOpt -eq $false) -and ($currentAdvertiseRoutes.Count -gt 0)
    $advertiseRoutesMismatch = ($isSubnetRouter -and (-not (Compare-StringSet -Left $desiredRoutes -Right $currentAdvertiseRoutes))) -or $clearAdvertiseRoutes

    $needsAuth = (-not $isAlreadyRunning) -or $isForceReauth -or $tagsMismatch
    $needsUp = $needsAuth -or $unattendedMismatch
    $needsSet = (-not $needsUp) -and ($dnsMismatch -or $acceptRoutesMismatch -or $advertiseRoutesMismatch)

    if (-not $needsUp -and -not $needsSet) {
        Write-Log "Tailscale is already running and matches all desired settings. No configuration changes required."
    } elseif ($needsUp) {
        if ($needsAuth -and [string]::IsNullOrWhiteSpace($AuthKey)) {
            if ($tagsMismatch -and $isAlreadyRunning) {
                throw "Updating ACL tags on a headless node requires an AuthKey via -AuthKey or TAILSCALE_AUTH_KEY."
            }
            throw "Tailscale requires authentication (BackendState: $backendState), but no AuthKey was provided via -AuthKey or TAILSCALE_AUTH_KEY."
        }

        $upArgs = New-Object 'System.Collections.Generic.List[string]'
        $upArgs.Add('up')
        $upArgs.Add('--timeout=60s')

        if ($needsAuth -and -not [string]::IsNullOrWhiteSpace($AuthKey)) {
            $upArgs.Add("--auth-key=$AuthKey")
        }
        if ($isForceReauth -or ($tagsMismatch -and $isAlreadyRunning)) {
            $upArgs.Add('--force-reauth')
        }
        if ($isUnattended) {
            $upArgs.Add('--unattended')
        } elseif ($unattendedMismatch) {
            $upArgs.Add('--unattended=false')
        }

        # Determine effective flags to prevent Tailscale from rejecting omitted non-default flags on re-runs
        $effectiveDns = if ($null -ne $acceptDnsOpt) { $acceptDnsOpt } elseif ($isAlreadyRunning -and $null -ne $currentCorpDns) { $currentCorpDns } else { $null }
        if ($null -ne $effectiveDns) {
            $upArgs.Add("--accept-dns=$($effectiveDns.ToString().ToLowerInvariant())")
        }

        $effectiveAcceptRoutes = if ($null -ne $acceptRoutesOpt) { $acceptRoutesOpt } elseif ($isAlreadyRunning -and $null -ne $currentRouteAll) { $currentRouteAll } else { $null }
        if ($null -ne $effectiveAcceptRoutes) {
            $upArgs.Add("--accept-routes=$($effectiveAcceptRoutes.ToString().ToLowerInvariant())")
        }

        $effectiveTags = if ($desiredTags.Count -gt 0) { $desiredTags } elseif ($isAlreadyRunning -and $currentAdvertiseTags.Count -gt 0) { $currentAdvertiseTags } else { @() }
        if ($effectiveTags.Count -gt 0) {
            $upArgs.Add("--advertise-tags=$($effectiveTags -join ',')")
        }

        if ($clearAdvertiseRoutes) {
            $upArgs.Add('--advertise-routes=')
        } elseif ($isSubnetRouter) {
            $upArgs.Add("--advertise-routes=$($desiredRoutes -join ',')")
        } elseif ($isAlreadyRunning -and $currentAdvertiseRoutes.Count -gt 0) {
            $upArgs.Add("--advertise-routes=$($currentAdvertiseRoutes -join ',')")
        }

        $sanitizedArgs = $upArgs | ForEach-Object {
            if ($_ -like '--auth-key=*') { '--auth-key=***REDACTED***' } else { $_ }
        }
        Write-Log "Executing: tailscale $($sanitizedArgs -join ' ')"

        $upResult = Invoke-TailscaleCli -TailscaleExe $tailscaleExe -Arguments ($upArgs.ToArray())
        if ($upResult.ExitCode -ne 0) {
            throw "tailscale up failed (Exit Code: $($upResult.ExitCode)): $($upResult.Output)"
        }
        Write-Log "tailscale up completed successfully."
    } elseif ($needsSet) {
        $setArgs = New-Object 'System.Collections.Generic.List[string]'
        $setArgs.Add('set')

        if ($dnsMismatch) {
            $setArgs.Add("--accept-dns=$($acceptDnsOpt.ToString().ToLowerInvariant())")
        }
        if ($acceptRoutesMismatch) {
            $setArgs.Add("--accept-routes=$($acceptRoutesOpt.ToString().ToLowerInvariant())")
        }
        if ($clearAdvertiseRoutes) {
            $setArgs.Add('--advertise-routes=')
        } elseif ($advertiseRoutesMismatch) {
            $setArgs.Add("--advertise-routes=$($desiredRoutes -join ',')")
        }

        Write-Log "Updating Tailscale preferences: tailscale $($setArgs -join ' ')"
        $setResult = Invoke-TailscaleCli -TailscaleExe $tailscaleExe -Arguments ($setArgs.ToArray())
        if ($setResult.ExitCode -ne 0) {
            throw "tailscale set failed (Exit Code: $($setResult.ExitCode)): $($setResult.Output)"
        }
        Write-Log "Tailscale preferences updated successfully."
    }

    # -------------------------------------------------------------------------
    # 6. Final Verification
    # -------------------------------------------------------------------------
    $finalStatusResult = Invoke-TailscaleCli -TailscaleExe $tailscaleExe -Arguments @('status', '--json')
    if ($finalStatusResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($finalStatusResult.Output)) {
        throw "Failed to retrieve final Tailscale status: $($finalStatusResult.Output)"
    }

    $finalStatus = $finalStatusResult.Output | ConvertFrom-Json
    if ($finalStatus.BackendState -ne 'Running') {
        throw "Tailscale is not in Running state after configuration (Current state: $($finalStatus.BackendState))."
    }

    $tailscaleIps = if ($finalStatus.TailscaleIPs) { ($finalStatus.TailscaleIPs -join ', ') } else { 'N/A' }
    $dnsName = if ($finalStatus.Self -and $finalStatus.Self.DNSName) { $finalStatus.Self.DNSName.TrimEnd('.') } else { $env:COMPUTERNAME }
    Write-Log "Tailscale is active and running. Node: $dnsName | Tailscale IPs: $tailscaleIps"

    if ($isSubnetRouter) {
        Write-Log "Subnet routes advertised ($($desiredRoutes -join ', ')). Ensure these routes are approved in the Tailscale Admin Console or via ACL autoApprovers."
    }

    exit 0
} catch {
    Write-Log "$_" -Level ERROR
    exit 1
}
