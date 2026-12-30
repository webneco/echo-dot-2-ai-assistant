# Home Assistant in Docker Desktop. An existing container is only read, never changed.

$script:HaImage = 'ghcr.io/home-assistant/home-assistant:stable'
$script:HaContainerName = 'homeassistant'
$script:HaVolumeName = 'homeassistant_config'

function Invoke-Docker {
    # Every call to Docker goes through here, so the tests can replace it.
    param([string[]]$Arguments, [int]$TimeoutSeconds = 60)
    $docker = Find-Tool 'docker'
    if (-not $docker) { return [pscustomobject]@{ ExitCode = -1; Output = ''; ErrorText = 'Docker is not installed.' } }
    return (Invoke-Program $docker $Arguments $TimeoutSeconds)
}

function Test-DockerRunning {
    $result = Invoke-Docker @('info', '--format', '{{.ServerVersion}}') 30
    return ($result.ExitCode -eq 0 -and $result.Output -match '^\d')
}

function ConvertFrom-PortText {
    # "0.0.0.0:8123->8123/tcp, [::]:8123->8123/tcp" gives the port on the PC and whether only this PC can use it.
    param([string]$Text)
    $found = [regex]::Matches($Text, '(?<host>\S+):(?<port>\d+)->8123/tcp')
    if ($found.Count -eq 0) { return $null }
    $hosts = @($found | ForEach-Object { $_.Groups['host'].Value })
    $open = @($hosts | Where-Object { $_ -ne '127.0.0.1' -and $_ -ne '[::1]' })
    return [pscustomobject]@{ Port = [int]$found[0].Groups['port'].Value; OnlyThisPc = ($open.Count -eq 0) }
}

function Find-HaContainer {
    # Returns the Home Assistant container, a running one first, or $null. Reads only.
    $result = Invoke-Docker @('ps', '-a', '--no-trunc', '--format', '{{json .}}')
    if ($result.ExitCode -ne 0) { return $null }
    $containers = foreach ($line in ($result.Output -split "`r?`n")) {
        if (-not $line.Trim()) { continue }
        $item = $line | ConvertFrom-Json
        $isHa = $item.Image -match '(home-assistant/home-assistant|homeassistant/home-assistant|linuxserver/homeassistant)' -or
            $item.Names -match '^(homeassistant|home-assistant)$'
        if (-not $isHa) { continue }
        [pscustomobject]@{ Id = $item.ID; Name = $item.Names; State = $item.State; Ports = [string]$item.Ports }
    }
    $containers = @($containers | Sort-Object { $_.State -ne 'running' })
    if ($containers.Count -eq 0) { return $null }
    $best = $containers[0]
    $network = ''
    $restart = ''
    $details = Invoke-Docker @('inspect', '--format', '{{.HostConfig.NetworkMode}}|{{.HostConfig.RestartPolicy.Name}}', $best.Id)
    if ($details.ExitCode -eq 0 -and $details.Output -match '^([^|]*)\|(.*)$') { $network = $Matches[1]; $restart = $Matches[2] }
    $published = ConvertFrom-PortText $best.Ports
    $port = 0
    $onlyThisPc = $false
    if ($published) { $port = $published.Port; $onlyThisPc = $published.OnlyThisPc }
    return [pscustomobject]@{
        Id = $best.Id; Name = $best.Name; Running = ($best.State -eq 'running'); Port = $port
        OnlyThisPc = $onlyThisPc; Network = $network; Restart = $restart; Count = $containers.Count
    }
}

function Get-HaRunArguments {
    # Port mapping on purpose. Host networking left localhost:8123 unreachable on Docker Desktop for Windows.
    return @('run', '-d', '--name', $script:HaContainerName, '--restart', 'unless-stopped', '--stop-timeout', '60',
        '-p', '8123:8123', '-v', "$($script:HaVolumeName):/config", $script:HaImage)
}

function Start-NewHaContainer {
    $arguments = Get-HaRunArguments
    if ($script:IsDryRun) { Write-Would "run: docker $($arguments -join ' ')"; return $true }
    Write-Info 'Downloading and starting Home Assistant. The first time this can take several minutes.'
    $result = Invoke-Docker $arguments 1800
    if ($result.ExitCode -ne 0) { Write-Bad "Docker said: $($result.ErrorText)"; return $false }
    return $true
}
