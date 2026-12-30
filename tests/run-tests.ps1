<#
.SYNOPSIS
    Runs all tests. Needs only Windows PowerShell 5.1.
.DESCRIPTION
    Home Assistant is a mock on localhost. Docker, the Echo and every question are replaced, so your real setup is not
    touched. The dry run of setup.ps1 at the end only reads: it lists containers, network adapters and firewall rules.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
#>
param(
    # Unit runs everything but the dry run. The two parts can run at the same time.
    [ValidateSet('All', 'Unit', 'DryRun')]
    [string]$Part = 'All'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
foreach ($file in 'Common', 'Network', 'Docker', 'HomeAssistant', 'Assist', 'Doctor') { . (Join-Path $root "lib\$file.ps1") }
. (Join-Path $PSScriptRoot 'MockHomeAssistant.ps1')

# The step functions of setup.ps1, without running the setup itself.
$parsed = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'setup.ps1'), [ref]$null, [ref]$null)
foreach ($function in $parsed.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}

$script:PollMilliseconds = 50
$script:Passed = 0
$script:Failed = 0
$script:Printed = New-Object Collections.ArrayList
$script:Secrets = New-Object Collections.Queue
$script:Answers = New-Object Collections.Queue
$script:Choices = @{}
$script:DockerCalls = New-Object Collections.ArrayList
$script:DockerPs = ''
$script:DockerInspect = 'bridge|unless-stopped'

# --- replacements -----------------------------------------------------------

function Write-Host { param([Parameter(Position = 0)]$Object = '', $ForegroundColor) [void]$script:Printed.Add([string]$Object) }
function Read-Secret { param([string]$Question) if ($script:Secrets.Count -eq 0) { return $null }; $next = $script:Secrets.Dequeue(); if ($next) { return (ConvertTo-Secret $next) }; return $null }
function Read-Answer { param([string]$Question, [string]$Default = '') if ($script:Answers.Count -eq 0) { return $Default }; return $script:Answers.Dequeue() }
function Confirm-Choice { param([string]$Question, [bool]$Default = $true) foreach ($key in $script:Choices.Keys) { if ($Question -like $key) { return $script:Choices[$key] } }; return $Default }
function Wait-Enter { param([string]$Text) }
function Invoke-Docker {
    param([string[]]$Arguments, [int]$TimeoutSeconds)
    [void]$script:DockerCalls.Add($Arguments -join ' ')
    $output = ''
    if ($Arguments[0] -eq 'ps') { $output = $script:DockerPs }
    if ($Arguments[0] -eq 'inspect') { $output = $script:DockerInspect }
    return [pscustomobject]@{ ExitCode = 0; Output = $output; ErrorText = '' }
}
function Test-TcpPort { param([string]$Address, [int]$Port, [int]$TimeoutMilliseconds) return $true }

# --- a very small test runner -----------------------------------------------

function Test-Case {
    param([string]$Name, [scriptblock]$Body, [string]$In = 'Unit')
    if ($Part -ne 'All' -and $Part -ne $In) { return }
    $script:Printed.Clear(); $script:Secrets.Clear(); $script:Answers.Clear(); $script:Choices = @{}
    $script:DockerCalls.Clear(); $script:DockerPs = ''; $script:DockerInspect = 'bridge|unless-stopped'
    $DryRun = $false; $script:IsDryRun = $false; $script:HaPort = 8123
    try { & $Body; $script:Passed++; Microsoft.PowerShell.Utility\Write-Host "  pass  $Name" -ForegroundColor Green }
    catch { $script:Failed++; Microsoft.PowerShell.Utility\Write-Host "  FAIL  $Name`n        $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" -ForegroundColor Red }
}
function Assert-Equal { param($Actual, $Expected, [string]$What = 'value') if ($Actual -ne $Expected) { throw "$What is '$Actual', expected '$Expected'" } }
function Assert-True { param($Value, [string]$What) if (-not $Value) { throw "Not true: $What" } }
function Assert-Throws { param([scriptblock]$Body, [string]$Like) try { & $Body } catch { if ($_.Exception.Message -like $Like) { return }; throw "Threw '$($_.Exception.Message)', expected '$Like'" }; throw "Did not throw '$Like'" }
function Write-Section { param([string]$Text) Microsoft.PowerShell.Utility\Write-Host "`n$Text" -ForegroundColor Cyan }

function Use-Mock {
    # Runs a test with a fresh pretend Home Assistant and a client for it.
    param([scriptblock]$Body, [switch]$ReadOnly)
    $mock = Start-MockHa
    $client = New-HaClient $mock.Url (ConvertTo-Secret $mock.State.Token) -ReadOnly:$ReadOnly
    try {
        & $Body $mock $client
        $crash = @($mock.State.Calls | Where-Object { $_ -like 'MOCK ERROR*' })
        if ($crash.Count) { throw "The mock failed: $($crash[0])" }
    } finally { Close-HaClient $client; Stop-MockHa $mock }
}
function Get-Preferred { param($Mock) return @($Mock.State.Pipelines | Where-Object { $_.id -eq $Mock.State.Preferred })[0] }

# Addresses for documentation only (RFC 5737). They belong to nobody.
$lan = 'http://192.0.2.10:8123'
$echo = '192.0.2.20'

# --- files ------------------------------------------------------------------

Write-Section 'Files'
$allFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object { $_.FullName -notmatch '\\(\.git|\.state|upstream|downloads)\\' })
$textFiles = @($allFiles | Where-Object { $_.Extension -ne '.png' })

Test-Case 'every script parses without errors' {
    foreach ($file in $allFiles | Where-Object { $_.Extension -eq '.ps1' }) {
        $problems = $null
        [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$problems)
        if ($problems.Count) { throw "$($file.Name): $($problems[0].Message) (line $($problems[0].Extent.StartLineNumber))" }
    }
}
Test-Case 'files are plain ASCII, so there are no em dashes and PowerShell 5.1 reads them right' {
    foreach ($file in $textFiles) {
        $lineNumber = 0
        foreach ($line in [IO.File]::ReadAllLines($file.FullName, [Text.Encoding]::UTF8)) {
            $lineNumber++
            if ($line -match '[^\x09\x20-\x7E]') { throw "$($file.Name) line $lineNumber has a special character" }
        }
    }
}
Test-Case 'no private data: home IP addresses, MAC addresses, keys or user folders' {
    foreach ($file in $textFiles) {
        $text = [IO.File]::ReadAllText($file.FullName)
        if ($text -match '\b(192\.168|10\.\d{1,3})\.\d{1,3}\.\d{1,3}\b') { throw "$($file.Name): $($Matches[0])" }
        if ($text -match '\b([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b') { throw "$($file.Name) has a MAC address" }
        if ($text -match 'AIza[0-9A-Za-z_-]{30}|sk-ant-[0-9A-Za-z_-]{10}|eyJ[0-9A-Za-z_-]{20}') { throw "$($file.Name) has something that looks like a key" }
        if ($text -match '[A-Za-z]:\\Users\\[A-Za-z]') { throw "$($file.Name) has a user folder" }
    }
}
Test-Case 'the project never runs adb and never automates the unlock' {
    foreach ($file in $allFiles | Where-Object { $_.Extension -eq '.ps1' -and $_.DirectoryName -notlike '*\tests' }) {
        $tree = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
        foreach ($command in $tree.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true)) {
            if ([string]$command.GetCommandName() -match '^(adb|uvx|uv|firebreak|fastboot)(\.exe)?$') { throw "$($file.Name): $($command.Extent.Text)" }
        }
    }
}

Test-Case 'links inside the documents lead somewhere' {
    foreach ($file in $allFiles | Where-Object { $_.Extension -eq '.md' }) {
        foreach ($link in [regex]::Matches([IO.File]::ReadAllText($file.FullName), '\]\((?<target>[^)\s]+)\)|\b(src|srcset|href)="(?<target>[^"\s]+)"')) {
            $target = $link.Groups['target'].Value
            if ($target -match '^https://') { continue }
            $path, $anchor = $target -split '#', 2
            $linked = $file.FullName
            if ($path) { $linked = Join-Path $file.DirectoryName $path }
            if (-not (Test-Path -LiteralPath $linked)) { throw "$($file.Name): $target" }
            if ($anchor) {
                $anchors = @([IO.File]::ReadAllLines($linked) | Where-Object { $_ -match '^#+ ' } | ForEach-Object { (($_ -replace '^#+ ', '').ToLower() -replace '[^a-z0-9 _-]', '') -replace ' ', '-' })
                if ($anchors -notcontains $anchor) { throw "$($file.Name): $target has no such heading" }
            }
        }
    }
}

# --- network ----------------------------------------------------------------

Write-Section 'Network'
function New-Adapter {
    param([string]$Name, [string]$Description, [string]$Address, [int]$Metric, [bool]$IsVirtual = $false)
    return [pscustomobject]@{ Name = $Name; Description = $Description; IsVirtual = $IsVirtual; HasAdapter = $true; Address = $Address; Metric = $Metric; IsDhcp = $true; Category = 'Private' }
}
Test-Case 'the Wi-Fi adapter wins over WSL, Hyper-V, Docker and VPN, even when those have a better metric' {
    $picked = Select-LanAdapter @(
        New-Adapter 'vEthernet (WSL)' 'Hyper-V Virtual Ethernet Adapter' '198.51.100.1' 1
        New-Adapter 'My VPN' 'WireGuard Tunnel' '198.51.100.2' 2
        New-Adapter 'Work' 'TAP-Windows Adapter V9' '198.51.100.3' 3
        New-Adapter 'DockerNAT' 'Some adapter' '198.51.100.4' 4
        New-Adapter 'Odd' 'Unknown brand' '198.51.100.5' 5 $true
        New-Adapter 'Wi-Fi' 'Some Wi-Fi 6 Adapter' '192.0.2.10' 50
    )
    Assert-Equal $picked.Address '192.0.2.10'
}
Test-Case 'cable wins over Wi-Fi when Windows prefers it' {
    Assert-Equal (Select-LanAdapter @((New-Adapter 'Wi-Fi' 'Wi-Fi card' '192.0.2.10' 50), (New-Adapter 'Ethernet' 'PCIe GbE' '192.0.2.11' 25))).Address '192.0.2.11'
}
Test-Case 'nothing is guessed when there is no real adapter or no address' {
    Assert-True ($null -eq (Select-LanAdapter @((New-Adapter 'vEthernet' 'Hyper-V' '198.51.100.1' 1), (New-Adapter 'Wi-Fi' 'Wi-Fi card' '169.254.3.4' 5)))) 'no adapter'
    Assert-True ($null -eq (Select-LanAdapter @())) 'empty list'
}
Test-Case 'IP addresses and language codes are checked' {
    Assert-True (Test-IPv4 '192.0.2.1') 'good address'
    foreach ($bad in '192.0.2.256', '192.0.2', 'echo', '') { Assert-True (-not (Test-IPv4 $bad)) "bad address '$bad'" }
    foreach ($good in 'en-IN', 'hi-IN', 'de') { Assert-True (Test-LanguageTag $good) $good }
    foreach ($bad in 'EN-in', 'english', 'en_IN', '') { Assert-True (-not (Test-LanguageTag $bad)) "bad language '$bad'" }
}

function New-Rule {
    param([bool]$Allow, [string]$Ports = '*', [string]$Program = '', [int]$Profiles = 2, [int]$Protocol = 6, [string]$Remote = '*')
    return [pscustomobject]@{ Name = "rule $Allow $Ports"; Allow = $Allow; Protocol = $Protocol; LocalPorts = $Ports; Program = $Program; Service = ''; Package = ''; RemoteAddresses = $Remote; Profiles = $Profiles }
}
function Get-Verdict { param([object[]]$Rules, [bool]$Enabled = $true) return (Get-FirewallVerdict ([pscustomobject]@{ Other = ''; Enabled = $Enabled; BlockAll = $false; ProfileBit = 2; Programs = @('C:\apps\listener.exe'); Rules = $Rules }) 8123).State }
Test-Case 'firewall: port rules, ranges and the Docker program rule count' {
    Assert-Equal (Get-Verdict @(New-Rule $true '8123')) 'Open'
    Assert-Equal (Get-Verdict @(New-Rule $true '80,8000-9000')) 'Open'
    Assert-Equal (Get-Verdict @(New-Rule $true '*' 'C:\Program Files\Docker\com.docker.backend.exe')) 'Open'
    Assert-Equal (Get-Verdict @(New-Rule $true '*' 'C:\apps\listener.exe')) 'Open'
    Assert-Equal (Get-Verdict @() $false) 'Off'
}
Test-Case 'firewall: other ports, programs, networks and UDP do not count' {
    Assert-Equal (Get-Verdict @((New-Rule $true '443'), (New-Rule $true '*' 'C:\apps\game.exe'), (New-Rule $true '8123' '' 4), (New-Rule $true '8123' '' 2 17), (New-Rule $true '8123' '' 2 6 '198.51.100.9'))) 'Closed'
}
Test-Case 'firewall: rules for one Windows app or for the System program do not count' {
    $app = New-Rule $true
    $app.Package = 'S-1-5-18'
    Assert-Equal (Get-Verdict @($app, (New-Rule $true '*' 'System'))) 'Closed'
}
Test-Case 'firewall: an active firewall of another maker is named, and no Windows rule is judged or added' {
    Assert-Equal (Get-OtherFirewall @([pscustomobject]@{ displayName = 'Some Firewall'; productState = 0x41000 })) 'Some Firewall'
    Assert-Equal (Get-OtherFirewall @([pscustomobject]@{ displayName = 'Some Firewall'; productState = 0x40000 })) ''
    Assert-Equal (Get-OtherFirewall @()) ''
    function Get-NetworkCandidates { return (New-Adapter 'Wi-Fi' 'Wi-Fi card' '192.0.2.10' 50) }
    function Test-HaAnswers { return $true }
    function Get-FirewallSnapshot { return [pscustomobject]@{ Other = 'Some Firewall'; Enabled = $true; BlockAll = $false; ProfileBit = 2; Programs = @(); Rules = @() } }
    function Add-PrivateFirewallRule { throw 'a rule was added' }
    Invoke-StepNetwork
    Assert-True (($script:Printed -join "`n") -match 'Some Firewall decides here') 'message'
}
Test-Case 'firewall: a rule is added only after a yes' {
    $script:Added = 0
    function Get-NetworkCandidates { return (New-Adapter 'Wi-Fi' 'Wi-Fi card' '192.0.2.10' 50) }
    function Test-HaAnswers { return $true }
    function Get-FirewallSnapshot { return [pscustomobject]@{ Other = ''; Enabled = $true; BlockAll = $false; ProfileBit = 2; Programs = @(); Rules = @() } }
    function Add-PrivateFirewallRule { $script:Added++; return $true }
    $script:Choices['Add a rule*'] = $false
    Invoke-StepNetwork
    Assert-Equal $script:Added 0 'after a no'
    $script:Choices['Add a rule*'] = $true
    Invoke-StepNetwork
    Assert-Equal $script:Added 1 'after a yes'
}
Test-Case 'firewall: a public network is a problem only when the port is closed there' {
    $closed = @(Get-FirewallFindings ([pscustomobject]@{ State = 'Closed'; Rule = '' }) 8123 'Public')
    Assert-Equal (($closed | ForEach-Object { $_.State }) -join ',') 'Problem'
    $open = @(Get-FirewallFindings ([pscustomobject]@{ State = 'Open'; Rule = 'x' }) 8123 'Public')
    Assert-Equal (($open | ForEach-Object { $_.State }) -join ',') 'Note,Ok'
}
Test-Case 'firewall: a block rule beats an allow rule' {
    Assert-Equal (Get-Verdict @((New-Rule $true '8123'), (New-Rule $false '*' 'C:\Program Files\Docker\com.docker.backend.exe'))) 'Blocked'
}
Test-Case 'firewall: the rule to add is for private networks only' {
    $command = Get-FirewallRuleCommand 8123
    Assert-True ($command -match '-Profile Private$' -and $command -notmatch 'Public|Any') $command
}

# --- Docker -----------------------------------------------------------------

Write-Section 'Docker'
Test-Case 'a new container uses port mapping, a named volume and unless-stopped, never host networking' {
    $text = (Get-HaRunArguments) -join ' '
    Assert-True ($text -like '*-p 8123:8123*') 'port mapping'
    Assert-True ($text -match '-v [a-z_]+:/config') 'named volume'
    Assert-True ($text -like '*--restart unless-stopped*') 'restart policy'
    Assert-True ($text -notmatch 'network|privileged') 'no host network'
}
Test-Case 'an existing container is found and only read' {
    $script:DockerPs = '{"ID":"aaa","Image":"redis","Names":"cache","State":"running","Ports":""}' + "`n" +
        '{"ID":"bbb","Image":"ghcr.io/home-assistant/home-assistant:stable","Names":"my-ha","State":"running","Ports":"0.0.0.0:9000->8123/tcp, [::]:9000->8123/tcp"}'
    $found = Find-HaContainer
    Assert-Equal $found.Name 'my-ha'
    Assert-Equal $found.Port 9000
    Assert-Equal $found.OnlyThisPc $false
    foreach ($call in $script:DockerCalls) { Assert-True ($call -match '^(ps|inspect) ') "only reads: $call" }
}
Test-Case 'step 4 uses an existing container and starts none' {
    $mock = Start-MockHa
    try {
        $script:DockerPs = "{`"ID`":`"bbb`",`"Image`":`"homeassistant/home-assistant`",`"Names`":`"my-ha`",`"State`":`"running`",`"Ports`":`"0.0.0.0:$($mock.Port)->8123/tcp`"}"
        function Test-HaAnswers { param([string]$BaseUrl) return ($BaseUrl -like "*:$($mock.Port)") }
        function Test-HaNeedsAccount { param([string]$BaseUrl) return $false }
        Invoke-StepDocker
        Assert-Equal $script:HaPort $mock.Port 'port'
        foreach ($call in $script:DockerCalls) { Assert-True ($call -match '^(ps|inspect) ') "only reads: $call" }
    } finally { Stop-MockHa $mock }
}
Test-Case 'step 4 makes one container when there is none' {
    $script:Tries = 0
    function Test-HaAnswers { param([string]$BaseUrl) $script:Tries++; return ($script:Tries -gt 1) }
    function Test-HaNeedsAccount { param([string]$BaseUrl) return $false }
    function Test-TcpPort { return $false }
    Invoke-StepDocker
    Assert-Equal @($script:DockerCalls | Where-Object { $_ -like 'run *' }).Count 1 'docker run calls'
}

# --- the unlock is guided only ----------------------------------------------

Write-Section 'Unlock'
Test-Case 'another model number stops the setup' {
    $script:Answers.Enqueue('C78MP8')
    Assert-Throws { Invoke-StepUnlock } '*Only the Echo Dot 2nd gen*'
}
Test-Case 'RS03QR shows the warnings and the firebreak command, and waits for a yes' {
    $script:FirebreakUrl = 'https://github.com/bboe/firebreak'
    $script:Answers.Enqueue('RS03QR')
    Assert-Throws { Invoke-StepUnlock } '*Run setup.ps1 again when the Echo is unlocked*'
    $text = $script:Printed -join "`n"
    Assert-True ($text -match 'brick' -and $text -match 'warranty') 'warnings'
    Assert-True ($text -match 'uvx --managed-python firebreak@latest unlock') 'command'
    Assert-True ($text -match '20 to 25 seconds') 'factory reset'
}
Test-Case 'Windows 11 25H2 and ARM get a warning' {
    function Get-WindowsFacts { return [pscustomobject]@{ Build = 26200; IsArm = $true } }
    $script:Answers.Enqueue('RS03QR')
    try { Invoke-StepUnlock } catch { }
    $text = $script:Printed -join "`n"
    Assert-True ($text -match '25H2' -and $text -match 'UsbDk' -and $text -match 'ARM') 'both warnings'
}

# --- Home Assistant ---------------------------------------------------------

Write-Section 'Home Assistant (mock)'
Test-Case 'token: good, wrong, not an administrator, no answer' {
    Use-Mock {
        param($mock, $client)
        Assert-Equal (Test-HaToken $client) 'Ok'
        $bad = New-HaClient $mock.Url (ConvertTo-Secret 'nonsense')
        Assert-Equal (Test-HaToken $bad) 'Wrong'
        $mock.State.IsAdmin = $false
        Assert-Equal (Test-HaToken $client) 'NotAdmin'
        $off = New-HaClient 'http://localhost:1' (ConvertTo-Secret 'x')
        Assert-Equal (Test-HaToken $off) 'NoAnswer'
    }
}
Test-Case 'a new Home Assistant without an account is noticed' {
    Use-Mock {
        param($mock, $client)
        Assert-True (Test-HaAnswers $mock.Url) 'answers'
        Assert-True (-not (Test-HaNeedsAccount $mock.Url)) 'has an account'
        $mock.State.Onboarded = $false
        Assert-True (Test-HaNeedsAccount $mock.Url) 'needs an account'
    }
}
Test-Case 'whole setup with Claude: address, keys, pipeline, preferred, Echo' {
    Use-Mock {
        param($mock, $client)
        $script:Secrets.Enqueue($mock.State.GeminiKey); $script:Secrets.Enqueue($mock.State.ClaudeKey)
        $report = Invoke-AssistSetup $client $lan $echo 'en-IN'
        Assert-Equal $mock.State.InternalUrl $lan 'internal URL'
        $p = Get-Preferred $mock
        Assert-Equal $p.name 'Echo Dot AI'
        Assert-Equal $p.stt_engine 'stt.google_ai_stt'
        Assert-Equal $p.stt_language 'en-IN'
        Assert-Equal $p.conversation_engine 'conversation.claude_conversation'
        Assert-Equal $p.tts_engine 'tts.google_translate_en_com'
        Assert-Equal $p.tts_language 'en-in'
        Assert-Equal $p.prefer_local_intents $true
        Assert-True ($report.EchoReady -and $report.UsesClaude) 'report'
        Assert-Equal $mock.State.Flows.Count 0 'open flows'
    }
}
Test-Case 'whole setup without a Claude key uses Gemini for answers, here in Hindi' {
    Use-Mock {
        param($mock, $client)
        $script:Secrets.Enqueue($mock.State.GeminiKey)
        $report = Invoke-AssistSetup $client $lan $echo 'hi-IN'
        $p = Get-Preferred $mock
        Assert-Equal $p.conversation_engine 'conversation.google_ai_conversation'
        Assert-Equal $p.tts_language 'hi'
        Assert-Equal $report.UsesClaude $false
    }
}
Test-Case 'a second run changes nothing twice and asks for no key' {
    Use-Mock {
        param($mock, $client)
        $script:Secrets.Enqueue($mock.State.GeminiKey); $script:Secrets.Enqueue($mock.State.ClaudeKey)
        [void](Invoke-AssistSetup $client $lan $echo 'en-IN')
        $entries = $mock.State.Entries.Count
        [void](Invoke-AssistSetup $client $lan $echo 'hi-IN')
        Assert-Equal $mock.State.Entries.Count $entries 'integrations'
        Assert-Equal $mock.State.Pipelines.Count 2 'pipelines'
        Assert-Equal (Get-Preferred $mock).language 'hi-IN' 'language'
    }
}
Test-Case 'keys and token never show up on screen' {
    Use-Mock {
        param($mock, $client)
        $script:Secrets.Enqueue('mock-wrong-key'); $script:Secrets.Enqueue($mock.State.GeminiKey); $script:Secrets.Enqueue($mock.State.ClaudeKey)
        [void](Invoke-AssistSetup $client $lan $echo 'en-IN')
        $text = $script:Printed -join "`n"
        Assert-True ($text -match 'key was not accepted') 'the wrong key was reported'
        foreach ($secret in 'mock-wrong-key', $mock.State.GeminiKey, $mock.State.ClaudeKey, $mock.State.Token) { Assert-True (-not $text.Contains($secret)) 'no secret on screen' }
        Assert-Equal $mock.State.Flows.Count 0 'open flows'
    }
}
Test-Case 'three wrong Gemini keys stop the setup and leave the pipeline alone' {
    Use-Mock {
        param($mock, $client)
        1..3 | ForEach-Object { $script:Secrets.Enqueue('wrong') }
        Assert-Throws { Invoke-AssistSetup $client $lan $echo 'en-IN' } '*Google Gemini is needed*'
        Assert-Equal $mock.State.Preferred 'pipeline0'
    }
}
Test-Case 'a language that Google Translate does not speak is refused' {
    Use-Mock {
        param($mock, $client)
        $script:Secrets.Enqueue($mock.State.GeminiKey)
        Assert-Throws { Invoke-AssistSetup $client $lan $echo 'xx-YY' } '*does not support the language xx-YY*'
    }
}
Test-Case 'an unavailable Echo is reloaded once and comes back' {
    Use-Mock {
        param($mock, $client)
        [void](Add-HaEcho $client $echo)
        $mock.State.EchoState = 'unavailable'
        Assert-True (Repair-HaEcho $client $mock.State.Entries[0].entry_id 1) 'repaired'
        Assert-Equal @($mock.State.Calls | Where-Object { $_ -like '*/reload' }).Count 1 'reloads'
    }
}
Test-Case 'an Echo that stays away is reported, not hidden' {
    Use-Mock {
        param($mock, $client)
        [void](Add-HaEcho $client $echo)
        $mock.State.EchoState = 'unavailable'; $mock.State.ReloadFixes = $false
        Assert-Equal (Repair-HaEcho $client $mock.State.Entries[0].entry_id 1) $false
        Assert-True (($script:Printed -join "`n") -match 'orange') 'hint about the ring'
    }
}
Test-Case 'an Echo that cannot be added gives a plain reason and leaves no open flow' {
    Use-Mock {
        param($mock, $client)
        $mock.State.EchoError = 'connection_error'
        Assert-Equal (Add-HaEcho $client $echo) ''
        $mock.State.EchoError = 'encryption_key'
        Assert-Equal (Add-HaEcho $client $echo) ''
        $text = $script:Printed -join "`n"
        Assert-True ($text -match 'could not connect to the Echo' -and $text -match 'already has a key') 'both reasons'
        Assert-Equal $mock.State.Flows.Count 0 'open flows'
    }
}
Test-Case 'an address you set yourself is changed only after a yes' {
    Use-Mock {
        param($mock, $client)
        $mock.State.InternalUrl = 'http://ha.example:8123'
        $script:Choices['Change it to*'] = $false
        Set-HaInternalUrl $client $lan
        Assert-Equal $mock.State.InternalUrl 'http://ha.example:8123'
    }
}

# --- doctor -----------------------------------------------------------------

Write-Section 'Doctor'
function Get-Problems { param([object[]]$Findings) return (@($Findings | Where-Object { $_.State -eq 'Problem' } | ForEach-Object { "$($_.Text) $($_.Fix)" }) -join "`n") }
Test-Case 'finds the empty address, the missing speech engines and the Echo that is away, and writes nothing' {
    Use-Mock -ReadOnly {
        param($mock, $client)
        $mock.State.ExternalUrl = $lan
        $mock.State.Pipelines[0].name = 'Gemini'
        [void]$mock.State.Entries.Add(@{ entry_id = 'e1'; domain = 'esphome'; title = 'Echo Dot 2 abc123'; source = 'user'; state = 'setup_retry' })
        $text = Get-Problems (Get-HaFindings $client $lan)
        Assert-True ($text -match 'on Automatic' -and $text -match 'Only the "Internet" address') 'address'
        Assert-True ($text -match 'no speech-to-text and no text-to-speech') 'speech'
        Assert-True ($text -match 'Its name alone does not connect it') 'name'
        Assert-True ($text -match 'Google Gemini is not set up') 'Gemini'
        Assert-True ($text -match 'unavailable in Home Assistant') 'Echo'
        foreach ($call in $mock.State.Calls) { Assert-True ($call -match '^(GET|WS) ' -and $call -notmatch 'update|create|set_preferred') "only reads: $call" }
    }
}
Test-Case 'finds nothing wrong after a good setup' {
    Use-Mock {
        param($mock, $client)
        $script:Secrets.Enqueue($mock.State.GeminiKey)
        [void](Invoke-AssistSetup $client $lan $echo 'en-IN')
        Assert-Equal (Get-Problems (Get-HaFindings $client $lan)) ''
    }
}
Test-Case 'the read-only client refuses every write' {
    Use-Mock -ReadOnly {
        param($mock, $client)
        Assert-Throws { Invoke-HaRest $client 'POST' '/api/config/config_entries/flow' @{ handler = 'esphome' } } '*may only read*'
        Assert-Throws { Invoke-HaCommand $client 'config/core/update' @{ internal_url = $lan } } '*may only read*'
        Assert-Equal $mock.State.Calls.Count 0 'calls that got through'
    }
}
Test-Case 'finds a container address, an old PC address, host networking and sleep' {
    Assert-True ((Get-Problems (Get-UrlFindings ([pscustomobject]@{ internal_url = 'http://172.17.0.2:8123' }) $lan)) -match 'cannot reach') 'container address'
    Assert-True ((Get-Problems (Get-UrlFindings ([pscustomobject]@{ internal_url = 'http://192.0.2.99:8123' }) $lan)) -match 'but this PC is') 'old address'
    $container = [pscustomobject]@{ Name = 'ha'; Running = $true; Port = 0; OnlyThisPc = $false; Network = 'host'; Restart = 'no' }
    $text = Get-Problems (Get-DockerFindings $true $container $true)
    Assert-True ($text -match 'host networking' -and $text -match 'does not start again') 'container'
    Assert-True ((Get-Problems (Get-DockerFindings $false $null $false)) -match 'Docker Desktop is not running') 'Docker off'
    Assert-True ((Get-Problems (Get-SleepFindings 30)) -match 'after 30 minutes') 'sleep'
    Assert-Equal (Get-Problems (Get-SleepFindings 0)) ''
    Assert-True ((Get-Problems (Get-EchoFindings $echo $false)) -match 'dropped off the Wi-Fi') 'Echo off Wi-Fi'
}

# --- progress and handover --------------------------------------------------

Write-Section 'Progress and handover'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('echo dot test ' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path (Join-Path $temp 'build\biscuit'))
Test-Case 'progress is kept, and holds only step names and the language' {
    $file = Join-Path $temp 'state\progress.json'
    Save-Progress $file @{ Done = @('tools', 'unlock'); Language = 'hi-IN' }
    $loaded = Read-Progress $file
    Assert-Equal ($loaded.Done -join ',') 'tools,unlock'
    Assert-Equal $loaded.Language 'hi-IN'
    Assert-Equal ((([IO.File]::ReadAllText($file) | ConvertFrom-Json).PSObject.Properties.Name | Sort-Object) -join ',') 'done,language'
    [IO.File]::WriteAllText($file, 'broken')
    Assert-Equal (Read-Progress $file).Done.Count 0 'a broken file starts over'
}
Test-Case 'only the address line of the upstream result is used' {
    $UpstreamPath = $temp
    [IO.File]::WriteAllText((Join-Path $temp 'build\biscuit\setup.env'), "SAT_NAME=Test\ Echo`nSAT_IP=192.0.2.20`nSAT_TOKEN=mock`n")
    Assert-Equal (Get-UpstreamEchoAddress) '192.0.2.20'
    Assert-Equal (Test-UpstreamInstalled) $false
    [IO.File]::WriteAllText((Join-Path $temp 'build\biscuit\setup.done'), "tools`ninstall`n")
    Assert-Equal (Test-UpstreamInstalled) $true
}
Test-Case 'arguments with spaces and quotes reach a program unchanged' {
    $wanted = 'a b', 'c"d', 'e\', 'f g\'
    $result = Invoke-Program (Get-Command powershell.exe).Source (@('-NoProfile', '-File', (Join-Path $PSScriptRoot 'echo-args.ps1')) + $wanted) 60
    Assert-Equal ($result.Output -replace "`r", '') ($wanted -join "`n")
}
Remove-Item -LiteralPath $temp -Recurse -Force

# --- the scripts as a user runs them ----------------------------------------

if ($Part -ne 'Unit') {
    Write-Section 'Dry run'
    Test-Case -In 'DryRun' 'setup.ps1 -DryRun goes through all steps, changes nothing and ends well' {
        $state = Join-Path $root '.state\progress.json'
        $before = ''
        if (Test-Path -LiteralPath $state) { $before = [IO.File]::ReadAllText($state) }
        $missing = Join-Path ([IO.Path]::GetTempPath()) ('no-upstream-' + [Guid]::NewGuid().ToString('N'))
        $result = Invoke-Program (Get-Command powershell.exe).Source @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'setup.ps1'), '-DryRun', '-Language', 'en-IN', '-UpstreamPath', $missing) 300
        Assert-Equal $result.ExitCode 0 "exit code ($($result.ErrorText) $($result.Output.Substring([Math]::Max(0, $result.Output.Length - 400))))"
        foreach ($number in 1..6) { Assert-True ($result.Output -match "Step $number of 6") "step $number" }
        Assert-True ($result.Output -match 'Nothing was changed') 'last line'
        Assert-True (-not (Test-Path -LiteralPath $missing)) 'nothing downloaded'
        $after = ''
        if (Test-Path -LiteralPath $state) { $after = [IO.File]::ReadAllText($state) }
        Assert-Equal $after $before 'progress file'
        foreach ($plan in 'ask you to type the model number', 'run: git clone', 'open Git Bash', 'internal_url', 'port 26053') { Assert-True ($result.Output -match "\[dry run\] Would .*$plan") "the plan names '$plan'" }
    }
    Test-Case -In 'DryRun' 'setup.ps1 refuses a bad language and a bad address' {
        foreach ($bad in @('-Language', 'english'), @('-EchoIp', 'echo')) {
            $result = Invoke-Program (Get-Command powershell.exe).Source (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'setup.ps1'), '-DryRun') + $bad) 60
            Assert-Equal $result.ExitCode 1 'exit code'
        }
    }
}

Microsoft.PowerShell.Utility\Write-Host "`n$($script:Passed) passed, $($script:Failed) failed"
if ($script:Failed -gt 0) { exit 1 }
exit 0
