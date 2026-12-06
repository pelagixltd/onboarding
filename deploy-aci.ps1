# Deploy soc-agent to Azure Container Instances.
#
# Workflow:
#   1. Partner runs Prepare-Tenant.ps1 in the customer tenant -> it writes
#      easysoc-deploy.config.ps1 (all customer values + secrets).
#   2. The ACR pull-token password (below) never lives in this script -- it's the
#      same file synced verbatim to the public partner onboarding repo. Supply it
#      either as a $AcrPullPassword line in the tenant-specific easysoc-deploy.config.ps1
#      (gitignored, per-deployment, never public), or leave it out entirely and this
#      script prompts for it interactively at deploy time (unless -NonInteractive).
#   3. Partner places this script next to the config file and runs:  .\deploy-aci.ps1
#
# This script dot-sources the config file for every customer-specific value, so the
# only manual edits normally needed live in the config file, never in this script.
#
# Enterprise secrets (BL-109, D-0112): with $ManagedIdentityName the container group gets ONE user-assigned
# identity that reads Key Vault and is the principal of the AWS trust. It survives a redeploy (this script
# deletes and recreates the container group every time; a system-assigned principal would change each time).
# With $KeyVaultName as well, no secret is an env var of the container: the agent reads ${kv:<name>} of its
# config from the vault. This script never reads or writes a secret value.
#
# Image pull (BL-122): the identity also pulls the image (no registry password) ONLY when the registry is in
# the identity's tenant. A registry in another tenant cannot be pulled by identity (InaccessibleImage), so the
# script pulls with $AcrPullUser / $AcrPullPassword and still attaches the identity for Key Vault and AWS.
# The script prints which mode it chose and why.
#
# Order (BL-122): the manifest is rendered and checked BEFORE the old container group is deleted. If the
# create still fails, the rendered manifest stays on disk and the script prints the command that creates the
# group from it.
#
# Limit on the create (BL-123): `az container create` can hang for ever (38 min on 2026-12-06: group Creating,
# container "Waiting to run", no events). The script creates with --no-wait and polls provisioningState up to
# $CreateTimeoutSec. On a timeout it prints the events, deletes the group and creates once more from the same
# manifest; a second timeout stops the script. A hang costs at most about 2 x $CreateTimeoutSec.
# Every run uploads $CustomerConfigPath (and $CustomerSecretFiles) to the share, so the file on the share is
# overwritten with the local one each time.

param(
    # Config file produced by Prepare-Tenant.ps1 (dot-sourced for all customer values).
    [string]$ConfigFile = (Join-Path $PSScriptRoot "easysoc-deploy.config.ps1"),

    # Never prompt (including for a missing AcrPullPassword) -- fail instead. For CI/pipelines.
    [switch]$NonInteractive,

    # Resolve the pull mode, render the manifest and print its imageRegistryCredentials block (password
    # redacted) and its identity block, then the registry tenant and where it came from. Creates, deletes and
    # uploads nothing, and makes no network call. The one az call it may make is the read-only tenant lookup of the
    # subscription in $AcrResourceId (BL-123), only when $AcrTenantId is empty and `az account show` says this
    # login works; else it says the tenant was not looked up. The identity and storage values are placeholders.
    [switch]$RenderOnly
)

# ============================================================
# PROVIDER SECTION - filled once by EasySOC (constant across customers)
# ============================================================

# Go port publishes to easysoccr (see server/scripts/deploy-server-aci.ps1's
# PROVIDER section comment for why: a separate registry from the retired
# Python-era easysoc.azurecr.io, which no longer exists in this
# subscription -- confirmed via `az acr show -n easysoc` returning
# ResourceNotFound 2026-09-05). Pull token+scope-map (confirmed live via
# `az acr token list -r easysoccr` / an oauth2/token 200 check, same as
# soc-server's) are named "soc-agent" / "soc-agent-scope" -- if the token is
# ever recreated:
#   az acr scope-map create -n soc-agent-scope -r easysoccr --repository soc-agent content/read
#   az acr token create -n soc-agent -r easysoccr --scope-map soc-agent-scope   # capture password1 once
$AcrLoginServer  = "easysoccr-gyfwc2acakhmg5h0.azurecr.io"
$AcrPullUser     = "soc-agent"
$AcrPullPassword = ""          # ACR pull token password -- do NOT paste a real value here.
                               # This file (deploy-aci.ps1) is synced verbatim to the public
                               # partner onboarding repo -- never hardcode a secret into it.
                               # Supply it instead via the tenant-specific easysoc-deploy.config.ps1
                               # (dot-sourced below; a $AcrPullPassword line there overrides this
                               # blank default and never leaves the local machine), or leave both
                               # blank and this script will prompt for it interactively at deploy
                               # time (unless -NonInteractive).

# EasySOC control endpoint (licensing / prompt delivery / telemetry).
# $BootstrapUrl + $BootstrapTlsVerify are constant across customers.
# $BootstrapToken is the PER-TENANT license token EasySOC issues for THIS customer
# (paste it per deployment, like $AcrPullPassword). Leave blank ONLY for local/dev
# deploys with no control server -> license enforcement is then DISABLED (fail-open).
#
# api.easysoc.pro is the soc-server custom domain in front of Azure Front
# Door (see server/scripts/setup-server-custom-domain.ps1 /
# setup-server-frontdoor.ps1) -- replaced the old
# easysoc-bootstrap-poc.southeastasia.azurecontainer.io raw-ACI POC
# endpoint, which this script had never been updated off of. Front Door
# terminates TLS with its own Microsoft-managed certificate, so
# $BootstrapTlsVerify can use the secure "true" default rather than the
# dev-only "false" the stale POC endpoint required. Confirmed live
# 2026-09-05 (resolves through Front Door, responds over HTTPS).
$BootstrapUrl       = "https://api.easysoc.pro"
$BootstrapToken     = ""        # per-tenant license token (provided by EasySOC)
$BootstrapTlsVerify = "true"    # "true" | "false" (dev only) | path to CA bundle

$ImageTag        = "latest"
$LogLevel        = "INFO"      # DEBUG for verbose diagnostics

$Cpu             = 1
$Memory          = 1.5

# POC fallback inference key - used ONLY if the config file leaves $AnthropicApiKey blank
# (i.e. no customer Azure AI Foundry endpoint). Leave blank to require a config-supplied key.
$ProviderAnthropicApiKey = ""

# ============================================================

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ----- defaults for optional values (config file may override) -----
$ContainerName       = "soc-agent"
$SocCaseBackend      = "xdr"
$SiemTenantSku       = "business_premium"   # business_premium | mde_sentinel | sentinel_only
$MsSubscriptionId    = ""
$MsSentinelWorkspace = ""
# Resource group the storage account itself lives in -- normally the same as
# $ResourceGroup below, but Prepare-Tenant.ps1 sets this distinctly when it found
# and reused an existing storage account in a different resource group (storage
# account names are globally unique across Azure, so this can legitimately diverge).
# Blank here (an older config file, or a config written before this field existed)
# falls back to $ResourceGroup after the config file is loaded, below.
$StorageResourceGroup = ""
# Sentinel case backend (only used when $SocCaseBackend = "sentinel")
$MsSentinelResourceGroup     = ""   # Sentinel workspace's own resource group (NOT $ResourceGroup -- see note below)
$MsSentinelWorkspaceName     = ""   # Sentinel workspace's ARM name (not the GUID -- that's $MsSentinelWorkspace above)
$MsSentinelSpObjectId        = ""   # agent app registration's service-principal OBJECT id (az ad sp show --id ... --query id)
# ACI container-log integration (Azure Portal doesn't support this for this container's
# config - secure env vars + a volume mount - so it must be set here, at deploy time).
# Populated by Prepare-Tenant.ps1 from the same workspace as $MsSentinelWorkspace above.
$LogAnalyticsWorkspaceId  = ""
$LogAnalyticsWorkspaceKey = ""
# Anthropic backend (llm_backend: anthropic)
$AnthropicBaseUrl    = ""
$AnthropicApiKey     = ""
# Azure OpenAI backend (llm_backend: azure_openai)
$LlmBackend          = ""           # "anthropic" (default) | "azure_openai"
$AzureOpenAiApiKey   = ""
$AzureOpenAiEndpoint = ""
$AzureOpenAiDeployment = ""
$AzureOpenAiApi      = ""           # "" = chat_completions | "responses" (required for gpt-6-sol)
$TeamsWebhookUrl     = ""
$TeamsTeamId         = ""
$TeamsChannelId      = ""
$VirusTotalApiKey    = ""
$AbuseIpDbApiKey     = ""
$IpInfoToken         = ""
# SharePoint backend (only when $SocCaseBackend = "sharepoint")
$SpSiteUrl           = ""
$SpListId            = ""
$SpListName          = ""
# XDR audit Log Analytics DCR (optional)
$XdrDcrEndpoint      = ""
$XdrDcrRuleId        = ""
# Enterprise deployment (BL-104). All blank = the Business Premium / MSP deployment, unchanged.
#   $CustomerConfigPath  local customer config.yaml (agent/config/customer.enterprise.example.yaml);
#                        uploaded to the share as customer/config.yaml, and the agent starts on it
#   $CustomerSecretFiles local slack-secret.json / jira-secret.json; uploaded to customer/ on the share
#   $AssignManagedIdentity  $true = the container group gets a system-assigned identity (AWS entra_web_identity)
#   $CloudflareApiToken  read-only Cloudflare token -> secure env var CLOUDFLARE_API_TOKEN (blank = not set)
$CustomerConfigPath    = ""
$CustomerSecretFiles   = @()
$AssignManagedIdentity = $false
$CloudflareApiToken    = ""
# BL-109, D-0112. Both blank = the deployment as before.
#   $ManagedIdentityName  name of ONE user-assigned identity in $ResourceGroup (created here when absent, never
#                         deleted or recreated). ACR pull, Key Vault and the AWS trust all use it.
#                         $AssignManagedIdentity is ignored when it is set.
#   $KeyVaultName         the vault (RBAC mode) that holds every secret; needs $ManagedIdentityName and
#                         $CustomerConfigPath. The identity gets "Key Vault Secrets User" on it.
#   $AcrResourceId        the registry's resource id (scope of the AcrPull role; its subscription tells the registry's
#                         tenant); blank = looked up by $AcrLoginServer with `az acr list` in the current subscription.
#   $AcrTenantId          BL-122: tenant id of the registry, when it cannot be read from $AcrResourceId (for example the
#                         registry's subscription is not visible to this login). Blank and not found = unknown.
#                         The image is pulled by identity only when this tenant is the identity's (the signed-in
#                         subscription's); a different or unknown tenant = pull with $AcrPullUser/$AcrPullPassword.
#   $RoleWaitSeconds      wait after a role assignment was created (role propagation) before the container is created.
#   $SkipSecretNameCheck  $true = the pre-flight does not check that each secret name of the config exists.
$ManagedIdentityName   = ""
$KeyVaultName          = ""
$AcrResourceId         = ""
$AcrTenantId           = ""
$RoleWaitSeconds       = 30
# BL-123: the limit on one `az container create` (poll provisioningState every $CreatePollSec seconds); 2 tries.
$CreateTimeoutSec      = 600
$CreatePollSec         = 15
$SkipSecretNameCheck   = $false
# BL-122: the manifest apiVersion. 2019-12-01 rejects an identity in imageRegistryCredentials
# (InvalidImageRegistryCredentialType); 2021-10-01 accepts it and every other field this script writes.
$ManifestApiVersion    = "2021-10-01"

# ----- helpers (BL-122) -----

# Runs az, returns its trimmed output, or "" when it exits non-zero. For read-only lookups that may fail.
function Get-AzValue([string[]]$AzArgs) {
    $out = $null
    try { $out = & az @AzArgs 2>$null } catch {}
    if ($LASTEXITCODE -ne 0) { return "" }
    return ([string]($out | Out-String)).Trim()
}

# Identity pull only when the registry's tenant is known and is the identity's tenant. Anything else is a password pull.
function Resolve-AcrAuthMode([bool]$HasIdentity, [string]$RegistryTenant, [string]$IdentityTenant) {
    if (-not $HasIdentity) { return @{ Mode = "password"; Reason = "no ManagedIdentityName" } }
    if (-not $RegistryTenant) { return @{ Mode = "password"; Reason = "the registry's tenant is unknown: set `$AcrTenantId or `$AcrResourceId (a subscription this login can see)" } }
    if (-not $IdentityTenant) { return @{ Mode = "password"; Reason = "the identity's tenant is unknown" } }
    if ($RegistryTenant -ieq $IdentityTenant) { return @{ Mode = "identity"; Reason = "the registry and the identity are in the same tenant" } }
    return @{ Mode = "password"; Reason = "the registry is in another tenant than the identity, and identity pull fails with InaccessibleImage across tenants" }
}

function Get-HttpStatus($ErrRecord) {
    try { return [int]$ErrRecord.Exception.Response.StatusCode } catch { return 0 }
}

# Returns "" when the tag exists or could not be checked (a warning says so); a message only on positive evidence that
# the deploy would fail: the registry rejects the pull credentials, or the tag is not there.
function Test-AcrImage([string]$Mode, [string]$Server, [string]$RegistryName, [string]$Repo, [string]$Tag, [string]$User, [string]$Password) {
    if ($Mode -eq "identity") {
        $tags = $null
        try { $tags = az acr repository show-tags --name $RegistryName --repository $Repo --output tsv 2>$null } catch {}
        if ($LASTEXITCODE -ne 0) { Write-Warning "image check skipped: az acr repository show-tags failed for $RegistryName/$Repo (your account may not read the registry; the identity may still pull)."; return "" }
        if (@($tags) -notcontains $Tag) { return "tag '$Tag' of $Repo is not in registry $RegistryName." }
        return ""
    }
    # Pull-token password: the registry's own token endpoint, then the manifest. Pull scope is all the token has
    # (it cannot list tags), so ask for the one manifest.
    $basic = "Basic " + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${User}:$Password"))
    $token = ""
    try {
        $resp = Invoke-RestMethod -Method Get -Uri "https://$Server/oauth2/token?service=$Server&scope=repository:${Repo}:pull" -Headers @{ Authorization = $basic } -TimeoutSec 30
        $token = [string]$resp.access_token
    } catch {
        $code = Get-HttpStatus $_
        if ($code -eq 401 -or $code -eq 403) { return "registry $Server rejected the pull credentials (user '$User', HTTP $code)." }
        Write-Warning "image check skipped: no token from $Server ($($_.Exception.Message))."
        return ""
    }
    if (-not $token) { Write-Warning "image check skipped: $Server returned no access token."; return "" }
    $accept = "application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json"
    try {
        [void](Invoke-WebRequest -Method Head -UseBasicParsing -Uri "https://$Server/v2/$Repo/manifests/$Tag" -Headers @{ Authorization = "Bearer $token"; Accept = $accept } -TimeoutSec 30)
    } catch {
        $code = Get-HttpStatus $_
        if ($code -eq 404) { return "tag '$Tag' of $Repo is not in registry $Server." }
        Write-Warning "image check skipped: manifest request to $Server failed ($($_.Exception.Message))."
    }
    return ""
}

# Prints the group's and the container's events (what ACI says it is doing), or why there are none to print (BL-123).
function Write-ContainerEvents([string]$Rg, [string]$Name) {
    $ev = Get-AzValue @("container", "show", "--resource-group", $Rg, "--name", $Name, "--query", "{group:instanceView.events,containers:containers[].instanceView.events}", "--output", "json")
    if (-not $ev) { Write-Host "    events: none could be read (the group may not exist or az failed)"; return }
    Write-Host "    events of the group and its containers:"
    Write-Host $ev
}

# Starts the create and waits for it, at most $TimeoutSec (BL-123). `az container create` itself can hang for ever, so it
# only starts the create (--no-wait) and provisioningState says how it went. Returns @{ Result; ExitCode }, Result being
# Succeeded, Failed, Timeout or CreateError (az refused to start the create). Prints the state each minute.
# Elapsed time is the larger of polls x $PollSec and the clock, so a slow az call counts and a stubbed Start-Sleep still ends.
function Invoke-ContainerCreate([string]$Rg, [string]$Name, [string]$YamlPath, [int]$TimeoutSec, [int]$PollSec) {
    # Out-Null: this function returns the result object only.
    az container create --resource-group $Rg --file $YamlPath --no-wait --output none | Out-Null
    if ($LASTEXITCODE -ne 0) { return @{ Result = "CreateError"; ExitCode = $LASTEXITCODE } }
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $polls = 0
    $nextReport = 60
    while ($true) {
        $state = Get-AzValue @("container", "show", "--resource-group", $Rg, "--name", $Name, "--query", "provisioningState", "--output", "tsv")
        if ($state -eq "Succeeded") { return @{ Result = "Succeeded"; ExitCode = 0 } }
        if ($state -eq "Failed") { return @{ Result = "Failed"; ExitCode = 0 } }
        $elapsed = [Math]::Max($polls * $PollSec, $clock.Elapsed.TotalSeconds)
        if ($elapsed -ge $TimeoutSec) { return @{ Result = "Timeout"; ExitCode = 0 } }
        if ($elapsed -ge $nextReport) {
            Write-Host "    $([int]($elapsed / 60)) min: provisioningState $(if ($state) { $state } else { '(group not visible yet)' }); limit $TimeoutSec s"
            $nextReport += 60
        }
        Start-Sleep -Seconds $PollSec
        $polls++
    }
}

# Checks the rendered manifest text before anything is deleted. Returns the list of problems (empty = ok).
# No YAML parser ships with Windows PowerShell; ConvertFrom-Yaml is used when a module provides it, the line checks always run.
function Test-ManifestText([string]$Yaml, [string]$Mode, [string]$ApiVersion) {
    $problems = New-Object System.Collections.Generic.List[string]
    if ($Yaml -notmatch "(?m)^apiVersion: $([regex]::Escape($ApiVersion))\s*$") { $problems.Add("apiVersion is not $ApiVersion.") }
    if ($Yaml.Contains("`t")) { $problems.Add("the manifest has a tab character (YAML does not allow it).") }
    $lineNo = 0
    foreach ($l in ($Yaml -split "`r?`n")) {
        $lineNo++
        if ($l.TrimStart().StartsWith('#')) { continue }
        if (([regex]::Matches($l, '"')).Count % 2 -ne 0) { $problems.Add("line $lineNo has an odd number of double quotes (a value contains a quote?): the YAML would not parse.") }
    }
    $m = [regex]::Match($Yaml, '(?ms)^  imageRegistryCredentials:\r?\n(.*?)^  (?:diagnostics|containers):')
    if (-not $m.Success) { $problems.Add("no imageRegistryCredentials block."); }
    else {
        $blk = $m.Groups[1].Value
        if ($blk -notmatch '(?m)^  - server: \S+') { $problems.Add("imageRegistryCredentials has no server.") }
        if ($Mode -eq "identity") {
            if ($blk -notmatch "(?m)^    identity: '[^']+'") { $problems.Add("identity pull, but imageRegistryCredentials has no identity.") }
            if ($blk -match '(?m)^\s+(username|password):') { $problems.Add("identity pull, but imageRegistryCredentials also has a user or password.") }
        } else {
            if ($blk -notmatch '(?m)^    username: \S+') { $problems.Add("password pull, but imageRegistryCredentials has no username.") }
            if ($blk -notmatch '(?m)^    password: "[^"]+"') { $problems.Add("password pull, but imageRegistryCredentials has no password.") }
            if ($blk -match '(?m)^\s+identity:') { $problems.Add("password pull, but imageRegistryCredentials has an identity.") }
        }
    }
    if ($Yaml -notmatch '(?m)^      image: \S+/\S+:\S+\s*$') { $problems.Add("the container image line is not <registry>/<repo>:<tag>.") }
    if (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue) {
        try { [void](ConvertFrom-Yaml $Yaml) } catch { $problems.Add("YAML parse error: $($_.Exception.Message)") }
    }
    return $problems
}

# ----- load customer config -----
if (-not (Test-Path $ConfigFile)) {
    throw "Config file not found: $ConfigFile`nRun Prepare-Tenant.ps1 first, or pass -ConfigFile <path>."
}
Write-Host "==> Loading config: $ConfigFile"
. $ConfigFile

# POC fallback: if no Foundry key in config, use the provider key.
if (-not $AnthropicApiKey) { $AnthropicApiKey = $ProviderAnthropicApiKey }

# BL-109, D-0112: which identity the container group has, and whether the secrets are in Key Vault.
$UseIdentity = [bool]$ManagedIdentityName
$UseVault    = [bool]$KeyVaultName
if ($UseVault -and -not $UseIdentity) { throw "KeyVaultName needs ManagedIdentityName: Key Vault is read with the user-assigned identity." }
if ($UseVault -and -not $CustomerConfigPath) { throw "KeyVaultName needs CustomerConfigPath: the customer config names the secrets as `${kv:name}." }
if ($UseIdentity -and $AssignManagedIdentity) {
    Write-Host "    AssignManagedIdentity is ignored: ManagedIdentityName is set, the container group gets that user-assigned identity."
    $AssignManagedIdentity = $false
} elseif ($AssignManagedIdentity) {
    Write-Warning "system-assigned identity: the principal id changes on every deploy; AWS trust and role assignments must be redone"
}
if ($UseVault -and @($CustomerSecretFiles | Where-Object { $_ }).Count -gt 0) {
    Write-Warning "CustomerSecretFiles is ignored with KeyVaultName: the Slack and Jira secrets are Key Vault secrets (slack-secret, jira-secret)."
    $CustomerSecretFiles = @()
}

# ----- validate required -----
if (-not $SocCustomerId)    { throw "SocCustomerId is required (config file)." }
if (-not $MsTenantId)       { throw "MsTenantId is required (config file)." }
if (-not $MsClientId)       { throw "MsClientId is required (config file)." }
if (-not $MsClientSecret -and -not $UseVault) { throw "MsClientSecret is required (config file)." }
$_effectiveBackend = if ($LlmBackend -and -not $LlmBackend.StartsWith('$')) { $LlmBackend } else { "anthropic" }
# With a vault the keys are Key Vault secrets (pre-flight checks the names the config uses), not values here.
if ($_effectiveBackend -eq "anthropic" -and -not $AnthropicApiKey -and -not $UseVault) {
    throw "AnthropicApiKey is required when llm_backend=anthropic - set it in the config file (Foundry) or the PROVIDER section."
}
if ($_effectiveBackend -eq "azure_openai" -and (-not $AzureOpenAiEndpoint -or (-not $AzureOpenAiApiKey -and -not $UseVault))) {
    throw "AzureOpenAiApiKey and AzureOpenAiEndpoint are required when llm_backend=azure_openai."
}
if (-not $StorageAccount)   { throw "StorageAccount is required (config file)." }
if (-not $ResourceGroup)    { throw "ResourceGroup is required (config file)." }
if (-not $StorageResourceGroup) { $StorageResourceGroup = $ResourceGroup }
if (-not $Location)         { throw "Location is required (config file)." }
if (-not $FileShare)        { throw "FileShare is required (config file)." }

# Enterprise files (BL-104): checked here, before any az call. Each file goes to customer/ on the
# share under its own file name; the agent reads them by the absolute /app/config/audit/customer/ path.
$CustomerUploads = New-Object System.Collections.Generic.List[object]
$ConfigArg = "config/config.yaml"
if ($CustomerConfigPath) {
    if (-not (Test-Path -LiteralPath $CustomerConfigPath -PathType Leaf)) { throw "CustomerConfigPath not found: $CustomerConfigPath" }
    $CustomerUploads.Add(@{ Local = (Resolve-Path -LiteralPath $CustomerConfigPath).Path; Remote = "customer/config.yaml" })
    $ConfigArg = "/app/config/audit/customer/config.yaml"
}
foreach ($f in @($CustomerSecretFiles | Where-Object { $_ })) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "CustomerSecretFiles entry not found: $f" }
    $leaf = Split-Path -Leaf $f
    if ($leaf -eq "config.yaml") { throw "CustomerSecretFiles entry '$f' would overwrite customer/config.yaml; rename it." }
    foreach ($u in $CustomerUploads) {
        if ($u.Remote -eq "customer/$leaf") { throw "Two customer files are named '$leaf'; rename one." }
    }
    $CustomerUploads.Add(@{ Local = (Resolve-Path -LiteralPath $f).Path; Remote = "customer/$leaf" })
}

# License enforcement: warn (don't block) if the per-tenant token is missing - the
# container fail-opens when url/token are blank, so this would silently disable licensing.
if ((-not $BootstrapToken -and -not $UseVault) -or -not $BootstrapUrl) {
    Write-Warning "BootstrapToken/BootstrapUrl not set (PROVIDER section) - LICENSE ENFORCEMENT WILL BE DISABLED for this deployment."
}

Write-Host "    Customer : $SocCustomerId"
Write-Host "    Backend  : $SocCaseBackend"
Write-Host "    RG       : $ResourceGroup ($Location)"
Write-Host "    License  : $(if (($BootstrapToken -or $UseVault) -and $BootstrapUrl) { "enforced ($BootstrapUrl)" } else { 'DISABLED' })"

# ----- registry pull mode (BL-122) --------------------------------------------------------------------
# Identity pull needs the registry in the identity's tenant. The registry's tenant comes from $AcrTenantId, else
# from the subscription of $AcrResourceId, else from `az acr list` in the signed-in subscription (then it is the
# signed-in tenant). Unknown or different = password pull. Only reads here; nothing is created or changed.
$IdentityTenantId = ""
$RegistryTenantId = ""
$RegistryTenantSource = ""
if ($UseIdentity) {
    if ($RenderOnly) { $IdentityTenantId = $MsTenantId }
    else { $IdentityTenantId = Get-AzValue @("account", "show", "--query", "tenantId", "--output", "tsv") }
    $RegistryTenantId = $AcrTenantId
    if ($RegistryTenantId) { $RegistryTenantSource = "`$AcrTenantId" }
    elseif ($AcrResourceId -match '^/subscriptions/([^/]+)/') {
        $acrSubscription = $Matches[1]
        # RenderOnly makes this one read-only call, and only when the login works (BL-123).
        $azLoggedIn = $true
        if ($RenderOnly) { $azLoggedIn = [bool](Get-AzValue @("account", "show", "--query", "tenantId", "--output", "tsv")) }
        if ($azLoggedIn) {
            $RegistryTenantId = Get-AzValue @("account", "show", "--subscription", $acrSubscription, "--query", "tenantId", "--output", "tsv")
            if ($RegistryTenantId) { $RegistryTenantSource = "subscription $acrSubscription of `$AcrResourceId" }
        } else {
            $RegistryTenantSource = "not looked up: az is not logged in"
        }
    }
    if (-not $RegistryTenantId -and -not $AcrResourceId -and -not $RenderOnly) {
        $found = Get-AzValue @("acr", "list", "--query", "[?loginServer=='$AcrLoginServer'].id | [0]", "--output", "tsv")
        if ($found) { $AcrResourceId = $found; $RegistryTenantId = $IdentityTenantId; $RegistryTenantSource = "the signed-in subscription (az acr list)" }
    }
}
$authMode = Resolve-AcrAuthMode $UseIdentity $RegistryTenantId $IdentityTenantId
$AcrAuthMode = $authMode.Mode
Write-Host "==> Registry pull: $AcrAuthMode ($($authMode.Reason))"
if ($AcrAuthMode -eq "identity" -and -not $AcrResourceId -and -not $RenderOnly) {
    $AcrResourceId = Get-AzValue @("acr", "list", "--query", "[?loginServer=='$AcrLoginServer'].id | [0]", "--output", "tsv")
    if (-not $AcrResourceId) { throw "Registry $AcrLoginServer not found in this subscription: set `$AcrResourceId (the registry's resource id) in the config file." }
}
if ($AcrAuthMode -eq "password") {
    # ACR pull-token password: PROVIDER section default (blank as shipped) or the config file's $AcrPullPassword
    # may already have supplied it. If not, prompt for it (not with -NonInteractive or -RenderOnly) rather than
    # require editing this script -- see the header comment for why that's the wrong place for a real secret.
    if (-not $AcrPullPassword -and -not $NonInteractive -and -not $RenderOnly) {
        $secure = Read-Host -Prompt "ACR pull-token password" -AsSecureString
        $AcrPullPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
    }
    if (-not $AcrPullUser) { throw "AcrPullUser is required for a password pull (PROVIDER section or config file)." }
    if (-not $AcrPullPassword) {
        $why = if ($UseIdentity) { " The registry cannot be pulled by identity ($($authMode.Reason)), so the registry password is the only way to pull." } else { "" }
        throw "AcrPullPassword is required -- set it in easysoc-deploy.config.ps1, or omit -NonInteractive to be prompted.$why"
    }
}

# Ensure ACI provider is registered (no-op if already registered)
if (-not $RenderOnly) {
    Write-Host "==> Registering Microsoft.ContainerInstance provider ..."
    az provider register --namespace Microsoft.ContainerInstance --wait
}

# ----- user-assigned identity, role assignments and pre-flight (BL-109, D-0112) -----------------------
# Nothing here reads or writes a secret value: `az keyvault secret show --query id` returns the id only.
$IdentityResourceId = ""
$IdentityClientId   = ""
$IdentityPrincipalId = ""
if ($UseIdentity -and $RenderOnly) {
    $IdentityResourceId  = "/subscriptions/<subscription-id>/resourceGroups/$ResourceGroup/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$ManagedIdentityName"
    $IdentityClientId    = "<identity-client-id>"
    $IdentityPrincipalId = "<identity-principal-id>"
}
if ($UseIdentity -and -not $RenderOnly) {
    Write-Host "==> User-assigned identity '$ManagedIdentityName' (rg=$ResourceGroup) ..."
    $idJson = $null
    try { $idJson = az identity show --resource-group $ResourceGroup --name $ManagedIdentityName --output json 2>$null } catch {}
    if ($LASTEXITCODE -ne 0 -or -not $idJson) {
        Write-Host "    not found -- creating it ($Location)"
        $idJson = az identity create --resource-group $ResourceGroup --name $ManagedIdentityName --location $Location --output json
        if ($LASTEXITCODE -ne 0 -or -not $idJson) { throw "az identity create failed for '$ManagedIdentityName' (exit code $LASTEXITCODE)." }
    } else {
        Write-Host "    exists -- kept as it is"
    }
    $idObj = ($idJson | Out-String) | ConvertFrom-Json
    $IdentityResourceId  = [string]$idObj.id
    $IdentityClientId    = [string]$idObj.clientId
    $IdentityPrincipalId = [string]$idObj.principalId
    if (-not $IdentityResourceId -or -not $IdentityClientId -or -not $IdentityPrincipalId) { throw "az identity did not return id, clientId and principalId for '$ManagedIdentityName'." }

    # Returns $true when it created the assignment. Looks first, so a second run creates nothing.
    function Set-RoleIfMissing([string]$Role, [string]$Scope, [string]$What) {
        $have = az role assignment list --assignee $IdentityPrincipalId --role $Role --scope $Scope --query "[0].id" --output tsv
        if ($LASTEXITCODE -ne 0) { throw "az role assignment list failed for $Role on $What (exit code $LASTEXITCODE)." }
        if ($have) { Write-Host "    $Role on ${What}: present"; return $false }
        az role assignment create --assignee-object-id $IdentityPrincipalId --assignee-principal-type ServicePrincipal --role $Role --scope $Scope --output none
        if ($LASTEXITCODE -ne 0) { throw "az role assignment create failed for $Role on $What (exit code $LASTEXITCODE). The signed-in account needs Owner or User Access Administrator on it." }
        Write-Host "    $Role on ${What}: assigned"
        return $true
    }

    # AcrPull only for an identity pull (BL-122): a registry in another tenant is pulled with the password, and the
    # role cannot be assigned there from this login anyway.
    $created = $false
    $acrScope = $AcrResourceId
    if ($AcrAuthMode -eq "identity") {
        if (Set-RoleIfMissing "AcrPull" $acrScope "registry $AcrLoginServer") { $created = $true }
    } else {
        Write-Host "    AcrPull: not assigned (the image is pulled with the registry password)"
    }

    $vaultScope = ""
    if ($UseVault) {
        $vaultJson = az keyvault show --name $KeyVaultName --query "{id:id, rbac:properties.enableRbacAuthorization}" --output json
        if ($LASTEXITCODE -ne 0 -or -not $vaultJson) { throw "Key Vault '$KeyVaultName' not found (create it with Prepare-Tenant.ps1 -KeyVaultName, or az keyvault create --enable-rbac-authorization true --enable-purge-protection true)." }
        $vault = ($vaultJson | Out-String) | ConvertFrom-Json
        if (-not $vault.rbac) { throw "Key Vault '$KeyVaultName' is not in RBAC mode (enableRbacAuthorization is false); access policies are not used by this deployment." }
        $vaultScope = [string]$vault.id
        if (Set-RoleIfMissing "Key Vault Secrets User" $vaultScope "vault $KeyVaultName") { $created = $true }
    }
    if ($created -and $RoleWaitSeconds -gt 0) {
        Write-Host "    waiting $RoleWaitSeconds s for the new role assignment(s) to propagate ..."
        Start-Sleep -Seconds $RoleWaitSeconds
    }

    # Pre-flight, read-only: the identity has the roles, and every secret name the customer config uses exists.
    Write-Host "==> Pre-flight ..."
    $roleChecks = @()
    if ($AcrAuthMode -eq "identity") { $roleChecks += @{ Role = "AcrPull"; Scope = $acrScope } }
    if ($UseVault) { $roleChecks += @{ Role = "Key Vault Secrets User"; Scope = $vaultScope } }
    foreach ($rc in $roleChecks) {
        $have = az role assignment list --assignee $IdentityPrincipalId --role $rc.Role --scope $rc.Scope --query "[0].id" --output tsv
        if ($LASTEXITCODE -ne 0 -or -not $have) { throw "Pre-flight: the identity '$ManagedIdentityName' does not have $($rc.Role) on $($rc.Scope)." }
        Write-Host "    role $($rc.Role): ok"
    }
    if ($UseVault) {
        if (-not (Test-Path -LiteralPath $CustomerConfigPath -PathType Leaf)) { throw "CustomerConfigPath not found: $CustomerConfigPath" }
        $configText = @(Get-Content -LiteralPath $CustomerConfigPath | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
        if ($configText -notmatch [regex]::Escape("$KeyVaultName.vault.azure.net")) {
            throw "key_vault.uri of $CustomerConfigPath does not name the vault '$KeyVaultName' (https://$KeyVaultName.vault.azure.net/)."
        }
        $secretNames = @([regex]::Matches($configText, '\$\{kv:([A-Za-z0-9-]+)\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        if ($secretNames.Count -eq 0) { throw "$CustomerConfigPath has no `${kv:name} placeholder; with KeyVaultName set the secrets are read from Key Vault." }
        if ($SkipSecretNameCheck) {
            Write-Host "    secret names: check skipped (SkipSecretNameCheck); the config names $($secretNames.Count): $($secretNames -join ', ')"
        } else {
            foreach ($n in $secretNames) {
                $sid = az keyvault secret show --vault-name $KeyVaultName --name $n --query id --output tsv
                if ($LASTEXITCODE -ne 0 -or -not $sid) {
                    throw "Pre-flight: secret '$n' (named by the config) is not in vault '$KeyVaultName', or your account cannot read secret names there (az keyvault secret set --vault-name $KeyVaultName --name $n ...)."
                }
            }
            Write-Host "    secret names: all $($secretNames.Count) exist ($($secretNames -join ', '))"
        }
    }
    Write-Host "    Identity principal id (the Entra token's sub claim, for the AWS trust): $IdentityPrincipalId"
    Write-Host "    Identity client id : $IdentityClientId"
    Write-Host "    Tenant id          : $MsTenantId"
}

# Resolve storage key
if ($RenderOnly) {
    $StorageKey = "<storage-key>"
} else {
    Write-Host "==> Fetching storage key for $StorageAccount (rg=$StorageResourceGroup) ..."
    $StorageKey = az storage account keys list `
        --resource-group $StorageResourceGroup `
        --account-name $StorageAccount `
        --query "[0].value" -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $StorageKey) { throw "az storage account keys list returned no key for $StorageAccount (rg=$StorageResourceGroup, exit code $LASTEXITCODE). Nothing was changed." }
}

# Upload the enterprise config and secret files to the share (BL-104). The key goes in the
# environment of this process only (az reads AZURE_STORAGE_KEY), never on a command line.
if ($CustomerUploads.Count -gt 0 -and -not $RenderOnly) {
    Write-Host "==> Uploading $($CustomerUploads.Count) customer file(s) to share '$FileShare' (customer/) ..."
    $env:AZURE_STORAGE_ACCOUNT = $StorageAccount
    $env:AZURE_STORAGE_KEY     = $StorageKey
    try {
        az storage directory create --share-name $FileShare --name customer --output none
        if ($LASTEXITCODE -ne 0) { throw "az storage directory create failed (exit code $LASTEXITCODE)." }
        foreach ($u in $CustomerUploads) {
            az storage file upload --share-name $FileShare --source $u.Local --path $u.Remote --output none
            if ($LASTEXITCODE -ne 0) { throw "az storage file upload failed for $($u.Remote) (exit code $LASTEXITCODE)." }
            Write-Host "    $($u.Remote)"
        }
    }
    finally {
        Remove-Item Env:AZURE_STORAGE_KEY -ErrorAction SilentlyContinue
        Remove-Item Env:AZURE_STORAGE_ACCOUNT -ErrorAction SilentlyContinue
    }
}

# Deploy. The old container group is deleted only after the manifest is rendered and checked (BL-122): ACI does not
# update the image in place, and a failed create after the delete leaves the agent down.
$Image = "$AcrLoginServer/soc-agent:$ImageTag"
Write-Host "==> Deploying $Image to ACI ($ResourceGroup / $ContainerName) ..."

# Built as a YAML manifest + `az container create --file`, NOT inline
# --environment-variables/--secure-environment-variables CLI arguments.
# `az` on Windows is az.cmd, a batch-file wrapper; an inline argument value
# containing an unescaped `&` (e.g. a Power Automate/Logic App webhook URL's
# `?api-version=1&sp=...&sv=...&sig=...` SAS query string) gets re-split by
# cmd.exe as a command separator, silently truncating the real `az container
# create` invocation at that point -- everything after it in the argument
# list (further env vars, the volume mount, --command-line, --output none)
# never reaches az at all. deploy-server-aci.ps1 already avoids this the
# same way; confirmed live 2026-09-05 (a deploy with the old inline-args
# form silently produced a container with no volume mount and no Log
# Analytics wiring, both listed after the webhook URL in the argument
# order, while everything before it in the list came through fine).
#
# ACI container-log integration is only settable at container-group creation
# (Portal and CLI can't add it after the fact), and only when both a
# workspace ID and its shared key are present -- passing one without the
# other errors out.
$diagnostics = ""
if ($LogAnalyticsWorkspaceId -and $LogAnalyticsWorkspaceKey) {
    $diagnostics = @"
  diagnostics:
    logAnalytics:
      workspaceId: "$LogAnalyticsWorkspaceId"
      workspaceKey: "$LogAnalyticsWorkspaceKey"
"@
    Write-Host "    Log Analytics logging: enabled ($LogAnalyticsWorkspaceId)"
} else {
    Write-Host "    Log Analytics logging: disabled (no workspace configured)"
}

# Mount path matches where the Go agent actually resolves audit_log_dir:
# cfgPath(configDir, config, "audit_log_dir", "audit") in
# agent/cmd/agent/run.go resolves relative to config.yaml's own directory
# (/app/config, since the container's config.yaml lives at
# /app/config/config.yaml -- see agent/Dockerfile), giving /app/config/audit
# -- NOT /app/audit, which this script mounted at until 2026-09-05 (a
# pre-existing mismatch: audit data, including customer_facts.json, was
# silently landing on ephemeral container storage instead of the persistent
# Azure Files share).
#
# Two optional pieces are appended to the END of an existing manifest line (not added as lines of
# their own), so a deployment that sets none of them renders the same manifest, byte for byte (BL-104):
#   $identity      a system-assigned managed identity for the container group (ACI takes it at the
#                  top level of the manifest). azidentity needs no extra env var for it: with none of
#                  IDENTITY_ENDPOINT / MSI_ENDPOINT / IMDS_ENDPOINT set it uses the IMDS endpoint.
#   $cloudflareEnv the Cloudflare read-only token, a secure env var, only when a token is set.
$identity = ""
if ($AssignManagedIdentity) { $identity = "`nidentity:`n  type: SystemAssigned" }
$cloudflareEnv = ""
if ($CloudflareApiToken) { $cloudflareEnv = "`n      - { name: CLOUDFLARE_API_TOKEN, secureValue: `"$CloudflareApiToken`" }" }
# BL-109, D-0112. With $ManagedIdentityName the group has that user-assigned identity, the registry credential is the
# identity (no user, no password) when $AcrAuthMode is identity (BL-122; else user and password), and AZURE_CLIENT_ID
# (not a secret) tells azidentity which identity to use. With
# $KeyVaultName no env var holds a secret: the agent reads ${kv:name} of its config from the vault. All three pieces
# are empty strings for a deployment that sets neither value, so its manifest is the same as before, byte for byte.
$registryAuth = "    username: $AcrPullUser`n    password: `"$AcrPullPassword`""
$azureClientEnv = ""
if ($UseIdentity) {
    $identity = "`nidentity:`n  type: UserAssigned`n  userAssignedIdentities:`n    '$IdentityResourceId': {}"
    if ($AcrAuthMode -eq "identity") { $registryAuth = "    identity: '$IdentityResourceId'" }
    $azureClientEnv = "`n      - { name: AZURE_CLIENT_ID, value: `"$IdentityClientId`" }"
}
$secureEnv = "`n      - { name: ANTHROPIC_API_KEY, secureValue: `"$AnthropicApiKey`" }" +
    "`n      - { name: AZURE_OPENAI_API_KEY, secureValue: `"$AzureOpenAiApiKey`" }" +
    "`n      - { name: BOOTSTRAP_TOKEN, secureValue: `"$BootstrapToken`" }" +
    "`n      - { name: MS_CLIENT_SECRET, secureValue: `"$MsClientSecret`" }" +
    "`n      - { name: MS_SENTINEL_WORKSPACE, secureValue: `"$MsSentinelWorkspace`" }" +
    "`n      - { name: TEAMS_WEBHOOK_URL, secureValue: `"$TeamsWebhookUrl`" }" +
    "`n      - { name: VIRUSTOTAL_API_KEY, secureValue: `"$VirusTotalApiKey`" }" +
    "`n      - { name: ABUSEIPDB_API_KEY, secureValue: `"$AbuseIpDbApiKey`" }" +
    "`n      - { name: IPINFO_TOKEN, secureValue: `"$IpInfoToken`" }" + $cloudflareEnv
if ($UseVault) { $secureEnv = "" }
$work = Join-Path ([IO.Path]::GetTempPath()) ("soc-agent-deploy-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$createStarted = $false
$deployed = $false
try {
    $yaml = @"
apiVersion: $ManifestApiVersion
location: $Location
name: $ContainerName
type: Microsoft.ContainerInstance/containerGroups$identity
properties:
  osType: Linux
  restartPolicy: Always
  imageRegistryCredentials:
  - server: $AcrLoginServer
$registryAuth
$diagnostics
  containers:
  - name: $ContainerName
    properties:
      image: $Image
      resources: { requests: { cpu: $Cpu, memoryInGB: $Memory } }
      command: ["/app/agent", "--config", "$ConfigArg", "--log-level", "$LogLevel"]
      environmentVariables:
      - { name: SOC_CUSTOMER_ID, value: "$SocCustomerId" }
      - { name: SOC_CASE_BACKEND, value: "$SocCaseBackend" }
      - { name: SIEM_TENANT_SKU, value: "$SiemTenantSku" }
      # Points config.yaml's auto_close_patterns/pre_enrichment_bundles at the
      # already-mounted Azure Files share (below) instead of the image's own
      # baked-in copy -- these are customer-tunable business rules, not product
      # logic, and a partner/customer editing them shouldn't need a redeploy.
      # Fixed container-internal paths, not a per-customer value -- same class
      # as the volume mountPath itself, not something Prepare-Tenant.ps1 sets.
      # Starts empty (no seeding) until a file is uploaded to the share; a
      # container restart picks up an edit (no hot-reload). See
      # Implementation/Go Agent Config Directory — Common vs Customer-Specific
      # Audit v3 in the project vault.
      - { name: AUTO_CLOSE_PATTERNS_PATH, value: "/app/config/audit/auto_close_patterns.yaml" }
      - { name: PRE_ENRICHMENT_BUNDLES_PATH, value: "/app/config/audit/pre_enrichment_bundles.yaml" }
      - { name: MS_TENANT_ID, value: "$MsTenantId" }
      - { name: MS_CLIENT_ID, value: "$MsClientId" }
      - { name: MS_SUBSCRIPTION_ID, value: "$MsSubscriptionId" }
      - { name: MS_SENTINEL_RESOURCE_GROUP, value: "$MsSentinelResourceGroup" }
      - { name: MS_SENTINEL_WORKSPACE_NAME, value: "$MsSentinelWorkspaceName" }
      - { name: SP_SITE_URL, value: "$SpSiteUrl" }
      - { name: SP_LIST_ID, value: "$SpListId" }
      - { name: SP_LIST_NAME, value: "$SpListName" }
      - { name: TEAMS_TEAM_ID, value: "$TeamsTeamId" }
      - { name: TEAMS_CHANNEL_ID, value: "$TeamsChannelId" }
      - { name: XDR_DCR_ENDPOINT, value: "$XdrDcrEndpoint" }
      - { name: XDR_DCR_RULE_ID, value: "$XdrDcrRuleId" }
      - { name: MS_SENTINEL_SP_OBJECT_ID, value: "$MsSentinelSpObjectId" }
      - { name: ANTHROPIC_BASE_URL, value: "$AnthropicBaseUrl" }
      - { name: LLM_BACKEND, value: "$LlmBackend" }
      - { name: AZURE_OPENAI_ENDPOINT, value: "$AzureOpenAiEndpoint" }
      - { name: AZURE_OPENAI_DEPLOYMENT, value: "$AzureOpenAiDeployment" }
      - { name: AZURE_OPENAI_API, value: "$AzureOpenAiApi" }
      - { name: BOOTSTRAP_URL, value: "$BootstrapUrl" }
      - { name: BOOTSTRAP_TLS_VERIFY, value: "$BootstrapTlsVerify" }$azureClientEnv$secureEnv
      volumeMounts:
      - { name: audit, mountPath: /app/config/audit }
  volumes:
  - name: audit
    azureFile:
      shareName: $FileShare
      storageAccountName: $StorageAccount
      storageAccountKey: "$StorageKey"
"@
    $yamlPath = Join-Path $work "soc-agent-aci.yaml"
    Set-Content -Path $yamlPath -Value $yaml -Encoding ascii

    # Everything that can be checked without touching the existing container group (BL-122).
    $problems = @(Test-ManifestText $yaml $AcrAuthMode $ManifestApiVersion)
    if ($problems.Count -gt 0) {
        throw "The rendered manifest is not valid; the existing container group was NOT touched:`n  - $($problems -join "`n  - ")"
    }
    Write-Host "    Manifest checks: ok (apiVersion $ManifestApiVersion, registry credential: $AcrAuthMode)"
    if ($RenderOnly) {
        Write-Host "    Image check: skipped (RenderOnly)"
    } else {
        $regName = ""
        if ($AcrAuthMode -eq "identity") { $regName = ($AcrResourceId.TrimEnd('/') -split '/')[-1] }
        $imageProblem = Test-AcrImage $AcrAuthMode $AcrLoginServer $regName "soc-agent" $ImageTag $AcrPullUser $AcrPullPassword
        if ($imageProblem) { throw "Image check failed: $imageProblem The existing container group was NOT touched." }
        Write-Host "    Image check: ok ($Image)"
    }

    if ($RenderOnly) {
        $regBlock = [regex]::Match($yaml, '(?ms)^  imageRegistryCredentials:\r?\n.*?(?=^  (?:diagnostics|containers):)').Value
        if ($AcrPullPassword) { $regBlock = $regBlock.Replace($AcrPullPassword, "<redacted>") }
        Write-Host ""
        Write-Host "==> RenderOnly: nothing was created, deleted or uploaded. Rendered manifest (apiVersion $ManifestApiVersion):"
        Write-Host $regBlock.TrimEnd()
        # BL-123: the identity block of the manifest, and which tenant each side of the pull decision is in.
        $idBlock = [regex]::Match($yaml, '(?ms)^identity:
?
.*?(?=^properties:)').Value
        if ($idBlock) { Write-Host $idBlock.TrimEnd() } else { Write-Host "identity: none (no ManagedIdentityName, no AssignManagedIdentity)" }
        if ($UseIdentity) {
            if ($RegistryTenantId) { Write-Host "    Registry tenant: $RegistryTenantId (from $RegistryTenantSource); identity tenant: $IdentityTenantId (MsTenantId)" }
            else {
                $why = if ($RegistryTenantSource) { " ($RegistryTenantSource)" } else { "" }
                Write-Host "    Registry tenant: registry tenant unknown -> password pull$why"
            }
        } else { Write-Host "    Registry tenant: not needed (no ManagedIdentityName: password pull)" }
    } else {
        # Delete existing instance (ACI does not support in-place image updates)
        $existing = $null
        try { $existing = az container show --resource-group $ResourceGroup --name $ContainerName --query "name" -o tsv 2>$null } catch {}
        if ($LASTEXITCODE -eq 0 -and $existing) {
            Write-Host "==> Deleting existing container instance: $ContainerName"
            az container delete --resource-group $ResourceGroup --name $ContainerName --yes
            if ($LASTEXITCODE -ne 0) { throw "az container delete failed (exit code $LASTEXITCODE); the container group was not replaced." }
        }
        # From here the agent may be down: keep the manifest if the create fails.
        $createStarted = $true
        $recovery = "az container create --resource-group $ResourceGroup --file `"$yamlPath`" --output none"
        # After a Failed or hung create the group exists, so the recovery deletes it first.
        $recoveryAfterGroup = "az container delete --resource-group $ResourceGroup --name $ContainerName --yes ; $recovery"
        $attempt = 0
        while (-not $deployed) {
            $attempt++
            Write-Host "==> Creating the container group (try $attempt of 2, limit $CreateTimeoutSec s) ..."
            $res = Invoke-ContainerCreate $ResourceGroup $ContainerName $yamlPath $CreateTimeoutSec $CreatePollSec
            if ($res.Result -eq "Succeeded") { $deployed = $true }
            elseif ($res.Result -eq "CreateError") {
                Write-Host ""
                Write-Host "==> az container create FAILED (exit code $($res.ExitCode)). The old container group is gone; the rendered manifest is kept."
                Write-Host "    Fix the cause (see the error above), then create the group from the saved manifest:"
                Write-Host "    $recovery"
                Write-Host "    The manifest holds the secrets ACI needs (registry password, storage key). Delete it afterwards: Remove-Item -Recurse -Force `"$work`""
                throw "az container create failed (exit code $($res.ExitCode)). Recovery: $recovery"
            }
            elseif ($res.Result -eq "Failed") {
                Write-Host ""
                Write-Host "==> The container group went to provisioningState Failed. The rendered manifest is kept."
                Write-ContainerEvents $ResourceGroup $ContainerName
                Write-Host "    Fix the cause (see the events above), then delete the failed group and create it again from the saved manifest:"
                Write-Host "    $recoveryAfterGroup"
                Write-Host "    The manifest holds the secrets ACI needs (registry password, storage key). Delete it afterwards: Remove-Item -Recurse -Force `"$work`""
                throw "container group provisioningState is Failed. Recovery: $recoveryAfterGroup"
            }
            else {
                Write-Host ""
                Write-Host "==> The create did not finish in $CreateTimeoutSec s (try $attempt of 2)."
                Write-ContainerEvents $ResourceGroup $ContainerName
                if ($attempt -ge 2) {
                    Write-Host "    Second timeout: stopping. The hung group is left as it is; the rendered manifest is kept."
                    Write-Host "    Look at the events above, then delete the group and create it again from the saved manifest:"
                    Write-Host "    $recoveryAfterGroup"
                    Write-Host "    The manifest holds the secrets ACI needs (registry password, storage key). Delete it afterwards: Remove-Item -Recurse -Force `"$work`""
                    throw "az container create did not finish twice in $CreateTimeoutSec s. Recovery: $recoveryAfterGroup"
                }
                Write-Host "    Deleting the hung group and creating it once more from the same manifest ..."
                az container delete --resource-group $ResourceGroup --name $ContainerName --yes
                if ($LASTEXITCODE -ne 0) { throw "az container delete failed (exit code $LASTEXITCODE) after a create that did not finish; the manifest is kept. Recovery: $recoveryAfterGroup" }
            }
        }
    }
}
finally {
    # Removed after a success, after a RenderOnly run and after any failure before the delete. Kept after a failed create.
    if ($deployed -or -not $createStarted) { Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue }
}

if ($RenderOnly) { return }

Write-Host ""
Write-Host "==> Container created. Waiting 10 seconds for startup ..."
Start-Sleep -Seconds 10

# Show container state
$state = az container show `
    --resource-group $ResourceGroup `
    --name $ContainerName `
    --query "containers[0].instanceView.currentState" -o json | ConvertFrom-Json

Write-Host "==> Status: $($state.state) - $($state.detailStatus)"
if ($state.exitCode) { Write-Host "    Exit code: $($state.exitCode)" }

if ($UseIdentity) {
    Write-Host ""
    Write-Host "==> User-assigned identity principal id (the Entra token's sub claim; it stays the same on every redeploy): $IdentityPrincipalId"
    Write-Host "    Client id: $IdentityClientId   Tenant id: $MsTenantId"
}
if ($AssignManagedIdentity) {
    # The AWS trust policy names this id as the token's `sub` claim (runbook: Enterprise Deploy to Container Instances).
    $principalId = az container show --resource-group $ResourceGroup --name $ContainerName --query "identity.principalId" -o tsv
    Write-Host ""
    Write-Host "==> Managed identity principal id (the Entra token's sub claim): $principalId"
    Write-Host "    Tenant id: $MsTenantId"
}

# Show startup logs
Write-Host ""
Write-Host "==> Startup logs:"
az container logs --resource-group $ResourceGroup --name $ContainerName

Write-Host ""
Write-Host "==> To follow live logs:"
Write-Host "    az container logs -g $ResourceGroup -n $ContainerName --follow"
