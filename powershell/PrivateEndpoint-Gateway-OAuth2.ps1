#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Config,
    [Parameter(Mandatory)][ValidateSet('gateway', 'mirror')][string] $Step,
    [switch] $CheckOnly
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot\Shared.ps1"

try {
    # Keep gateway preparation and mirror creation as explicit, separately resumable steps.
    $configuration = Read-SampleConfiguration $Config @('subscriptionId', 'tenantId', 'resourceGroup', 'accountName', 'database', 'workspaceId', 'mirrorName', 'vnetResourceGroup', 'vnetName', 'subnetName', 'gatewayName') @('subscriptionId', 'tenantId', 'workspaceId', 'connectionId', 'folderId')
    $scope = "/subscriptions/$($configuration.subscriptionId)/resourceGroups/$([uri]::EscapeDataString($configuration.resourceGroup))/providers/Microsoft.DocumentDB/databaseAccounts/$($configuration.accountName)"
    $accountUrl = "$Arm${scope}?api-version=$Version"
    $providerUrl = "$Arm/subscriptions/$($configuration.subscriptionId)/providers/Microsoft.PowerPlatform"
    $workspaceUrl = "$Base/workspaces/$($configuration.workspaceId)"
    # Both steps validate the existing source/network before any provider or account changes.
    $account = Invoke-Api GET $accountUrl
    $accountProperties = $account.properties
    $workspace = Invoke-Api GET $workspaceUrl
    $vnet = Invoke-Api GET "$Arm/subscriptions/$($configuration.subscriptionId)/resourceGroups/$([uri]::EscapeDataString($configuration.vnetResourceGroup))/providers/Microsoft.Network/virtualNetworks/$([uri]::EscapeDataString($configuration.vnetName))?api-version=2024-05-01"
    if ($account.kind -ne 'GlobalDocumentDB' -or $accountProperties['enableMultipleWriteLocations'] -or
        @($accountProperties.capabilities | Where-Object { $_.name -in @('EnableCassandra', 'EnableGremlin', 'EnableTable', 'EnableMongo') }).Count) {
        throw 'A single-write-region Cosmos DB for NoSQL account is required'
    }
    if ($accountProperties['publicNetworkAccess'] -ne 'Disabled') {
        throw 'This private-network sample requires publicNetworkAccess Disabled; it never changes that setting'
    }
    # This isolated workflow requires backup and Cosmos data permissions prepared beforehand.
    $backup = $accountProperties['backupPolicy']
    $migration = if ($backup -and $backup['migrationState']) {
        $backup.migrationState['status']
    }
    else {
        ''
    }
    if (-not $backup -or $backup['type'] -ne 'Continuous' -or $migration -in @('InProgress', 'Failed') -or $accountProperties.provisioningState -ne 'Succeeded') {
        throw 'Enable continuous backup and wait for the account to be ready before using this sample'
    }
    # The Cosmos account hub, not an arbitrary read replica, must match capacity/VNet location.
    $regions = @($account.location, $workspace['capacityRegion'], $vnet.location)
    if (-not $workspace['capacityId'] -or @($regions | Where-Object { -not $_ }).Count -or
        @($regions | ForEach-Object { $_.Replace(' ', '').ToLowerInvariant() } | Select-Object -Unique).Count -ne 1) {
        throw 'Cosmos hub, Fabric capacity, and gateway VNet must be in the same region'
    }
    $subnets = @($vnet.properties.subnets | Where-Object { $_.name -eq $configuration.subnetName })
    if ($subnets.Count -ne 1 -or -not @($subnets[0].properties.delegations | Where-Object {
                $_.properties.serviceName -eq 'Microsoft.PowerPlatform/vnetaccesslinks' }).Count) {
        throw 'An existing subnet delegated to Microsoft.PowerPlatform/vnetaccesslinks is required'
    }
    $databaseName = [uri]::EscapeDataString($configuration.database)
    $null = Invoke-Api GET "$Arm$scope/sqlDatabases/${databaseName}?api-version=$Version"
    $containers = @(Get-Items "$Arm$scope/sqlDatabases/$databaseName/containers?api-version=$Version")
    foreach ($name in $configuration.containers) {
        if ($name -cnotin @($containers | ForEach-Object { $_.name })) {
            throw "Container not found: $name"
        }
    }
    # Bind a one-member gateway to the supplied delegated subnet and the workspace's capacity.
    $network = @{
        subscriptionId = $configuration.subscriptionId
        resourceGroupName = $configuration.vnetResourceGroup
        virtualNetworkName = $configuration.vnetName
        subnetName = $configuration.subnetName
    }
    $expected = @{
        type = 'VirtualNetwork'
        displayName = $configuration.gatewayName
        capacityId = $workspace.capacityId
        inactivityMinutesBeforeSleep = 30
        numberOfMemberGateways = 1
        virtualNetworkAzureResource = $network
    }
    # Refuse same-name gateways on another capacity/subnet rather than reconfiguring them.
    $gateways = @(Get-Items "$Base/gateways" | Where-Object { $_.displayName -eq $configuration.gatewayName })
    if ($gateways.Count -gt 1) {
        throw 'Ambiguous gatewayName'
    }
    $gateway = if ($gateways.Count) {
        $gateways[0]
    }
    else {
        $null
    }
    if ($gateway) {
        if ($gateway.type -ne 'VirtualNetwork' -or $gateway.capacityId -ne $workspace.capacityId) {
            throw 'Existing gateway has a different type or capacity'
        }
        foreach ($key in $network.Keys) {
            if ($gateway.virtualNetworkAzureResource[$key] -ne $network[$key]) {
                throw 'Existing gateway is bound to a different VNet/subnet'
            }
        }
    }
    # Fabric's trusted-workspace ID deliberately contains an all-zero subscription segment.
    $trusted = "/tenants/$($configuration.tenantId)/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$($configuration.workspaceId)"
    $capabilities = @($accountProperties.capabilities)
    $resources = @($accountProperties['networkAclBypassResourceIds'] | Where-Object { $null -ne $_ })
    $hasCapability = @($capabilities | Where-Object { $_.name -eq 'EnableFabricNetworkAclBypass' }).Count -gt 0
    $configured = $hasCapability -and $accountProperties['networkAclBypass'] -eq 'AzureServices' -and $trusted -in $resources
    $provider = Invoke-Api GET "$providerUrl`?api-version=2021-04-01"
    if ($Step -eq 'gateway') {
        Write-Host "Gateway present: $($null -ne $gateway); trusted access configured: $configured"
        if ($CheckOnly) {
            Write-Host 'CHECK ONLY: no changes made. OAuth2 connection creation remains manual.'
            exit 0
        }
        # Register the provider that links the gateway service into the delegated subnet.
        if ($provider.registrationState -ne 'Registered') {
            $null = Invoke-Api POST "$providerUrl/register?api-version=2021-04-01"
            $ready = $false
            for ($i = 0; $i -lt 60; $i++) {
                if ((Invoke-Api GET "$providerUrl`?api-version=2021-04-01").registrationState -eq 'Registered') {
                    $ready = $true
                    break
                }
                Start-Sleep -Seconds 5
            }
            if (-not $ready) {
                throw 'PowerPlatform provider registration timed out'
            }
        }
        # Preserve existing trusted workspaces/capabilities; leave public access and IP rules alone.
        if (-not $configured) {
            if (-not $hasCapability) {
                $capabilities += @{
                    name = 'EnableFabricNetworkAclBypass'
                }
            }
            if ($trusted -notin $resources) {
                $resources += $trusted
            }
            $null = Invoke-Api PATCH $accountUrl @{
                properties = @{
                    capabilities = $capabilities
                    networkAclBypass = 'AzureServices'
                    networkAclBypassResourceIds = $resources
                }
            }
            $ready = $false
            for ($i = 0; $i -lt 180; $i++) {
                $state = (Invoke-Api GET $accountUrl).properties.provisioningState
                if ($state -eq 'Succeeded') {
                    $ready = $true
                    break
                }
                if ($state -in @('Failed', 'Canceled')) {
                    throw 'Trusted-access account update failed'
                }
                Start-Sleep -Seconds 10
            }
            if (-not $ready) {
                throw 'Trusted-access update timed out'
            }
        }
        # Stop at the manual OAuth2 handoff; a gateway and its connection are separate resources.
        if (-not $gateway) {
            $gateway = Invoke-Api POST "$Base/gateways" $expected
        }
        Write-Host "Gateway ID: $($gateway.id) (retained)."
        Write-Host "MANUAL STEP: In Fabric create an Azure Cosmos DB v2 connection on gateway '$($configuration.gatewayName)' using OAuth 2.0 and endpoint $($accountProperties.documentEndpoint). Test/save it, set connectionId, then run -Step mirror."
        exit 0
    }
    # The mirror step consumes prepared infrastructure and never repairs networking.
    if (-not $configured -or -not $gateway -or $provider.registrationState -ne 'Registered') {
        throw 'Run -Step gateway first to prepare trusted access and the gateway'
    }
    if (-not $configuration['connectionId']) {
        throw 'Create the OAuth2 connection manually in Fabric and set connectionId first'
    }
    # Check OAuth2 authentication, gateway ID and Cosmos endpoint before trusting a pasted ID.
    $connection = Invoke-Api GET "$Base/connections/$($configuration.connectionId)"
    $hostValue = $connection.connectionDetails.path
    if ($hostValue.StartsWith('{')) {
        $hostValue = ($hostValue | ConvertFrom-Json).host
    }
    if ($connection.connectivityType -ne 'VirtualNetworkGateway' -or $connection.gatewayId -ne $gateway.id -or
        $connection.credentialDetails.credentialType -ne 'OAuth2' -or $connection.connectionDetails.type -ne 'CosmosDB' -or
        $hostValue.TrimEnd('/') -ne $accountProperties.documentEndpoint.TrimEnd('/')) {
        throw 'Connection must be OAuth2 / CosmosDB on this gateway and source account'
    }
    if (@(Get-Items "$workspaceUrl/mirroredDatabases" | Where-Object { $_.displayName -eq $configuration.mirrorName }).Count) {
        throw 'Mirror already exists; choose a new mirrorName. Nothing was changed.'
    }
    if ($CheckOnly) {
        Write-Host 'CHECK ONLY: gateway, trusted access and OAuth2 connection validated; no changes made.'
        exit 0
    }
    # Reference the saved connection, never an OAuth token, in the mirror definition.
    $body = New-MirrorBody $configuration $connection.id
    $mirror = Invoke-Api POST "$workspaceUrl/mirroredDatabases" $body
    $url = "$workspaceUrl/mirroredDatabases/$($mirror.id)"
    Write-Host "Mirror ID: $($mirror.id) (retained on later failure)"
    Start-MirrorAndMonitor $url $mirror
}
catch {
    Write-Error -ErrorAction Continue "ERROR: $($_.Exception.Message)"
    exit 1
}
