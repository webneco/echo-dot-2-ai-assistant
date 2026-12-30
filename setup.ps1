<#
.SYNOPSIS
    Guided setup: turns an Echo Dot 2nd gen (RS03QR) into a Home Assistant voice assistant with Gemini and Claude.
.DESCRIPTION
    You can stop at any time with Ctrl+C and run it again. It goes on where you stopped.
    API keys and the access token are typed as hidden input. They are never written to a file or shown.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup.ps1 -DryRun
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Language hi-IN
#>
[CmdletBinding()]
param(
    # Shows what would happen. Changes nothing and asks nothing.
    [switch]$DryRun,
    # Language of the assistant, for example en-IN, hi-IN or en-US.
    [string]$Language = '',
    # IP address of the Echo, if you know it.
    [string]$EchoIp = '',
    # Folder of echo-dot-assist. It is downloaded there if it does not exist.
    [string]$UpstreamPath = '',
    # Start at this step, whatever is done already.
    [ValidateSet('', 'tools', 'unlock', 'install', 'docker', 'network', 'assist')]
    [string]$StartAt = '',
    # Forget the progress and start from the first step, for example for a second Echo.
    [switch]$Restart
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\Common.ps1')
. (Join-Path $PSScriptRoot 'lib\Network.ps1')
. (Join-Path $PSScriptRoot 'lib\Docker.ps1')
. (Join-Path $PSScriptRoot 'lib\HomeAssistant.ps1')
. (Join-Path $PSScriptRoot 'lib\Assist.ps1')

# The files above must not change what the user asked for. If they ever do, stop before anything runs.
if ([bool]$PSBoundParameters['DryRun'] -ne [bool]$DryRun) { throw 'The dry run switch was lost. Nothing was done.' }
$script:IsDryRun = [bool]$DryRun
$script:UpstreamUrl = 'https://github.com/Gamer92000/echo-dot-assist.git'
$script:FirebreakUrl = 'https://github.com/bboe/firebreak'
$script:UnlockThread = 'https://xdaforums.com/t/unlock-root-twrp-unbrick-amazon-echo-dot-2nd-gen-2016-biscuit.4761416/'
if (-not $UpstreamPath) { $UpstreamPath = Join-Path $HOME 'echo-dot-assist' }
$UpstreamPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($UpstreamPath)
$script:ProgressPath = Join-Path $PSScriptRoot '.state\progress.json'
$script:HaPort = 8123
$script:LanAddress = ''

# --- a. tools ---------------------------------------------------------------

function Update-SessionPath {
    # A program that was just installed is on the saved PATH, but not yet on the one of this window.
    $saved = @([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User')) -join ';'
    $env:Path = ($saved.Split(';') + $env:Path.Split(';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
}

function Get-ToolList {
    return @(
        @{ Name = 'Docker Desktop'; Id = 'Docker.DockerDesktop'; Test = { [bool](Find-Tool 'docker') } }
        @{ Name = 'Git for Windows'; Id = 'Git.Git'; Test = { [bool](Find-GitBash) } }
        @{ Name = 'Python'; Id = 'Python.Python.3.13'; Test = { Test-RealPython } }
        @{ Name = 'adb (Android platform tools)'; Id = 'Google.PlatformTools'; Test = { [bool](Find-Tool 'adb') } }
        @{ Name = 'uv (runs firebreak)'; Id = 'astral-sh.uv'; Test = { [bool](Find-Tool 'uvx') } }
    )
}

function Invoke-StepTools {
    $missing = 0
    foreach ($tool in Get-ToolList) {
        if (& $tool.Test) { Write-Good $tool.Name; continue }
        $command = "winget install --id $($tool.Id) -e --source winget"
        Write-Warn "$($tool.Name) is missing. To install it: $command"
        if ($DryRun) { Write-Would "offer to run: $command"; continue }
        if ((Find-Tool 'winget') -and (Confirm-Choice "Install $($tool.Name) now?" $true)) {
            & winget install --id $tool.Id -e --source winget | Out-Host
            Update-SessionPath
        }
        if (& $tool.Test) { Write-Good $tool.Name } else { $missing++ }
    }
    if ($missing -gt 0) { Stop-Setup 'Some tools are still missing. Install them, open a new PowerShell window and run setup.ps1 again.' }
    if (Test-DockerRunning) { Write-Good 'Docker Desktop is running.'; return }
    Write-Warn 'Docker Desktop is not running. Start it from the Start menu and wait until it says that the engine is running.'
    if ($DryRun) { return }
    Wait-Enter 'Press Enter when Docker Desktop is running'
    if (-not (Wait-Until { Test-DockerRunning } 120)) { Stop-Setup 'Docker Desktop still does not answer. Open it, finish its own setup, then run setup.ps1 again.' }
    Write-Good 'Docker Desktop is running.'
}

# --- b. unlock (guided, never automated) ------------------------------------

function Invoke-StepUnlock {
    Write-Warn 'The next steps can break the Echo for good ("brick" it). They end its warranty and erase everything on it.'
    Write-Warn 'This setup does not unlock the Echo. You do that yourself, with firebreak.'
    Write-Info 'Turn the Echo over and read the model number on the underside.'
    if ($DryRun) { Write-Would 'ask you to type the model number and go on only for RS03QR' }
    else {
        $model = Read-Answer 'Type the model number exactly as printed'
        if ($model -ne 'RS03QR') { Stop-Setup "Only the Echo Dot 2nd gen with the model number RS03QR is supported. You typed '$model'. Nothing was changed." }
        Write-Good 'RS03QR is the right model.'
    }

    Write-Title 'First, take the Echo offline'
    Write-Info 'Amazon can update the Echo while it is online, and a new version can stop the unlock.'
    Write-Info 'Deleting the Wi-Fi in the Alexa app is not enough. Do a factory reset:'
    Write-Info 'hold the action button (the one with the dot) for about 20 to 25 seconds. Do not set it up again in the Alexa app.'

    Write-Title 'Unlock and root with firebreak'
    $windows = Get-WindowsFacts
    if ($windows.IsArm) {
        Write-Bad 'This PC has an ARM chip. The USB drivers that firebreak needs exist only for x86 and x64. Use another PC for the unlock.'
    }
    if ($windows.Build -ge 26200) {
        Write-Warn "This is Windows 11 25H2 or later (build $($windows.Build)). firebreak's docs say its USB driver UsbDk is reported broken on 25H2."
        Write-Info 'If the unlock cannot reach the Echo, use a PC with Windows 11 23H2 or a PC started from a Linux USB stick.'
    }
    Write-Info '1. Read the whole firebreak README first, and do its one-time Windows setup (drivers):'
    Write-Info "   $($script:FirebreakUrl)#readme"
    Write-Info '2. Connect the Echo to this PC with a micro-USB cable that carries data.'
    Write-Info '3. Right-click Start, open Terminal (Admin) or PowerShell (Admin), and run this there:'
    Write-Host ''
    Write-Host '      uvx --managed-python firebreak@latest unlock'
    Write-Host ''
    Write-Info '4. Follow what firebreak says until it reports success.'
    Write-Info "The method is R0rt1z2's work. Background and help: $($script:UnlockThread)"
    if ($DryRun) { return }
    if (-not (Confirm-Choice 'Did firebreak report success?' $false)) { Stop-Setup 'That is fine. Run setup.ps1 again when the Echo is unlocked. It goes on at this step.' }
}

# --- c. Echo software (upstream's own setup) --------------------------------

function Get-UpstreamEchoAddress {
    # The upstream setup notes the Echo's address at the end. Only that one line is read.
    $file = Join-Path $UpstreamPath 'build\biscuit\setup.env'
    if (-not (Test-Path -LiteralPath $file)) { return '' }
    $line = Select-String -LiteralPath $file -Pattern '^SAT_IP=[''"]?([0-9.]+)[''"]?$' | Select-Object -First 1
    if ($line -and (Test-IPv4 $line.Matches[0].Groups[1].Value)) { return $line.Matches[0].Groups[1].Value }
    return ''
}

function Test-UpstreamInstalled {
    $file = Join-Path $UpstreamPath 'build\biscuit\setup.done'
    if (-not (Test-Path -LiteralPath $file)) { return $false }
    return [bool](Select-String -LiteralPath $file -Pattern '^install$' -Quiet)
}

function Start-UpstreamSetup {
    # Opens a real Git Bash window. The upstream setup needs one to ask its questions.
    param([string]$GitBash)
    $inner = "scripts/setup.sh biscuit; echo; read -r -p 'Finished. Press Enter to close this window.'"
    Start-Process -FilePath $GitBash -WorkingDirectory $UpstreamPath -ArgumentList "-c `"$inner`""
}

function Invoke-StepInstall {
    $upstreamSetup = Join-Path $UpstreamPath 'scripts\setup.sh'
    if (Test-Path -LiteralPath $UpstreamPath) {
        if (-not (Test-Path -LiteralPath $upstreamSetup)) { Stop-Setup "The folder $UpstreamPath exists but is not echo-dot-assist. Choose another one with -UpstreamPath." }
        Write-Good "Using echo-dot-assist in $UpstreamPath."
    } elseif ($DryRun) {
        Write-Would "run: git clone $($script:UpstreamUrl) `"$UpstreamPath`""
    } else {
        Write-Info "The Echo software is a separate project: echo-dot-assist by Julian Imhof (MIT)."
        if (-not (Confirm-Choice "Download it to $UpstreamPath?" $true)) { Stop-Setup 'Nothing was downloaded.' }
        & (Find-Tool 'git') clone $script:UpstreamUrl $UpstreamPath | Out-Host
        if ($LASTEXITCODE -ne 0) { Stop-Setup 'The download failed. Check the internet connection and run setup.ps1 again.' }
    }

    Write-Info 'A Git Bash window opens and runs the setup of echo-dot-assist. Leave the Echo on USB until it is finished.'
    Write-Info 'What it asks:'
    Write-Info '- A firmware file. It shows the link. Save the file in Downloads and do not rename it.'
    Write-Info '- boot-root, if it finds no root. You install that by hand, as the linked XDA thread says.'
    Write-Info '- The Wi-Fi name. Type it exactly as it is listed. Capital letters count.'
    Write-Info '- The Wi-Fi password. You do not see it while you type.'
    Write-Info '- "Settings to start with": press Enter.'
    Write-Info '- "Fixed address": press Enter.'
    Write-Info 'At the end it shows the IP address of the Echo. Write it down.'
    if ($DryRun) { Write-Would 'open Git Bash and run: scripts/setup.sh biscuit'; return }

    $gitBash = Find-GitBash
    if (-not $gitBash) { Stop-Setup 'Git Bash was not found. Install Git for Windows and run setup.ps1 again.' }
    if (Confirm-Choice 'Open it now?' $true) { Start-UpstreamSetup $gitBash }
    Wait-Enter 'Press Enter here when the Git Bash window says that the Echo is running'
    if (-not (Test-UpstreamInstalled)) {
        Write-Warn 'The setup of echo-dot-assist has not noted that it is finished.'
        if (-not (Confirm-Choice 'Is the Echo software installed anyway?' $false)) { Stop-Setup 'Run setup.ps1 again. Both setups go on where they stopped.' }
    }
    Write-Info "Keep a copy of $UpstreamPath\secrets\update.key in a safe place. The Echo trusts updates that are signed with it."
}

# --- d. Home Assistant ------------------------------------------------------

function Invoke-StepDocker {
    $container = Find-HaContainer
    if ($container) {
        Write-Good "Found your Home Assistant container '$($container.Name)'. It is used as it is."
        if ($container.Count -gt 1) { Write-Warn "There are $($container.Count) Home Assistant containers. This one is used." }
        if (-not $container.Running) {
            if ($DryRun) { Write-Would "offer to run: docker start $($container.Name)"; return }
            if (-not (Confirm-Choice "It is stopped. Start '$($container.Name)'?" $true)) { Stop-Setup 'Home Assistant has to run for the next steps.' }
            $started = Invoke-Docker @('start', $container.Id)
            if ($started.ExitCode -ne 0) { Stop-Setup "Docker could not start it: $($started.ErrorText)" }
            $container = Find-HaContainer
        }
        if ($container.Port) { $script:HaPort = $container.Port }
        if ($container.Network -eq 'host') { Write-Warn 'It uses host networking. On Docker Desktop for Windows that can make it unreachable. See docs/TROUBLESHOOTING.md.' }
    } elseif (Test-HaAnswers "http://127.0.0.1:$($script:HaPort)") {
        Write-Good 'Home Assistant already runs on this PC. It is used as it is.'
    } elseif (Test-TcpPort '127.0.0.1' $script:HaPort 1000) {
        Stop-Setup "Another program on this PC uses port $($script:HaPort). Close it and run setup.ps1 again."
    } else {
        if (-not (Start-NewHaContainer)) { Stop-Setup 'Home Assistant was not started.' }
    }
    if ($DryRun) { Write-Would "wait until Home Assistant answers at http://localhost:$($script:HaPort)"; return }

    Write-Info 'Waiting for Home Assistant. The first start can take a few minutes.'
    $base = "http://127.0.0.1:$($script:HaPort)"
    if (-not (Wait-Until { Test-HaAnswers $base } 420)) { Stop-Setup "Home Assistant does not answer at http://localhost:$($script:HaPort). Run doctor.ps1 to see why." }
    Write-Good "Home Assistant answers at http://localhost:$($script:HaPort)."
    while (Test-HaNeedsAccount $base) {
        Write-Info "Open http://localhost:$($script:HaPort) in your browser, create your account and finish the first setup."
        Wait-Enter
    }
}

# --- e. network -------------------------------------------------------------

function Get-LanAdapter {
    # Read again in every run, because the address of the PC can change.
    $adapter = Select-LanAdapter @(Get-NetworkCandidates)
    if ($adapter) { return $adapter }
    if ($DryRun) { Write-Warn 'No home network adapter was found.'; return $null }
    Write-Warn 'No home network adapter was found by itself. Open Settings > Network & internet to see the IPv4 address of this PC.'
    $typed = Read-Answer 'IPv4 address of this PC in your home network'
    if (-not (Test-IPv4 $typed)) { Stop-Setup 'That is not an IPv4 address.' }
    return [pscustomobject]@{ Name = 'typed by you'; Address = $typed; IsDhcp = $false; Category = 'Unknown' }
}

function Invoke-StepNetwork {
    $adapter = Get-LanAdapter
    if (-not $adapter) { return }
    $script:LanAddress = $adapter.Address
    Write-Good "This PC is $($adapter.Address) in your home network ($($adapter.Name))."
    if ($adapter.IsDhcp) { Write-Warn 'Your router can give this PC another address later. Reserve this address for it in the router (often called "DHCP reservation").' }

    if (Test-HaAnswers "http://$($adapter.Address):$($script:HaPort)") {
        Write-Good "Home Assistant answers at http://$($adapter.Address):$($script:HaPort) from this PC."
    } elseif ($DryRun) { Write-Warn "Home Assistant does not answer at http://$($adapter.Address):$($script:HaPort) right now." }
    else { Stop-Setup "Home Assistant does not answer at http://$($adapter.Address):$($script:HaPort). Run doctor.ps1 to see why." }

    # Judged for a private network, because that is the only kind this setup opens a port for.
    $verdict = Get-FirewallVerdict (Get-FirewallSnapshot $script:HaPort 'Private') $script:HaPort
    switch ($verdict.State) {
        'Open' { Write-Good "The Windows firewall lets your home network in (rule '$($verdict.Rule)')." }
        'Other' {
            Write-Warn "$($verdict.Rule) decides here instead of the Windows firewall. This setup cannot read or change its rules."
            Write-Info "If the phone test below fails, allow TCP port $($script:HaPort) for your home network in $($verdict.Rule)."
        }
        'Off' { Write-Good 'The Windows firewall is off for private networks, so it does not stop the Echo.' }
        'Blocked' {
            Write-Bad "The firewall rule '$($verdict.Rule)' blocks Home Assistant. A block beats every allow rule, so you have to remove it yourself."
            Write-Info 'Open "Windows Defender Firewall with Advanced Security" > Inbound Rules, and disable or change that rule.'
            Wait-Enter 'Press Enter to go on'
        }
        'BlockAll' { Write-Bad 'The firewall blocks all incoming connections. Turn that off for private networks in Windows Security > Firewall & network protection.' }
        'Closed' {
            Write-Warn "No firewall rule lets the Echo reach port $($script:HaPort) on this PC."
            if ($adapter.Category -eq 'Public') {
                Write-Warn 'Windows treats your network as public, so a rule for private networks does nothing yet.'
                Write-Info 'If this is your own home network: Settings > Network & internet > your connection > Private network.'
                Wait-Enter 'Press Enter to go on'
            }
            if (Confirm-Choice 'Add a rule for private networks only? Windows asks for administrator rights.' $true) {
                if (Add-PrivateFirewallRule $script:HaPort) { if (-not $DryRun) { Write-Good 'The rule was added.' } }
                else { Write-Bad "The rule was not added. As administrator, run: $(Get-FirewallRuleCommand $script:HaPort)" }
            }
        }
    }
    Write-Info "To be sure, open http://$($adapter.Address):$($script:HaPort) on your phone in the same Wi-Fi. If that page opens, the Echo can reach it too."
}

# --- f, g, h. Home Assistant settings ---------------------------------------

function Select-Language {
    param([string]$Saved)
    if ($Language) {
        if (-not (Test-LanguageTag $Language)) { Stop-Setup "'$Language' is not a language code. Examples: en-IN, hi-IN, en-US." }
        return $Language
    }
    if (-not $Saved) { $Saved = 'en-IN' }
    while ($true) {
        $answer = Read-Answer 'Language of the assistant, for example en-IN, hi-IN, en-US or en-GB' $Saved
        if (Test-LanguageTag $answer) { return $answer }
        Write-Info 'Please type it like en-IN: small letters, a dash, capital letters.'
    }
}

function Show-AssistPlan {
    param([string]$LanUrl, [string]$ChosenLanguage)
    Write-Would "ask for a Home Assistant long-lived access token (hidden, kept in memory only)"
    Write-Would "send config/core/update: internal_url = $LanUrl"
    Write-Would 'add Google Gemini with your key (hidden), if it is not there'
    Write-Would 'add Anthropic with your key (hidden), if you have one'
    Write-Would 'add Google Translate text-to-speech, if it is not there'
    Write-Would "create the assistant '$($script:PipelineName)' in ${ChosenLanguage}: speech-to-text Gemini, conversation Claude or Gemini, text-to-speech Google Translate, prefer handling commands locally"
    Write-Would 'make it the preferred assistant'
    Write-Would "add the Echo with the ESPHome integration, port $($script:EchoPort)"
    Write-Would 'reload the Echo in Home Assistant if it stays unavailable'
}

function Invoke-StepAssist {
    param($Progress)
    if (-not $script:LanAddress) {
        $adapter = Get-LanAdapter
        if ($adapter) { $script:LanAddress = $adapter.Address }
    }
    $lanUrl = "http://$($script:LanAddress):$($script:HaPort)"
    $chosen = Select-Language $Progress.Language
    if ($DryRun) { Show-AssistPlan $lanUrl $chosen; Show-ClaudeWebSearchClicks; return }
    $Progress.Language = $chosen
    Save-Progress $script:ProgressPath $Progress

    Write-Info 'This setup needs an access token to talk to your Home Assistant:'
    Write-Info "1. Open http://localhost:$($script:HaPort)/profile/security"
    Write-Info '2. Under "Long-lived access tokens" click "Create token", give it a name and copy it.'
    $client = $null
    for ($try = 1; $try -le 3 -and -not $client; $try++) {
        $token = Read-Secret 'Access token (hidden)'
        if ($null -eq $token) { continue }
        $client = New-HaClient "http://127.0.0.1:$($script:HaPort)" $token
        $state = Test-HaToken $client
        if ($state -eq 'Ok') { break }
        switch ($state) {
            'Wrong' { Write-Bad 'Home Assistant did not accept this token.' }
            'NotAdmin' { Write-Bad 'This token belongs to a user who is not an administrator.' }
            'NoAnswer' { Write-Bad 'Home Assistant did not answer.' }
        }
        Close-HaClient $client
        $client = $null
    }
    if (-not $client) { Stop-Setup 'No working access token. Run setup.ps1 again when you have one.' }
    try {
        Write-Good 'Connected to Home Assistant.'
        $address = $EchoIp
        if (-not $address) { $address = Get-UpstreamEchoAddress }
        $report = Invoke-AssistSetup $client $lanUrl $address $chosen
    } finally { Close-HaClient $client }
    if ($report.UsesClaude) { Show-ClaudeWebSearchClicks }

    Write-Title 'What is left for you'
    if ($report.EchoReady) { Write-Good 'Say "Alexa", wait for the blue ring, and ask something.' }
    else { Write-Warn 'The Echo is not connected yet. Run doctor.ps1 to see what is wrong.' }
    Write-Info 'Delete the access token in Home Assistant if you do not need it any more. Nothing here keeps it.'
    Write-Info 'Keep this PC on, with Docker Desktop running. Without it the Echo cannot answer.'
    Write-Info 'Reserve the address of this PC in your router.'
    if (-not $report.EchoReady) { Stop-Setup 'The assistant is set up, but the Echo is not connected.' }
}

# --- main -------------------------------------------------------------------

$steps = @(
    @{ Id = 'tools'; Title = 'Step 1 of 6: tools on this PC'; Run = { Invoke-StepTools }; Always = $true }
    @{ Id = 'unlock'; Title = 'Step 2 of 6: unlock the Echo (by hand)'; Run = { Invoke-StepUnlock } }
    @{ Id = 'install'; Title = 'Step 3 of 6: Echo software'; Run = { Invoke-StepInstall } }
    @{ Id = 'docker'; Title = 'Step 4 of 6: Home Assistant in Docker'; Run = { Invoke-StepDocker }; Always = $true }
    @{ Id = 'network'; Title = 'Step 5 of 6: network and firewall'; Run = { Invoke-StepNetwork }; Always = $true }
    @{ Id = 'assist'; Title = 'Step 6 of 6: voice assistant'; Run = { Invoke-StepAssist $progress } }
)

try {
    Write-Host 'Echo Dot 2 AI Assistant: setup' -ForegroundColor Cyan
    if ($DryRun) { Write-Host 'Dry run: this only looks at your PC. It changes nothing and asks nothing.' -ForegroundColor Magenta }
    if ($Language -and -not (Test-LanguageTag $Language)) { Stop-Setup "'$Language' is not a language code. Examples: en-IN, hi-IN, en-US." }
    if ($EchoIp -and -not (Test-IPv4 $EchoIp)) { Stop-Setup "'$EchoIp' is not an IP address." }
    $progress = @{ Done = @(); Language = '' }
    if (-not $Restart -and -not $DryRun) { $progress = Read-Progress $script:ProgressPath }
    $ids = @($steps | ForEach-Object { $_.Id })
    $first = 0
    if ($StartAt) { $first = [array]::IndexOf($ids, $StartAt) }

    for ($i = $first; $i -lt $steps.Count; $i++) {
        $step = $steps[$i]
        Write-Title $step.Title
        # Checks of the PC run every time. Work on the Echo is skipped once it is done.
        if (-not $StartAt -and -not $step.Always -and $progress.Done -contains $step.Id) {
            Write-Good "Done before. To do it again: setup.ps1 -StartAt $($step.Id)"
            continue
        }
        & $step.Run
        $progress.Done = @(@($progress.Done) + $step.Id | Select-Object -Unique)
        Save-Progress $script:ProgressPath $progress
    }
    Write-Host ''
    if ($DryRun) { Write-Host 'Dry run finished. Nothing was changed.' -ForegroundColor Magenta }
    else { Write-Host 'Finished. If something does not work, run doctor.ps1.' -ForegroundColor Green }
    exit 0
} catch [System.OperationCanceledException] {
    Write-Host ''
    Write-Host $_.Exception.Message -ForegroundColor Yellow
    exit 1
} catch {
    Write-Host ''
    Write-Host "Stopped: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'You can run setup.ps1 again. It goes on where it stopped.'
    exit 1
}
