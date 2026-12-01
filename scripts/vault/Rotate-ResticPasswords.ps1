<#
.SYNOPSIS
Rotates the passwords of the restic repositories (docker, databases, vault, netbird, forgejo): add the new password, test it, store
it in Vault, and only then remove the old one.

.DESCRIPTION
A restic repository can have several keys (passwords). A rotation therefore never has a moment without a working password:

  1. Add      the new key is added with the old password, then it is tested (the repository opens with it, the old key is still there),
  2. Add      the new password is written to Vault (every place that holds it, see below) and read back,
  3. consumers  everything that uses the password must get the new one first (see below),
  4. Remove   the old key is removed, using the new password.

If writing to Vault fails after the key was added, the new key is removed again and the Vault values that were already changed
are restored. The old password stays valid until step 4, so a consumer that still has it keeps working.

Who uses a repository password (the tool sets what it can, the rest is listed):
  - the container restic-backup reads it once at its start: it must be recreated (-Deploy runs scripts/docker/deploy.sh restic-backup
    on the Docker host; the tool then checks that the container really opens the repository with the NEW key before it removes the old),
  - vault:   also the CronJob vault-backup (Vault argocd/vault-backup, rendered by Argo CD: Hard Refresh of the Application "secrets"),
  - forgejo: also the CronJob forgejo-backup (Vault argocd/forgejo, same Hard Refresh),
  - netbird: also the password file /root/restic of the NetBird backup on the Docker host (the tool replaces it through SSH).
Remove asks you to confirm that the manual steps are done (-ConsumersUpdated answers it in advance).

The restic commands run inside the container restic-backup on the Docker host (through SSH and docker exec), where the S3 keys and
the endpoint are. Passwords go to restic through standard input only: they are not in a command line, in the container environment
(docker inspect) or in a file that stays; the new password is in a file in RAM (/dev/shm) for the one call of "restic key add".

    $env:VAULT_ADDR = 'https://vault.k8sdev.rjst.de'
    vault login -method=oidc role=default
    .\scripts\vault\Rotate-ResticPasswords.ps1 -SshHost root@docker01                                 # Status of all repositories
    .\scripts\vault\Rotate-ResticPasswords.ps1 -SshHost root@docker01 -Action Rotate -Deploy -DryRun  # shows the plan
    .\scripts\vault\Rotate-ResticPasswords.ps1 -SshHost root@docker01 -Action Rotate -Deploy -Repository docker, databases
    # step by step: -Action Add, do the consumer steps, deploy, then -Action Remove

Needs your own Vault login (the root token is refused) with read and update in docker/ and argocd/ (role admin), the Vault CLI and an
SSH key for the Docker host. Afterwards run Sync-VaultToKeePassXC.ps1, so that KeePassXC gets the new passwords.
Exit code: 0 all done, 1 something failed or was refused.
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Add', 'Remove', 'Rotate')][string]$Action = 'Status',
    [ValidateSet('docker', 'databases', 'vault', 'netbird', 'forgejo')][string[]]$Repository,
    [string]$SshHost,
    [string]$SshPath,
    [string]$Container = 'restic-backup',
    [string]$HostRepositoryPath = '/root/gitops',
    [string]$NetBirdPasswordFile = '/root/restic',
    [switch]$Deploy,
    [ValidateRange(24, 128)][int]$Length = 32,
    [string[]]$KeyId,
    [switch]$ConsumersUpdated,
    [switch]$SkipContainerCheck,
    [ValidateRange(0, 900)][int]$WaitForContainerSeconds = 180,
    [switch]$DryRun,
    [switch]$Yes,
    [string]$LocalShell
)

$ErrorActionPreference = 'Stop'

$ProcessTimeoutSeconds = 180
$DeployTimeoutSeconds = 900
$HostPattern = '^[A-Za-z0-9._@-]+$'
$PathPattern = '^/[A-Za-z0-9._/-]+$'

if (-not $env:VAULT_ADDR) { $env:VAULT_ADDR = 'https://vault.k8sdev.rjst.de' }

# Logging, processes (the standard input of a program carries the secrets) and Vault access are shared with Sync-VaultToKeePassXC.ps1
. (Join-Path $PSScriptRoot 'VaultCommon.ps1')

# --- What holds the password of which repository -----------------------------------------------------------------------------------
# Primary: the key the container restic-backup reads (docker/restic-backup). Copies: every other place in Vault with the same value;
# a copy that does not exist is not created. Manual: what has to happen before the old key may go.
$ArgoRefresh = 'Argo CD: Hard Refresh of the Application "secrets" (it renders the Secret from Vault), then wait for the next run of the CronJob'
$Repositories = [ordered]@{
    docker    = @{ Primary = 'docker/restic-backup#RESTIC_PASSWORD_DOCKER'; Copies = @(); Manual = @() }
    databases = @{ Primary = 'docker/restic-backup#RESTIC_PASSWORD_DATABASES'; Copies = @(); Manual = @() }
    vault     = @{ Primary = 'docker/restic-backup#RESTIC_PASSWORD_VAULT'; Copies = @('docker/vault-backup#RESTIC_PASSWORD', 'argocd/vault-backup#restic_password'); Manual = @("$ArgoRefresh vault-backup (namespace vault)") }
    netbird   = @{ Primary = 'docker/restic-backup#RESTIC_PASSWORD_NETBIRD'; Copies = @(); Manual = @(); HostFile = $true }
    forgejo   = @{ Primary = 'docker/restic-backup#RESTIC_PASSWORD_FORGEJO'; Copies = @('argocd/forgejo#backup.restic_password'); Manual = @("$ArgoRefresh forgejo-backup (namespace forgejo)") }
}

# --- Commands on the Docker host ---------------------------------------------------------------------------------------------------

# Runs inside the container restic-backup. Stdin, one line each: action, repository, password, new password, argument.
# common.sh of the container selects the repository (S3 endpoint and keys); "verify" keeps the password of the container itself.
$ResticScript = @'
set -u
umask 077
IFS= read -r action; IFS= read -r repo; IFS= read -r password; IFS= read -r newpassword; IFS= read -r argument
. "${ROTATE_COMMON:-/common.sh}" || exit 3
select_repository "$repo" s3 || exit 3
if [ "$action" != verify ]; then RESTIC_PASSWORD=$password; export RESTIC_PASSWORD; fi
case "$action" in
  list|verify) exec restic key list --json --retry-lock 5m ;;
  test) restic cat config >/dev/null || exit 4; exec restic key list --json --retry-lock 5m ;;
  add)
    file=$(mktemp "${ROTATE_TMPDIR:-/dev/shm}/rotate.XXXXXX") || exit 5
    trap 'rm -f "$file"' EXIT
    printf '%s\n' "$newpassword" > "$file"
    restic key add --new-password-file "$file" --user "$argument" --retry-lock 5m ;;
  remove) restic key remove "$argument" --retry-lock 5m ;;
  *) echo "unknown action $action" >&2; exit 2 ;;
esac
'@

# Runs on the host itself. Stdin: the file, the password. The file is replaced in one step (mode 600), never half written.
$PasswordFileScript = @'
set -eu
umask 077
IFS= read -r file; IFS= read -r password
tmp=$(mktemp "$(dirname "$file")/.rotate.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s\n' "$password" > "$tmp"
mv -f "$tmp" "$file"
trap - EXIT
'@

# Runs a script on the host (inside the container for Where=Container). The script travels as base64 in the command, the data
# (passwords) through standard input.
function Invoke-Remote {
    param(
        [Parameter(Mandatory)][string]$Script,
        [string]$StandardInput = '',
        [ValidateSet('Container', 'Host')][string]$Where = 'Container',
        [int]$TimeoutSeconds = $ProcessTimeoutSeconds
    )

    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Script))
    $inner = 'eval "$(printf %s ' + $encoded + ' | base64 -d)"'
    if ($LocalShell) {
        return Invoke-Program -FilePath $LocalShell -Arguments @('-c', $inner) -StandardInput $StandardInput -TimeoutSeconds $TimeoutSeconds
    }
    $remote = if ($Where -eq 'Container') { "docker exec -i $Container sh -c '$inner'" } else { "sh -c '$inner'" }
    return Invoke-Program -FilePath $script:SshPath -Arguments @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', $SshHost, $remote) -StandardInput $StandardInput -TimeoutSeconds $TimeoutSeconds
}

# The keys of a repository: @{ Id; User; Host; Created; Current } (Current: the key that opened the repository).
function Invoke-Restic {
    param(
        [Parameter(Mandatory)][ValidateSet('list', 'verify', 'test', 'add', 'remove')][string]$Verb,
        [Parameter(Mandatory)][string]$Repo,
        [string]$Password = '',
        [string]$NewPassword = '',
        [string]$Argument = ''
    )

    $lines = "$Verb`n$Repo`n$Password`n$NewPassword`n$Argument`n"
    return Invoke-Remote -Script $ResticScript -StandardInput $lines
}

# The last line of what a program wrote to stderr; restic writes {"message_type":"exit_error",...,"message":"Fatal: ..."} there.
function Get-ErrorText {
    param([string]$Text)

    $last = ($Text -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
    if ($last -match '"message"\s*:\s*"((?:[^"\\]|\\.)*)"') { return $Matches[1] }
    return $last
}

function Get-ResticKeys {
    param([string]$Repo, [string]$Password, [string]$Verb = 'list')

    $result = Invoke-Restic -Verb $Verb -Repo $Repo -Password $Password
    if ($result.ExitCode -ne 0) { return @{ Ok = $false; Error = "$(Get-ErrorText -Text $result.Error) (exit $($result.ExitCode))"; Keys = @() } }
    $keys = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($result.Output | ConvertFrom-Json)) {
        foreach ($key in @($item)) {
            $keys.Add([pscustomobject]@{ Id = [string]$key.id; User = [string]$key.userName; Host = [string]$key.hostName; Created = [string]$key.created; Current = [bool]$key.current })
        }
    }
    return @{ Ok = $true; Error = ''; Keys = $keys.ToArray() }
}

# A container that was just recreated installs its tools first (apk add restic ... at the start of backup.sh), so for a short time
# there is no restic in it. Waits until the container can run it; once it can, the answer is remembered for this run.
function Assert-ResticReady {
    param([switch]$Again)

    if ($Again) { $script:ResticReady = $false }
    if ($script:ResticReady) { return }
    $deadline = (Get-Date).AddSeconds($WaitForContainerSeconds)
    $announced = $false
    while ($true) {
        try {
            $probe = Invoke-Remote -Script 'command -v restic >/dev/null && restic version >/dev/null' -TimeoutSeconds 60
            if ($probe.ExitCode -eq 0) { $script:ResticReady = $true; return }
        }
        catch { Write-Verbose "The container did not answer yet: $($_.Exception.Message)" }
        if ((Get-Date) -ge $deadline) { throw "The container $Container cannot run restic (not within $WaitForContainerSeconds seconds). Look at: docker logs $Container. Nothing was changed; run it again when the container is up." }
        if (-not $announced) { Write-Info "Waiting until $Container can run restic (up to $WaitForContainerSeconds s, it installs its tools at the start) ..."; $announced = $true }
        Start-Sleep -Seconds 5
    }
}

function Format-Key {
    param($Key)

    $marker = if ($Key.Current) { '*' } else { ' ' }
    return "$marker $($Key.Id.Substring(0, 8))  $($Key.User)@$($Key.Host)  $($Key.Created)"
}

# --- Vault places ------------------------------------------------------------------------------------------------------------------

function Split-Location {
    param([string]$Location)

    $mountName, $rest = $Location -split '/', 2
    $path, $key = $rest -split '#', 2
    return [pscustomobject]@{ Mount = $mountName; Path = $path; Key = $key; Text = $Location }
}

# The primary place and the copies of a repository with their current values ($null when missing).
function Get-RepositoryState {
    param([string]$Name)

    $definition = $Repositories[$Name]
    $places = New-Object System.Collections.Generic.List[object]
    foreach ($location in (@($definition.Primary) + @($definition.Copies))) {
        $place = Split-Location -Location $location
        $read = Get-VaultSecretResult -MountName $place.Mount -Path $place.Path
        # A secret that the login may not read must not be taken for one that does not exist: its copy would stay behind
        if ($read.Denied) { throw "${location}: your Vault login may not read it ($($read.Reason)). Nothing was changed." }
        if ($null -eq $read.Secret -and -not $read.Missing) { throw "${location}: cannot be read ($($read.Reason)). Nothing was changed." }
        $secret = $read.Secret
        $value = $null
        if ($secret -and $secret.Data.ContainsKey($place.Key) -and $secret.Data[$place.Key] -is [string]) { $value = $secret.Data[$place.Key] }
        $places.Add([pscustomobject]@{ Place = $place; Value = $value; Version = $(if ($secret) { $secret.Version } else { 0 }); Primary = ($location -eq $definition.Primary) })
    }
    $primary = $places | Where-Object { $_.Primary } | Select-Object -First 1
    $differing = @($places | Where-Object { -not $_.Primary -and $null -ne $_.Value -and $_.Value -cne $primary.Value })
    return [pscustomobject]@{ Name = $Name; Places = $places.ToArray(); Password = $primary.Value; Differing = $differing }
}

function Assert-UsablePassword {
    param($State)

    if (-not $State.Password) { throw "$($State.Places[0].Place.Text) is missing or empty in Vault (or the login may not read it)" }
    if ($State.Password -match "[\r\n]") { throw "the password in Vault has a line break, the tool cannot hand it to restic" }
    if ($State.Differing.Count -gt 0) { throw "these places in Vault hold another value than $($State.Places[0].Place.Text): $(($State.Differing | ForEach-Object { $_.Place.Text }) -join ', '). Make them equal first." }
}

# --- Actions -----------------------------------------------------------------------------------------------------------------------

function Show-Status {
    param([string]$Name)

    $state = Get-RepositoryState -Name $Name
    $definition = $Repositories[$Name]
    Write-Host "`n== $Name" -ForegroundColor Cyan
    Assert-ResticReady
    foreach ($entry in $state.Places) {
        $what = if ($null -eq $entry.Value) { 'missing' } elseif ($entry.Primary) { 'found' } elseif ($entry.Value -ceq $state.Password) { 'same value' } else { 'DIFFERENT value' }
        Write-Info "$($entry.Place.Text): $what"
    }
    if ($state.Differing.Count -gt 0) { Write-Failure 'The places in Vault do not hold the same password.' }
    if (-not $state.Password) { Write-Failure 'No password in Vault, the repository cannot be opened.'; return $false }
    $keys = Get-ResticKeys -Repo $Name -Password $state.Password
    if (-not $keys.Ok) { Write-Failure "The repository does not open with the Vault password: $($keys.Error)"; return $false }
    $current = $keys.Keys | Where-Object { $_.Current } | Select-Object -First 1
    Write-Info "$($keys.Keys.Count) key(s) in the repository (* = the one the Vault password opens):"
    foreach ($key in $keys.Keys) { Write-Host "          $(Format-Key -Key $key)" }
    if ($keys.Keys.Count -gt 1) { Write-Notice 'More than one key: a rotation is not finished (run -Action Remove) or the repository has keys of other tools.' }
    $containerKeys = Get-ResticKeys -Repo $Name -Password '' -Verb 'verify'
    if (-not $containerKeys.Ok) { Write-Notice "The container $Container cannot open the repository: $($containerKeys.Error)" }
    else {
        $inUse = $containerKeys.Keys | Where-Object { $_.Current } | Select-Object -First 1
        if ($inUse.Id -eq $current.Id) { Write-Success "The container $Container uses the same key as the Vault password" }
        else { Write-Notice "The container $Container still uses the key $($inUse.Id.Substring(0, 8)): it has to be recreated (deploy restic-backup)" }
    }
    foreach ($manual in $definition.Manual) { Write-Info "Also: $manual" }
    if ($definition.HostFile) { Write-Info "Also: the password file $NetBirdPasswordFile on the host (replaced by -Action Add)" }
    return $true
}

# Puts the old values back after a failed write (best effort) and says what could not be restored.
function Undo-VaultWrites {
    param($Written, [string]$OldPassword)

    foreach ($entry in $Written) {
        try {
            $secret = Read-VaultSecret -MountName $entry.Place.Mount -Path $entry.Place.Path
            [void](Write-VaultSecret -MountName $entry.Place.Mount -Path $entry.Place.Path -Values @{ $entry.Place.Key = $OldPassword } -ExpectedVersion $secret.Version)
            Write-Notice "$($entry.Place.Text): old value restored"
        }
        catch { Write-Failure "$($entry.Place.Text): could NOT be restored ($($_.Exception.Message)). It holds the NEW password; the new key was removed, so set it back by hand." }
    }
}

function Invoke-Add {
    param([string]$Name)

    Write-Host "`n== ${Name}: add the new password" -ForegroundColor Cyan
    Assert-ResticReady
    $state = Get-RepositoryState -Name $Name
    Assert-UsablePassword -State $state
    $old = $state.Password

    foreach ($entry in ($state.Places | Where-Object { $null -ne $_.Value })) {
        if (-not (Test-VaultWriteAccess -MountName $entry.Place.Mount -Path $entry.Place.Path)) {
            throw "$($entry.Place.Text): your Vault login may not read and update this secret. Nothing was changed."
        }
    }
    $before = Get-ResticKeys -Repo $Name -Password $old
    if (-not $before.Ok) { throw "The repository does not open with the password in Vault: $($before.Error)" }
    if ($before.Keys.Count -gt 1) { throw "The repository already has $($before.Keys.Count) keys. Finish the last rotation first (-Action Remove), or check them with -Action Status." }
    $oldKey = $before.Keys[0]
    Write-Info "The repository opens with the Vault password (key $($oldKey.Id.Substring(0, 8)))"

    $targets = @($state.Places | Where-Object { $null -ne $_.Value })
    $skipped = @($state.Places | Where-Object { $null -eq $_.Value })
    foreach ($entry in $skipped) { Write-Notice "$($entry.Place.Text) does not exist in Vault, it is not created" }
    if ($DryRun) {
        Write-Info "Dry run: would add a key with a new $Length character password, write it to $(($targets | ForEach-Object { $_.Place.Text }) -join ', ')$(if ($Repositories[$Name].HostFile) { " and to $NetBirdPasswordFile on the host" })."
        return $true
    }

    $new = New-RandomText -Length $Length
    $label = "rotate-$(Get-Date -Format 'yyyy-MM-dd')"
    $added = Invoke-Restic -Verb 'add' -Repo $Name -Password $old -NewPassword $new -Argument $label
    if ($added.ExitCode -ne 0) { throw "restic key add failed: $(Get-ErrorText -Text $added.Error)" }

    $after = Get-ResticKeys -Repo $Name -Password $new -Verb 'test'
    $newKey = $null
    if ($after.Ok) { $newKey = $after.Keys | Where-Object { $_.Current } | Select-Object -First 1 }
    if (-not $after.Ok -or -not $newKey -or $newKey.Id -eq $oldKey.Id -or -not ($after.Keys | Where-Object { $_.Id -eq $oldKey.Id })) {
        # The new key does not work as it should: take it out again with the old password
        $reason = if ($after.Ok) { 'the key list is not as expected' } else { $after.Error }
        $fresh = Get-ResticKeys -Repo $Name -Password $old
        foreach ($stray in ($fresh.Keys | Where-Object { $_.Id -ne $oldKey.Id })) { [void](Invoke-Restic -Verb 'remove' -Repo $Name -Password $old -Argument $stray.Id) }
        throw "The new password does not pass the test ($reason). The new key was removed again, nothing else was changed."
    }
    Write-Success "New key $($newKey.Id.Substring(0, 8)) added and tested: the repository opens with the new password, the old key is still there"

    $written = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($entry in $targets) {
            $secret = Read-VaultSecret -MountName $entry.Place.Mount -Path $entry.Place.Path
            if (-not $secret) { throw "$($entry.Place.Text) cannot be read any more" }
            $version = Write-VaultSecret -MountName $entry.Place.Mount -Path $entry.Place.Path -Values @{ $entry.Place.Key = $new } -ExpectedVersion $secret.Version
            $written.Add($entry)
            Write-Success "$($entry.Place.Text): written (version $version)"
        }
        foreach ($entry in $targets) {
            $check = Read-VaultSecret -MountName $entry.Place.Mount -Path $entry.Place.Path
            if (-not $check -or $check.Data[$entry.Place.Key] -cne $new) { throw "$($entry.Place.Text): the value read back is not the new password" }
        }
    }
    catch {
        Write-Failure "Writing to Vault failed: $($_.Exception.Message)"
        Undo-VaultWrites -Written $written.ToArray() -OldPassword $old
        $removed = Invoke-Restic -Verb 'remove' -Repo $Name -Password $old -Argument $newKey.Id
        if ($removed.ExitCode -eq 0) { Write-Notice 'The new key was removed again; the repository is as before.' }
        else { Write-Failure "The new key $($newKey.Id.Substring(0, 8)) could not be removed: $(Get-ErrorText -Text $removed.Error)" }
        return $false
    }
    Write-Success 'Vault holds the new password everywhere and it was read back'

    if ($Repositories[$Name].HostFile) {
        $update = Invoke-Remote -Script $PasswordFileScript -StandardInput "$NetBirdPasswordFile`n$new`n" -Where 'Host'
        if ($update.ExitCode -eq 0) { Write-Success "$NetBirdPasswordFile on the host holds the new password" }
        else { Write-Notice "$NetBirdPasswordFile could not be replaced ($(Get-ErrorText -Text $update.Error)). Put the new password (Vault: $($Repositories[$Name].Primary)) into it by hand before the old key is removed." }
    }
    return $true
}

function Invoke-Remove {
    param([string]$Name)

    Write-Host "`n== ${Name}: remove the old key" -ForegroundColor Cyan
    Assert-ResticReady
    $state = Get-RepositoryState -Name $Name
    Assert-UsablePassword -State $state
    $keys = Get-ResticKeys -Repo $Name -Password $state.Password
    if (-not $keys.Ok) { throw "The repository does not open with the Vault password: $($keys.Error)" }
    $keep = $keys.Keys | Where-Object { $_.Current } | Select-Object -First 1
    $candidates = @($keys.Keys | Where-Object { -not $_.Current })
    if ($KeyId) {
        $candidates = @($candidates | Where-Object { $id = $_.Id; @($KeyId | Where-Object { $id.StartsWith($_) }).Count -gt 0 })
    }
    if ($candidates.Count -eq 0) { Write-Info 'Only the key of the Vault password is left, nothing to remove.'; return $true }
    Write-Info "Stays: $(Format-Key -Key $keep)"
    foreach ($key in $candidates) { Write-Notice "Candidate for removal: $(Format-Key -Key $key)" }

    if (-not $SkipContainerCheck) {
        $containerKeys = Get-ResticKeys -Repo $Name -Password '' -Verb 'verify'
        $inUse = if ($containerKeys.Ok) { $containerKeys.Keys | Where-Object { $_.Current } | Select-Object -First 1 } else { $null }
        if (-not $inUse -or $inUse.Id -ne $keep.Id) {
            $why = if ($containerKeys.Ok) { "still uses the key $($inUse.Id.Substring(0, 8))" } else { "cannot open the repository ($($containerKeys.Error))" }
            throw "The container $Container $why, not the key of the Vault password. Recreate it first (-Deploy, or sudo scripts/docker/deploy.sh restic-backup on the host). Nothing was removed."
        }
        Write-Success "The container $Container opens the repository with the key that stays"
    }
    $manual = @($Repositories[$Name].Manual)
    if ($manual.Count -gt 0 -and -not $ConsumersUpdated) {
        Write-Notice 'Before the old key goes, the other consumers need the new password:'
        foreach ($item in $manual) { Write-Host "          - $item" }
        if ($DryRun) { Write-Info 'Dry run: would ask for this confirmation.' }
        else {
            $answer = Read-Host -Prompt 'Is that done? Type yes to continue'
            if ($answer -ne 'yes') { Write-Info 'Nothing was removed.'; return $false }
        }
    }
    if ($DryRun) { Write-Info "Dry run: would remove $($candidates.Count) key(s)."; return $true }

    $removedAny = $false
    foreach ($key in $candidates) {
        if (-not $Yes) {
            $answer = Read-Host -Prompt "Remove key $($key.Id.Substring(0, 8)) ($($key.User)@$($key.Host), $($key.Created))? [y/N]"
            if ($answer -notmatch '^(y|yes|j|ja)$') { Write-Info "Key $($key.Id.Substring(0, 8)) stays."; continue }
        }
        $result = Invoke-Restic -Verb 'remove' -Repo $Name -Password $state.Password -Argument $key.Id
        if ($result.ExitCode -ne 0) { throw "restic key remove failed: $(Get-ErrorText -Text $result.Error)" }
        Write-Success "Key $($key.Id.Substring(0, 8)) removed"
        $removedAny = $true
    }
    if ($removedAny) {
        $final = Get-ResticKeys -Repo $Name -Password $state.Password -Verb 'test'
        if (-not $final.Ok) { throw "The repository does not open with the Vault password after the removal: $($final.Error)" }
        Write-Success "The repository opens with the Vault password, $($final.Keys.Count) key(s) left"
    }
    return $true
}

function Invoke-DeployOnHost {
    Write-Host "`n== Recreate restic-backup" -ForegroundColor Cyan
    if ($LocalShell) { Write-Notice 'Local shell: the deploy is skipped.'; return $true }
    if ($DryRun) { Write-Info "Dry run: would run scripts/docker/deploy.sh restic-backup in $HostRepositoryPath on $SshHost."; return $true }
    $command = "cd $HostRepositoryPath && scripts/docker/deploy.sh restic-backup"
    $result = Invoke-Program -FilePath $script:SshPath -Arguments @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', $SshHost, $command) -TimeoutSeconds $DeployTimeoutSeconds
    foreach ($line in ($result.Output -split "`r?`n" | Where-Object { $_.Trim() })) { Write-Host "          $($line -replace '\x1b\[[0-9;]*m', '')" }
    if ($result.ExitCode -ne 0) { Write-Failure "deploy.sh failed (exit $($result.ExitCode)): $(Get-ErrorText -Text $result.Error)"; return $false }
    try { Assert-ResticReady -Again }
    catch { Write-Failure "restic-backup was recreated, but: $($_.Exception.Message) The old keys stay."; return $false }
    Write-Success 'restic-backup was recreated, can run restic and reads the new passwords'
    return $true
}

# --- Start -------------------------------------------------------------------------------------------------------------------------

$script:VaultPath = (Get-Command vault -ErrorAction SilentlyContinue).Source
if (-not $script:VaultPath) { throw 'The Vault CLI (vault) is required. winget install HashiCorp.Vault' }
if (-not $LocalShell) {
    $script:SshPath = if ($SshPath) { $SshPath } else { (Get-Command ssh -ErrorAction SilentlyContinue).Source }
    if (-not $script:SshPath) { throw 'ssh is required (Windows: the OpenSSH client)' }
    if (-not $SshHost -or $SshHost -cnotmatch $HostPattern) { throw '-SshHost is required, for example root@docker01' }
}
if ($Container -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$') { throw "Invalid container name: $Container" }
if ($HostRepositoryPath -cnotmatch $PathPattern -or $NetBirdPasswordFile -cnotmatch $PathPattern) { throw 'Invalid path (letters, digits and . _ - / only)' }
if ($KeyId -and ($KeyId | Where-Object { $_ -cnotmatch '^[0-9a-f]{8,64}$' })) { throw '-KeyId takes the beginning (8 or more characters) of a key ID' }
if ($Deploy -and $Action -in 'Status', 'Remove') { Write-Notice "-Deploy has no effect with -Action $Action" }
$names = if ($Repository) { @($Repository | Select-Object -Unique) } else { @($Repositories.Keys) }

Write-Host "`n== Login at $env:VAULT_ADDR" -ForegroundColor Cyan
Assert-OwnLogin
Write-Success 'Logged in with your own token'

$failed = 0
$added = New-Object System.Collections.Generic.List[string]

function Invoke-ForEachRepository {
    param([string]$Step, [scriptblock]$Work)

    foreach ($name in $names) {
        try {
            # The result of the work is the last thing it returns (a function can return other output before it)
            $ok = @(& $Work $name)[-1]
            if (-not $ok) { $script:failed++ }
            elseif ($Step -eq 'Add') { $script:added.Add($name) }
        }
        catch {
            $script:failed++
            Write-Failure "${name}: $($_.Exception.Message)"
        }
    }
}

if ($Action -eq 'Status') { Invoke-ForEachRepository -Step 'Status' -Work { param($n) Show-Status -Name $n } }
if ($Action -in 'Add', 'Rotate') { Invoke-ForEachRepository -Step 'Add' -Work { param($n) Invoke-Add -Name $n } }

if ($Action -in 'Add', 'Rotate' -and $added.Count -gt 0 -and -not $DryRun) {
    if ($Deploy) { if (-not (Invoke-DeployOnHost)) { $failed++ } }
    else { Write-Notice 'restic-backup still has the old passwords in memory: recreate it (sudo scripts/docker/deploy.sh restic-backup on the host, or -Deploy) before the old keys are removed.' }
}
if ($Action -eq 'Rotate' -and $DryRun) {
    [void](Invoke-DeployOnHost)
    Write-Info 'Dry run: after the deploy the old keys would be removed (check of the container, confirmation of the other consumers, one question per key).'
}

if ($Action -eq 'Remove') { Invoke-ForEachRepository -Step 'Remove' -Work { param($n) Invoke-Remove -Name $n } }
if ($Action -eq 'Rotate' -and -not $DryRun) {
    if ($Deploy -or $SkipContainerCheck) {
        $names = @($added)
        Invoke-ForEachRepository -Step 'Remove' -Work { param($n) Invoke-Remove -Name $n }
    }
    elseif ($added.Count -gt 0) { Write-Info 'The old keys stay for now. Recreate restic-backup, do the other steps above, then run -Action Remove.' }
}

Write-Host ''
if ($failed -gt 0) { Write-Failure "$failed step(s) failed or were refused. See above."; exit 1 }
if ($Action -in 'Add', 'Rotate', 'Remove' -and -not $DryRun) { Write-Info 'Run Sync-VaultToKeePassXC.ps1 so that KeePassXC gets the new passwords.' }
exit 0
