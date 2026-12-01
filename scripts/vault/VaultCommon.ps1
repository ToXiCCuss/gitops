<#
Shared functions of the PowerShell tools in this folder (Sync-VaultToKeePassXC.ps1, Rotate-ResticPasswords.ps1). Not a script to run:
the tools load it with ". (Join-Path $PSScriptRoot 'VaultCommon.ps1')" into their own scope.

The tool has to set before it calls them: $script:VaultPath (the Vault CLI) and $ProcessTimeoutSeconds (default for Invoke-Program).
Values (secrets) go to other programs through their standard input only, never through the command line, and are never printed.
#>

function Write-Info($Text) { Write-Host "[INFO]  $Text" -ForegroundColor Cyan }
function Write-Success($Text) { Write-Host "[OK]    $Text" -ForegroundColor Green }
function Write-Notice($Text) { Write-Host "[WARN]  $Text" -ForegroundColor Yellow }
function Write-Failure($Text) { Write-Host "[ERROR] $Text" -ForegroundColor Red }

# --- Processes -------------------------------------------------------------------------------------------------------------------

# The standard input of a started process is written with the encoding of the console. With a UTF-8 console that includes a byte order
# mark in front of the first line, which would end up in the master password or a secret. So the console encoding is switched to
# UTF-8 without BOM while the process starts; if that is not possible, nothing is written.
function Start-ProcessWithoutBom {
    param([Parameter(Mandatory)][System.Diagnostics.ProcessStartInfo]$StartInfo)

    $previous = [Console]::InputEncoding
    $switched = $false
    if ($StartInfo.RedirectStandardInput -and $previous.GetPreamble().Length -gt 0) {
        try { [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false); $switched = $true }
        catch { throw 'This console writes a byte order mark to the standard input of a program and the encoding cannot be changed. Use a normal PowerShell console (not a hosted one).' }
    }
    try { return [System.Diagnostics.Process]::Start($StartInfo) }
    finally { if ($switched) { [Console]::InputEncoding = $previous } }
}

# One argument as CommandLineToArgvW reads it back (backslashes before a quote are doubled).
function ConvertTo-Argument {
    param([string]$Argument)

    if ($Argument -ne '' -and $Argument -notmatch '[\s"]') { return $Argument }
    $quoted = [regex]::Replace($Argument, '(\\*)"', '$1$1\"')
    $quoted = [regex]::Replace($quoted, '(\\+)$', '$1$1')
    return '"' + $quoted + '"'
}

# Runs a program. The text goes to its standard input (UTF-8, no BOM); it never shows up in the process list. Returns the exit code
# and what the program wrote to stdout and stderr.
function Invoke-Program {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$StandardInput = '',
        [int]$TimeoutSeconds = $ProcessTimeoutSeconds
    )

    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.Arguments = ($Arguments | ForEach-Object { ConvertTo-Argument -Argument $_ }) -join ' '
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $start.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $process = Start-ProcessWithoutBom -StartInfo $start
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($StandardInput)
    try { $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length) } catch { Write-Verbose 'The program closed its standard input early' }
    try { $process.StandardInput.Close() } catch { Write-Verbose 'The standard input was already closed' }
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $process.Kill() } catch { Write-Verbose 'The program ended on its own' }
        throw "$([System.IO.Path]::GetFileName($FilePath)) did not finish within $TimeoutSeconds seconds (waiting for a YubiKey touch, a locked database or a slow connection?)"
    }
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output.Result; Error = $errors.Result.Trim() }
}

# --- Vault -----------------------------------------------------------------------------------------------------------------------

function Invoke-Vault {
    param([Parameter(Mandatory)][string[]]$Arguments, [string]$StandardInput = '')

    return Invoke-Program -FilePath $script:VaultPath -Arguments $Arguments -StandardInput $StandardInput
}

# vault token lookup: only the policies line is looked at, nothing is shown.
function Assert-OwnLogin {
    $lookup = Invoke-Vault -Arguments @('token', 'lookup')
    if ($lookup.ExitCode -ne 0) { throw "Not logged in to $env:VAULT_ADDR. Log in first: vault login -method=oidc role=default" }
    $policies = ($lookup.Output -split "`r?`n" | Where-Object { $_ -match '^policies\s' }) -join ' '
    # The root token needs no policy to write anything: a script that runs with it could change every secret.
    if ($policies -match '\broot\b') { throw 'Logged in with the root token. Use your own login: vault login -method=oidc role=default' }
}

# The strings of a JSON list. An empty or missing folder is {} instead of a list, and Windows PowerShell 5.1 returns a list as one
# object (PowerShell 7 unrolls it), so the items are taken one by one in both cases.
function ConvertFrom-JsonList {
    param([string]$Json)

    $names = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Json | ConvertFrom-Json)) {
        if ($item -is [string]) { $names.Add($item) }
        elseif ($item -is [System.Array]) { foreach ($inner in $item) { if ($inner -is [string]) { $names.Add($inner) } } }
    }
    return $names.ToArray()
}

# The secret (the newest version, or the one asked for) and why it may not be there:
# @{ Secret = @{ Version; Data = @{ key = value } } or $null; Missing = $true when it does not exist; Denied = $true when the login
# may not read it; Reason = the message of vault }
function Get-VaultSecretResult {
    param([string]$MountName, [string]$Path, [int]$Version = 0)

    $arguments = @('kv', 'get', "-mount=$MountName", '-format=json')
    if ($Version -gt 0) { $arguments += "-version=$Version" }
    $arguments += $Path
    $result = Invoke-Vault -Arguments $arguments
    if ($result.ExitCode -ne 0) {
        # vault puts the cause (Code: 403 ... permission denied) after a first generic line
        $reason = ($result.Error -replace '\s+', ' ').Trim()
        if ($reason.Length -gt 200) { $reason = $reason.Substring(0, 200) }
        return @{ Secret = $null; Missing = ($result.Error -match 'No value found'); Denied = ($result.Error -match 'permission denied|403'); Reason = $reason }
    }
    $secret = $result.Output | ConvertFrom-Json
    $data = @{}
    foreach ($property in $secret.data.data.PSObject.Properties) { $data[$property.Name] = $property.Value }
    return @{ Secret = @{ Version = [int]$secret.data.metadata.version; Data = $data }; Missing = $false; Denied = $false; Reason = '' }
}

# The secret as @{ Version; Data = @{ key = value } }, $null when it cannot be read.
function Read-VaultSecret {
    param([string]$MountName, [string]$Path, [int]$Version = 0)

    return (Get-VaultSecretResult -MountName $MountName -Path $Path -Version $Version).Secret
}

# Writes keys of one secret. The values go to vault as JSON through the standard input. A secret that exists is patched with a check
# of its version (a change made in the meantime is not overwritten), a new one is created with -cas=0. Returns the new version or
# throws.
function Write-VaultSecret {
    param([string]$MountName, [string]$Path, [hashtable]$Values, [int]$ExpectedVersion)

    $json = $Values | ConvertTo-Json -Compress
    if ($ExpectedVersion -gt 0) { $arguments = @('kv', 'patch', '-method=rw', "-cas=$ExpectedVersion", "-mount=$MountName", '-format=json', $Path, '-') }
    else { $arguments = @('kv', 'put', '-cas=0', "-mount=$MountName", '-format=json', $Path, '-') }
    $result = Invoke-Vault -Arguments $arguments -StandardInput $json
    if ($result.ExitCode -ne 0) { throw "$($result.Error.Split("`n")[0])" }
    return [int](($result.Output | ConvertFrom-Json).data.version)
}

# True when the login may read and update the secret (vault kv patch -method=rw needs both). The answer comes from the policies, so a
# missing right is found before anything is changed.
function Test-VaultWriteAccess {
    param([string]$MountName, [string]$Path)

    $result = Invoke-Vault -Arguments @('token', 'capabilities', "$MountName/data/$Path")
    if ($result.ExitCode -ne 0) { return $false }
    $capabilities = @($result.Output -split '[,\s]+' | Where-Object { $_ })
    if ($capabilities -contains 'root' -or $capabilities -contains 'sudo') { return $true }
    return ($capabilities -contains 'read') -and ($capabilities -contains 'update')
}

# --- Random text -----------------------------------------------------------------------------------------------------------------

# True when the text has a lower case letter, an upper case letter and a digit.
function Test-HasAllKinds {
    param([string]$Text)

    return ($Text -cmatch '[a-z]') -and ($Text -cmatch '[A-Z]') -and ($Text -match '[0-9]')
}

# Random alphanumeric text (A-Z, a-z, 0-9, each kind at least once) from the cryptographic generator of the system, without modulo
# bias: 62 characters, so a byte below 248 (4 x 62) maps evenly and a larger one is thrown away.
function New-RandomText {
    param([Parameter(Mandatory)][int]$Length)

    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $buffer = New-Object byte[] 256
    try {
        do {
            $text = New-Object System.Text.StringBuilder
            while ($text.Length -lt $Length) {
                $generator.GetBytes($buffer)
                foreach ($byte in $buffer) {
                    if ($byte -lt 248 -and $text.Length -lt $Length) { [void]$text.Append($alphabet[$byte % $alphabet.Length]) }
                }
            }
        } until (Test-HasAllKinds -Text $text.ToString())
    }
    finally { $generator.Dispose() }
    return $text.ToString()
}
