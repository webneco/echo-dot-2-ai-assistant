# The PC's real home network address, port checks and the Windows firewall.
# Reading is kept apart from deciding, so the decisions can be tested with made-up data.

$script:VirtualAdapterPattern = 'Hyper-V|vEthernet|WSL|Docker|VirtualBox|VMware|Loopback|TAP-|\bTUN\b|Wintun|WireGuard|' +
    'OpenVPN|NordLynx|Tailscale|ZeroTier|VPN|AnyConnect|Fortinet|PANGP|GlobalProtect|Juniper|Check Point|Cloudflare|' +
    'Bluetooth|WAN Miniport|Wi-Fi Direct|Teredo|6to4'

function Get-NetworkCandidates {
    # Every adapter that has a default gateway for IPv4. Reads only.
    $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    foreach ($route in $routes) {
        $index = $route.InterfaceIndex
        $adapter = Get-NetAdapter -InterfaceIndex $index -ErrorAction SilentlyContinue
        $interface = Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $address = Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.AddressState -eq 'Preferred' } | Select-Object -First 1
        $network = Get-NetConnectionProfile -InterfaceIndex $index -ErrorAction SilentlyContinue | Select-Object -First 1
        $interfaceMetric = 0
        if ($interface) { $interfaceMetric = [int]$interface.InterfaceMetric }
        [pscustomobject]@{
            Name        = [string]$route.InterfaceAlias
            Description = [string](Get-Prop $adapter 'InterfaceDescription' '')
            IsVirtual   = [bool](Get-Prop $adapter 'Virtual' $false)
            HasAdapter  = ($null -ne $adapter)
            Address     = [string](Get-Prop $address 'IPAddress' '')
            Metric      = [int]$route.RouteMetric + $interfaceMetric
            IsDhcp      = ([string](Get-Prop $address 'PrefixOrigin' '') -eq 'Dhcp')
            Category    = [string](Get-Prop $network 'NetworkCategory' 'Unknown')
        }
    }
}

function Select-LanAdapter {
    # Picks the adapter that goes to the router. Skips WSL, Hyper-V, Docker and VPN adapters.
    param([object[]]$Candidates)
    $real = @($Candidates | Where-Object {
            $_ -and $_.HasAdapter -and -not $_.IsVirtual -and
            (Test-IPv4 $_.Address) -and $_.Address -notlike '169.254.*' -and
            $_.Description -notmatch $script:VirtualAdapterPattern -and
            $_.Name -notmatch $script:VirtualAdapterPattern
        } | Sort-Object Metric)
    if ($real.Count -eq 0) { return $null }
    return $real[0]
}

function Test-TcpPort {
    param([string]$Address, [int]$Port, [int]$TimeoutMilliseconds = 3000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $pending = $client.BeginConnect($Address, $Port, $null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne($TimeoutMilliseconds)) { return $false }
        $client.EndConnect($pending)
        return $true
    } catch { return $false }
    finally { $client.Close() }
}

# --- firewall ---------------------------------------------------------------
# The COM interface is used because Get-NetFirewallPortFilter hides part of the rules from a normal user.

$script:ProfileBits = @{ DomainAuthenticated = 1; Private = 2; Public = 4 }

function Get-OtherFirewall {
    # The name of an active firewall from another maker, or an empty text. Such a firewall decides instead of Windows.
    param([object[]]$Products)
    foreach ($product in $Products) {
        if ($product -and ([int64]$product.productState -band 0x1000)) { return [string]$product.displayName }
    }
    return ''
}

function Get-FirewallSnapshot {
    # Reads only. Needs no administrator rights.
    param([int]$Port, [string]$Category)
    $policy = New-Object -ComObject HNetCfg.FwPolicy2
    $bit = $script:ProfileBits[$Category]
    if (-not $bit) { $bit = 4 }
    $programs = @()
    try {
        foreach ($connection in @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)) {
            $path = (Get-Process -Id $connection.OwningProcess -ErrorAction SilentlyContinue).Path
            if ($path) { $programs += $path }
        }
    } catch { }
    $rules = foreach ($rule in $policy.Rules) {
        if (-not $rule.Enabled -or $rule.Direction -ne 1) { continue }
        [pscustomobject]@{
            Name            = [string]$rule.Name
            Allow           = ($rule.Action -eq 1)
            Protocol        = [int]$rule.Protocol
            LocalPorts      = [string]$rule.LocalPorts
            Program         = [Environment]::ExpandEnvironmentVariables([string]$rule.ApplicationName)
            Service         = [string]$rule.serviceName
            # Rules for a Windows Store app have a package or an owner. They let in that app only.
            Package         = [string](Get-ComText $rule 'LocalAppPackageId') + [string](Get-ComText $rule 'LocalUserOwner')
            RemoteAddresses = [string]$rule.RemoteAddresses
            Profiles        = [int]$rule.Profiles
        }
    }
    $products = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName FirewallProduct -ErrorAction SilentlyContinue)
    return [pscustomobject]@{
        Other      = Get-OtherFirewall $products
        Enabled    = [bool]$policy.FirewallEnabled($bit)
        BlockAll   = [bool]$policy.BlockAllInboundTraffic($bit)
        ProfileBit = $bit
        Programs   = @($programs | Select-Object -Unique)
        Rules      = @($rules)
    }
}

function Get-ComText {
    param($Object, [string]$Name)
    try { return $Object.$Name } catch { return '' }
}

function Test-PortInList {
    param([string]$List, [int]$Port)
    if (-not $List -or $List -eq '*') { return $true }
    foreach ($item in $List.Split(',')) {
        $item = $item.Trim()
        if ($item -match '^\d+$' -and [int]$item -eq $Port) { return $true }
        if ($item -match '^(\d+)-(\d+)$' -and $Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { return $true }
    }
    return $false
}

function Get-FirewallVerdict {
    # Returns Open, Off, Closed, Blocked, BlockAll or Other, and the rule or the other firewall that decided it.
    # In Windows a block rule beats every allow rule.
    param($Snapshot, [int]$Port)
    $result = [pscustomobject]@{ State = 'Closed'; Rule = '' }
    if ($Snapshot.Other) { $result.State = 'Other'; $result.Rule = $Snapshot.Other; return $result }
    if (-not $Snapshot.Enabled) { $result.State = 'Off'; return $result }
    if ($Snapshot.BlockAll) { $result.State = 'BlockAll'; return $result }
    foreach ($rule in $Snapshot.Rules) {
        if (($rule.Profiles -band $Snapshot.ProfileBit) -eq 0) { continue }
        if ($rule.Protocol -ne 6 -and $rule.Protocol -ne 256) { continue }
        if ($rule.Service -or $rule.Package) { continue }
        if (-not (Test-PortInList $rule.LocalPorts $Port)) { continue }
        if ($rule.RemoteAddresses -and $rule.RemoteAddresses -ne '*' -and $rule.RemoteAddresses -notmatch 'LocalSubnet') { continue }
        if ($rule.Program) {
            $isDocker = $rule.Program -match '\\com\.docker\.backend\.exe$'
            if (-not $isDocker -and $Snapshot.Programs -notcontains $rule.Program) { continue }
        }
        if (-not $rule.Allow) { $result.State = 'Blocked'; $result.Rule = $rule.Name; return $result }
        $result.State = 'Open'
        $result.Rule = $rule.Name
    }
    return $result
}

function Get-FirewallRuleCommand {
    param([int]$Port)
    return "New-NetFirewallRule -DisplayName 'Home Assistant $Port (private networks)' -Direction Inbound " +
        "-Protocol TCP -LocalPort $Port -Action Allow -Profile Private"
}

function Add-PrivateFirewallRule {
    # Call this only after the user said yes. Private networks only.
    param([int]$Port)
    $command = Get-FirewallRuleCommand $Port
    if ($script:IsDryRun) { Write-Would "run as administrator: $command"; return $true }
    try {
        if (Test-Administrator) { [void](Invoke-Expression "$command -ErrorAction Stop"); return $true }
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(
                "try { $command -ErrorAction Stop } catch { exit 1 }"))
        $process = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden `
            -ArgumentList "-NoProfile -EncodedCommand $encoded"
        return ($process.ExitCode -eq 0)
    } catch { return $false }
}
