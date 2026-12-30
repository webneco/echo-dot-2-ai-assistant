# Shared helpers: messages, questions, secrets, progress and running programs.
# Dot-source this file. Works in Windows PowerShell 5.1. ASCII only: PowerShell 5.1 misreads other characters.

Set-StrictMode -Version 1

$script:IsDryRun = $false
$script:PollMilliseconds = 2000

# --- messages ---------------------------------------------------------------

function Write-Title { param([string]$Text) Write-Host ''; Write-Host "== $Text ==" -ForegroundColor Cyan }
function Write-Info { param([string]$Text) Write-Host "   $Text" }
function Write-Good { param([string]$Text) Write-Host "   [OK] $Text" -ForegroundColor Green }
function Write-Warn { param([string]$Text) Write-Host "   [!]  $Text" -ForegroundColor Yellow }
function Write-Bad { param([string]$Text) Write-Host "   [X]  $Text" -ForegroundColor Red }
function Write-Would { param([string]$Text) Write-Host "   [dry run] Would $Text" -ForegroundColor Magenta }

# Stops the setup with a plain message. setup.ps1 catches it, so the user sees no stack trace.
function Stop-Setup {
    param([string]$Message)
    throw (New-Object System.OperationCanceledException($Message))
}

# --- questions --------------------------------------------------------------

function Read-Answer {
    param([string]$Question, [string]$Default = '')
    $shown = $Question
    if ($Default) { $shown = "$Question [$Default]" }
    if ($script:IsDryRun) { Write-Would "ask: $shown"; return $Default }
    $answer = Read-Host "   $shown"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return $answer.Trim()
}

function Confirm-Choice {
    param([string]$Question, [bool]$Default = $true)
    $hint = 'y/N'
    if ($Default) { $hint = 'Y/n' }
    if ($script:IsDryRun) { Write-Would "ask: $Question [$hint]"; return $Default }
    while ($true) {
        $answer = Read-Host "   $Question [$hint]"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        if ($answer -match '^\s*(y|yes)\s*$') { return $true }
        if ($answer -match '^\s*(n|no)\s*$') { return $false }
        Write-Info 'Please type y or n.'
    }
}

function Wait-Enter {
    param([string]$Text = 'Press Enter when you are done')
    if ($script:IsDryRun) { Write-Would "wait: $Text"; return }
    [void](Read-Host "   $Text")
}

# --- secrets ----------------------------------------------------------------
# Secrets are typed as hidden input and stay in memory. Nothing here writes or prints them.

function Read-Secret {
    param([string]$Question)
    if ($script:IsDryRun) { Write-Would "ask for hidden input: $Question"; return $null }
    $secret = Read-Host "   $Question" -AsSecureString
    if ($null -eq $secret -or $secret.Length -eq 0) { return $null }
    # Pasted keys often carry a space or a line end with them.
    $plain = (ConvertFrom-Secret $secret).Trim()
    if (-not $plain) { return $null }
    return (ConvertTo-Secret $plain)
}

function ConvertTo-Secret {
    param([string]$Text)
    $secret = New-Object System.Security.SecureString
    foreach ($character in $Text.ToCharArray()) { $secret.AppendChar($character) }
    $secret.MakeReadOnly()
    return $secret
}

function ConvertFrom-Secret {
    param([System.Security.SecureString]$Secret)
    if ($null -eq $Secret) { return '' }
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secret)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

# --- small checks -----------------------------------------------------------

function Get-Prop {
    # Reads a property that may be missing.
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Test-IPv4 {
    param([string]$Text)
    if ($Text -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $false }
    foreach ($part in $Text.Split('.')) { if ([int]$part -gt 255) { return $false } }
    return $true
}

function Wait-Until {
    # Runs $Test until it returns something true. Returns that value, or $null when the time is up.
    param([scriptblock]$Test, [int]$Seconds = 60)
    $waitDeadline = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        $waitResult = & $Test
        if ($waitResult) { return $waitResult }
        if ((Get-Date) -ge $waitDeadline) { return $null }
        Start-Sleep -Milliseconds $script:PollMilliseconds
    }
}

# --- progress ---------------------------------------------------------------
# Holds only the names of finished steps and the chosen language. No addresses, names, tokens or keys.

function Read-Progress {
    param([string]$Path)
    $progress = @{ Done = @(); Language = '' }
    if (Test-Path -LiteralPath $Path) {
        try {
            $saved = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
            $progress.Done = @(Get-Prop $saved 'done' @() | Where-Object { $_ -match '^[a-z]+$' })
            $language = [string](Get-Prop $saved 'language' '')
            if (Test-LanguageTag $language) { $progress.Language = $language }
        } catch { Write-Warn 'The progress file could not be read. Starting from the first step.' }
    }
    return $progress
}

function Save-Progress {
    param([string]$Path, $Progress)
    if ($script:IsDryRun) { return }
    $folder = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $folder)) { [void](New-Item -ItemType Directory -Path $folder) }
    $json = ConvertTo-Json @{ done = @($Progress.Done); language = [string]$Progress.Language }
    [IO.File]::WriteAllText($Path, $json)
}

function Test-LanguageTag {
    param([string]$Text)
    return ($Text -cmatch '^[a-z]{2,3}(-[A-Z]{2})?$')
}

# --- programs ---------------------------------------------------------------

function Find-Tool {
    param([string]$Name)
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    return $null
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-NativeArgument {
    param([string]$Text)
    if ($Text -and $Text -notmatch '[\s"]') { return $Text }
    $escaped = [regex]::Replace($Text, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Invoke-Program {
    # Runs a program, waits, and returns its exit code and output. Does not use PowerShell's own stderr handling,
    # which turns harmless messages into errors in Windows PowerShell 5.1.
    param([string]$Path, [string[]]$Arguments = @(), [int]$TimeoutSeconds = 60)
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $Path
    $start.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $start
    try { [void]$process.Start() }
    catch { return [pscustomobject]@{ ExitCode = -1; Output = ''; ErrorText = 'The program could not be started.' } }
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $process.Kill() } catch { }
        return [pscustomobject]@{ ExitCode = -1; Output = ''; ErrorText = "No answer after $TimeoutSeconds seconds." }
    }
    return [pscustomobject]@{
        ExitCode  = $process.ExitCode
        Output    = ([string]$output.Result).Trim()
        ErrorText = ([string]$errors.Result).Trim()
    }
}

function Test-RealPython {
    # Windows has a fake python.exe that only opens the Store. Running it is the way to tell them apart.
    foreach ($name in 'python', 'python3') {
        $path = Find-Tool $name
        if (-not $path) { continue }
        $result = Invoke-Program $path @('-c', 'print(40 + 2)') 20
        if ($result.ExitCode -eq 0 -and $result.Output -eq '42') { return $true }
    }
    return $false
}

function Find-GitBash {
    # Looks upwards from git.exe, then in the usual place. Never the bash.exe of Windows itself: that one is WSL.
    $folders = @()
    $git = Find-Tool 'git'
    if ($git) {
        $folder = Split-Path -Parent $git
        while ($folder) { $folders += $folder; $folder = Split-Path -Parent $folder }
    }
    if ($env:ProgramFiles) { $folders += (Join-Path $env:ProgramFiles 'Git') }
    if ($env:LOCALAPPDATA) { $folders += (Join-Path $env:LOCALAPPDATA 'Programs\Git') }
    foreach ($folder in $folders) {
        $candidate = Join-Path $folder 'git-bash.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Get-WindowsFacts {
    $build = [Environment]::OSVersion.Version.Build
    $chip = $env:PROCESSOR_ARCHITEW6432
    if (-not $chip) { $chip = $env:PROCESSOR_ARCHITECTURE }
    try {
        $machine = [string](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
        if ($machine) { $chip = $machine }
    } catch { }
    return [pscustomobject]@{ Build = $build; IsArm = ($chip -match 'ARM') }
}
