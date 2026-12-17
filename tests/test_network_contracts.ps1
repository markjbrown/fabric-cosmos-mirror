#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot\..\powershell\Network.ps1"
$Arm = 'https://management.azure.com'
$Version = '2024-11-15'
$guid = '11111111-1111-1111-1111-111111111111'
$scope = "/subscriptions/$guid/resourceGroups/test-rg/providers/Microsoft.DocumentDB/databaseAccounts/test-account"
$root = Join-Path ([IO.Path]::GetTempPath()) ("mirror-network-" + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $root
$configuration = @{
    subscriptionId = $guid; tenantId = $guid; workspaceId = $guid
    nspResourceGroup = 'network-rg'; nspName = 'test-nsp'; nspProfileName = 'test-profile'
    networkStateFile = Join-Path $root 'network.local.json'
}
$workspace = @{ capacityRegion = 'West Central US' }
$script:account = @{ location = 'West Central US'; properties = @{
    disableLocalAuth = $true; publicNetworkAccess = 'Enabled'; provisioningState = 'Succeeded'
    isVirtualNetworkFilterEnabled = $false; ipRules = @(); virtualNetworkRules = @()
    capabilities = @(); networkAclBypass = 'None'; networkAclBypassResourceIds = @()
    privateEndpointConnections = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } })
} }
$script:resources = @{}
$script:configurations = @()
$script:writes = [Collections.Generic.List[object]]::new()
function Assert($Condition, [string] $Message) { if (-not $Condition) { throw $Message } }
function Start-Sleep { param($Seconds) }
function Get-Items([string] $Url) {
    if ($Url.Contains('networkSecurityPerimeterConfigurations')) { return $script:configurations }
    if ($Url.Contains('/accessRules')) {
        $prefix = $Url.Split('?')[0] + '/'
        return @($script:resources.GetEnumerator() | Where-Object { $_.Key.StartsWith($prefix) } | ForEach-Object Value)
    }
    if ($Url.Contains('/nspServiceTags')) { return @{ serviceTags = @('DataFactory.WestCentralUS', 'PowerQueryOnline', 'PowerBI.WestCentralUS') } }
    throw "Unexpected collection: $Url"
}
function Invoke-Api([string] $Method, [string] $Url, $Body = $null) {
    $path = $Url.Split('?')[0]
    if ($Method -ne 'GET') { $script:writes.Add(@{ method = $Method; url = $Url; body = $Body }) }
    if ($path -eq "$Arm$scope") {
        if ($Method -eq 'PATCH') {
            foreach ($key in $Body.properties.Keys) { $script:account.properties[$key] = $Body.properties[$key] }
        }
        return $script:account
    }
    if ($path.EndsWith('/serviceTags')) {
        $values = @()
        $index = 0
        foreach ($service in @('DataFactory', 'PowerBI', 'PowerPlatformInfra', 'PowerQueryOnline')) {
            $values += @{ name = $service; properties = @{ systemService = $service; region = 'westcentralus'; addressPrefixes = @("20.0.$index.0/24", '2001:db8::/64') } }
            $index++
        }
        return @{ values = $values }
    }
    if ($path.EndsWith('/resourceGroups/network-rg')) { return @{} }
    if ($Method -eq 'GET') {
        if ($script:resources.ContainsKey($path)) { return $script:resources[$path] }
        $error = [InvalidOperationException]::new('Not found')
        $error.Data['StatusCode'] = 404
        throw $error
    }
    if ($Method -eq 'PUT') {
        $script:resources[$path] = $Body
        if ($path.Contains('/resourceAssociations/')) {
            $nsp = $path.Split('/resourceAssociations/')[0].Substring($Arm.Length)
            $script:configurations = @(@{ properties = @{
                provisioningState = 'Succeeded'; networkSecurityPerimeter = @{ id = $nsp }
                profile = @{ name = $Body.properties.profile.id.Split('/')[-1]; accessRules = @(Get-Items "$Arm$($Body.properties.profile.id)/accessRules") }
                resourceAssociation = @{ name = $path.Split('/')[-1]; accessMode = $Body.properties.accessMode }
            } })
        }
        return $Body
    }
    if ($Method -eq 'DELETE') {
        $script:resources.Remove($path)
        $script:configurations = @()
        return @{}
    }
    throw "Unexpected request: $Method $Url"
}
try {
    $plan = New-NetworkPlan 'Enforced' $configuration $script:account $workspace $scope
    Assert ($script:writes.Count -eq 0) 'Preflight performed a write'
    Assert (-not (Test-Path $configuration.networkStateFile)) 'Preflight created a journal'
    Start-NetworkPlan $plan
    Complete-NetworkPlan $plan $false
    $deletes = @($script:writes | Where-Object method -eq 'DELETE')
    Assert ($deletes.Count -eq 1 -and $deletes[0].url.Contains('/resourceAssociations/')) 'Failure did not remove only its association'
    Assert ($script:resources.Count -eq 2) 'NSP/profile should be retained'

    $configuration.networkStateFile = Join-Path $root 'success.local.json'
    $plan = New-NetworkPlan 'Learning' $configuration $script:account $workspace $scope
    Start-NetworkPlan $plan
    Complete-NetworkPlan $plan $true
    Assert ($script:configurations.Count -eq 1) 'Successful association was removed'
    $configuration.networkStateFile = Join-Path $root 'reuse.local.json'
    $plan = New-NetworkPlan 'Learning' $configuration $script:account $workspace $scope
    Start-NetworkPlan $plan
    $before = $script:writes.Count
    Complete-NetworkPlan $plan $false
    Assert ($script:writes.Count -eq $before) 'Failure modified a reused association'

    $script:configurations = @()
    $script:account.properties.publicNetworkAccess = 'Disabled'
    $script:account.properties.ipRules = @(@{ ipAddressOrRange = '203.0.113.1' })
    $configuration.networkStateFile = Join-Path $root 'firewall.local.json'
    $plan = New-NetworkPlan 'Firewall' $configuration $script:account $workspace $scope
    Start-NetworkPlan $plan
    Assert ($script:account.properties.publicNetworkAccess -eq 'Enabled') 'Temporary firewall not applied'
    Assert ($script:account.properties.ipRules.Count -eq 4) 'Service tag filtering is incorrect'
    Complete-NetworkPlan $plan $false
    Assert ($script:account.properties.publicNetworkAccess -eq 'Disabled') 'Firewall not restored on failure'
    Assert ($script:account.properties.ipRules[0].ipAddressOrRange -eq '203.0.113.1') 'Original firewall rule lost'
    Assert ($script:account.properties.networkAclBypass -eq 'AzureServices') 'Trusted workspace access should persist'
    $configuration.networkStateFile = Join-Path $root 'private-transition.local.json'
    $original = $script:account | ConvertTo-Json -Depth 20 -Compress
    $before = $script:writes.Count
    $plan = New-NetworkPlan 'PrivateLearning' $configuration $script:account $workspace $scope
    Assert ($script:writes.Count -eq $before) 'Private Transition preflight performed a write'
    Assert (-not (Test-Path $configuration.networkStateFile)) 'Private Transition preflight created a journal'
    Start-NetworkPlan $plan
    Assert ($script:configurations[0].properties.resourceAssociation.accessMode -eq 'Learning') 'Wrong private NSP mode'
    Complete-NetworkPlan $plan $false
    Assert (($script:account | ConvertTo-Json -Depth 20 -Compress) -eq $original) 'Private Transition changed account settings'
    Assert ($script:configurations.Count -eq 0) 'Private Transition did not remove its failed association'
    $script:account.properties.publicNetworkAccess = 'SecuredByPerimeter'
    $configuration.networkStateFile = Join-Path $root 'secured.local.json'
    $before = $script:writes.Count
    $plan = New-NetworkPlan 'Secured' $configuration $script:account $workspace $scope
    Start-NetworkPlan $plan
    Complete-NetworkPlan $plan $true
    Assert ($script:writes.Count -eq $before) 'Secured no-association modified network resources'
    Assert ($script:account.properties.publicNetworkAccess -eq 'SecuredByPerimeter') 'Secured mode was changed'
    foreach ($mode in @('PrivateEnforcedTags', 'SecuredLearningTags', 'SecuredEnforcedTags')) {
        $script:account.properties.publicNetworkAccess = if ($mode -eq 'PrivateEnforcedTags') { 'Disabled' } else { 'SecuredByPerimeter' }
        $configuration.nspProfileName = $mode
        $configuration.networkStateFile = Join-Path $root "$mode.local.json"
        $before = $script:writes.Count
        $plan = New-NetworkPlan $mode $configuration $script:account $workspace $scope
        Assert ($script:writes.Count -eq $before) 'Fabric NSP preflight performed writes'
        Start-NetworkPlan $plan
        Assert (Test-NspConfiguration $plan $script:configurations[0]) 'Fabric NSP policy did not synchronize'
        Assert ($script:configurations[0].properties.profile.accessRules.Count -eq 3) 'Expected exactly three scoped service tags'
        Complete-NetworkPlan $plan $false
        Assert ($script:configurations.Count -eq 0) 'Failed Fabric NSP association was not removed'
        Assert (@(Get-Items "$Arm$($plan.profileId)/accessRules").Count -eq 3) 'Fabric NSP rules were incorrectly deleted'
    }
    Write-Output 'PowerShell network lifecycle contracts passed.'
}
finally {
    foreach ($name in @('network.local.json', 'success.local.json', 'reuse.local.json', 'firewall.local.json', 'private-transition.local.json', 'secured.local.json',
        'PrivateEnforcedTags.local.json', 'SecuredLearningTags.local.json', 'SecuredEnforcedTags.local.json')) {
        $path = Join-Path $root $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
    Remove-Item -LiteralPath $root
}
