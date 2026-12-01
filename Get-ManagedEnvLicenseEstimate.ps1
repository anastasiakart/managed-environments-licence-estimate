<#
.SYNOPSIS
    Estimates how many premium licenses are needed before environments are turned into
    Managed Environments.

.DESCRIPTION
    For each target environment the script inventories:
      - Canvas apps        : owner, co-owners and every user / group / "Everyone" the app is shared with
      - Model-driven apps  : users and teams holding the security roles linked to each app
      - Cloud flows        : owner and co-owners (users and groups)
      - Copilot Studio agents : owner (user or owner team) and users / teams the agent is shared with
      - Power Pages sites  : inventory only (Power Pages is licensed by site capacity, not per user)
      - Environment admins : System Administrator role holders (or Environment Admins without Dataverse)

    Then it:
      1. Expands every Entra security / M365 group (transitively, so nested groups are covered)
         and every Dataverse owner team or Entra group team.
      2. Checks every person against Entra ID: exists, deleted / not found, disabled, guest.
      3. De-duplicates, so a person who reaches five apps through three groups counts once.
      4. Reads each person's assigned licenses (honouring disabled service plans) and classifies them
         as Premium / Trial / Dynamics 365 in-context only / None.

    Licensing rules used (Microsoft Learn, "Licensing requirements for managed environments"):
      - Everyone running an app or a cloud flow in a managed environment needs Power Apps Premium,
        Power Automate Premium or a qualifying Dynamics 365 Enterprise / Team Members license
        (either one covers both apps and flows), unless per-app / per-flow capacity is allocated
        to the environment.
      - Flows that run in the context of an app or agent are covered by that app's or agent's license.
      - Copilot Studio agent end users are covered by Copilot Studio capacity (credits) allocated to the
        environment, not by a per-user license; makers need a Copilot Studio user license. Agent people
        are therefore reported separately and are NOT in the premium count unless you pass
        -IncludeAgentPeopleInCount.
      - Power Pages is licensed per site by authenticated / anonymous users per month (capacity).

    IMPORTANT: sharing is not usage. The result is an UPPER BOUND of people who CAN run something.
    Cross-check with the Power Platform admin center: Licensing > Power Apps > Download report
    ("Active users" for environments not yet managed, and "Users requiring licenses in Managed
    Environments" once they are).

.OUTPUTS
    A folder (see -OutputFolder) containing:
      Resources.csv       every app, flow, agent and site found, with owner and state
      Access.csv          every sharing / ownership entry as found (user, group, team, Everyone)
      UserAccess.csv      one row per person per resource, showing the route (Direct / Group / Team)
      Users.csv           one row per UNIQUE person with Entra status and license status
      Groups.csv          every group referenced, whether it still exists, and its member count
      TenantSkus.csv      licenses the tenant owns (purchased / assigned / spare) with service plans
      Summary.txt         the headline numbers

.PARAMETER EnvironmentIds
    One or more environment IDs (GUIDs as shown in the admin center), for example the
    environments that are about to be switched to managed.

.PARAMETER AllUnmanagedEnvironments
    Process every environment in the tenant that is not managed yet.

.PARAMETER IncludeStoppedFlows
    Count owners of turned-off flows too. By default turned-off flows are inventoried but not counted.

.PARAMETER IncludeAgentPeopleInCount
    Add agent owners / editors to the premium count. Off by default (see licensing notes above).

.PARAMETER SkipEveryone
    Don't expand apps shared with "Everyone". By default every enabled member user in the tenant is
    counted for those apps (guests aren't included in an Everyone share). Use this to see the
    number without them; the apps are still listed in the summary.

.PARAMETER SkipAdmins
    Don't count environment admins. By default, holders of the System Administrator role (Dataverse
    environments) or the Environment Admin role (environments without Dataverse) are counted,
    because they can open every app in the environment. They're flagged in Users.csv
    (OnlyAsAdmin) so you can see who is in scope only because of admin rights.

.PARAMETER ModelDrivenAppExcludePattern
    Regex on model-driven app unique names to skip (Microsoft first-party admin apps by default).

.PARAMETER ModelDrivenAppExcludeNames
    Model-driven app display names to skip. Defaults to Microsoft admin apps (Environment Settings,
    Deployment Pipeline Configuration, Solution Health Hub, Power Pages Management). Admins are
    counted through their admin role instead (see -SkipAdmins), so these apps add nothing extra.

.EXAMPLE
    .\Get-ManagedEnvLicenseEstimate.ps1 -EnvironmentIds 'a1b2c3d4-...','e5f6a7b8-...'

.EXAMPLE
    .\Get-ManagedEnvLicenseEstimate.ps1 -AllUnmanagedEnvironments -TenantId contoso.onmicrosoft.com

.NOTES
    Run as: Power Platform Administrator (or Global Administrator). The model-driven app, agent and
            Power Pages sections also need System Administrator in each environment's Dataverse
            (self-elevate in the admin center: Environments > Membership > Add me).
    Sign-ins: Power Apps, then one Azure sign-in whose tokens are used for both Microsoft Graph and
            Dataverse. No Azure subscription or Graph app consent is needed.
    Modules (install once):
        Install-Module Microsoft.PowerApps.Administration.PowerShell -Scope CurrentUser
        Install-Module Az.Accounts -Scope CurrentUser
    The Microsoft.Graph module is deliberately not used: alongside Az.Accounts in Windows
    PowerShell 5.1 it causes assembly conflicts.
    Written for Windows PowerShell 5.1, which is what the Power Apps admin module supports.
    Read-only: the script changes nothing in the tenant.
#>

[CmdletBinding(DefaultParameterSetName = 'ByEnvironment')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'ByEnvironment')]
    [string[]] $EnvironmentIds,

    [Parameter(Mandatory = $true, ParameterSetName = 'AllUnmanaged')]
    [switch] $AllUnmanagedEnvironments,

    [string] $TenantId,

    [string] $OutputFolder = (Join-Path (Get-Location).Path ('ME-LicenseEstimate-' + (Get-Date -Format 'yyyyMMdd-HHmm'))),

    [switch] $SkipModelDrivenApps,
    [switch] $SkipAgents,
    [switch] $SkipPowerPages,
    [switch] $IncludeStoppedFlows,
    [switch] $IncludeAgentPeopleInCount,
    [switch] $SkipEveryone,
    [switch] $SkipAdmins,
    [string] $ModelDrivenAppExcludePattern = '^(msdyn_|msdynce_|mspp_)',
    # Microsoft admin apps that only administrators open. Their users aren't business users.
    [string[]] $ModelDrivenAppExcludeNames = @('Power Platform Environment Settings', 'Deployment Pipeline Configuration',
                                               'Solution Health Hub', 'Power Pages Management'),

    # Sign in to Graph and Azure with a device code (a code you enter at microsoft.com/devicelogin)
    # instead of a browser pop-up. Use it if the pop-up sign-in fails or never appears.
    [switch] $UseDeviceCode
)

$ErrorActionPreference = 'Stop'

#region ---------- License rules (review against the current Power Platform Licensing Guide) ----------
# Service plans that give premium Power Apps / Power Automate use rights in a managed environment.
# These names are a starting point. Check TenantSkus.csv (written by this script) for the plans
# this tenant actually has, and add or remove names here before relying on the numbers.
$PremiumServicePlans = @{
    'POWERAPPS_PER_USER'          = 'Power Apps Premium'
    'POWERAPPS_P2'                = 'Power Apps Plan 2 (legacy)'
    'FLOW_PER_USER'               = 'Power Automate per user'
    'FLOW_P2'                     = 'Power Automate Plan 2 (legacy)'
    'POWER_AUTOMATE_ATTENDED_RPA' = 'Power Automate Premium'
    'POWERAPPS_DYN_APPS'          = 'Power Apps for Dynamics 365 Enterprise'
    'FLOW_DYN_APPS'               = 'Power Automate for Dynamics 365 Enterprise'
    'POWERAPPS_DYN_P2'            = 'Power Apps for Dynamics 365 Plan 2'
    'FLOW_DYN_P2'                 = 'Power Automate for Dynamics 365 Plan 2'
    'POWERAPPS_DYN_TEAM'          = 'Power Apps for Dynamics 365 Team Members'
    'FLOW_DYN_TEAM'               = 'Power Automate for Dynamics 365 Team Members'
}

# Dynamics 365 Professional plans: premium rights only inside the licensed Dynamics 365 app.
$InContextOnlyServicePlans = @{
    'POWERAPPS_SALES_PRO'            = 'Power Apps for Dynamics 365 Sales Professional'
    'FLOW_SALES_PRO'                 = 'Power Automate for Dynamics 365 Sales Professional'
    'POWERAPPS_CUSTOMER_SERVICE_PRO' = 'Power Apps for Dynamics 365 Customer Service Professional'
    'FLOW_CUSTOMER_SERVICE_PRO'      = 'Power Automate for Dynamics 365 Customer Service Professional'
}

# Trials: they license the user, but only for the trial period.
# Matched on SKU part number or on an enabled service plan (Dynamics 365 viral trials carry these plans).
# Not trials for this purpose: FLOW_FREE (FLOW_P2_VIRAL) and the Developer Plan (POWERAPPS_DEV),
# neither of which licenses use in a managed environment.
$TrialSkuPartNumbers    = @('POWERAPPS_VIRAL')
$TrialServicePlanPattern = '^(POWERAPPS_P2_VIRAL|POWER_APPS_DYN365_VIRAL_TRIAL|POWER_AUTOMATE_DYN365_VIRAL_TRIAL)$'

# SKUs that let someone author Copilot Studio agents (Copilot Studio user license or trial, Microsoft 365 Copilot).
$CopilotStudioMakerSkuPattern = 'VIRTUAL_AGENT|COPILOT_STUDIO|Microsoft_365_Copilot|CCIBOTS'
#endregion

#region ---------- Helpers ----------
function Write-Step([string] $Message) {
    Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message) -ForegroundColor Cyan
}

# Graph is called over REST with a token from the Azure sign-in. Loading the Microsoft.Graph module
# alongside Az.Accounts in Windows PowerShell 5.1 causes assembly conflicts, so it isn't used.
# Get-AzAccessToken caches and refreshes the token, so asking for it on every call is cheap.
function Get-PlainAzToken([string] $ResourceUrl) {
    $token = (Get-AzAccessToken -ResourceUrl $ResourceUrl).Token
    if ($token -is [System.Security.SecureString]) {
        $token = [System.Net.NetworkCredential]::new('', $token).Password
    }
    return $token
}

function Invoke-Graph {
    param([string] $Method = 'GET', [string] $Uri, [hashtable] $Headers = @{}, [string] $Body)
    $h = @{ Authorization = "Bearer $(Get-PlainAzToken 'https://graph.microsoft.com')" }
    foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
    $p = @{ Method = $Method; Uri = $Uri; Headers = $h }
    if ($Body) { $p.Body = [System.Text.Encoding]::UTF8.GetBytes($Body); $p.ContentType = 'application/json' }
    return Invoke-RestMethod @p
}

function Get-GraphAll {
    param([string] $Uri, [hashtable] $Headers = @{})
    $out = New-Object System.Collections.Generic.List[object]
    while ($Uri) {
        $r = Invoke-Graph -Uri $Uri -Headers $Headers
        foreach ($v in @($r.value)) { if ($null -ne $v) { $out.Add($v) } }
        $Uri = $null
        if ($r.PSObject.Properties['@odata.nextLink']) { $Uri = $r.'@odata.nextLink' }
    }
    return $out.ToArray()
}

# Runs GET requests through Graph $batch (20 per call) with retry on throttling.
# Returns a hashtable: relative URL -> response (status + body).
function Invoke-GraphBatch {
    param([string[]] $RelativeUrls)
    $results = @{}
    if (-not $RelativeUrls -or $RelativeUrls.Count -eq 0) { return $results }
    for ($i = 0; $i -lt $RelativeUrls.Count; $i += 20) {
        $last  = [Math]::Min($i + 19, $RelativeUrls.Count - 1)
        $chunk = @($RelativeUrls[$i..$last])
        $pending = @()
        for ($j = 0; $j -lt $chunk.Count; $j++) {
            $pending += @{ id = [string]$j; method = 'GET'; url = $chunk[$j] }
        }
        $attempt = 0
        while ($pending.Count -gt 0 -and $attempt -lt 6) {
            $body = @{ requests = @($pending) } | ConvertTo-Json -Depth 5
            $resp = Invoke-Graph -Method POST -Uri 'https://graph.microsoft.com/v1.0/$batch' -Body $body
            $retry = @()
            foreach ($r in @($resp.responses)) {
                $req = @($pending | Where-Object { $_.id -eq [string]$r.id })[0]
                if ($r.status -eq 429 -or $r.status -ge 500) { $retry += $req }
                else { $results[$req.url] = $r }
            }
            $pending = @($retry)
            if ($pending.Count -gt 0) { Start-Sleep -Seconds ([Math]::Pow(2, $attempt)); $attempt++ }
        }
        foreach ($p in $pending) { $results[$p.url] = [pscustomobject]@{ status = 429; body = $null } }
        Write-Progress -Activity 'Entra ID lookups' -Status "$($last + 1) of $($RelativeUrls.Count)" `
            -PercentComplete ((($last + 1) / $RelativeUrls.Count) * 100)
    }
    Write-Progress -Activity 'Entra ID lookups' -Completed
    return $results
}

function Get-DataverseToken([string] $OrgUrl) { return Get-PlainAzToken $OrgUrl }

function Invoke-DvGet {
    param([string] $OrgUrl, [string] $Token, [string] $RelativeUrl)
    $headers = @{
        Authorization      = "Bearer $Token"
        Accept             = 'application/json'
        'OData-MaxVersion' = '4.0'
        'OData-Version'    = '4.0'
        Prefer             = 'odata.include-annotations="*",odata.maxpagesize=5000'
    }
    $url = "$OrgUrl/api/data/v9.2/$RelativeUrl"
    $out = New-Object System.Collections.Generic.List[object]
    while ($url) {
        $r = Invoke-RestMethod -Method Get -Uri $url -Headers $headers
        if ($r.PSObject.Properties['value']) {
            foreach ($v in @($r.value)) { if ($null -ne $v) { $out.Add($v) } }
        } else { $out.Add($r) }
        $url = $null
        if ($r.PSObject.Properties['@odata.nextLink']) { $url = $r.'@odata.nextLink' }
    }
    return $out.ToArray()
}

# Turns a Dataverse systemuser record into a principal, or $null for accounts that are not people
# (application users, disabled users, support / non-interactive / delegated admin access modes).
function ConvertFrom-DvUser($u) {
    if (-not $u) { return $null }
    if ($u.PSObject.Properties['applicationid'] -and $u.applicationid) { return $null }
    if ($u.PSObject.Properties['isdisabled'] -and $u.isdisabled) { return $null }
    if ($u.PSObject.Properties['accessmode'] -and (@(3, 4, 5) -contains [int]$u.accessmode)) { return $null }
    if (-not $u.azureactivedirectoryobjectid) { return $null }
    return [pscustomobject]@{ Type = 'User'; Id = [string]$u.azureactivedirectoryobjectid; Name = $u.fullname; Via = '' }
}

$script:DvCache = @{}
$UserSelect = 'systemuserid,azureactivedirectoryobjectid,fullname,isdisabled,accessmode,applicationid'

# Resolves a Dataverse principal (systemuser or team) into people / Entra groups.
function Resolve-DvPrincipal {
    param([string] $OrgUrl, [string] $Token, [string] $LogicalName, [string] $Id)
    $key = "$OrgUrl|$LogicalName|$Id"
    if ($script:DvCache.ContainsKey($key)) { return $script:DvCache[$key] }
    $result = @()
    try {
        if ($LogicalName -eq 'systemuser') {
            $u = @(Invoke-DvGet $OrgUrl $Token "systemusers($Id)?`$select=$UserSelect")[0]
            $p = ConvertFrom-DvUser $u
            if ($p) { $result = @($p) }
        }
        elseif ($LogicalName -eq 'team') {
            $t = @(Invoke-DvGet $OrgUrl $Token "teams($Id)?`$select=teamid,name,teamtype,azureactivedirectoryobjectid")[0]
            if (@(2, 3) -contains [int]$t.teamtype -and $t.azureactivedirectoryobjectid) {
                # Entra group team: resolve the group itself so membership comes from Entra ID
                $result = @([pscustomobject]@{ Type = 'Group'; Id = [string]$t.azureactivedirectoryobjectid; Name = $t.name; Via = "Team: $($t.name)" })
            }
            else {
                $members = @(Invoke-DvGet $OrgUrl $Token "teams($Id)/teammembership_association?`$select=$UserSelect")
                foreach ($m in $members) {
                    $p = ConvertFrom-DvUser $m
                    if ($p) { $p.Via = "Team: $($t.name)"; $result += $p }
                }
            }
        }
    }
    catch { Write-Warning "  Could not resolve $LogicalName $Id : $($_.Exception.Message)" }
    $script:DvCache[$key] = $result
    return $result
}

# Everyone holding a Dataverse security role (every business unit copy), directly or through a team.
$script:RoleHolderCache = @{}
# Built-in role template IDs are the same in every environment and language.
$SystemAdministratorTemplateId = '627090ff-40a3-4053-8790-584edc5be201'
function Get-DvRoleHolders {
    param([string] $OrgUrl, [string] $Token, [string] $RootRoleId, [string] $RoleName)
    $key = "$OrgUrl|$RootRoleId"
    if ($script:RoleHolderCache.ContainsKey($key)) { return $script:RoleHolderCache[$key] }
    $holders = @()
    $copies  = @(Invoke-DvGet $OrgUrl $Token "roles?`$select=roleid&`$filter=_parentrootroleid_value eq $RootRoleId")
    $copyIds = @($copies | ForEach-Object { $_.roleid }) + @($RootRoleId) | Select-Object -Unique
    foreach ($cid in $copyIds) {
        foreach ($u in @(Invoke-DvGet $OrgUrl $Token "roles($cid)/systemuserroles_association?`$select=$UserSelect")) {
            $p = ConvertFrom-DvUser $u
            if ($p) { $p.Via = "Role: $RoleName"; $holders += $p }
        }
        foreach ($t in @(Invoke-DvGet $OrgUrl $Token "roles($cid)/teamroles_association?`$select=teamid")) {
            foreach ($p in @(Resolve-DvPrincipal $OrgUrl $Token 'team' $t.teamid)) {
                $holders += [pscustomobject]@{ Type = $p.Type; Id = $p.Id; Name = $p.Name; Via = "Role: $RoleName / $($p.Via)" }
            }
        }
    }
    $script:RoleHolderCache[$key] = $holders
    return $holders
}

$script:Resources = New-Object System.Collections.Generic.List[object]
$script:Access    = New-Object System.Collections.Generic.List[object]

function Add-Resource {
    param($Environment, [string] $Type, [string] $Name, [string] $Id, [string] $Owner, [string] $State,
          $LastModified, [bool] $Counted, [string] $Notes = '')
    $script:Resources.Add([pscustomobject]@{
        EnvironmentId   = $Environment.EnvironmentName
        EnvironmentName = $Environment.DisplayName
        ResourceType    = $Type
        ResourceName    = $Name
        ResourceId      = $Id
        Owner           = $Owner
        State           = $State
        LastModified    = $LastModified
        CountedForLicensing = $Counted
        Notes           = $Notes
    })
}

function Add-Access {
    param($Environment, [string] $Type, [string] $Name, [string] $Id, [string] $Role,
          [string] $PrincipalType, [string] $PrincipalId, [string] $PrincipalName, [string] $Via = 'Direct',
          [bool] $Counted = $true)
    $script:Access.Add([pscustomobject]@{
        EnvironmentId   = $Environment.EnvironmentName
        EnvironmentName = $Environment.DisplayName
        ResourceType    = $Type
        ResourceName    = $Name
        ResourceId      = $Id
        Role            = $Role
        PrincipalType   = $PrincipalType   # User | Group | Everyone
        PrincipalId     = $PrincipalId
        PrincipalName   = $PrincipalName
        Via             = $Via
        CountedForLicensing = $Counted
    })
}
#endregion

#region ---------- Connect ----------
New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$needDataverse = -not ($SkipModelDrivenApps -and $SkipAgents -and $SkipPowerPages)

Write-Step 'Signing in to Power Platform...'
Import-Module Microsoft.PowerApps.Administration.PowerShell
if ($TenantId) { Add-PowerAppsAccount -TenantID $TenantId | Out-Null } else { Add-PowerAppsAccount | Out-Null }

Write-Step 'Signing in to Azure (tokens for Microsoft Graph and Dataverse)...'
Import-Module Az.Accounts
# Windows Web Account Manager (WAM) sign-in fails in some consoles (for example PowerShell ISE) with
# "A window handle must be configured". -Scope Process keeps this change to this window only.
try { Update-AzConfig -EnableLoginByWam $false -Scope Process | Out-Null }
catch { Write-Warning "  Could not switch off WAM for Azure: $($_.Exception.Message)" }
$az = @{}
if ($TenantId) { $az.Tenant = $TenantId }
if ($UseDeviceCode) { $az.UseDeviceAuthentication = $true }
Connect-AzAccount @az | Out-Null

# Check Graph access now, so a problem shows up before the long inventory rather than after it.
try { Invoke-Graph -Uri 'https://graph.microsoft.com/v1.0/organization?$select=id' | Out-Null }
catch { throw "Signed in, but Microsoft Graph refused the request: $($_.Exception.Message)" }
#endregion

#region ---------- Environments ----------
Write-Step 'Getting environments...'
$ppUser = ''; $ppTenant = ''
if (Get-Variable -Name currentSession -Scope Global -ErrorAction SilentlyContinue) {
    $ppUser = $global:currentSession.upn; $ppTenant = $global:currentSession.tenantId
}
$azContext = Get-AzContext
if ($ppUser) { Write-Host "  Power Platform account: $ppUser (tenant $ppTenant)" }
else         { Write-Host "  Power Platform tenant:  $ppTenant" }
Write-Host "  Azure account:          $($azContext.Account.Id) (tenant $($azContext.Tenant.Id))"
if ($ppTenant -and $azContext.Tenant.Id -and $ppTenant -ne $azContext.Tenant.Id) {
    throw 'The Power Platform and Azure sign-ins are in different tenants. Run again with -TenantId <tenant> and use the same admin account for both.'
}

if ($AllUnmanagedEnvironments) {
    $allEnvironments = @(Get-AdminPowerAppEnvironment | Where-Object { $_ -and $_.EnvironmentName })
    if ($allEnvironments.Count -eq 0) {
        throw "Power Platform returned no environments for $ppUser. Check that this account is a Power Platform Administrator in this tenant, or pass -TenantId."
    }
    $environments = @($allEnvironments | Where-Object {
        $gc = $_.Internal.properties.PSObject.Properties['governanceConfiguration']
        -not ($gc -and $gc.Value.protectionLevel -eq 'Standard')
    })
    Write-Host "  $($allEnvironments.Count) environment(s) in the tenant, $($allEnvironments.Count - $environments.Count) already managed."
}
else {
    $environments = @($EnvironmentIds | ForEach-Object { Get-AdminPowerAppEnvironment -EnvironmentName $_ } |
                      Where-Object { $_ -and $_.EnvironmentName })
}
if ($environments.Count -eq 0) { throw 'No environments to process (none found, or all of them are already managed).' }
Write-Host "  $($environments.Count) environment(s): $(($environments | ForEach-Object DisplayName) -join ', ')"
#endregion

#region ---------- Inventory ----------
foreach ($envObj in $environments) {
    $envId = $envObj.EnvironmentName
    Write-Step "Environment: $($envObj.DisplayName) ($envId)"

    # ----- Canvas apps -----
    $apps = @(Get-AdminPowerApp -EnvironmentName $envId)
    Write-Host "  Canvas apps: $($apps.Count)"
    foreach ($app in $apps) {
        $ownerName = ''
        if ($app.Owner) { $ownerName = "$($app.Owner.displayName) <$($app.Owner.email)>" }
        Add-Resource $envObj 'CanvasApp' $app.DisplayName $app.AppName $ownerName '' $app.LastModifiedTime $true
        try {
            foreach ($ra in @(Get-AdminPowerAppRoleAssignment -EnvironmentName $envId -AppName $app.AppName)) {
                # Apps owned by an application user (for example sample apps installed with Dataverse)
                # come back with an empty entry - nothing to count.
                if (-not $ra -or -not $ra.PrincipalType -or -not $ra.PrincipalObjectId) { continue }
                $ptype = switch ($ra.PrincipalType) { 'User' { 'User' } 'Group' { 'Group' } 'Tenant' { 'Everyone' } default { $ra.PrincipalType } }
                $pname = $ra.PrincipalDisplayName
                if ($ptype -eq 'User' -and $ra.PrincipalEmail) { $pname = "$pname <$($ra.PrincipalEmail)>" }
                Add-Access $envObj 'CanvasApp' $app.DisplayName $app.AppName $ra.RoleType $ptype $ra.PrincipalObjectId $pname
            }
        }
        catch { Write-Warning "  Sharing for app '$($app.DisplayName)': $($_.Exception.Message)" }
    }

    # ----- Cloud flows -----
    $flows = @(Get-AdminFlow -EnvironmentName $envId)
    Write-Host "  Cloud flows: $($flows.Count)"
    foreach ($flow in $flows) {
        $on = [bool]$flow.Enabled
        $counted = $on -or [bool]$IncludeStoppedFlows
        $state = 'Off'; if ($on) { $state = 'On' }
        $notes = ''; if (-not $counted) { $notes = 'Turned off - not counted' }
        Add-Resource $envObj 'CloudFlow' $flow.DisplayName $flow.FlowName '' $state $flow.LastModifiedTime $counted $notes
        try {
            foreach ($or in @(Get-AdminFlowOwnerRole -EnvironmentName $envId -FlowName $flow.FlowName)) {
                $pname = ''
                if ($or.PSObject.Properties['PrincipalDisplayName']) { $pname = $or.PrincipalDisplayName }
                if ($or.PSObject.Properties['PrincipalEmail'] -and $or.PrincipalEmail) { $pname = "$pname <$($or.PrincipalEmail)>" }
                Add-Access $envObj 'CloudFlow' $flow.DisplayName $flow.FlowName $or.RoleType $or.PrincipalType $or.PrincipalObjectId $pname 'Direct' $counted
            }
        }
        catch { Write-Warning "  Owners for flow '$($flow.DisplayName)': $($_.Exception.Message)" }
    }

    $orgUrl = $null
    $lem = $envObj.Internal.properties.PSObject.Properties['linkedEnvironmentMetadata']
    if ($lem -and $lem.Value.instanceUrl) { $orgUrl = ([string]$lem.Value.instanceUrl).TrimEnd('/') }

    # ----- Environment admins (no Dataverse: Environment Admin role) -----
    if (-not $SkipAdmins -and -not $orgUrl) {
        try {
            $admins = @(Get-AdminPowerAppEnvironmentRoleAssignment -EnvironmentName $envId |
                        Where-Object { $_ -and $_.RoleType -eq 'EnvironmentAdmin' -and $_.PrincipalObjectId })
            Write-Host "  Environment admins: $($admins.Count) assignment(s)"
            if ($admins.Count) { Add-Resource $envObj 'EnvironmentAdmin' 'Environment Admin role' $envId '' '' $null $true 'Admins can open every app in the environment' }
            foreach ($a in $admins) {
                $ptype = switch ($a.PrincipalType) { 'User' { 'User' } 'Group' { 'Group' } default { $a.PrincipalType } }
                Add-Access $envObj 'EnvironmentAdmin' 'Environment Admin role' $envId 'EnvironmentAdmin' $ptype $a.PrincipalObjectId $a.PrincipalDisplayName 'Admin role'
            }
        }
        catch { Write-Warning "  Environment admins: $($_.Exception.Message)" }
    }

    # ----- Dataverse-based resources -----
    if (-not $needDataverse -and $SkipAdmins) { continue }
    if (-not $orgUrl) { Write-Host '  No Dataverse database - skipping model-driven apps, agents and Power Pages.'; continue }

    try { $token = Get-DataverseToken $orgUrl }
    catch { Write-Warning "  Could not get a Dataverse token for $orgUrl : $($_.Exception.Message)"; continue }

    # ----- Environment admins (Dataverse: System Administrator role) -----
    if (-not $SkipAdmins) {
        try {
            $saRoles = @(Invoke-DvGet $orgUrl $token "roles?`$select=roleid,name,_parentrootroleid_value&`$filter=_roletemplateid_value eq $SystemAdministratorTemplateId and _parentroleid_value eq null")
            $adminCount = 0
            foreach ($r in $saRoles) {
                $rootId = $r.roleid
                if ($r._parentrootroleid_value) { $rootId = $r._parentrootroleid_value }
                $holders = @(Get-DvRoleHolders $orgUrl $token $rootId 'System Administrator')
                if ($holders.Count) { Add-Resource $envObj 'EnvironmentAdmin' 'System Administrator role' $rootId '' '' $null $true 'Admins can open every app in the environment' }
                foreach ($h in $holders) {
                    Add-Access $envObj 'EnvironmentAdmin' 'System Administrator role' $rootId 'System Administrator' $h.Type $h.Id $h.Name $h.Via
                    $adminCount++
                }
            }
            Write-Host "  System Administrators: $adminCount"
        }
        catch { Write-Warning "  System Administrators: $($_.Exception.Message)" }
    }

    # ----- Model-driven apps -----
    if (-not $SkipModelDrivenApps) {
        try {
            $mdas = @(Invoke-DvGet $orgUrl $token 'appmodules?$select=appmoduleid,name,uniquename,ismanaged,modifiedon')
            Write-Host "  Model-driven apps: $($mdas.Count)"
            foreach ($mda in $mdas) {
                if (($ModelDrivenAppExcludePattern -and $mda.uniquename -match $ModelDrivenAppExcludePattern) -or
                    ($ModelDrivenAppExcludeNames -contains $mda.name)) {
                    Add-Resource $envObj 'ModelDrivenApp' $mda.name $mda.appmoduleid '' '' $mda.modifiedon $false 'Microsoft admin app - admins counted through their admin role'
                    continue
                }
                Add-Resource $envObj 'ModelDrivenApp' $mda.name $mda.appmoduleid '' '' $mda.modifiedon $true 'Access via security roles'
                $appRoles = @(Invoke-DvGet $orgUrl $token "appmodules($($mda.appmoduleid))/appmoduleroles_association?`$select=roleid,name,_parentrootroleid_value,_roletemplateid_value")
                foreach ($role in $appRoles) {
                    # System Administrators can open every app and are counted as admins (see -SkipAdmins).
                    if (-not $SkipAdmins -and [string]$role._roletemplateid_value -eq $SystemAdministratorTemplateId) { continue }
                    $rootId = $role.roleid
                    if ($role._parentrootroleid_value) { $rootId = $role._parentrootroleid_value }
                    foreach ($h in @(Get-DvRoleHolders $orgUrl $token $rootId $role.name)) {
                        Add-Access $envObj 'ModelDrivenApp' $mda.name $mda.appmoduleid "Role: $($role.name)" $h.Type $h.Id $h.Name $h.Via
                    }
                }
            }
        }
        catch { Write-Warning "  Model-driven apps: $($_.Exception.Message)" }
    }

    # ----- Copilot Studio agents -----
    if (-not $SkipAgents) {
        try {
            $bots = @(Invoke-DvGet $orgUrl $token 'bots?$select=botid,name,schemaname,statecode,publishedon,modifiedon,_ownerid_value')
            Write-Host "  Agents: $($bots.Count)"
            $agentCounted = [bool]$IncludeAgentPeopleInCount
            foreach ($bot in $bots) {
                $ownerType = $bot.'_ownerid_value@Microsoft.Dynamics.CRM.lookuplogicalname'
                $ownerName = $bot.'_ownerid_value@OData.Community.Display.V1.FormattedValue'
                $state = 'Not published'; if ($bot.publishedon) { $state = "Published $($bot.publishedon)" }
                Add-Resource $envObj 'Agent' $bot.name $bot.botid $ownerName $state $bot.modifiedon $agentCounted 'End users covered by Copilot Studio capacity; makers need a Copilot Studio user license'

                foreach ($p in (Resolve-DvPrincipal $orgUrl $token $ownerType $bot._ownerid_value)) {
                    $via = 'Direct'; if ($p.Via) { $via = $p.Via }
                    Add-Access $envObj 'Agent' $bot.name $bot.botid 'Owner' $p.Type $p.Id $p.Name $via $agentCounted
                }
                try {
                    $shares = @(Invoke-DvGet $orgUrl $token "principalobjectaccessset?`$select=principalid,principaltypecode,accessrightsmask&`$filter=objectid eq $($bot.botid)")
                    foreach ($s in $shares) {
                        if ([int]$s.accessrightsmask -eq 0) { continue }
                        # principaltypecode comes back as a name or as a code (8 = user, 9 = team)
                        $ptc = [string]$s.principaltypecode
                        if ($ptc -eq '8') { $ptc = 'systemuser' } elseif ($ptc -eq '9') { $ptc = 'team' }
                        foreach ($p in (Resolve-DvPrincipal $orgUrl $token $ptc.ToLower() $s.principalid)) {
                            $via = 'Direct'; if ($p.Via) { $via = $p.Via }
                            Add-Access $envObj 'Agent' $bot.name $bot.botid 'Shared' $p.Type $p.Id $p.Name $via $agentCounted
                        }
                    }
                }
                catch { Write-Warning "  Sharing for agent '$($bot.name)': $($_.Exception.Message)" }
            }
        }
        catch { Write-Warning "  Agents: $($_.Exception.Message)" }
    }

    # ----- Power Pages (inventory only) -----
    if (-not $SkipPowerPages) {
        $siteCount = 0
        try {
            foreach ($s in (Invoke-DvGet $orgUrl $token 'powerpagesites?$select=powerpagesiteid,name,modifiedon')) {
                Add-Resource $envObj 'PowerPagesSite' $s.name $s.powerpagesiteid '' 'Enhanced data model' $s.modifiedon $false 'Licensed by site capacity (users per month), not per user'
                $siteCount++
            }
        } catch { }
        try {
            foreach ($s in (Invoke-DvGet $orgUrl $token 'adx_websites?$select=adx_websiteid,adx_name,modifiedon')) {
                Add-Resource $envObj 'PowerPagesSite' $s.adx_name $s.adx_websiteid '' 'Standard data model' $s.modifiedon $false 'Licensed by site capacity (users per month), not per user'
                $siteCount++
            }
        } catch { }
        Write-Host "  Power Pages sites: $siteCount"
    }
}
#endregion

#region ---------- Tenant licenses ----------
Write-Step 'Reading tenant license SKUs...'
$skus = @(Get-GraphAll 'https://graph.microsoft.com/v1.0/subscribedSkus')
$skuById = @{}
$skuRows = foreach ($sku in $skus) {
    $skuById[[string]$sku.skuId] = $sku
    $planNames = @($sku.servicePlans | ForEach-Object { $_.servicePlanName })
    $grantsPremium = @($planNames | Where-Object { $PremiumServicePlans.ContainsKey($_) }).Count -gt 0
    $isTrial = ($TrialSkuPartNumbers -contains $sku.skuPartNumber) -or
               (@($planNames | Where-Object { $_ -match $TrialServicePlanPattern }).Count -gt 0)
    [pscustomobject]@{
        SkuPartNumber  = $sku.skuPartNumber
        SkuId          = $sku.skuId
        Purchased      = $sku.prepaidUnits.enabled
        Assigned       = $sku.consumedUnits
        Spare          = [int]$sku.prepaidUnits.enabled - [int]$sku.consumedUnits
        GrantsPremium  = ($grantsPremium -and -not $isTrial)
        IsTrial        = $isTrial
        ServicePlans   = ($planNames -join '; ')
    }
}
$skuRows | Sort-Object SkuPartNumber | Export-Csv (Join-Path $OutputFolder 'TenantSkus.csv') -NoTypeInformation -Encoding UTF8
#endregion

#region ---------- Expand groups ----------
$groupIds = @($script:Access | Where-Object { $_.PrincipalType -eq 'Group' -and $_.PrincipalId } |
              ForEach-Object { $_.PrincipalId } | Select-Object -Unique)
Write-Step "Expanding $($groupIds.Count) group(s) (transitive membership)..."
$groupInfo    = Invoke-GraphBatch @($groupIds | ForEach-Object { "/groups/$($_)?`$select=id,displayName,securityEnabled,groupTypes" })
$groupMembers = @{}
$groupRows = foreach ($gid in $groupIds) {
    $info = $groupInfo["/groups/$($gid)?`$select=id,displayName,securityEnabled,groupTypes"]
    $exists = ($info -and $info.status -eq 200)
    $members = @()
    if ($exists) {
        try {
            $members = @(Get-GraphAll "https://graph.microsoft.com/v1.0/groups/$gid/transitiveMembers/microsoft.graph.user?`$select=id&`$top=999" |
                         ForEach-Object { [string]$_.id })
        }
        catch { Write-Warning "  Members of group $gid : $($_.Exception.Message)" }
    }
    $groupMembers[$gid] = $members
    $name = ''; $kind = ''
    if ($exists) {
        $name = $info.body.displayName
        $kind = 'Security'
        if (@($info.body.groupTypes) -contains 'Unified') { $kind = 'Microsoft 365' }
    }
    [pscustomobject]@{
        GroupId         = $gid
        GroupName       = $name
        GroupType       = $kind
        ExistsInEntra   = $exists
        TransitiveUsers = $members.Count
    }
}
@($groupRows) | Export-Csv (Join-Path $OutputFolder 'Groups.csv') -NoTypeInformation -Encoding UTF8
$groupNameById = @{}; foreach ($g in @($groupRows)) { $groupNameById[$g.GroupId] = $g.GroupName }

$everyoneMembers = @()
$prefetchedUsers = @{}
$everyoneShares  = @($script:Access | Where-Object { $_.PrincipalType -eq 'Everyone' })
$userSelect = 'id,displayName,userPrincipalName,mail,accountEnabled,userType,assignedLicenses'
if (-not $SkipEveryone -and $everyoneShares.Count -gt 0) {
    Write-Step 'Expanding "Everyone" (all enabled member users in the tenant)...'
    # Read licences in the same listing, so these users don't need a lookup each later.
    $all = @(Get-GraphAll -Uri "https://graph.microsoft.com/v1.0/users?`$select=$userSelect&`$filter=accountEnabled eq true and userType eq 'Member'&`$count=true&`$top=999" `
                          -Headers @{ ConsistencyLevel = 'eventual' })
    foreach ($u in $all) { $prefetchedUsers[[string]$u.id] = $u }
    $everyoneMembers = @($all | ForEach-Object { [string]$_.id })
    Write-Host "  $($everyoneMembers.Count) enabled member users"
}
#endregion

#region ---------- One row per person per resource ----------
Write-Step 'De-duplicating people...'
$userIndex = @{}
$userAccess = New-Object System.Collections.Generic.List[object]

function Register-UserAccess($row, [string] $userId, [string] $via) {
    if (-not $userId) { return }
    $userAccess.Add([pscustomobject]@{
        UserId          = $userId
        EnvironmentName = $row.EnvironmentName
        ResourceType    = $row.ResourceType
        ResourceName    = $row.ResourceName
        Role            = $row.Role
        Via             = $via
        CountedForLicensing = $row.CountedForLicensing
    })
    if (-not $userIndex.ContainsKey($userId)) {
        $userIndex[$userId] = @{
            CountedTypes = New-Object System.Collections.Generic.HashSet[string]
            AllTypes     = New-Object System.Collections.Generic.HashSet[string]
            Envs         = New-Object System.Collections.Generic.HashSet[string]
            Resources    = New-Object System.Collections.Generic.HashSet[string]
            Routes       = New-Object System.Collections.Generic.HashSet[string]
        }
    }
    $e = $userIndex[$userId]
    [void]$e.AllTypes.Add($row.ResourceType)
    if ($row.CountedForLicensing) { [void]$e.CountedTypes.Add($row.ResourceType) }
    [void]$e.Envs.Add($row.EnvironmentName)
    [void]$e.Resources.Add("$($row.EnvironmentName)|$($row.ResourceType)|$($row.ResourceId)")
    [void]$e.Routes.Add($via)
}

foreach ($row in $script:Access) {
    switch ($row.PrincipalType) {
        'User'  { Register-UserAccess $row ([string]$row.PrincipalId) $row.Via }
        'Group' {
            $gName = $groupNameById[$row.PrincipalId]; if (-not $gName) { $gName = $row.PrincipalName }
            $via = "Group: $gName"; if ($row.Via -and $row.Via -ne 'Direct') { $via = "$($row.Via) / Group: $gName" }
            foreach ($m in @($groupMembers[$row.PrincipalId])) { Register-UserAccess $row $m $via }
        }
        'Everyone' { foreach ($m in $everyoneMembers) { Register-UserAccess $row $m 'Everyone' } }
    }
}
#endregion

#region ---------- Entra ID status and licenses for each unique person ----------
$ids = @($userIndex.Keys)
Write-Step "Checking $($ids.Count) unique people in Entra ID..."
$select = $userSelect
$userLookups = Invoke-GraphBatch @($ids | Where-Object { -not $prefetchedUsers.ContainsKey($_) } |
                                   ForEach-Object { "/users/$($_)?`$select=$select" })
foreach ($k in $prefetchedUsers.Keys) {
    $userLookups["/users/$($k)?`$select=$select"] = [pscustomobject]@{ status = 200; body = $prefetchedUsers[$k] }
}

$users = foreach ($id in $ids) {
    $r = $userLookups["/users/$($id)?`$select=$select"]
    $e = $userIndex[$id]
    $entra = 'Not found (deleted?)'; $upn = ''; $name = ''; $utype = ''
    $skuNames = @(); $premiumPlans = @(); $inContextPlans = @()
    $enabledPlans = New-Object System.Collections.Generic.HashSet[string]
    if ($r -and $r.status -eq 200) {
        $u = $r.body
        $upn = $u.userPrincipalName; $name = $u.displayName; $utype = $u.userType
        if ($u.accountEnabled) { $entra = 'Active' } else { $entra = 'Disabled' }
        foreach ($al in @($u.assignedLicenses)) {
            if (-not $al) { continue }
            $sku = $skuById[[string]$al.skuId]
            if (-not $sku) { continue }
            $skuNames += $sku.skuPartNumber
            $disabled = @($al.disabledPlans | ForEach-Object { [string]$_ })
            foreach ($sp in @($sku.servicePlans)) {
                if ($disabled -notcontains [string]$sp.servicePlanId) { [void]$enabledPlans.Add($sp.servicePlanName) }
            }
        }
        $premiumPlans   = @($enabledPlans | Where-Object { $PremiumServicePlans.ContainsKey($_) })
        $inContextPlans = @($enabledPlans | Where-Object { $InContextOnlyServicePlans.ContainsKey($_) })
    }
    elseif ($r -and $r.status -eq 429) { $entra = 'Lookup throttled - rerun' }

    $isTrial = (@($skuNames | Where-Object { $TrialSkuPartNumbers -contains $_ }).Count -gt 0) -or
               (@($enabledPlans | Where-Object { $_ -match $TrialServicePlanPattern }).Count -gt 0)
    $license = 'None'
    if ($premiumPlans.Count -gt 0) { $license = 'Premium' }
    elseif ($isTrial) { $license = 'Trial' }
    elseif ($inContextPlans.Count -gt 0) { $license = 'D365 in-context only (review)' }

    $needsPremium = $e.CountedTypes.Count -gt 0
    $agentOnly    = (-not $needsPremium) -and $e.AllTypes.Contains('Agent')
    $countedOther = @($e.CountedTypes | Where-Object { $_ -ne 'EnvironmentAdmin' }).Count
    $onlyAsAdmin  = $needsPremium -and $countedOther -eq 0
    $routes       = @($e.Routes)
    $onlyEveryone = $needsPremium -and $routes.Count -eq 1 -and $routes[0] -eq 'Everyone' -and -not $e.CountedTypes.Contains('EnvironmentAdmin')
    $hasMakerSku  = @($skuNames | Where-Object { $_ -match $CopilotStudioMakerSkuPattern }).Count -gt 0

    [pscustomobject]@{
        UserId              = $id
        DisplayName         = $name
        UserPrincipalName   = $upn
        UserType            = $utype
        EntraStatus         = $entra
        InScopeForPremium   = $needsPremium
        LicenseStatus       = $license
        NeedsLicense        = ($needsPremium -and $entra -eq 'Active' -and $license -ne 'Premium')
        AgentOnly           = $agentOnly
        OnlyAsAdmin         = $onlyAsAdmin
        OnlyViaEveryone     = $onlyEveryone
        HasCopilotStudioMakerLicense = $hasMakerSku
        ResourceTypes       = (@($e.AllTypes) -join ', ')
        ResourceCount       = $e.Resources.Count
        Environments        = (@($e.Envs) -join '; ')
        AccessRoutes        = (@($e.Routes) -join '; ')
        PremiumPlans        = ($premiumPlans -join '; ')
        AllSkus             = (($skuNames | Select-Object -Unique) -join '; ')
    }
}
$users = @($users)

# Add names to the expanded rows and write everything out
$userById = @{}; foreach ($u in $users) { $userById[$u.UserId] = $u }
$userAccess | ForEach-Object {
    $u = $userById[$_.UserId]
    [pscustomobject]@{
        UserPrincipalName = $u.UserPrincipalName; DisplayName = $u.DisplayName; EntraStatus = $u.EntraStatus
        LicenseStatus = $u.LicenseStatus; EnvironmentName = $_.EnvironmentName; ResourceType = $_.ResourceType
        ResourceName = $_.ResourceName; Role = $_.Role; Via = $_.Via; CountedForLicensing = $_.CountedForLicensing; UserId = $_.UserId
    }
} | Export-Csv (Join-Path $OutputFolder 'UserAccess.csv') -NoTypeInformation -Encoding UTF8

$script:Resources | Export-Csv (Join-Path $OutputFolder 'Resources.csv') -NoTypeInformation -Encoding UTF8
# Flow owner entries come back without names - fill them in from the Entra lookups
foreach ($a in $script:Access) {
    if ($a.PrincipalType -eq 'User' -and -not $a.PrincipalName -and $userById.ContainsKey([string]$a.PrincipalId)) {
        $u = $userById[[string]$a.PrincipalId]
        $a.PrincipalName = "$($u.DisplayName) <$($u.UserPrincipalName)>"
    }
}
$script:Access    | Export-Csv (Join-Path $OutputFolder 'Access.csv')    -NoTypeInformation -Encoding UTF8
$users | Sort-Object NeedsLicense, EntraStatus, UserPrincipalName -Descending |
    Export-Csv (Join-Path $OutputFolder 'Users.csv') -NoTypeInformation -Encoding UTF8
#endregion

#region ---------- Summary ----------
$inScope      = @($users | Where-Object { $_.InScopeForPremium })
$active       = @($inScope | Where-Object { $_.EntraStatus -eq 'Active' })
$premium      = @($active | Where-Object { $_.LicenseStatus -eq 'Premium' })
$trial        = @($active | Where-Object { $_.LicenseStatus -eq 'Trial' })
$inContext    = @($active | Where-Object { $_.LicenseStatus -like 'D365 in-context*' })
$none         = @($active | Where-Object { $_.LicenseStatus -eq 'None' })
$guests       = @($active | Where-Object { $_.UserType -eq 'Guest' })
$needList     = @($active | Where-Object { $_.NeedsLicense })
$needAdmin    = @($needList | Where-Object { $_.OnlyAsAdmin })
$needEveryone = @($needList | Where-Object { $_.OnlyViaEveryone })
$disabled     = @($inScope | Where-Object { $_.EntraStatus -eq 'Disabled' })
$notFound     = @($inScope | Where-Object { $_.EntraStatus -like 'Not found*' })
$throttled    = @($users | Where-Object { $_.EntraStatus -like 'Lookup throttled*' })
$agentOnly    = @($users | Where-Object { $_.AgentOnly -and $_.EntraStatus -eq 'Active' })
$agentNoMaker = @($agentOnly | Where-Object { -not $_.HasCopilotStudioMakerLicense })
$deletedGroups = @($groupRows | Where-Object { -not $_.ExistsInEntra })
$spare        = ($skuRows | Where-Object { $_.GrantsPremium } | Measure-Object -Property Spare -Sum).Sum
if (-not $spare) { $spare = 0 }
$toBuy        = [Math]::Max(0, $none.Count + $inContext.Count - $spare)

$typeCounts = $script:Resources | Group-Object ResourceType | ForEach-Object { "    {0,-16} {1}" -f $_.Name, $_.Count }
$everyoneList = $everyoneShares | Select-Object -Unique EnvironmentName, ResourceName |
                ForEach-Object { "    $($_.EnvironmentName) / $($_.ResourceName)" }

$summary = @"
Managed Environments license estimate - $(Get-Date -Format 'yyyy-MM-dd HH:mm')
Environments: $(($environments | ForEach-Object DisplayName) -join ', ')

Resources found
$($typeCounts -join "`r`n")

People who can run apps / flows (unique, after group expansion)
    In scope ............................... $($inScope.Count)
      Active in Entra ID ................... $($active.Count)   (of which guests: $($guests.Count))
      Disabled in Entra ID ................. $($disabled.Count)  -> remove access, no license needed
      Not found in Entra ID (deleted) ...... $($notFound.Count)  -> clean up sharing, no license needed

Active people by license
    Premium already ........................ $($premium.Count)
    Trial only (expires) ................... $($trial.Count)
    Dynamics 365 Professional only ......... $($inContext.Count)  -> covered only inside the D365 app; review
    No qualifying license .................. $($none.Count)

    NEED A LICENSE (no license + D365 Pro only) $($none.Count + $inContext.Count)
    Spare premium licenses already owned ... $spare
    Estimated licenses to buy .............. $toBuy
    (Trial users not included above: $($trial.Count). Add them if their trials will lapse.)

    Of the people who need a license:
      in scope only as environment admins .. $($needAdmin.Count)$(if ($SkipAdmins) { '  (admins skipped - -SkipAdmins)' })
      in scope only through "Everyone" ..... $($needEveryone.Count)$(if ($SkipEveryone) { '  (Everyone not expanded - -SkipEveryone)' })

Agents (not in the count above unless -IncludeAgentPeopleInCount)
    Active people with agent access only ... $($agentOnly.Count)
      without a Copilot Studio maker / M365 Copilot license: $($agentNoMaker.Count)
    End users of agents are covered by Copilot Studio capacity allocated to the environment.

Power Pages
    Licensed by site capacity (authenticated / anonymous users per month), not per user.

Things to look at
    Resources shared with Everyone ......... $(@($everyoneList).Count)$(if (@($everyoneList).Count -gt 0) { if ($SkipEveryone) { '  (NOT expanded)' } else { "  (expanded: $($everyoneMembers.Count) users in scope)" } })
$($everyoneList -join "`r`n")
    Groups that no longer exist ............ $($deletedGroups.Count)
    Entra lookups throttled ................ $($throttled.Count)$(if ($throttled.Count) { '  -> rerun the script' })

Caveats
    - Sharing is not usage: this is the maximum number of people who CAN run something.
      Compare with PPAC > Licensing > Power Apps > Download report > Active users.
    - Per-app / per-flow capacity allocated to an environment covers users without a per-user license.
    - Flows run only in the context of an app or agent are covered by that app's / agent's license.
    - Run-only users of flows are not returned by the admin cmdlets and are not counted.
    - Check the service plan lists at the top of the script against TenantSkus.csv.
"@

$summary | Set-Content (Join-Path $OutputFolder 'Summary.txt') -Encoding UTF8
Write-Host ''
Write-Host $summary
Write-Step "Done. Files are in $OutputFolder"
#endregion
