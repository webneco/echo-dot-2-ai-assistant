# A pretend Home Assistant for the tests. It speaks real HTTP and WebSocket on localhost, and is as strict as the real
# one (2026.12.4) about the fields it accepts. It holds no real data and never leaves this PC.

$script:MockHandler = {
    param($Shared, $Context)

    function ConvertTo-MockJson { param($Value) if ($null -eq $Value) { 'null' } else { ConvertTo-Json -InputObject $Value -Depth 10 -Compress } }

    function Send-Json {
        param($Response, [int]$Status, [string]$Json)
        $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
        $Response.StatusCode = $Status
        $Response.ContentType = 'application/json'
        $Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $Response.Close()
    }

    function New-Entry {
        param([string]$Domain, [string]$Title)
        $Shared.Counter++
        return @{ entry_id = "entry$($Shared.Counter)"; domain = $Domain; title = $Title; source = 'user'; state = 'loaded'; disabled_by = $null }
    }

    function Add-Entity {
        param([string]$EntityId, [string]$Platform, [string]$EntryId, $Key = $null)
        [void]$Shared.Entities.Add(@{ entity_id = $EntityId; platform = $Platform; config_entry_id = $EntryId; disabled_by = $null; translation_key = $Key })
    }

    function Get-FlowAnswer {
        # The answer to a filled-in form, as the real config flows give it. $null means the fields were wrong.
        param([string]$Domain, $Form, [string]$FlowId)
        $names = @($Form.PSObject.Properties | ForEach-Object { $_.Name } | Sort-Object) -join ','
        switch ($Domain) {
            'esphome' {
                if ($names -ne 'host,port' -or $Form.port -isnot [int]) { return $null }
                if ($Shared.EchoError) {
                    if ($Shared.EchoError -eq 'encryption_key') { return @{ type = 'form'; flow_id = $FlowId; step_id = 'encryption_key'; errors = @{} } }
                    return @{ type = 'form'; flow_id = $FlowId; step_id = 'user'; errors = @{ base = $Shared.EchoError } }
                }
                $known = @($Shared.Entries | Where-Object { $_.domain -eq 'esphome' }) | Select-Object -First 1
                if ($known) { return @{ type = 'abort'; reason = 'already_configured_updates'; description_placeholders = @{ title = $known.title } } }
                $entry = New-Entry 'esphome' 'Echo Dot 2 abc123'
                [void]$Shared.Entries.Add($entry)
                Add-Entity 'assist_satellite.echo_dot_2' 'esphome' $entry.entry_id
                Add-Entity 'select.echo_dot_2_assistant' 'esphome' $entry.entry_id 'pipeline'
                return @{ type = 'create_entry'; title = $entry.title; result = $entry }
            }
            'google_generative_ai_conversation' {
                if ($names -ne 'api_key') { return $null }
                if ($Form.api_key -ne $Shared.GeminiKey) { return @{ type = 'form'; flow_id = $FlowId; step_id = 'api'; errors = @{ base = 'invalid_auth' } } }
                $entry = New-Entry $Domain 'Google Generative AI'
                [void]$Shared.Entries.Add($entry)
                Add-Entity 'conversation.google_ai_conversation' $Domain $entry.entry_id
                Add-Entity 'tts.google_ai_tts' $Domain $entry.entry_id
                Add-Entity 'stt.google_ai_stt' $Domain $entry.entry_id
                return @{ type = 'create_entry'; title = $entry.title; result = $entry }
            }
            'anthropic' {
                if ($names -ne 'api_key') { return $null }
                if ($Form.api_key -ne $Shared.ClaudeKey) { return @{ type = 'form'; flow_id = $FlowId; step_id = 'user'; errors = @{ base = 'authentication_error' } } }
                $entry = New-Entry $Domain 'Claude'
                [void]$Shared.Entries.Add($entry)
                Add-Entity 'conversation.claude_conversation' $Domain $entry.entry_id
                return @{ type = 'create_entry'; title = $entry.title; result = $entry }
            }
            'google_translate' {
                if ($names -ne 'language,tld') { return $null }
                $entry = New-Entry $Domain 'Google Translate text-to-speech'
                [void]$Shared.Entries.Add($entry)
                Add-Entity 'tts.google_translate_en_com' $Domain $entry.entry_id
                return @{ type = 'create_entry'; title = $entry.title; result = $entry }
            }
        }
        return $null
    }

    function Invoke-MockCommand {
        # Returns @{ ok; value } like the WebSocket API.
        param($Message)
        $names = @($Message.PSObject.Properties | ForEach-Object { $_.Name } | Where-Object { $_ -ne 'id' -and $_ -ne 'type' })
        $pipelineFields = 'conversation_engine', 'conversation_language', 'language', 'name', 'stt_engine', 'stt_language', 'tts_engine', 'tts_language', 'tts_voice', 'wake_word_entity', 'wake_word_id'
        $optional = 'prefer_local_intents', 'acknowledge_media_id'
        switch ($Message.type) {
            'auth/current_user' { return @{ ok = $true; value = @{ id = 'user1'; name = 'Test'; is_owner = $Shared.IsAdmin; is_admin = $Shared.IsAdmin } } }
            'config/entity_registry/list' { return @{ ok = $true; value = @($Shared.Entities.ToArray()) } }
            'config/core/update' {
                if (@($names | Where-Object { $_ -notin 'internal_url', 'external_url' }).Count -gt 0) { return @{ ok = $false; value = 'extra keys not allowed' } }
                if (([Uri]$Message.internal_url).AbsolutePath -ne '/') { return @{ ok = $false; value = 'url is not allowed to have a path component' } }
                $Shared.InternalUrl = $Message.internal_url
                return @{ ok = $true; value = $null }
            }
            'stt/engine/list' {
                $match = @('en-IN', 'hi-IN', 'en-US' | Where-Object { $_ -eq $Message.language })
                return @{ ok = $true; value = @{ providers = @(@{ engine_id = 'stt.google_ai_stt'; supported_languages = $match }) } }
            }
            'tts/engine/list' {
                $match = switch ($Message.language) { 'en-IN' { 'en-in', 'en' } 'en-US' { 'en-us', 'en' } 'hi-IN' { , 'hi' } default { , @() } }
                return @{ ok = $true; value = @{ providers = @(@{ engine_id = 'tts.google_ai_tts'; supported_languages = @('en-US') }, @{ engine_id = 'tts.google_translate_en_com'; supported_languages = @($match) }) } }
            }
            'assist_pipeline/pipeline/list' { return @{ ok = $true; value = @{ pipelines = @($Shared.Pipelines.ToArray()); preferred_pipeline = $Shared.Preferred } } }
            { $_ -in 'assist_pipeline/pipeline/create', 'assist_pipeline/pipeline/update' } {
                $isUpdate = $Message.type -like '*update'
                $given = @($names | Where-Object { $_ -ne 'pipeline_id' })
                $missing = @($pipelineFields | Where-Object { $given -notcontains $_ })
                $extra = @($given | Where-Object { $pipelineFields -notcontains $_ -and $optional -notcontains $_ })
                if ($missing.Count -or $extra.Count -or ($isUpdate -ne ($names -contains 'pipeline_id'))) { return @{ ok = $false; value = "invalid fields: $missing $extra" } }
                $pipeline = @{}
                foreach ($name in $given) { $pipeline[$name] = $Message.$name }
                if ($isUpdate) {
                    $old = @($Shared.Pipelines | Where-Object { $_.id -eq $Message.pipeline_id })
                    if ($old.Count -eq 0) { return @{ ok = $false; value = 'Unable to find pipeline' } }
                    $pipeline.id = $Message.pipeline_id
                    $Shared.Pipelines.Remove($old[0])
                } else { $Shared.Counter++; $pipeline.id = "pipeline$($Shared.Counter)" }
                [void]$Shared.Pipelines.Add($pipeline)
                return @{ ok = $true; value = $pipeline }
            }
            'assist_pipeline/pipeline/set_preferred' {
                if (@($Shared.Pipelines | Where-Object { $_.id -eq $Message.pipeline_id }).Count -eq 0) { return @{ ok = $false; value = 'unknown item' } }
                $Shared.Preferred = $Message.pipeline_id
                return @{ ok = $true; value = $null }
            }
        }
        return @{ ok = $false; value = 'Unknown command.' }
    }

    $none = [Threading.CancellationToken]::None
    if ($Context.Request.IsWebSocketRequest) {
        $socket = $Context.AcceptWebSocketAsync([NullString]::Value).GetAwaiter().GetResult().WebSocket
        function Send-Text {
            param([string]$Text)
            # In two parts on purpose: long answers arrive in pieces, and the client has to join them.
            $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
            $half = [int][Math]::Floor($bytes.Length / 2)
            $a = New-Object 'System.ArraySegment[byte]' -ArgumentList $bytes, 0, $half
            $b = New-Object 'System.ArraySegment[byte]' -ArgumentList $bytes, $half, ($bytes.Length - $half)
            [void]$socket.SendAsync($a, 'Text', $false, $none).GetAwaiter().GetResult()
            [void]$socket.SendAsync($b, 'Text', $true, $none).GetAwaiter().GetResult()
        }
        function Read-Text {
            $buffer = New-Object byte[] 65536
            $segment = New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $buffer)
            $part = $socket.ReceiveAsync($segment, $none).GetAwaiter().GetResult()
            if ($part.MessageType -eq 'Close') { return $null }
            return [Text.Encoding]::UTF8.GetString($buffer, 0, $part.Count)
        }
        try {
            Send-Text '{"type":"auth_required","ha_version":"2026.12.4"}'
            $auth = Read-Text | ConvertFrom-Json
            if ($auth.type -ne 'auth' -or $auth.access_token -ne $Shared.Token) { Send-Text '{"type":"auth_invalid","message":"Invalid access token or password"}'; return }
            Send-Text '{"type":"auth_ok","ha_version":"2026.12.4"}'
            $lastId = 0
            while ($text = Read-Text) {
                $message = $text | ConvertFrom-Json
                [void]$Shared.Calls.Add("WS $($message.type)")
                if ($message.id -le $lastId) { Send-Text "{`"id`":$($message.id),`"type`":`"result`",`"success`":false,`"error`":{`"code`":`"id_reuse`",`"message`":`"Identifier values have to increase.`"}}"; continue }
                $lastId = $message.id
                $answer = Invoke-MockCommand $message
                if ($answer.ok) { Send-Text "{`"id`":$($message.id),`"type`":`"result`",`"success`":true,`"result`":$(ConvertTo-MockJson $answer.value)}" }
                else { Send-Text "{`"id`":$($message.id),`"type`":`"result`",`"success`":false,`"error`":{`"code`":`"invalid_format`",`"message`":$(ConvertTo-MockJson $answer.value)}}" }
            }
        } catch { } finally { $socket.Dispose() }
        return
    }

    $request = $Context.Request
    $response = $Context.Response
    try {
        $path = $request.Url.AbsolutePath
        $method = $request.HttpMethod
        [void]$Shared.Calls.Add("$method $path")
        if ($path -eq '/manifest.json') { Send-Json $response 200 '{"name":"Home Assistant"}'; return }
        if ($path -eq '/api/onboarding') {
            if ($Shared.Onboarded) { Send-Json $response 404 '{}' } else { Send-Json $response 200 '[{"step":"user","done":false},{"step":"core_config","done":false}]' }
            return
        }
        if ($request.Headers['Authorization'] -ne "Bearer $($Shared.Token)") { Send-Json $response 401 '{"message":"401: Unauthorized"}'; return }
        $body = $null
        if ($request.HasEntityBody) { $body = (New-Object IO.StreamReader($request.InputStream, [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json }

        if ($path -eq '/api/') { Send-Json $response 200 '{"message":"API running."}'; return }
        if ($path -eq '/api/config') {
            Send-Json $response 200 (ConvertTo-MockJson @{ version = $Shared.Version; internal_url = $Shared.InternalUrl; external_url = $Shared.ExternalUrl; state = 'RUNNING' }); return
        }
        if ($method -eq 'GET' -and $path -eq '/api/config/config_entries/entry') {
            $domain = $request.QueryString['domain']
            $list = @($Shared.Entries | Where-Object { $_.domain -eq $domain })
            if ($list.Count -eq 0) { Send-Json $response 200 '[]' } else { Send-Json $response 200 (ConvertTo-MockJson $list) }
            return
        }
        if ($method -eq 'POST' -and $path -match '^/api/config/config_entries/entry/([^/]+)/reload$') {
            if ($Shared.ReloadFixes) { $Shared.EchoState = 'idle' }
            Send-Json $response 200 '{"require_restart":false}'; return
        }
        if ($method -eq 'POST' -and $path -eq '/api/config/config_entries/flow') {
            $Shared.Counter++
            $flowId = "flow$($Shared.Counter)"
            $Shared.Flows[$flowId] = [string]$body.handler
            Send-Json $response 200 (ConvertTo-MockJson @{ type = 'form'; flow_id = $flowId; handler = $body.handler; step_id = 'user'; data_schema = @(); errors = $null }); return
        }
        if ($path -match '^/api/config/config_entries/flow/([^/]+)$') {
            $flowId = $Matches[1]
            if (-not $Shared.Flows.ContainsKey($flowId)) { Send-Json $response 404 '{"message":"Invalid flow specified"}'; return }
            if ($method -eq 'DELETE') { $Shared.Flows.Remove($flowId); Send-Json $response 200 '{"message":"Flow aborted"}'; return }
            $answer = Get-FlowAnswer $Shared.Flows[$flowId] $body $flowId
            if ($null -eq $answer) { Send-Json $response 400 '{"errors":{"base":"schema"}}'; return }
            if ($answer.type -ne 'form') { $Shared.Flows.Remove($flowId) }
            Send-Json $response 200 (ConvertTo-MockJson $answer); return
        }
        if ($path -match '^/api/states/(.+)$') {
            $id = $Matches[1]
            if ($id -like 'assist_satellite.*') { Send-Json $response 200 (ConvertTo-MockJson @{ entity_id = $id; state = $Shared.EchoState }); return }
            if ($id -like 'select.*') { Send-Json $response 200 (ConvertTo-MockJson @{ entity_id = $id; state = $Shared.EchoAssistant }); return }
        }
        Send-Json $response 404 '{"message":"not found"}'
    } catch {
        [void]$Shared.Calls.Add("MOCK ERROR $($_.Exception.Message)")
        try { $response.StatusCode = 500; $response.Close() } catch { }
    }
}

function Start-MockHa {
    # The keys are made up for each run. They look like nothing real.
    $shared = [hashtable]::Synchronized(@{
            Token = 'mock-token-' + [Guid]::NewGuid().ToString('N'); GeminiKey = 'mock-gemini-' + [Guid]::NewGuid().ToString('N')
            ClaudeKey = 'mock-claude-' + [Guid]::NewGuid().ToString('N'); IsAdmin = $true; Onboarded = $true; Version = '2026.12.4'
            InternalUrl = $null; ExternalUrl = $null; EchoState = 'idle'; EchoError = ''; EchoAssistant = 'preferred'; ReloadFixes = $true
            Counter = 0; Preferred = 'pipeline0'; Flows = [hashtable]::Synchronized(@{})
            Entries = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
            Entities = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
            Pipelines = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
            Calls = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
        })
    # What a fresh Home Assistant starts with: a pipeline without speech.
    [void]$shared.Pipelines.Add(@{ id = 'pipeline0'; name = 'Home Assistant'; language = 'en'; conversation_engine = 'conversation.home_assistant'; conversation_language = 'en'
            stt_engine = $null; stt_language = $null; tts_engine = $null; tts_language = $null; tts_voice = $null; wake_word_entity = $null; wake_word_id = $null; prefer_local_intents = $false
        })

    $listener = $null
    foreach ($attempt in 1..20) {
        $port = Get-Random -Minimum 20000 -Maximum 45000
        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("http://localhost:$port/")
        try { $listener.Start(); break } catch { $listener = $null }
    }
    if (-not $listener) { throw 'The mock could not find a free port.' }

    $pool = [RunspaceFactory]::CreateRunspacePool(1, 8)
    $pool.Open()
    $loop = [PowerShell]::Create()
    [void]$loop.AddScript({
            param($Listener, $Pool, $Handler, $Shared)
            while ($Listener.IsListening) {
                try { $context = $Listener.GetContext() } catch { break }
                $worker = [PowerShell]::Create()
                $worker.RunspacePool = $Pool
                [void]$worker.AddScript($Handler).AddArgument($Shared).AddArgument($context)
                [void]$worker.BeginInvoke()
            }
        }).AddArgument($listener).AddArgument($pool).AddArgument($script:MockHandler.ToString()).AddArgument($shared)
    [void]$loop.BeginInvoke()
    return [pscustomobject]@{ Url = "http://localhost:$port"; Port = $port; State = $shared; Listener = $listener; Pool = $pool; Loop = $loop }
}

function Stop-MockHa {
    param($Mock)
    $Mock.Listener.Stop()
    $Mock.Listener.Close()
    $Mock.Loop.Dispose()
    [void]$Mock.Pool.BeginClose($null, $null)
}
