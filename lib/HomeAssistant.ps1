# A small client for Home Assistant's REST and WebSocket APIs.
# The shapes were read in the source of Home Assistant 2026.12.4: components/config/config_entries.py,
# components/config/core.py, components/config/entity_registry.py, components/assist_pipeline/pipeline.py,
# components/websocket_api/auth.py and the config flows of esphome, google_generative_ai_conversation,
# anthropic and google_translate.

Add-Type -AssemblyName System.Net.Http

# A read-only client may send these WebSocket commands and nothing else.
$script:ReadOnlyCommands = @(
    'auth/current_user', 'config/entity_registry/list', 'network/url',
    'assist_pipeline/pipeline/list', 'stt/engine/list', 'tts/engine/list', 'conversation/agent/list'
)

function New-HaClient {
    param([string]$BaseUrl, [System.Security.SecureString]$Token, [switch]$ReadOnly)
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $http = New-Object System.Net.Http.HttpClient($handler)
    $http.Timeout = [TimeSpan]::FromSeconds(90)
    return [pscustomobject]@{
        BaseUrl = $BaseUrl.TrimEnd('/'); Token = $Token; ReadOnly = [bool]$ReadOnly
        Http = $http; Socket = $null; LastId = 0
    }
}

function Close-HaClient {
    param($Client)
    if ($null -eq $Client) { return }
    if ($Client.Socket) { $Client.Socket.Dispose(); $Client.Socket = $null }
    $Client.Http.Dispose()
    if ($Client.Token) { $Client.Token.Dispose(); $Client.Token = $null }
}

# --- REST -------------------------------------------------------------------

function Invoke-HaRest {
    # Returns the status code and the parsed body. Status 0 means no answer. Never prints what was sent.
    param($Client, [string]$Method, [string]$Path, $Body = $null, [switch]$NoToken)
    if ($Client.ReadOnly -and $Method -ne 'GET') { throw 'This check may only read. A write was refused.' }
    $request = New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod($Method)), ($Client.BaseUrl + $Path))
    if (-not $NoToken -and $Client.Token) {
        $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', (ConvertFrom-Secret $Client.Token))
    }
    if ($null -ne $Body) {
        $json = ConvertTo-Json $Body -Depth 10 -Compress
        $request.Content = New-Object System.Net.Http.StringContent($json, [Text.Encoding]::UTF8, 'application/json')
    }
    try {
        $response = $Client.Http.SendAsync($request).GetAwaiter().GetResult()
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $status = [int]$response.StatusCode
        $response.Dispose()
    } catch { return [pscustomobject]@{ Status = 0; Data = $null } }
    finally { $request.Dispose() }
    $data = $null
    $text = [Text.Encoding]::UTF8.GetString($bytes)
    if ($text) { try { $data = ConvertFrom-Json $text } catch { $data = $null } }
    return [pscustomobject]@{ Status = $status; Data = $data }
}

function Test-HaAnswers {
    # True when Home Assistant itself answers at this address. Needs no token.
    param([string]$BaseUrl)
    $client = New-HaClient $BaseUrl
    try {
        $answer = Invoke-HaRest $client 'GET' '/manifest.json' -NoToken
        return ($answer.Status -eq 200 -and [string](Get-Prop $answer.Data 'name' '') -match 'Home Assistant')
    } finally { Close-HaClient $client }
}

function Test-HaNeedsAccount {
    # A new Home Assistant has no user yet. The page is gone (404) once the first setup is finished.
    param([string]$BaseUrl)
    $client = New-HaClient $BaseUrl
    try {
        $answer = Invoke-HaRest $client 'GET' '/api/onboarding' -NoToken
        if ($answer.Status -ne 200) { return $false }
        foreach ($step in @($answer.Data)) { if (-not $step.done) { return $true } }
        return $false
    } finally { Close-HaClient $client }
}

function Test-HaToken {
    # Returns Ok, Wrong, NotAdmin or NoAnswer.
    param($Client)
    $answer = Invoke-HaRest $Client 'GET' '/api/'
    if ($answer.Status -eq 0) { return 'NoAnswer' }
    if ($answer.Status -ne 200) { return 'Wrong' }
    $user = Invoke-HaCommand $Client 'auth/current_user'
    if (-not (Get-Prop $user 'is_admin' $false)) { return 'NotAdmin' }
    return 'Ok'
}

# --- WebSocket --------------------------------------------------------------

function Receive-HaMessage {
    param($Client)
    $buffer = New-Object byte[] 65536
    $stream = New-Object System.IO.MemoryStream
    $cancel = New-Object System.Threading.CancellationTokenSource(60000)
    try {
        do {
            $segment = New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $buffer)
            $part = $Client.Socket.ReceiveAsync($segment, $cancel.Token).GetAwaiter().GetResult()
            if ($part.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'Home Assistant closed the connection.' }
            $stream.Write($buffer, 0, $part.Count)
        } while (-not $part.EndOfMessage)
        return (ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($stream.ToArray())))
    } finally { $stream.Dispose(); $cancel.Dispose() }
}

function Send-HaMessage {
    param($Client, $Message)
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $Message -Depth 10 -Compress))
    $segment = New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $bytes)
    $cancel = New-Object System.Threading.CancellationTokenSource(30000)
    try {
        [void]$Client.Socket.SendAsync($segment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cancel.Token).GetAwaiter().GetResult()
    } finally { $cancel.Dispose() }
}

function Connect-HaSocket {
    param($Client)
    if ($Client.Socket -and $Client.Socket.State -eq 'Open') { return }
    if ($Client.Socket) { $Client.Socket.Dispose() }
    $Client.Socket = New-Object System.Net.WebSockets.ClientWebSocket
    $Client.Socket.Options.Proxy = $null
    $Client.LastId = 0
    $address = [Uri](($Client.BaseUrl -replace '^http', 'ws') + '/api/websocket')
    $cancel = New-Object System.Threading.CancellationTokenSource(30000)
    try { [void]$Client.Socket.ConnectAsync($address, $cancel.Token).GetAwaiter().GetResult() } finally { $cancel.Dispose() }
    $hello = Receive-HaMessage $Client
    if ($hello.type -ne 'auth_required') { throw 'Home Assistant answered in an unexpected way.' }
    Send-HaMessage $Client @{ type = 'auth'; access_token = (ConvertFrom-Secret $Client.Token) }
    $answer = Receive-HaMessage $Client
    if ($answer.type -ne 'auth_ok') { throw 'Home Assistant did not accept the access token.' }
}

function Invoke-HaCommand {
    # Sends one WebSocket command and returns its result. Throws with Home Assistant's own words when it fails.
    param($Client, [string]$Type, [hashtable]$Fields = @{})
    if ($Client.ReadOnly -and $script:ReadOnlyCommands -notcontains $Type) { throw "This check may only read. '$Type' was refused." }
    Connect-HaSocket $Client
    $Client.LastId++
    $id = $Client.LastId
    $message = @{ id = $id; type = $Type }
    foreach ($key in $Fields.Keys) { $message[$key] = $Fields[$key] }
    Send-HaMessage $Client $message
    while ($true) {
        $answer = Receive-HaMessage $Client
        if ($answer.type -ne 'result' -or $answer.id -ne $id) { continue }
        if (-not $answer.success) { throw "Home Assistant refused '$Type': $($answer.error.message)" }
        return $answer.result
    }
}

# --- integrations -----------------------------------------------------------

function Get-HaEntries {
    param($Client, [string]$Domain)
    $answer = Invoke-HaRest $Client 'GET' "/api/config/config_entries/entry?domain=$Domain"
    if ($answer.Status -ne 200) { throw "Home Assistant did not list its integrations (code $($answer.Status))." }
    return @($answer.Data | Where-Object { $_ -and $_.source -ne 'ignore' })
}

function Invoke-HaFlow {
    # Starts "Add integration" for a domain, sends the first form, and reports what came of it.
    # Outcome: Created, Exists or Failed. A flow that did not finish is cancelled.
    param($Client, [string]$Domain, [hashtable]$Form)
    $result = [pscustomobject]@{ Outcome = 'Failed'; Reason = 'unexpected'; EntryId = ''; Title = '' }
    $path = '/api/config/config_entries/flow'
    $first = Invoke-HaRest $Client 'POST' $path @{ handler = $Domain }
    if ($first.Status -ne 200) { $result.Reason = "code $($first.Status)"; return $result }
    $step = $first.Data
    if ($step.type -eq 'form') {
        $flowId = $step.flow_id
        $second = Invoke-HaRest $Client 'POST' "$path/$flowId" $Form
        if ($second.Status -eq 200) { $step = $second.Data } else { $step = $null; $result.Reason = "code $($second.Status)" }
        $isOpen = ($null -eq $step) -or ($step.type -ne 'create_entry' -and $step.type -ne 'abort')
        if ($isOpen) { [void](Invoke-HaRest $Client 'DELETE' "$path/$flowId") }
        if ($null -eq $step) { return $result }
    }
    switch ($step.type) {
        'create_entry' {
            $result.Outcome = 'Created'
            $result.Reason = ''
            $result.EntryId = [string]$step.result.entry_id
            $result.Title = [string]$step.result.title
        }
        'abort' {
            $result.Reason = [string]$step.reason
            if ($result.Reason -like 'already_configured*') {
                $result.Outcome = 'Exists'
                $result.Title = [string](Get-Prop (Get-Prop $step 'description_placeholders') 'title' '')
            }
        }
        'form' {
            $result.Reason = [string](Get-Prop (Get-Prop $step 'errors') 'base' '')
            if (-not $result.Reason) { $result.Reason = "step_$($step.step_id)" }
        }
        'menu' { $result.Reason = "step_$($step.step_id)" }
    }
    return $result
}

function Get-HaEntities {
    # Entities of one integration, for example every speech-to-text entity of Google Gemini.
    param($Client, [string]$Platform, [string]$Domain, [string]$EntryId = '')
    $all = Invoke-HaCommand $Client 'config/entity_registry/list'
    return @($all | Where-Object {
            $_ -and $_.platform -eq $Platform -and $_.entity_id -like "$Domain.*" -and -not $_.disabled_by -and
            (-not $EntryId -or $_.config_entry_id -eq $EntryId)
        })
}

function Get-HaState {
    # The state text of an entity, or an empty text when it does not exist.
    param($Client, [string]$EntityId)
    $answer = Invoke-HaRest $Client 'GET' "/api/states/$EntityId"
    if ($answer.Status -ne 200) { return '' }
    return [string](Get-Prop $answer.Data 'state' '')
}
