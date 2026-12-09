<#
.SYNOPSIS
One-time move of the Keycloak secrets from the Docker host to the cluster: copies docker/keycloak and docker/keycloak-config into
argocd/keycloak.

.DESCRIPTION
Keycloak moves from docker01 to the cluster (docs/keycloak.md: Move from Docker to Kubernetes). The Secret keycloak and the Secret
keycloak-config (kubernetes/secrets/keycloak.yaml) read argocd/data/keycloak, so these keys have to exist there before the merge:

    docker/keycloak         KC_DB_USERNAME              -> database.username
    docker/keycloak         KC_DB_PASSWORD              -> database.password
    docker/keycloak         KC_BOOTSTRAP_ADMIN_PASSWORD -> bootstrap_admin_password
    docker/keycloak-config  KEYCLOAK_USER               -> config.username
    docker/keycloak-config  KEYCLOAK_PASSWORD           -> config.password
    docker/keycloak-config  RUSTFS_CLIENT_SECRET        -> rustfs.client_secret
    docker/keycloak-config  ARCANE_CLIENT_SECRET        -> arcane.client_secret

The values stay as they are, so they still match docker/rustfs and docker/arcane. The client secrets of the other apps are not
copied: the Secret keycloak-config reads them from the Vault secrets of the apps (argocd/<app>#oidc.client_secret). The script compares
them with the old copies in docker/keycloak-config and the two copied ones with docker/rustfs and docker/arcane, and reports "same
value" or "DIFFERS" without showing a value (a difference for rustfs or arcane stops the script). Run it BEFORE Generate-Secrets.ps1 (which would
create a missing key with a new random value).

Log in first with your own Keycloak login (the root token is refused), the login needs read on docker and create, read, update on argocd:

    $env:VAULT_ADDR = 'https://vault.k8sdev.rjst.de'
    vault login -method=oidc role=default
    .\scripts\vault\Copy-KeycloakSecrets.ps1 -DryRun
    .\scripts\vault\Copy-KeycloakSecrets.ps1

Nothing is overwritten: a key that already exists in argocd/keycloak is left alone and reported (a different value is reported as
"differs", without showing it). The values go to Vault through the standard input of the vault process and are never printed.
Idempotent: a second run reports "unchanged". The old secrets docker/keycloak and docker/keycloak-config stay (they are the rollback).
Windows PowerShell 5.1 or PowerShell 7 and the Vault CLI (vault) are needed. Delete this script once the move is done.
#>
[CmdletBinding()]
param(
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$ProcessTimeoutSeconds = 60
$TargetMount = 'argocd'
$TargetSecret = 'keycloak'

# Target key = source mount, source secret, source key
$Map = [ordered]@{
    'database.username'        = @('docker', 'keycloak', 'KC_DB_USERNAME')
    'database.password'        = @('docker', 'keycloak', 'KC_DB_PASSWORD')
    'bootstrap_admin_password' = @('docker', 'keycloak', 'KC_BOOTSTRAP_ADMIN_PASSWORD')
    'config.username'          = @('docker', 'keycloak-config', 'KEYCLOAK_USER')
    'config.password'          = @('docker', 'keycloak-config', 'KEYCLOAK_PASSWORD')
    'rustfs.client_secret'     = @('docker', 'keycloak-config', 'RUSTFS_CLIENT_SECRET')
    'arcane.client_secret'     = @('docker', 'keycloak-config', 'ARCANE_CLIENT_SECRET')
}

if (-not $env:VAULT_ADDR) { $env:VAULT_ADDR = 'https://vault.k8sdev.rjst.de' }

# Logging, processes (the standard input of a program carries the secrets) and Vault access are shared with the other tools
. (Join-Path $PSScriptRoot 'VaultCommon.ps1')

$script:VaultPath = (Get-Command vault -ErrorAction SilentlyContinue).Source
if (-not $script:VaultPath) { throw 'The Vault CLI (vault) is required. winget install HashiCorp.Vault' }

Assert-OwnLogin

# --- Read the sources --------------------------------------------------------------------------------------------------------------
$sources = @{}
foreach ($pair in ($Map.Values | ForEach-Object { "$($_[0])/$($_[1])" } | Select-Object -Unique)) {
    $mountName, $path = $pair -split '/', 2
    $result = Get-VaultSecretResult -MountName $mountName -Path $path
    if (-not $result.Secret) {
        if ($result.Denied) { throw "No right to read $pair ($($result.Reason))" }
        if ($result.Missing) { throw "$pair does not exist in Vault" }
        throw "Cannot read ${pair}: $($result.Reason)"
    }
    $sources[$pair] = $result.Secret.Data
}

$wanted = [ordered]@{}
$problems = New-Object System.Collections.Generic.List[string]
foreach ($target in $Map.Keys) {
    $mountName, $secretName, $key = $Map[$target]
    $value = $sources["$mountName/$secretName"][$key]
    if ([string]::IsNullOrEmpty([string]$value)) { $problems.Add("$mountName/$secretName#$key is missing or empty"); continue }
    $wanted[$target] = [string]$value
}
if ($problems.Count -gt 0) {
    $problems | ForEach-Object { Write-Failure $_ }
    throw 'Source values are missing, nothing was written'
}

# --- Check that the other client secrets match (read only, also with -DryRun) --------------------------------------------------------
# The Job keycloak-config reads the client secrets of the apps in the cluster from their own Vault secrets, so nothing is copied for
# them. The old docker/keycloak-config held copies: a difference is harmless there (the Job sets the client in Keycloak to the value
# of the app) but worth knowing. rustfs and arcane read their secret on docker01 and must equal the value copied above: a difference
# there would break their login after the move.
$Checks = @(
    @{ Name = 'GRAFANA_CLIENT_SECRET'; Other = 'argocd/prometheus#oidc.client_secret'; Breaks = $false }
    @{ Name = 'HARBOR_CLIENT_SECRET'; Other = 'argocd/harbor#oidc.client_secret'; Breaks = $false }
    @{ Name = 'JENKINS_CLIENT_SECRET'; Other = 'argocd/jenkins#oidc.client_secret'; Breaks = $false }
    @{ Name = 'VAULT_CLIENT_SECRET'; Other = 'argocd/vault#oidc.client_secret'; Breaks = $false }
    @{ Name = 'FORGEJO_CLIENT_SECRET'; Other = 'argocd/forgejo#oidc.client_secret'; Breaks = $false }
    @{ Name = 'ARGOCD_CLIENT_SECRET'; Other = 'argocd/argocd#oidc.client_secret'; Breaks = $false }
    @{ Name = 'DEVELOPER_PORTAL_CLIENT_SECRET'; Other = 'argocd/developer-portal#oidc.client_secret'; Breaks = $false }
    @{ Name = 'DEVELOPER_PORTAL_CATALOG_CLIENT_SECRET'; Other = 'argocd/developer-portal#keycloak_sync.client_secret'; Breaks = $false }
    @{ Name = 'RUSTFS_CLIENT_SECRET'; Other = 'docker/rustfs#RUSTFS_IDENTITY_OPENID_CLIENT_SECRET'; Breaks = $true }
    @{ Name = 'ARCANE_CLIENT_SECRET'; Other = 'docker/arcane#ARCANE_OIDC_CLIENT_SECRET'; Breaks = $true }
)
$oldConfig = $sources['docker/keycloak-config']
foreach ($check in $Checks) {
    $location, $otherKey = $check.Other -split '#', 2
    $otherMount, $otherSecret = $location -split '/', 2
    $otherResult = Get-VaultSecretResult -MountName $otherMount -Path $otherSecret
    $label = "$($check.Name) = $($check.Other)"
    if (-not $otherResult.Secret -or -not $otherResult.Secret.Data.ContainsKey($otherKey)) {
        Write-Notice "${label} : cannot be compared ($(if ($otherResult.Denied) { 'no right to read' } elseif ($otherResult.Missing) { 'does not exist' } else { 'key missing' }))"
    }
    elseif ([string]$oldConfig[$check.Name] -ceq [string]$otherResult.Secret.Data[$otherKey]) {
        Write-Success "${label} : same value"
    }
    elseif ($check.Breaks) {
        Write-Failure "${label} : DIFFERS. The app on docker01 would no longer match Keycloak, fix it before the merge"
        $problems.Add($label)
    }
    else {
        Write-Notice "${label} : differs from the old copy, harmless (the Job sets the client to the value of the app)"
    }
}
if ($problems.Count -gt 0) { throw 'rustfs or arcane do not match the value to be copied, nothing was written' }

# --- Compare with the target ---------------------------------------------------------------------------------------------------------
$existing = Get-VaultSecretResult -MountName $TargetMount -Path $TargetSecret
if ($existing.Denied) { throw "No right to read $TargetMount/$TargetSecret ($($existing.Reason))" }
$current = if ($existing.Secret) { $existing.Secret.Data } else { @{} }

$toWrite = @{}
foreach ($target in $wanted.Keys) {
    if (-not $current.ContainsKey($target)) {
        Write-Info "$TargetMount/${TargetSecret}#$target : will be created"
        $toWrite[$target] = $wanted[$target]
    }
    elseif ([string]$current[$target] -ceq $wanted[$target]) {
        Write-Success "$TargetMount/${TargetSecret}#$target : unchanged"
    }
    else {
        Write-Notice "$TargetMount/${TargetSecret}#$target : exists and differs from the source, left alone"
    }
}

if ($toWrite.Count -eq 0) { Write-Success 'Nothing to do'; return }
if ($DryRun) { Write-Info "Dry run: $($toWrite.Count) key(s) would be written to $TargetMount/$TargetSecret"; return }

# A new secret is created (-cas=0), an existing one is patched with a check of its version: a change made in the meantime is not overwritten
$version = if ($existing.Secret) { $existing.Secret.Version } else { 0 }
if ($version -gt 0 -and -not (Test-VaultWriteAccess -MountName $TargetMount -Path $TargetSecret)) { throw "No right to update $TargetMount/$TargetSecret" }
$null = Write-VaultSecret -MountName $TargetMount -Path $TargetSecret -Values $toWrite -ExpectedVersion $version
Write-Success "$($toWrite.Count) key(s) written to $TargetMount/$TargetSecret"
