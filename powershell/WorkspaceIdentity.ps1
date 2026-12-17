. "$PSScriptRoot\Shared.ps1"
. "$PSScriptRoot\Network.ps1"
$Actions = @('Microsoft.DocumentDB/databaseAccounts/readMetadata',
    'Microsoft.DocumentDB/databaseAccounts/readAnalytics')

function Get-ArmUrl([string] $Path) {
    return "$Arm$script:Scope/${Path}?api-version=$Version"
}

function Invoke-WorkspaceIdentity([string] $Config, [bool] $CheckOnly, [string] $NetworkMode = '') {
    $network = $null
    # Validate inputs before requesting tokens or changing Azure/Fabric resources.
    $configuration = Read-SampleConfiguration $Config @('subscriptionId', 'resourceGroup', 'accountName', 'database', 'workspaceId', 'mirrorName', 'connectionName') @('subscriptionId', 'workspaceId', 'workspaceIdentityId', 'folderId')
    $script:Scope = "/subscriptions/$($configuration.subscriptionId)/resourceGroups/$([uri]::EscapeDataString($configuration.resourceGroup))/providers/Microsoft.DocumentDB/databaseAccounts/$($configuration.accountName)"
    $accountUrl = "$Arm${Scope}?api-version=$Version"
    $workspaceUrl = "$Base/workspaces/$($configuration.workspaceId)"
    # Complete source/workspace preflight before backup migration or role assignments.
    $account = Invoke-Api GET $accountUrl
    $workspace = Invoke-Api GET $workspaceUrl
    $accountProperties = $account.properties
    if (-not $accountProperties['backupPolicy'] -or $accountProperties.backupPolicy['type'] -notin @('Periodic', 'Continuous')) {
        throw 'Cannot determine the account backup policy'
    }
    if ($accountProperties.backupPolicy['migrationState'] -and $accountProperties.backupPolicy.migrationState['status'] -eq 'Failed') {
        throw 'Continuous backup migration failed; resolve it before running this sample'
    }
    if ($account.kind -ne 'GlobalDocumentDB' -or @($accountProperties.capabilities | Where-Object { $_.name -in @('EnableCassandra', 'EnableGremlin', 'EnableTable', 'EnableMongo') }).Count) {
        throw 'Only Cosmos DB for NoSQL is supported'
    }
    if ($accountProperties['enableMultipleWriteLocations']) {
        throw 'Multi-region writes are not supported'
    }
    # Cosmos data roles use the workspace identity's object ID, not its application/client ID.
    $principal = if ($workspace['workspaceIdentity']) {
        $workspace.workspaceIdentity['servicePrincipalId']
    }
    else {
        $null
    }
    if (-not $principal) {
        throw 'Workspace has no identity; ask a Fabric workspace admin to create one.'
    }
    if ($configuration['workspaceIdentityId'] -and $configuration.workspaceIdentityId -ne $principal) {
        throw 'workspaceIdentityId must match servicePrincipalId, not App ID'
    }
    $hub = $account.location
    $capacity = $workspace['capacityRegion']
    if (-not $hub -or -not $capacity -or -not $workspace['capacityId']) {
        throw 'Cannot determine hub/capacity regions'
    }
    Write-Host "Cosmos hub: $hub; Fabric capacity: $capacity; workspace identity: $principal"
    # Never relax firewall settings or substitute OAuth2 inside the Workspace Identity workflow.
    if ($NetworkMode) {
        $network = New-NetworkPlan $NetworkMode $configuration $account $workspace $Scope
    }
    elseif (($accountProperties['publicNetworkAccess'] -and $accountProperties.publicNetworkAccess -ne 'Enabled') -or $accountProperties['isVirtualNetworkFilterEnabled'] -or @($accountProperties['ipRules'] | Where-Object { $null -ne $_ }).Count) {
        if ($hub.Replace(' ', '') -ne $capacity.Replace(' ', '')) {
            throw 'Private networking requires matching Cosmos hub and Fabric capacity regions'
        }
        throw 'Private-network region check passed, but VNet gateways rejected WorkspaceIdentity (DMTS_InvalidCredentialTypeError). Use the separate private-network/OAuth2 sample. Networking was not changed.'
    }
    $databaseName = [uri]::EscapeDataString($configuration.database)
    $null = Invoke-Api GET (Get-ArmUrl "sqlDatabases/$databaseName")
    $available = @(Get-Items (Get-ArmUrl "sqlDatabases/$databaseName/containers"))
    foreach ($name in $configuration.containers) {
        if ($name -cnotin @($available | ForEach-Object { $_.name })) {
            throw "Container not found: $name"
        }
    }
    $mirrors = @(Get-Items "$workspaceUrl/mirroredDatabases")
    if (@($mirrors | Where-Object { $_.displayName -eq $configuration.mirrorName }).Count) {
        throw 'Mirror already exists; choose a new mirrorName. Nothing was changed.'
    }
    $endpoint = $accountProperties.documentEndpoint
    # Reuse a name only after checking the source account and Workspace Identity credential type.
    $connections = @(Get-Items "$Base/connections" | Where-Object { $_.displayName -eq $configuration.connectionName })
    if ($connections.Count -gt 1) {
        throw 'Ambiguous connectionName'
    }
    if ($connections.Count) {
        $connection = $connections[0]
        $hostValue = $connection.connectionDetails.path
        if ($hostValue.StartsWith('{')) {
            $hostValue = ($hostValue | ConvertFrom-Json).host
        }
        if ($connection.connectionDetails.type -ne 'CosmosDB' -or $connection.connectivityType -ne 'ShareableCloud' -or
            $connection.credentialDetails.credentialType -ne 'WorkspaceIdentity' -or $hostValue.TrimEnd('/') -ne $endpoint.TrimEnd('/')) {
            throw 'Existing connection has a different source or authentication type'
        }
    }
    # A conflicting role is an error, not permission to overwrite another application's access.
    $roleName = if ($configuration.ContainsKey('mirroringRoleName')) { $configuration.mirroringRoleName } else { 'FabricMirroringRole' }
    if ($roleName -isnot [string] -or -not $roleName.Trim()) { throw 'mirroringRoleName must not be empty' }
    $roles = @(Get-Items (Get-ArmUrl 'sqlRoleDefinitions') | Where-Object { $_.properties.roleName -eq $roleName })
    if ($roles.Count -gt 1) {
        throw 'Ambiguous FabricMirroringRole'
    }
    if ($roles.Count) {
        $present = @($roles[0].properties.permissions | ForEach-Object { $_.dataActions })
        foreach ($action in $Actions) {
            if ($action -notin $present) {
                throw 'Existing FabricMirroringRole is missing required actions'
            }
        }
        if (@($roles[0].properties.permissions | Where-Object { $_['notDataActions'] }).Count) {
            throw 'Existing FabricMirroringRole has permission exclusions'
        }
        if ('/' -notin $roles[0].properties.assignableScopes -and $Scope -notin $roles[0].properties.assignableScopes) {
            throw 'Existing FabricMirroringRole cannot be assigned at account scope'
        }
    }
    $assignments = @(Get-Items (Get-ArmUrl 'sqlRoleAssignments'))
    Write-Host "Continuous backup: $($accountProperties.backupPolicy.type); mirroring role present: $($roles.Count -gt 0)"
    # All persistent mutations occur below this read-only boundary.
    if ($CheckOnly) {
        Write-Host 'CHECK ONLY: no changes made.'
        return
    }
    # Preserve existing continuous retention and wait for a migration already in progress.
    $migrationStatus = if ($accountProperties.backupPolicy['migrationState']) {
        $accountProperties.backupPolicy.migrationState['status']
    }
    else {
        ''
    }
    if ($accountProperties.backupPolicy.type -ne 'Continuous' -and $migrationStatus -ne 'InProgress') {
        Write-Host 'Enabling Continuous7Days. Migration cannot be reversed to periodic backup.'
        $null = Invoke-Api PATCH $accountUrl @{
            properties = @{
                backupPolicy = @{
                    type = 'Continuous'
                    continuousModeProperties = @{
                        tier = 'Continuous7Days'
                    }
                }
            }
        }
    }
    $ready = $false
    for ($i = 0; $i -lt 180; $i++) {
        $accountProperties = (Invoke-Api GET $accountUrl).properties
        $migration = if ($accountProperties.backupPolicy['migrationState']) {
            $accountProperties.backupPolicy.migrationState['status']
        }
        else {
            ''
        }
        if ($accountProperties.provisioningState -in @('Failed', 'Canceled') -or $migration -eq 'Failed') {
            throw 'Account/backup update failed'
        }
        if ($accountProperties.backupPolicy.type -eq 'Continuous' -and $migration -ne 'InProgress' -and $accountProperties.provisioningState -eq 'Succeeded') {
            $ready = $true
            break
        }
        Start-Sleep -Seconds 10
    }
    if (-not $ready) {
        throw 'Continuous backup not ready after 30 minutes'
    }
    $roleId = if ($roles.Count) {
        $roles[0].id
    }
    else {
        (Invoke-Api PUT (Get-ArmUrl "sqlRoleDefinitions/$([guid]::NewGuid())") @{
            properties = @{
                roleName = $roleName
                type = 'CustomRole'
                assignableScopes = @($Scope)
                permissions = @(
                    @{
                        dataActions = $Actions
                    }
                )
            }
        }).id
    }
    # Assign the tested data-plane roles to the workspace identity, not the CLI user.
    foreach ($roleDefinitionId in @($roleId, "$Scope/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002")) {
        if (-not @($assignments | Where-Object { $_.properties.principalId -eq $principal -and $_.properties.roleDefinitionId -eq $roleDefinitionId -and $_.properties.scope -eq $Scope }).Count) {
            $null = Invoke-Api PUT (Get-ArmUrl "sqlRoleAssignments/$([guid]::NewGuid())") @{
                properties = @{
                    principalId = $principal
                    roleDefinitionId = $roleDefinitionId
                    scope = $Scope
                }
            }
        }
    }
    Write-Host 'RBAC configured; new assignments can take minutes to propagate.'
    $succeeded = $false
    try {
        if ($network) { Start-NetworkPlan $network }
    # User tokens authorize this POST; WorkspaceIdentity is the source credential Fabric will use.
    if (-not $connections.Count) {
        $connection = Invoke-Api POST "$Base/connections" @{
            connectivityType = 'ShareableCloud'
            displayName = $configuration.connectionName
            connectionDetails = @{
                type = 'CosmosDB'
                creationMethod = 'CosmosDB.Contents'
                parameters = @(
                    @{
                        dataType = 'Text'
                        name = 'host'
                        value = $endpoint
                    }
                )
            }
            privacyLevel = 'Organizational'
            allowUsageInUserControlledCode = $true
            credentialDetails = @{
                singleSignOnType = 'None'
                connectionEncryption = 'NotEncrypted'
                skipTestConnection = $false
                credentials = @{
                    credentialType = 'WorkspaceIdentity'
                }
            }
        }
    }
    Write-Host "Connection ID: $($connection.id) (retained on later failure)"
    $body = New-MirrorBody $configuration $connection.id
    $mirror = Invoke-Api POST "$workspaceUrl/mirroredDatabases" $body
    $mirrorUrl = "$workspaceUrl/mirroredDatabases/$($mirror.id)"
    Write-Host "Mirror ID: $($mirror.id) (retained on startup failure)"
    Start-MirrorAndMonitor $mirrorUrl $mirror $connection.id
        if ($network -and $network.mode -eq 'Firewall') {
            Restore-NetworkFirewall $network
            $null = Invoke-Api POST "$mirrorUrl/stopMirroring"
            $stopped = $false
            for ($i = 0; $i -lt 120; $i++) {
                $status = (Invoke-Api POST "$mirrorUrl/getMirroringStatus").status
                if ($status -eq 'Stopped') { $stopped = $true; break }
                if ($status -eq 'Failed') { throw 'Mirror failed while stopping after firewall restoration' }
                Start-Sleep -Seconds 5
            }
            if (-not $stopped) { throw 'Mirror did not stop after firewall restoration' }
            Start-MirrorAndMonitor $mirrorUrl $mirror $connection.id
        }
        $succeeded = $true
    }
    finally {
        if ($network) { Complete-NetworkPlan $network $succeeded }
    }
}

function Invoke-WorkspaceIdentityCommand([string] $Config, [bool] $CheckOnly, [string] $NetworkMode = '') {
    try { Invoke-WorkspaceIdentity $Config $CheckOnly $NetworkMode }
    catch {
        Write-Error -ErrorAction Continue "ERROR: $($_.Exception.Message)"
        exit 1
    }
}
