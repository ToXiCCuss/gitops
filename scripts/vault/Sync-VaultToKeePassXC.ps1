<#
.SYNOPSIS
Syncs the KV secrets of Vault with a group of a KeePassXC database, in both directions.

.DESCRIPTION
Every key of every secret is one KeePassXC entry. The group path is <Group>/<mount>/<secret path>, the title is the key, the
password is the value:

    Vault/argocd/forgejo/admin.password       <->   argocd/forgejo, key admin.password
    Vault/prod/er-launcher-service/launcher.auth.publisher-token   <->   prod/er-launcher-service, key launcher.auth.publisher-token

The first run loads everything from Vault into KeePassXC. After that:
  - a new entry that you create in KeePassXC (in a group <Group>/<mount>/<secret>) is created in Vault,
  - a value that you change in KeePassXC is written to Vault, a value that changed in Vault is written to KeePassXC,
  - a key that is new in Vault is created in KeePassXC.
Vault is never deleted from. A key that is gone in Vault is only reported; with -Prune its entry moves to the recycle bin of the
database. KeePassXC keeps the old values in the history of the entry.

How it knows what changed: every entry that was synced has the line "vault-sync version=<n>" in its notes (the version of the secret
in Vault at the last sync). If both sides differ, the value of that old version is read from Vault and compared with the entry: the
side that no longer has it has changed. If both changed, it is a conflict: it is reported and nothing is written, unless
-OnConflict says which side wins. Entries without the line are new (or the same as in Vault: then they are adopted).

Log in first with your own Keycloak login. The root token is refused. Reading needs read and list, pushing needs create and update
in the mounts (role admin for argocd and docker, developer for dev and prod):

    $env:VAULT_ADDR = 'https://vault.pcloud.rjst.de'
    vault login -method=oidc role=default
    .\scripts\vault\Sync-VaultToKeePassXC.ps1 -Database C:\Users\me\secrets.kdbx -DryRun
    .\scripts\vault\Sync-VaultToKeePassXC.ps1 -Database C:\Users\me\secrets.kdbx

The database is opened with its master password (asked for, not shown; -MasterPassword takes a SecureString for automation),
optionally a key file (-KeyFile) and a YubiKey in
challenge-response mode (-YubiKeySlot 2, or 2:<serial>). Close the KeePassXC window of the database or lock it while the script
runs, the YubiKey can only answer one program at a time. Every change to the database is one call of keepassxc-cli that opens it
again: with a slot that needs a touch you touch the key for every call, so the first run (all entries are new) takes a while.
Reading is one call.

Values go to keepassxc-cli and to vault through standard input, never through the command line, and are never printed or written
to a file. The log shows secret paths and keys only.

A value with a line break (a PEM key, for example) cannot go through standard input: keepassxc-cli reads one line for a password and
takes notes only as a command line argument. Without -MultilineInNotes such a key is reported and skipped. With -MultilineInNotes it
is stored in the Notes field of its entry (the password field stays empty): the first line is "vault-sync version=<n> value=notes",
the value follows. The sync works on it like on any other key, in both directions. **Cost: for the one call of keepassxc-cli that
writes such an entry, the value is part of that program's command line and can be read by other programs of your user (task list,
WMI) until the call ends; with a YubiKey that lasts until you have touched it.** Line endings are kept as LF, and a line break at the
end of the value is not compared.

Windows PowerShell 5.1 or PowerShell 7, the Vault CLI (vault) and KeePassXC with keepassxc-cli are needed.
Exit code: 0 all done, 1 something failed, 2 conflicts remain.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Database,
    [string]$KeyFile,
    [string]$YubiKeySlot,
    [switch]$NoMasterPassword,
    [securestring]$MasterPassword,
    [string]$Group = 'Vault',
    [string[]]$Mount,
    [ValidateSet('Both', 'ToKeePass', 'ToVault')][string]$Direction = 'Both',
    [ValidateSet('Skip', 'Vault', 'KeePass')][string]$OnConflict = 'Skip',
    [switch]$Prune,
    [switch]$MultilineInNotes,
    [switch]$DryRun,
    [switch]$Yes,
    [string]$KeePassCli
)

$ErrorActionPreference = 'Stop'

$DefaultMounts = @('argocd', 'docker', 'dev', 'prod', 'databases')
# Mount, secret path segments and keys: what can be a group or an entry title of keepassxc-cli without any quoting
$NamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
# "vault-sync version=<n>" marks a synced entry; "... value=notes" an entry whose value (with line breaks) is in the notes
$MarkerPattern = '(?m)^vault-sync version=(\d+)(?: (value=notes))?[ \t]*\r?$'
$ProcessTimeoutSeconds = 30
$YubiKeyTimeoutSeconds = 120
$MaximumFailuresInARow = 3

if (-not $env:VAULT_ADDR) { $env:VAULT_ADDR = 'https://vault.pcloud.rjst.de' }

# Logging, processes (the standard input of a program carries the secrets) and Vault access are shared with Rotate-ResticPasswords.ps1
. (Join-Path $PSScriptRoot 'VaultCommon.ps1')

# --- Vault -----------------------------------------------------------------------------------------------------------------------

# The KV version 2 mounts, or the default list when the login may not list the mounts.
function Get-VaultMounts {
    $result = Invoke-Vault -Arguments @('secrets', 'list', '-format=json')
    if ($result.ExitCode -ne 0) {
        Write-Notice "The mounts cannot be listed ($($result.Error.Split("`n")[0])), using the default list: $($DefaultMounts -join ', ')"
        return $DefaultMounts
    }
    $mounts = $result.Output | ConvertFrom-Json
    $names = foreach ($property in $mounts.PSObject.Properties) {
        $options = $property.Value.options
        if ($property.Value.type -eq 'kv' -and $options -and [string]$options.version -eq '2') { $property.Name.TrimEnd('/') }
    }
    return @($names)
}

# All secret paths of a mount below a path (a name that ends with / is a folder).
function Get-VaultSecretPaths {
    param([string]$MountName, [string]$Path = '')

    $arguments = @('kv', 'list', "-mount=$MountName", '-format=json')
    # The root of a mount has no path argument ("/" lists nothing)
    if ($Path -ne '') { $arguments += $Path }
    $result = Invoke-Vault -Arguments $arguments
    if ($result.ExitCode -ne 0) {
        # An empty mount or folder is no error
        if ($result.Error -match 'No value found') { return @() }
        throw "Cannot list $MountName/${Path}: $($result.Error.Split("`n")[0])"
    }
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($name in (ConvertFrom-JsonList -Json $result.Output)) {
        $full = if ($Path -ne '') { "$Path/$($name.TrimEnd('/'))" } else { $name.TrimEnd('/') }
        if ($name.EndsWith('/')) { foreach ($child in (Get-VaultSecretPaths -MountName $MountName -Path $full)) { $paths.Add($child) } }
        else { $paths.Add($full) }
    }
    return $paths.ToArray()
}

# --- KeePassXC -------------------------------------------------------------------------------------------------------------------

# One call of keepassxc-cli. The master password is the first line of the standard input, an entry password the second.
function Invoke-KeePass {
    param([Parameter(Mandatory)][string]$Command, [string[]]$Arguments = @(), [string]$EntryPassword)

    # No -q: with it a database that cannot be unlocked ends with exit code 1 and no message at all. Without it the question for the
    # password goes to stderr (Get-KeePassError leaves it out) and stdout holds only the result (the XML of an export).
    $common = @($Command)
    if ($KeyFile) { $common += @('-k', $KeyFile) }
    if ($YubiKeySlot) { $common += @('-y', $YubiKeySlot) }
    if ($NoMasterPassword) { $common += '--no-password' }
    $lines = New-Object System.Collections.Generic.List[string]
    if (-not $NoMasterPassword) { $lines.Add($script:PlainPassword) }
    if ($PSBoundParameters.ContainsKey('EntryPassword')) { $lines.Add($EntryPassword) }
    $text = if ($lines.Count -gt 0) { ($lines -join "`n") + "`n" } else { '' }
    $timeout = if ($YubiKeySlot) { $YubiKeyTimeoutSeconds } else { $ProcessTimeoutSeconds }
    return Invoke-Program -FilePath $script:KeePassPath -Arguments ($common + $Arguments) -StandardInput $text -TimeoutSeconds $timeout
}

# What keepassxc-cli complained about, without the line that asks for the password. A database that cannot be unlocked can end with
# exit code 1 and no text at all; then the exit code and the usual causes are named.
function Get-KeePassError {
    param($Result)

    $fileName = [System.IO.Path]::GetFileName($Database)
    $lines = @($Result.Error -split "`r?`n" | Where-Object { $_.Trim() -and -not ($_.Contains($fileName) -and $_.TrimEnd().EndsWith(':')) })
    if ($lines.Count -gt 0) { return ($lines -join ' ') }
    $causes = if ($YubiKeySlot) { 'touch the YubiKey when it blinks, and close or lock the database in the KeePassXC window (the key answers one program at a time)' }
    else { 'check the master password and the key file, and that no other program holds the database open' }
    return "keepassxc-cli ended with exit code $($Result.ExitCode) and no message, most likely because it could not unlock the database: $causes"
}

function Get-XmlText {
    param($Node)

    if ($null -eq $Node) { return '' }
    return [string]$Node.InnerText
}

function Get-EntryField {
    param($Entry, [string]$Name)

    return Get-XmlText -Node $Entry.SelectSingleNode("String[Key='$Name']/Value")
}

# Reads the group with one export (the whole database as XML, held in memory only). Returns the entries below <Group> and the paths
# of all its groups.
function Read-KeePass {
    $result = Invoke-KeePass -Command 'export' -Arguments @('-f', 'xml', $Database)
    if ($result.ExitCode -ne 0) { throw "keepassxc-cli cannot open the database: $(Get-KeePassError -Result $result)" }
    # The XML starts at its declaration, whatever the program wrote in front of it
    $start = $result.Output.IndexOf('<?xml')
    if ($start -lt 0) { throw "keepassxc-cli did not return the database as XML: $(Get-KeePassError -Result $result)" }
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($result.Output.Substring($start))
    $node = $xml.SelectSingleNode('/KeePassFile/Root/Group')
    $groups = New-Object 'System.Collections.Generic.HashSet[string]'
    $entries = New-Object System.Collections.Generic.List[object]
    $path = @()
    foreach ($segment in $Group.Split('/')) {
        $child = $node.SelectNodes('Group') | Where-Object { (Get-XmlText -Node $_.SelectSingleNode('Name')) -ceq $segment } | Select-Object -First 1
        $path += $segment
        if (-not $child) { return @{ Entries = $entries; Groups = $groups; GroupExists = $false } }
        [void]$groups.Add($path -join '/')
        $node = $child
    }
    Read-KeePassGroup -Node $node -Path @() -Entries $entries -Groups $groups
    return @{ Entries = $entries; Groups = $groups; GroupExists = $true }
}

function Read-KeePassGroup {
    param($Node, [string[]]$Path, $Entries, $Groups)

    foreach ($entry in $Node.SelectNodes('Entry')) {
        $Entries.Add([pscustomobject]@{
                Path     = $Path
                Title    = Get-EntryField -Entry $entry -Name 'Title'
                Password = Get-EntryField -Entry $entry -Name 'Password'
                Notes    = Get-EntryField -Entry $entry -Name 'Notes'
            })
    }
    foreach ($child in $Node.SelectNodes('Group')) {
        $childPath = $Path + (Get-XmlText -Node $child.SelectSingleNode('Name'))
        [void]$Groups.Add((@($Group) + $childPath) -join '/')
        Read-KeePassGroup -Node $child -Path $childPath -Entries $Entries -Groups $Groups
    }
}

# Line endings as KeePassXC keeps them (LF) and no line break at the end: the form in which values with line breaks are compared.
function ConvertTo-ComparableText {
    param([string]$Text)

    return ($Text -replace "`r`n", "`n" -replace "`r", "`n").TrimEnd("`n")
}

# True when two values are the same. A value with a line break is compared in the form above, as it is kept in the notes.
function Test-SameValue {
    param([string]$Left, [string]$Right)

    if ($Left -match "[\r\n]" -or $Right -match "[\r\n]") { return (ConvertTo-ComparableText -Text $Left) -ceq (ConvertTo-ComparableText -Text $Right) }
    return $Left -ceq $Right
}

# The notes of an entry that holds its value in the notes: the marker line, then the value.
function Get-ValueNotes {
    param([string]$Value, [int]$Version)

    return "vault-sync version=$Version value=notes`n" + (ConvertTo-ComparableText -Text $Value)
}

# The notes of an entry with the line "vault-sync version=<n>" set (the other lines are kept).
function Set-Marker {
    param([string]$Notes, [int]$Version)

    $kept = @($Notes -split "`r?`n" | Where-Object { $_ -notmatch '^vault-sync version=\d+(?: value=notes)?[ \t]*$' })
    while ($kept.Count -gt 0 -and $kept[-1].Trim() -eq '') { $kept = @($kept | Select-Object -SkipLast 1) }
    return (($kept + "vault-sync version=$Version") -join "`n").TrimStart("`n")
}

# Creates the groups of an entry that do not exist yet, one level at a time (keepassxc-cli makes no parents).
function Confirm-KeePassGroup {
    param([string]$GroupPath)

    $current = $null
    foreach ($segment in $GroupPath.Split('/')) {
        $current = if ($current) { "$current/$segment" } else { $segment }
        if ($script:KeePassGroups.Contains($current)) { continue }
        $result = Invoke-KeePass -Command 'mkdir' -Arguments @($Database, $current)
        if ($result.ExitCode -ne 0) { throw "cannot create the group ${current}: $(Get-KeePassError -Result $result)" }
        [void]$script:KeePassGroups.Add($current)
    }
}

# Sets value and/or notes of an entry (the entry is created when it does not exist yet). The value goes to the password field through
# standard input; without -Value the password is left as it is (empty for a new entry: the value is in the notes then).
function Save-KeePassEntry {
    param([string]$GroupPath, [string]$Title, [string]$Notes, [string]$Value, [switch]$Create, [switch]$ValueChanged)

    $entryPath = "$GroupPath/$Title"
    if ($Create) {
        Confirm-KeePassGroup -GroupPath $GroupPath
        if ($PSBoundParameters.ContainsKey('Value')) { $result = Invoke-KeePass -Command 'add' -Arguments @('-p', '--notes', $Notes, $Database, $entryPath) -EntryPassword $Value }
        else { $result = Invoke-KeePass -Command 'add' -Arguments @('--notes', $Notes, $Database, $entryPath) }
    }
    elseif ($ValueChanged) {
        $result = Invoke-KeePass -Command 'edit' -Arguments @('-p', '--notes', $Notes, $Database, $entryPath) -EntryPassword $Value
    }
    else {
        $result = Invoke-KeePass -Command 'edit' -Arguments @('--notes', $Notes, $Database, $entryPath)
    }
    if ($result.ExitCode -ne 0) { throw (Get-KeePassError -Result $result) }
}

# --- Start -----------------------------------------------------------------------------------------------------------------------

$script:VaultPath = (Get-Command vault -ErrorAction SilentlyContinue).Source
if (-not $script:VaultPath) { throw 'The Vault CLI (vault) is required. winget install HashiCorp.Vault' }
$script:KeePassPath = $KeePassCli
if (-not $script:KeePassPath) { $script:KeePassPath = (Get-Command keepassxc-cli -ErrorAction SilentlyContinue).Source }
if (-not $script:KeePassPath) { $script:KeePassPath = Join-Path $env:ProgramFiles 'KeePassXC\keepassxc-cli.exe' }
if (-not (Test-Path -LiteralPath $script:KeePassPath -PathType Leaf)) { throw 'keepassxc-cli is required (it comes with KeePassXC). Use -KeePassCli to name its path.' }
if (-not (Test-Path -LiteralPath $Database -PathType Leaf)) { throw "Database not found: $Database" }
if (($Group.Split('/') | Where-Object { $_ -cnotmatch '^[A-Za-z0-9][A-Za-z0-9 ._-]*$' }).Count -gt 0) { throw "Invalid group: $Group" }
if ($YubiKeySlot -and $YubiKeySlot -notmatch '^[0-9]+(:[0-9]+)?$') { throw "Invalid YubiKey slot: $YubiKeySlot (1 or 2, optionally with :<serial>)" }
if ($Direction -eq 'ToKeePass' -and $OnConflict -eq 'KeePass') { throw '-OnConflict KeePass pushes to Vault, but -Direction is ToKeePass' }
if ($Direction -eq 'ToVault' -and $OnConflict -eq 'Vault') { throw '-OnConflict Vault writes to KeePassXC, but -Direction is ToVault' }

$script:PlainPassword = ''
if (-not $NoMasterPassword) {
    $secure = $MasterPassword
    if (-not $secure) { $secure = Read-Host -Prompt "Master password of $([System.IO.Path]::GetFileName($Database))" -AsSecureString }
    $pointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $script:PlainPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}
if ($YubiKeySlot) { Write-Info "Touch the YubiKey when it blinks (every call of keepassxc-cli needs it if the slot asks for a touch)." }

Write-Host "`n== Login at $env:VAULT_ADDR" -ForegroundColor Cyan
Assert-OwnLogin
Write-Success 'Logged in with your own token'

# --- Read both sides -------------------------------------------------------------------------------------------------------------

Write-Host "`n== Reading Vault" -ForegroundColor Cyan
$mounts = if ($Mount) { $Mount } else { Get-VaultMounts }
$vaultKeys = @{}
$vaultSecrets = @{}
$skipped = 0
foreach ($mountName in $mounts) {
    if ($mountName -cnotmatch $NamePattern) { throw "Invalid mount: $mountName" }
    $count = 0
    foreach ($path in (Get-VaultSecretPaths -MountName $mountName)) {
        if (($path.Split('/') | Where-Object { $_ -cnotmatch $NamePattern }).Count -gt 0) {
            Write-Notice "${mountName}/${path}: the name has characters that KeePassXC paths cannot hold, skipped"
            $skipped++
            continue
        }
        $secret = Read-VaultSecret -MountName $mountName -Path $path
        if (-not $secret) { Write-Notice "${mountName}/${path}: cannot be read (no permission, or it was deleted), skipped"; $skipped++; continue }
        $vaultSecrets["$mountName/$path"] = $secret
        foreach ($key in $secret.Data.Keys) {
            $value = $secret.Data[$key]
            if ($key -cnotmatch $NamePattern -or $value -isnot [string] -or $value -eq '') {
                Write-Notice "${mountName}/${path} ${key}: key name, empty or not a text value, skipped"
                $skipped++
                continue
            }
            $vaultKeys["$mountName/$path#$key"] = [pscustomobject]@{ Mount = $mountName; Path = $path; Key = $key; Value = $value; Version = $secret.Version }
            $count++
        }
    }
    Write-Info "$mountName/: $count key(s)"
}

Write-Host "`n== Reading KeePassXC ($Group)" -ForegroundColor Cyan
$state = Read-KeePass
$script:KeePassGroups = $state.Groups
$kpKeys = @{}
$titles = @{}
foreach ($entry in $state.Entries) {
    if ($entry.Path.Count -lt 2) {
        Write-Notice "Entry '$($entry.Title)' is not in a group $Group/<mount>/<secret>, ignored"
        continue
    }
    $mountName = $entry.Path[0]
    $path = ($entry.Path | Select-Object -Skip 1) -join '/'
    $id = "$mountName/$path#$($entry.Title)"
    if ($titles.ContainsKey($id)) { Write-Notice "$id exists more than once in KeePassXC, both ignored"; $kpKeys.Remove($id); $titles[$id] = 2; continue }
    $titles[$id] = 1
    if (($entry.Path | Where-Object { $_ -cnotmatch $NamePattern }).Count -gt 0 -or $entry.Title -cnotmatch $NamePattern) {
        Write-Notice "$id has characters that Vault names should not have, ignored"
        continue
    }
    if ($mounts -notcontains $mountName) { Write-Notice "$id is in a mount that is not synced ($mountName), ignored"; continue }
    $marker = $null
    $value = $entry.Password
    $valueInNotes = $false
    $found = [regex]::Match($entry.Notes, $MarkerPattern)
    if ($found.Success) {
        $marker = [int]$found.Groups[1].Value
        if ($found.Groups[2].Success) {
            # The value is what follows the marker line (one line break after it belongs to the marker)
            $valueInNotes = $true
            $value = $entry.Notes.Substring($found.Index + $found.Length) -replace '^\r?\n', ''
        }
    }
    $kpKeys[$id] = [pscustomobject]@{ Id = $id; Mount = $mountName; Path = $path; Key = $entry.Title; Value = $value; ValueInNotes = $valueInNotes; Notes = $entry.Notes; Marker = $marker; GroupPath = (@($Group) + $entry.Path) -join '/' }
}
Write-Info "$($kpKeys.Count) entr(ies)"

# --- Plan ------------------------------------------------------------------------------------------------------------------------

# Actions: KpCreate, KpUpdate, KpMarker (the notes only), VaultCreate, VaultUpdate, Prune, Gone, Conflict
$plan = New-Object System.Collections.Generic.List[object]
function Add-Plan {
    param([string]$Action, [string]$Id, $Vault, $Kp, [string]$Text)

    $plan.Add([pscustomobject]@{ Action = $Action; Id = $Id; Vault = $Vault; Kp = $Kp; Text = $Text })
}

foreach ($id in (@($vaultKeys.Keys) + @($kpKeys.Keys) | Sort-Object -Unique)) {
    $v = $vaultKeys[$id]
    $k = $kpKeys[$id]
    if ($v -and -not $k) { Add-Plan -Action 'KpCreate' -Id $id -Vault $v; continue }
    if ($k -and -not $v) {
        if ($null -eq $k.Marker) { Add-Plan -Action 'VaultCreate' -Id $id -Kp $k }
        else { Add-Plan -Action $(if ($Prune) { 'Prune' } else { 'Gone' }) -Id $id -Kp $k }
        continue
    }
    if (Test-SameValue -Left $v.Value -Right $k.Value) {
        if ($k.Marker -ne $v.Version) { Add-Plan -Action 'KpMarker' -Id $id -Vault $v -Kp $k }
        continue
    }
    # The values differ: who changed?
    $changedSide = $null
    if ($null -eq $k.Marker) { $changedSide = 'Conflict'; $why = 'the entry is not synced yet and has another value than Vault' }
    elseif ($k.Marker -eq $v.Version) { $changedSide = 'KeePass' }
    else {
        $old = Read-VaultSecret -MountName $v.Mount -Path $v.Path -Version $k.Marker
        if (-not $old -or -not $old.Data.ContainsKey($v.Key)) { $changedSide = 'Conflict'; $why = "Vault changed since version $($k.Marker) and that version cannot be read any more" }
        elseif (Test-SameValue -Left $k.Value -Right $old.Data[$v.Key]) { $changedSide = 'Vault' }
        elseif (Test-SameValue -Left $v.Value -Right $old.Data[$v.Key]) { $changedSide = 'KeePass' }
        else { $changedSide = 'Conflict'; $why = 'both sides changed' }
    }
    if ($changedSide -eq 'Conflict') {
        if ($OnConflict -eq 'Skip') { Add-Plan -Action 'Conflict' -Id $id -Vault $v -Kp $k -Text $why; continue }
        $changedSide = if ($OnConflict -eq 'KeePass') { 'KeePass' } else { 'Vault' }
    }
    if ($changedSide -eq 'KeePass') { Add-Plan -Action 'VaultUpdate' -Id $id -Vault $v -Kp $k }
    else { Add-Plan -Action 'KpUpdate' -Id $id -Vault $v -Kp $k }
}

# What the direction does not allow is left out and said so
$toVault = @($plan | Where-Object { $_.Action -in 'VaultCreate', 'VaultUpdate' })
$toKeePass = @($plan | Where-Object { $_.Action -in 'KpCreate', 'KpUpdate', 'KpMarker', 'Prune' })
if ($Direction -eq 'ToKeePass' -and $toVault.Count -gt 0) {
    foreach ($item in $toVault) { Write-Notice "$($item.Id): changed in KeePassXC, not pushed (-Direction ToKeePass)" }
    $toVault = @()
}
if ($Direction -eq 'ToVault' -and $toKeePass.Count -gt 0) {
    foreach ($item in ($toKeePass | Where-Object { $_.Action -in 'KpCreate', 'KpUpdate' })) { Write-Notice "$($item.Id): only in or changed in Vault, not loaded (-Direction ToVault)" }
    $toKeePass = @()
}
$conflicts = @($plan | Where-Object { $_.Action -eq 'Conflict' })
$gone = @($plan | Where-Object { $_.Action -eq 'Gone' })

Write-Host "`n== Plan" -ForegroundColor Cyan
$unchanged = $vaultKeys.Count - @($plan | Where-Object { $_.Vault }).Count
foreach ($item in $toKeePass) {
    $label = switch ($item.Action) { 'KpCreate' { 'Vault -> KeePassXC: new entry' } 'KpUpdate' { 'Vault -> KeePassXC: value changed' } 'KpMarker' { 'KeePassXC: sync mark updated' } 'Prune' { 'KeePassXC: gone in Vault, to the recycle bin' } }
    Write-Info "$($item.Id): $label"
}
foreach ($item in $toVault) {
    $label = if ($item.Action -eq 'VaultCreate') { 'KeePassXC -> Vault: new key' } else { 'KeePassXC -> Vault: value changed' }
    Write-Notice "$($item.Id): $label"
}
foreach ($item in $conflicts) { Write-Failure "$($item.Id): conflict, $($item.Text)" }
foreach ($item in $gone) { Write-Notice "$($item.Id): gone in Vault, the entry stays (-Prune moves it to the recycle bin)" }
Write-Info "$($toKeePass.Count) change(s) in KeePassXC, $($toVault.Count) in Vault, $($conflicts.Count) conflict(s), $unchanged unchanged"

if ($DryRun) { Write-Info 'Dry run: nothing was written.'; if ($conflicts.Count -gt 0) { exit 2 } else { exit 0 } }
if ($toVault.Count -gt 0 -and -not $Yes) {
    $answer = Read-Host -Prompt "Write $($toVault.Count) key(s) to Vault at $env:VAULT_ADDR? [y/N]"
    if ($answer -notmatch '^(y|yes|j|ja)$') { Write-Info 'Nothing was written.'; exit 1 }
}

# --- Apply -----------------------------------------------------------------------------------------------------------------------

$failed = 0
$done = 0
$skippedLines = 0

# Vault first: one write per secret, with the version that was read
$markerAfterPush = @{}
foreach ($secretGroup in ($toVault | Group-Object { "$($_.Kp.Mount)/$($_.Kp.Path)" })) {
    $first = $secretGroup.Group[0].Kp
    $values = @{}
    foreach ($item in $secretGroup.Group) { $values[$item.Kp.Key] = $item.Kp.Value }
    $existing = $vaultSecrets[$secretGroup.Name]
    $expected = if ($existing) { $existing.Version } else { 0 }
    try {
        $newVersion = Write-VaultSecret -MountName $first.Mount -Path $first.Path -Values $values -ExpectedVersion $expected
        foreach ($item in $secretGroup.Group) { $markerAfterPush[$item.Id] = $newVersion; $done++ }
        Write-Success "$($secretGroup.Name): $($values.Count) key(s) written to Vault (version $newVersion)"
    }
    catch {
        $failed += $secretGroup.Count
        Write-Failure "$($secretGroup.Name): not written to Vault: $($_.Exception.Message)"
    }
}

# Then KeePassXC: the changes from Vault and the sync marks of what was pushed
$work = New-Object System.Collections.Generic.List[object]
foreach ($item in $toKeePass) { $work.Add($item) }
foreach ($item in ($toVault | Where-Object { $markerAfterPush.ContainsKey($_.Id) })) { $work.Add([pscustomobject]@{ Action = 'KpMarker'; Id = $item.Id; Vault = $null; Kp = $item.Kp; Text = ''; Version = $markerAfterPush[$item.Id] }) }
$index = 0
$failuresInARow = 0
foreach ($item in $work) {
    $index++
    Write-Progress -Activity 'Writing KeePassXC' -Status "$index of $($work.Count)" -PercentComplete ([int](100 * $index / [Math]::Max($work.Count, 1)))
    try {
        # No switch here: a continue inside a switch only leaves the switch, not the loop
        if ($item.Action -eq 'KpCreate') {
            $multiline = $item.Vault.Value -match "[\r\n]"
            if ($multiline -and -not $MultilineInNotes) { Write-Notice "$($item.Id): the value has a line break, keepassxc-cli can only set it through the notes (-MultilineInNotes). Not copied"; $skippedLines++; continue }
            $groupPath = (@($Group, $item.Vault.Mount) + $item.Vault.Path.Split('/')) -join '/'
            if ($multiline) { Save-KeePassEntry -GroupPath $groupPath -Title $item.Vault.Key -Notes (Get-ValueNotes -Value $item.Vault.Value -Version $item.Vault.Version) -Create }
            else { Save-KeePassEntry -GroupPath $groupPath -Title $item.Vault.Key -Notes (Set-Marker -Notes '' -Version $item.Vault.Version) -Value $item.Vault.Value -Create }
            Write-Success "$($item.Id): created in KeePassXC$(if ($multiline) { ' (the value is in the notes)' })"
        }
        elseif ($item.Action -eq 'KpUpdate') {
            $multiline = $item.Vault.Value -match "[\r\n]"
            if ($multiline -and -not $MultilineInNotes) { Write-Notice "$($item.Id): the value has a line break, keepassxc-cli can only set it through the notes (-MultilineInNotes). Not changed"; $skippedLines++; continue }
            if ($multiline) {
                $notes = Get-ValueNotes -Value $item.Vault.Value -Version $item.Vault.Version
                # An entry that held the value in the password field gets an empty password; one that has it in the notes keeps it
                if ($item.Kp.ValueInNotes) { Save-KeePassEntry -GroupPath $item.Kp.GroupPath -Title $item.Kp.Key -Notes $notes }
                else { Save-KeePassEntry -GroupPath $item.Kp.GroupPath -Title $item.Kp.Key -Notes $notes -Value '' -ValueChanged }
            }
            else {
                # The notes of an entry with the value in them are the value: they are replaced, not kept
                $keptNotes = if ($item.Kp.ValueInNotes) { '' } else { $item.Kp.Notes }
                Save-KeePassEntry -GroupPath $item.Kp.GroupPath -Title $item.Kp.Key -Notes (Set-Marker -Notes $keptNotes -Version $item.Vault.Version) -Value $item.Vault.Value -ValueChanged
            }
            Write-Success "$($item.Id): updated in KeePassXC$(if ($multiline) { ' (the value is in the notes)' })"
        }
        elseif ($item.Action -eq 'KpMarker') {
            $version = if ($item.Vault) { $item.Vault.Version } else { $item.Version }
            $notes = if ($item.Kp.ValueInNotes) { Get-ValueNotes -Value $item.Kp.Value -Version $version } else { Set-Marker -Notes $item.Kp.Notes -Version $version }
            Save-KeePassEntry -GroupPath $item.Kp.GroupPath -Title $item.Kp.Key -Notes $notes
            Write-Success "$($item.Id): sync mark set (version $version)"
        }
        elseif ($item.Action -eq 'Prune') {
            $result = Invoke-KeePass -Command 'rm' -Arguments @($Database, "$($item.Kp.GroupPath)/$($item.Kp.Key)")
            if ($result.ExitCode -ne 0) { throw (Get-KeePassError -Result $result) }
            Write-Success "$($item.Id): moved to the recycle bin"
        }
        $done++
        $failuresInARow = 0
    }
    catch {
        $failed++
        $failuresInARow++
        Write-Failure "$($item.Id): $($item.Action) failed: $($_.Exception.Message)"
        # The same reason over and over (a database that cannot be written) would also cost a YubiKey touch for every entry
        if ($failuresInARow -ge $MaximumFailuresInARow) {
            Write-Failure "Stopped after $MaximumFailuresInARow failures in a row, $($work.Count - $index) change(s) were not tried. Fix the cause above and run it again: what is done stays, the rest is picked up."
            break
        }
    }
}
Write-Progress -Activity 'Writing KeePassXC' -Completed

Write-Host ''
Write-Info "$done change(s) done, $failed failed, $($conflicts.Count) conflict(s) left."
if ($skippedLines -gt 0) { Write-Notice "$skippedLines value(s) with a line break were not copied to KeePassXC (see above). -MultilineInNotes stores them in the notes; read its note on the command line in the help first." }
if ($failed -gt 0) { exit 1 }
if ($conflicts.Count -gt 0) { exit 2 }
exit 0
