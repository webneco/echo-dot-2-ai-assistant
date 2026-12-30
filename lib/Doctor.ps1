# The checks of doctor.ps1. Each one returns findings. Nothing here changes anything.

function New-Finding {
    # State: Ok, Problem, Note (worth knowing) or Skipped (could not be checked).
    param([string]$State, [string]$Text, [string]$Fix = '')
    return [pscustomobject]@{ State = $State; Text = $Text; Fix = $Fix }
}

function Get-DockerFindings {
    param([bool]$DockerRunning, $Container, [bool]$HaAnswersHere)
    if (-not $DockerRunning) {
        if ($HaAnswersHere) { return (New-Finding 'Note' 'Docker does not answer, but Home Assistant runs on this PC in some other way.') }
        return (New-Finding 'Problem' 'Docker Desktop is not running, so Home Assistant is off.' 'Start Docker Desktop. In its Settings > General, turn on "Start Docker Desktop when you sign in".')
    }
    New-Finding 'Ok' 'Docker Desktop is running.'
    if (-not $Container) {
        if ($HaAnswersHere) { return (New-Finding 'Note' 'Home Assistant answers, but not from a Docker container that this check knows.') }
        return (New-Finding 'Problem' 'There is no Home Assistant container.' 'Run setup.ps1 -StartAt docker.')
    }
    if (-not $Container.Running) { return (New-Finding 'Problem' "The Home Assistant container '$($Container.Name)' is stopped." "Run: docker start $($Container.Name)") }
    New-Finding 'Ok' "The Home Assistant container '$($Container.Name)' is running."
    if ($Container.Network -eq 'host') {
        New-Finding 'Problem' 'The container uses host networking, which can make port 8123 unreachable on Docker Desktop for Windows.' 'Make it again with "-p 8123:8123" and the same volume. The steps are in docs/TROUBLESHOOTING.md.'
    } elseif (-not $Container.Port) {
        New-Finding 'Problem' 'The container does not publish port 8123, so nothing outside Docker can reach it.' 'Make it again with "-p 8123:8123" and the same volume. The steps are in docs/TROUBLESHOOTING.md.'
    } elseif ($Container.OnlyThisPc) {
        New-Finding 'Problem' 'The container publishes its port to this PC only, so the Echo cannot reach it.' 'Make it again with "-p 8123:8123" and the same volume. The steps are in docs/TROUBLESHOOTING.md.'
    }
    if ($Container.Restart -and $Container.Restart -ne 'unless-stopped' -and $Container.Restart -ne 'always') {
        New-Finding 'Problem' 'Home Assistant does not start again by itself after a restart of the PC.' "Run: docker update --restart unless-stopped $($Container.Name)"
    }
}

function Get-LanFindings {
    param($Adapter, [int]$Port, [bool]$AnswersHere, [bool]$AnswersOnLan)
    if (-not $AnswersHere) { New-Finding 'Problem' "Home Assistant does not answer at http://localhost:$Port." 'Wait two minutes if it has just started. Then look at "docker logs homeassistant".' }
    else { New-Finding 'Ok' "Home Assistant answers at http://localhost:$Port." }
    if (-not $Adapter) { return (New-Finding 'Problem' 'This PC has no home network connection that could be found.' 'Connect it to the same router as the Echo.') }
    New-Finding 'Ok' "This PC is $($Adapter.Address) in your home network."
    if ($AnswersHere -and -not $AnswersOnLan) {
        New-Finding 'Problem' "Home Assistant does not answer at http://$($Adapter.Address):$Port." 'The container must publish its port with "-p 8123:8123". See docs/TROUBLESHOOTING.md.'
    } elseif ($AnswersOnLan) { New-Finding 'Ok' "Home Assistant answers at http://$($Adapter.Address):$Port from this PC." }
    if ($Adapter.IsDhcp) { New-Finding 'Note' 'The router can give this PC another address later, and then the Echo goes silent.' 'Reserve the address of this PC in the router (DHCP reservation).' }
}

function Get-FirewallFindings {
    param($Verdict, [int]$Port, [string]$Category = 'Private')
    if ($Category -eq 'Public') {
        $fix = 'If it is your own home network: Settings > Network & internet > your connection > Private network.'
        if ($Verdict.State -eq 'Closed') { return (New-Finding 'Problem' "Windows treats this network as public, and no firewall rule lets the Echo reach port $Port there." "$fix Then run setup.ps1 -StartAt network.") }
        New-Finding 'Note' 'Windows treats this network as public.' $fix
    }
    switch ($Verdict.State) {
        'Open' { New-Finding 'Ok' "The Windows firewall lets other devices reach port $Port (rule '$($Verdict.Rule)')." }
        'Other' { New-Finding 'Note' "$($Verdict.Rule) decides here instead of the Windows firewall, and this check cannot read its rules." "If the Echo is silent, open this PC's address with port $Port on your phone. If that page does not open, allow TCP port $Port for your home network in $($Verdict.Rule)." }
        'Off' { New-Finding 'Ok' 'The Windows firewall is off for this network, so it does not stop the Echo.' }
        'Blocked' { New-Finding 'Problem' "The firewall rule '$($Verdict.Rule)' blocks Home Assistant." 'Disable that rule in Windows Defender Firewall with Advanced Security > Inbound Rules. A block beats every allow rule.' }
        'BlockAll' { New-Finding 'Problem' 'The Windows firewall blocks all incoming connections.' 'Turn that off for private networks in Windows Security > Firewall & network protection.' }
        default { New-Finding 'Problem' "No firewall rule lets the Echo reach port $Port." 'Run setup.ps1 -StartAt network. It asks before it adds a rule.' }
    }
}

function Get-SleepMinutes {
    # Minutes until this PC sleeps on mains power. 0 means never, -1 means unknown.
    $result = Invoke-Program (Join-Path $env:SystemRoot 'System32\powercfg.exe') @('/query', 'SCHEME_CURRENT', 'SUB_SLEEP', 'STANDBYIDLE') 20
    # The words are translated in other languages of Windows. The last two values are always mains, then battery.
    $values = @([regex]::Matches($result.Output, '0x[0-9a-fA-F]{8}') | ForEach-Object { $_.Value })
    if ($result.ExitCode -ne 0 -or $values.Count -lt 2) { return -1 }
    return [int]([Convert]::ToInt64($values[$values.Count - 2], 16) / 60)
}

function Get-SleepFindings {
    param([int]$Minutes)
    if ($Minutes -lt 0) { return (New-Finding 'Skipped' 'The sleep setting of this PC could not be read.') }
    if ($Minutes -eq 0) { return (New-Finding 'Ok' 'This PC does not go to sleep on mains power.') }
    return (New-Finding 'Problem' "This PC goes to sleep after $Minutes minutes, and then the Echo cannot answer." 'Settings > System > Power & battery > Screen, sleep: set sleep to Never when plugged in.')
}

function Get-EchoFindings {
    param([string]$Address, [bool]$Answers)
    if (-not $Address) { return (New-Finding 'Skipped' 'The Echo was not checked directly, because no address was given.' 'Run: doctor.ps1 -EchoIp ECHO-IP') }
    if ($Answers) { return (New-Finding 'Ok' "The Echo answers at $Address, port 26053.") }
    return (New-Finding 'Problem' "The Echo does not answer at $Address, port 26053. It is off, has another address or has dropped off the Wi-Fi." 'If its ring spins orange, join the Wi-Fi again with scripts/wifi-join.sh. The steps are in docs/TROUBLESHOOTING.md.')
}

# --- checks inside Home Assistant (need a token, only read) -----------------

function Get-UrlFindings {
    param($Config, [string]$LanUrl)
    $internal = ([string](Get-Prop $Config 'internal_url' '')).TrimEnd('/')
    $external = ([string](Get-Prop $Config 'external_url' '')).TrimEnd('/')
    $fix = "Settings > System > Network > Home Assistant URL: turn off Automatic at `"Local network`" and enter $LanUrl. Or run setup.ps1 -StartAt assist."
    if (-not $internal) {
        $text = 'The "Local network" address in Home Assistant is on Automatic, so the Echo gets an address inside Docker and stays silent.'
        if ($external) { $text += ' Only the "Internet" address is set, and that is not enough.' }
        return (New-Finding 'Problem' $text $fix)
    }
    if ($LanUrl -and $internal -ne $LanUrl) {
        if ($internal -match '^http://(172\.(1[6-9]|2\d|3[01])\.|127\.|localhost)') { return (New-Finding 'Problem' "The `"Local network`" address is $internal, which the Echo cannot reach." $fix) }
        if ($internal -match '^http://\d+(\.\d+){3}(:\d+)?$') { return (New-Finding 'Problem' "The `"Local network`" address is $internal, but this PC is $LanUrl." $fix) }
        return (New-Finding 'Note' "The `"Local network`" address is $internal. This check cannot tell if the Echo can reach it." 'If the Echo thinks but never speaks, use the IP address of this PC instead.')
    }
    return (New-Finding 'Ok' "The `"Local network`" address in Home Assistant is $internal.")
}

function Get-PipelineFindings {
    param($List, [object[]]$AiAgents)
    $pipeline = @($List.pipelines | Where-Object { $_ -and $_.id -eq $List.preferred_pipeline }) | Select-Object -First 1
    if (-not $pipeline) { return (New-Finding 'Problem' 'There is no preferred assistant.' 'Run setup.ps1 -StartAt assist.') }
    $name = $pipeline.name
    $place = "Settings > Voice assistants > $name"
    $missing = @()
    if (-not $pipeline.stt_engine) { $missing += 'speech-to-text' }
    if (-not $pipeline.tts_engine) { $missing += 'text-to-speech' }
    if ($missing.Count -gt 0) {
        New-Finding 'Problem' "The assistant '$name' has no $($missing -join ' and no '). The ring turns red after the wake word." "$place`: choose Google AI STT and Google Translate. Or run setup.ps1 -StartAt assist."
    } else { New-Finding 'Ok' "The assistant '$name' has speech-to-text and text-to-speech." }
    if ($AiAgents -notcontains $pipeline.conversation_engine) {
        $text = "The assistant '$name' is not connected to Gemini or Claude."
        if ($name -match 'gemini|claude|google') { $text += ' Its name alone does not connect it.' }
        New-Finding 'Problem' $text "$place`: under Conversation agent choose Claude conversation or Google AI Conversation."
    } else { New-Finding 'Ok' "The assistant '$name' uses $($pipeline.conversation_engine) for answers." }
    if (-not (Get-Prop $pipeline 'prefer_local_intents' $false)) { New-Finding 'Note' 'Simple commands also go to the AI, which is slower and uses your quota.' "$place`: turn on `"Prefer handling commands locally`"." }
}

function Get-HaFindings {
    param($Client, [string]$LanUrl)
    $config = (Invoke-HaRest $Client 'GET' '/api/config').Data
    $version = [string](Get-Prop $config 'version' '')
    if ($version -match '^(\d+)\.(\d+)' -and ([int]$Matches[1] * 100 + [int]$Matches[2]) -lt 202608) {
        New-Finding 'Problem' "Home Assistant $version is too old for the Echo software." 'Update it to 2026.8 or later. The README shows how.'
    } else { New-Finding 'Ok' "Home Assistant is version $version." }
    Get-UrlFindings $config $LanUrl

    foreach ($item in @(@{ Domain = 'google_generative_ai_conversation'; Name = 'Google Gemini' }, @{ Domain = 'anthropic'; Name = 'Anthropic' })) {
        $entries = @(Get-HaEntries $Client $item.Domain)
        if ($entries.Count -eq 0) {
            if ($item.Domain -eq 'anthropic') { New-Finding 'Note' 'Anthropic (Claude) is not set up. That is fine, it is optional.' }
            else { New-Finding 'Problem' 'Google Gemini is not set up.' 'Run setup.ps1 -StartAt assist. A Gemini app subscription does not include an API key, so you need a key from Google AI Studio.' }
        } elseif (@($entries | Where-Object { $_.state -eq 'loaded' }).Count -eq 0) {
            New-Finding 'Problem' "$($item.Name) is set up but not working (state: $($entries[0].state))." "Settings > Devices & services > $($item.Name) shows the reason. Often the key was deleted or the credit is used up."
        } else {
            New-Finding 'Ok' "$($item.Name) is set up and loaded."
            if ($item.Domain -eq 'anthropic') { New-Finding 'Note' 'This check cannot see if web search is on for Claude.' 'If Claude knows no current news, follow "Web search for Claude" in the README.' }
        }
    }

    $agents = @()
    foreach ($platform in 'google_generative_ai_conversation', 'anthropic') {
        $agents += @(Get-HaEntities $Client $platform 'conversation' | ForEach-Object { $_.entity_id })
    }
    Get-PipelineFindings (Invoke-HaCommand $Client 'assist_pipeline/pipeline/list') $agents

    $echoes = @(Get-HaEntries $Client 'esphome' | Where-Object { $_.title -match 'Echo' })
    if ($echoes.Count -eq 0) { New-Finding 'Problem' 'No Echo was found in Home Assistant.' 'Run setup.ps1 -StartAt assist, or add it by hand: ESPHome, the IP address of the Echo, port 26053.' }
    foreach ($entry in $echoes) {
        if ((Get-SatelliteState $Client $entry.entry_id) -ne 'Ready') {
            New-Finding 'Problem' "'$($entry.title)' is unavailable in Home Assistant." 'If the Echo is on the Wi-Fi, reload it: Settings > Devices & services > ESPHome > the three dots next to the Echo > Reload. If its ring spins orange, see docs/TROUBLESHOOTING.md.'
            continue
        }
        New-Finding 'Ok' "'$($entry.title)' is connected."
        $other = Test-EchoUsesPreferred $Client $entry.entry_id
        if ($other) { New-Finding 'Note' "'$($entry.title)' uses the assistant '$other', not the preferred one." 'On its device page, set Assistant to Preferred.' }
    }
}
