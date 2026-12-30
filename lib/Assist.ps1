# Sets up the voice assistant inside Home Assistant: address, Echo, Gemini, Claude, speech and the Assist pipeline.
# Every step looks first at what is there, so it is safe to run again.

$script:EchoPort = 26053
$script:PipelineName = 'Echo Dot AI'
$script:Gemini = 'google_generative_ai_conversation'
$script:Claude = 'anthropic'

function Get-FlowReasonText {
    # Home Assistant's error codes in plain words.
    param([string]$Reason)
    switch -Regex ($Reason) {
        '^(invalid_auth|authentication_error)$' { return 'The key was not accepted. Check that you copied all of it. A new Gemini key can need up to a minute before it works.' }
        '^timeout_connect$' { return 'The service did not answer in time. Check the internet connection and try again.' }
        '^cannot_connect$' { return 'The service refused the request or could not be reached. Check the internet connection and the project or credits behind the key.' }
        '^connection_error$' { return 'Home Assistant could not connect to the Echo. Check its address and that it is on the Wi-Fi.' }
        '^resolve_error$' { return 'Home Assistant could not find that address.' }
        '^provisioning_closed$' { return 'The Echo no longer accepts a new connection. Unplug it, plug it in again and retry.' }
        '^step_encryption_key$' { return 'The Echo already has a key from another setup. See "Invalid encryption key" in docs/TROUBLESHOOTING.md.' }
        '^step_name_conflict$' { return 'Home Assistant already knows another Echo with this name. Add it by hand: Settings > Devices & services > Add integration > ESPHome.' }
        default { return "Home Assistant answered: $Reason" }
    }
}

# --- address ----------------------------------------------------------------

function Set-HaInternalUrl {
    # Without this, Home Assistant in Docker gives the Echo its container address and replies stay silent.
    param($Client, [string]$LanUrl)
    $config = (Invoke-HaRest $Client 'GET' '/api/config').Data
    $current = [string](Get-Prop $config 'internal_url' '')
    if ($current.TrimEnd('/') -eq $LanUrl) { Write-Good "The local network address is already $LanUrl."; return }
    if ($current) {
        Write-Warn "The local network address in Home Assistant is $current. This PC is $LanUrl."
        if (-not (Confirm-Choice "Change it to $LanUrl?" $true)) { return }
    }
    [void](Invoke-HaCommand $Client 'config/core/update' @{ internal_url = $LanUrl })
    $config = (Invoke-HaRest $Client 'GET' '/api/config').Data
    if ([string](Get-Prop $config 'internal_url' '') -ne $LanUrl) { throw 'The local network address was not saved.' }
    Write-Good "Set the local network address to $LanUrl."
}

# --- the Echo ---------------------------------------------------------------

function Add-HaEcho {
    # Returns the entry id of the Echo's ESPHome entry, or an empty text.
    param($Client, [string]$EchoAddress)
    $known = @(Get-HaEntries $Client 'esphome')
    foreach ($entry in @($known | Where-Object { $_.title -match 'Echo' })) {
        if (Confirm-Choice "Home Assistant already has '$($entry.title)'. Is this the Echo you are setting up?" $true) {
            Write-Good "Using '$($entry.title)'."
            return [string]$entry.entry_id
        }
    }
    while (-not (Test-IPv4 $EchoAddress)) {
        $EchoAddress = Read-Answer 'IP address of the Echo (the setup in Git Bash showed it at the end)'
        if (-not $EchoAddress) { return '' }
        if (-not (Test-IPv4 $EchoAddress)) { Write-Info 'That is not an IP address. It has four numbers with dots between them.' }
    }
    if (-not (Test-TcpPort $EchoAddress $script:EchoPort)) {
        Write-Warn "The Echo does not answer at $EchoAddress, port $($script:EchoPort). An orange spinning ring means it is not connected yet."
    }
    $result = Invoke-HaFlow $Client 'esphome' @{ host = $EchoAddress; port = $script:EchoPort }
    switch ($result.Outcome) {
        'Created' { Write-Good "Added '$($result.Title)'."; return $result.EntryId }
        'Exists' {
            Write-Good 'Home Assistant already has this Echo.'
            $match = @(Get-HaEntries $Client 'esphome' | Where-Object { $result.Title -and $_.title -eq $result.Title })
            if ($match.Count -eq 0 -and $known.Count -eq 1) { $match = $known }
            if ($match.Count -ge 1) { return [string]$match[0].entry_id }
            return ''
        }
    }
    Write-Bad (Get-FlowReasonText $result.Reason)
    return ''
}

function Get-SatelliteState {
    # Ready, Unavailable or Missing.
    param($Client, [string]$EntryId)
    $satellites = @(Get-HaEntities $Client 'esphome' 'assist_satellite' $EntryId)
    if ($satellites.Count -eq 0) { return 'Missing' }
    $state = Get-HaState $Client $satellites[0].entity_id
    if (-not $state -or $state -eq 'unavailable') { return 'Unavailable' }
    return 'Ready'
}

function Repair-HaEcho {
    # Waits for the Echo. If it stays unavailable, reloads its ESPHome entry once and waits again.
    param($Client, [string]$EntryId, [int]$WaitSeconds = 45)
    Write-Info 'Waiting for the Echo to connect.'
    if (Wait-Until { (Get-SatelliteState $Client $EntryId) -eq 'Ready' } $WaitSeconds) { Write-Good 'The Echo is connected.'; return $true }
    Write-Warn 'The Echo is still unavailable. Reloading its entry in Home Assistant.'
    $answer = Invoke-HaRest $Client 'POST' "/api/config/config_entries/entry/$EntryId/reload"
    if ($answer.Status -ne 200) { Write-Bad "The reload failed (code $($answer.Status))."; return $false }
    if (Wait-Until { (Get-SatelliteState $Client $EntryId) -eq 'Ready' } $WaitSeconds) { Write-Good 'The Echo is connected after the reload.'; return $true }
    Write-Bad 'The Echo is still unavailable. If its ring spins orange it may be off the Wi-Fi: see docs/TROUBLESHOOTING.md.'
    return $false
}

# --- Gemini, Claude and Google Translate ------------------------------------

function Add-HaKeyIntegration {
    # Adds an integration that needs an API key. The key is typed as hidden input and goes only to Home Assistant.
    # Returns $true when the integration is there.
    param($Client, [string]$Domain, [string]$Name, [bool]$Required)
    $entries = @(Get-HaEntries $Client $Domain)
    if ($entries.Count -gt 0) {
        if (@($entries | Where-Object { $_.state -eq 'loaded' }).Count -gt 0) { Write-Good "$Name is already set up."; return $true }
        Write-Warn "$Name is set up but not working (state: $($entries[0].state)). Open Settings > Devices & services > $Name to see why."
        return $false
    }
    for ($try = 1; $try -le 3; $try++) {
        $question = "$Name API key (hidden)"
        if (-not $Required) { $question = "$Name API key (hidden, Enter to skip)" }
        $key = Read-Secret $question
        if ($null -eq $key) {
            if (-not $Required) { Write-Info "$Name was skipped."; return $false }
            Write-Info 'This key is needed.'
            continue
        }
        try { $result = Invoke-HaFlow $Client $Domain @{ api_key = (ConvertFrom-Secret $key) } } finally { $key.Dispose() }
        if ($result.Outcome -ne 'Failed') { Write-Good "$Name is set up."; return $true }
        Write-Bad (Get-FlowReasonText $result.Reason)
    }
    return $false
}

function Add-HaGoogleTranslate {
    param($Client)
    if (@(Get-HaEntries $Client 'google_translate').Count -gt 0) { Write-Good 'Google Translate speech is already set up.'; return }
    $result = Invoke-HaFlow $Client 'google_translate' @{ language = 'en'; tld = 'com' }
    if ($result.Outcome -eq 'Failed') { throw "Google Translate speech was not added. $(Get-FlowReasonText $result.Reason)" }
    Write-Good 'Added Google Translate speech.'
}

function Get-FirstEntityId {
    param($Client, [string]$Platform, [string]$Domain)
    $entity = @(Get-HaEntities $Client $Platform $Domain) | Select-Object -First 1
    if ($entity) { return [string]$entity.entity_id }
    return ''
}

function Get-EngineLanguage {
    # Asks Home Assistant for the engine's own name of the language, for example en-IN for Gemini and en-in for Google.
    param($Client, [string]$Command, [string]$EngineId, [string]$Language)
    $answer = Invoke-HaCommand $Client $Command @{ language = $Language }
    foreach ($provider in @($answer.providers)) {
        if ($provider.engine_id -eq $EngineId) { return [string](@($provider.supported_languages) | Select-Object -First 1) }
    }
    return ''
}

# --- the Assist pipeline ----------------------------------------------------

function Set-HaPipeline {
    # Creates or updates our own pipeline and makes it the preferred one. Other pipelines are not changed.
    param($Client, [string]$Language, [string]$SpeechToText, [string]$Agent, [string]$TextToSpeech)
    $sttLanguage = Get-EngineLanguage $Client 'stt/engine/list' $SpeechToText $Language
    if (-not $sttLanguage) { throw "Gemini speech-to-text does not support the language $Language." }
    $ttsLanguage = Get-EngineLanguage $Client 'tts/engine/list' $TextToSpeech $Language
    if (-not $ttsLanguage) { throw "Google Translate speech does not support the language $Language." }

    $fields = @{
        name = $script:PipelineName
        language = $Language
        stt_engine = $SpeechToText
        stt_language = $sttLanguage
        conversation_engine = $Agent
        conversation_language = '*'
        tts_engine = $TextToSpeech
        tts_language = $ttsLanguage
        tts_voice = $null
        wake_word_entity = $null
        wake_word_id = $null
        prefer_local_intents = $true
    }
    $list = Invoke-HaCommand $Client 'assist_pipeline/pipeline/list'
    $mine = @($list.pipelines | Where-Object { $_ -and $_.name -eq $script:PipelineName }) | Select-Object -First 1
    if ($mine) {
        $sound = Get-Prop $mine 'acknowledge_media_id'
        if ($sound) { $fields.acknowledge_media_id = $sound }
        $fields.pipeline_id = $mine.id
        [void](Invoke-HaCommand $Client 'assist_pipeline/pipeline/update' $fields)
        $id = [string]$mine.id
        Write-Good "Updated the assistant '$($script:PipelineName)'."
    } else {
        $id = [string](Invoke-HaCommand $Client 'assist_pipeline/pipeline/create' $fields).id
        Write-Good "Created the assistant '$($script:PipelineName)'."
    }
    [void](Invoke-HaCommand $Client 'assist_pipeline/pipeline/set_preferred' @{ pipeline_id = $id })

    $list = Invoke-HaCommand $Client 'assist_pipeline/pipeline/list'
    $saved = @($list.pipelines | Where-Object { $_ -and $_.id -eq $id }) | Select-Object -First 1
    if ($list.preferred_pipeline -ne $id -or -not $saved.stt_engine -or -not $saved.tts_engine) { throw 'Home Assistant did not keep the assistant as it was sent.' }
    Write-Good "It is now the preferred assistant: $SpeechToText, $Agent, $TextToSpeech."
}

function Test-EchoUsesPreferred {
    param($Client, [string]$EntryId)
    foreach ($select in @(Get-HaEntities $Client 'esphome' 'select' $EntryId | Where-Object { $_.translation_key -eq 'pipeline' })) {
        $state = Get-HaState $Client $select.entity_id
        if ($state -and $state -ne 'preferred' -and $state -ne 'unavailable' -and $state -ne $script:PipelineName) { return $state }
    }
    return ''
}

# --- all together -----------------------------------------------------------

function Invoke-AssistSetup {
    # Returns a short report. Throws a plain message when it cannot go on.
    param($Client, [string]$LanUrl, [string]$EchoAddress, [string]$Language)
    $report = [pscustomobject]@{ EchoReady = $false; UsesClaude = $false; ClaudeAdded = $false }

    $version = [string](Get-Prop (Invoke-HaRest $Client 'GET' '/api/config').Data 'version' '')
    if ($version -match '^(\d+)\.(\d+)' -and ([int]$Matches[1] * 100 + [int]$Matches[2]) -lt 202608) {
        Write-Warn "Home Assistant $version is too old for the Echo software. It needs 2026.8 or later. Please update it."
    }
    Set-HaInternalUrl $Client $LanUrl

    Write-Title 'Google Gemini'
    Write-Info 'You need your own API key: https://aistudio.google.com/app/apikey'
    if (-not (Add-HaKeyIntegration $Client $script:Gemini 'Google Gemini' $true)) { throw 'Google Gemini is needed to understand speech. Run setup.ps1 again when you have a working key.' }

    Write-Title 'Anthropic Claude (optional)'
    Write-Info 'Claude answers the questions if you give a key. Without one, Gemini does. Claude costs money and has no free tier.'
    $before = @(Get-HaEntries $Client $script:Claude).Count
    $report.UsesClaude = Add-HaKeyIntegration $Client $script:Claude 'Anthropic Claude' $false
    $report.ClaudeAdded = ($report.UsesClaude -and $before -eq 0)

    Write-Title 'Voice assistant'
    Add-HaGoogleTranslate $Client
    $stt = Wait-Until { Get-FirstEntityId $Client $script:Gemini 'stt' } 30
    if (-not $stt) {
        Write-Warn 'Google Gemini has no speech-to-text service yet. An older setup does not have one.'
        Write-Info 'In Home Assistant: Settings > Devices & services > Google Gemini > Add speech-to-text service > Submit.'
        Wait-Enter 'Press Enter when it is added'
        $stt = Wait-Until { Get-FirstEntityId $Client $script:Gemini 'stt' } 30
        if (-not $stt) { throw 'There is still no Gemini speech-to-text service.' }
    }
    $platform = $script:Gemini
    if ($report.UsesClaude) { $platform = $script:Claude }
    $agent = Wait-Until { Get-FirstEntityId $Client $platform 'conversation' } 30
    if (-not $agent) { throw 'No conversation agent was found. In Home Assistant, open the integration and choose Add conversation agent.' }
    $tts = Wait-Until { Get-FirstEntityId $Client 'google_translate' 'tts' } 30
    if (-not $tts) { throw 'No Google Translate voice was found.' }
    Set-HaPipeline $Client $Language $stt $agent $tts

    Write-Title 'Echo'
    $entryId = Add-HaEcho $Client $EchoAddress
    if ($entryId) {
        $report.EchoReady = Repair-HaEcho $Client $entryId
        $other = Test-EchoUsesPreferred $Client $entryId
        if ($other) { Write-Warn "The Echo uses the assistant '$other'. On its device page, set Assistant to Preferred." }
    } else { Write-Warn 'The Echo was not added. Run setup.ps1 again when it is on the Wi-Fi.' }
    return $report
}

function Show-ClaudeWebSearchClicks {
    # Shown, not automated: the form has two pages, the fields on the second depend on the model, and sending it
    # replaces the saved options. A script could overwrite what you set there yourself.
    Write-Title 'Current news for Claude: do this by hand'
    Write-Info '1. In Home Assistant open Settings > Devices & services > Anthropic.'
    Write-Info '2. Next to "Claude conversation" click the cogwheel.'
    Write-Info '3. In "Instructions" add this line at the end, exactly as it is:'
    Write-Host ''
    Write-Host "Today's date is {{ now().strftime('%d %B %Y') }}. Use web search for news, weather and anything recent."
    Write-Host ''
    Write-Info '4. Turn off "Recommended model settings" and click Submit. A second page opens.'
    Write-Info '5. Turn on "Enable web search" and "Enable web fetch". Click Submit.'
    Write-Info 'Web search costs extra. See the README for the price.'
}
