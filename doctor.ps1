<#
.SYNOPSIS
    Finds out why the Echo does not answer. Reads only and changes nothing.
.DESCRIPTION
    Checks Docker, Home Assistant, the network, the Windows firewall, the Echo and the voice assistant, and says for
    each problem in one line what is wrong and how to fix it. The access token is typed as hidden input and is never
    written or shown.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\doctor.ps1 -EchoIp ECHO-IP
#>
[CmdletBinding()]
param(
    # IP address of the Echo. Without it, the Echo is checked only through Home Assistant.
    [string]$EchoIp = '',
    # Do not ask for an access token. Skips the checks inside Home Assistant.
    [switch]$NoToken
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')
. (Join-Path $PSScriptRoot 'lib\Network.ps1')
. (Join-Path $PSScriptRoot 'lib\Docker.ps1')
. (Join-Path $PSScriptRoot 'lib\HomeAssistant.ps1')
. (Join-Path $PSScriptRoot 'lib\Assist.ps1')
. (Join-Path $PSScriptRoot 'lib\Doctor.ps1')

$script:Problems = 0

function Show-Findings {
    param([object[]]$Findings)
    foreach ($finding in $Findings) {
        if (-not $finding) { continue }
        $line = $finding.Text
        if ($finding.Fix) { $line = "$line Fix: $($finding.Fix)" }
        switch ($finding.State) {
            'Ok' { Write-Good $line }
            'Problem' { Write-Bad $line; $script:Problems++ }
            'Note' { Write-Warn $line }
            'Skipped' { Write-Info "[--] $line" }
        }
    }
}

function Invoke-Checks {
    # One failed check must not stop the others.
    param([string]$Name, [scriptblock]$Checks)
    try { Show-Findings @(& $Checks) }
    catch { Show-Findings @(New-Finding 'Skipped' "$Name could not be checked: $($_.Exception.Message)") }
}

if ($EchoIp -and -not (Test-IPv4 $EchoIp)) { Write-Host "'$EchoIp' is not an IP address."; exit 2 }

Write-Host 'Echo Dot 2 AI Assistant: doctor (reads only, changes nothing)' -ForegroundColor Cyan

Write-Title 'Docker and Home Assistant'
$running = Test-DockerRunning
$container = $null
if ($running) { $container = Find-HaContainer }
$port = 8123
if ($container -and $container.Port) { $port = $container.Port }
$answersHere = Test-HaAnswers "http://127.0.0.1:$port"
Invoke-Checks 'Docker' { Get-DockerFindings $running $container $answersHere }

Write-Title 'Network and firewall'
$adapter = $null
try { $adapter = Select-LanAdapter @(Get-NetworkCandidates) } catch { }
$lanUrl = ''
$answersOnLan = $false
if ($adapter) { $lanUrl = "http://$($adapter.Address):$port"; $answersOnLan = Test-HaAnswers $lanUrl }
Invoke-Checks 'The network' { Get-LanFindings $adapter $port $answersHere $answersOnLan }
Invoke-Checks 'The firewall' {
    $category = 'Private'
    if ($adapter -and $adapter.Category -ne 'Unknown') { $category = $adapter.Category }
    Get-FirewallFindings (Get-FirewallVerdict (Get-FirewallSnapshot $port $category) $port) $port $category
}
Invoke-Checks 'The sleep setting' { Get-SleepFindings (Get-SleepMinutes) }

Write-Title 'Echo'
Invoke-Checks 'The Echo' {
    $echoAnswers = $false
    if ($EchoIp) { $echoAnswers = Test-TcpPort $EchoIp 26053 }
    Get-EchoFindings $EchoIp $echoAnswers
}

Write-Title 'Voice assistant'
$token = $null
if ($answersHere -and -not $NoToken) {
    Write-Info "To check the assistant too, create a token at http://localhost:$port/profile/security"
    $token = Read-Secret 'Access token (hidden, Enter to skip)'
}
if ($null -eq $token) { Show-Findings @(New-Finding 'Skipped' 'The settings inside Home Assistant were not checked.') }
else {
    $client = New-HaClient "http://127.0.0.1:$port" $token -ReadOnly
    try {
        if ((Test-HaToken $client) -eq 'Ok') { Invoke-Checks 'Home Assistant' { Get-HaFindings $client $lanUrl } }
        else { Show-Findings @(New-Finding 'Skipped' 'The token was not accepted, or its user is not an administrator.' 'Create a new token with an administrator account.') }
    } finally { Close-HaClient $client }
}

Write-Host ''
if ($script:Problems -eq 0) { Write-Host 'No problems found.' -ForegroundColor Green; exit 0 }
Write-Host "$($script:Problems) problem(s) found. More help: docs/TROUBLESHOOTING.md" -ForegroundColor Yellow
exit 1
