function Get-OptionalNetworkResource([string] $Url) {
    try { return Invoke-Api GET $Url }
    catch {
        if ($_.Exception.Data['StatusCode'] -eq 404) { return $null }
        throw
    }
}

function ConvertTo-NetworkCanonical($Value) {
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = @($Value.Keys | Sort-Object -CaseSensitive | ForEach-Object {
            ($_ | ConvertTo-Json -Compress) + ':' + (ConvertTo-NetworkCanonical $Value[$_])
        })
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [array]) {
        $parts = @($Value | ForEach-Object { ConvertTo-NetworkCanonical $_ } | Sort-Object -CaseSensitive)
        return '[' + ($parts -join ',') + ']'
    }
    return ConvertTo-Json -InputObject $Value -Compress -Depth 40
}

function Test-NetworkFields([hashtable] $Properties, [hashtable] $Expected) {
    foreach ($key in $Expected.Keys) {
        if ((ConvertTo-NetworkCanonical $Properties[$key]) -cne (ConvertTo-NetworkCanonical $Expected[$key])) { return $false }
    }
    return $true
}

function Wait-NetworkAccount([string] $Url, [hashtable] $Expected) {
    for ($i = 0; $i -lt 180; $i++) {
        $properties = (Invoke-Api GET $Url).properties
        if ($properties.provisioningState -in @('Failed', 'Canceled')) { throw 'Account network update failed' }
        if ($properties.provisioningState -eq 'Succeeded' -and (Test-NetworkFields $properties $Expected)) { return }
        Start-Sleep -Seconds 10
    }
    throw 'Account network settings did not converge; inspect the saved network state'
}

function Write-NetworkState([hashtable] $Plan, [switch] $Initial) {
    $path = if ($Initial) { $Plan.path } else { $Plan.path + '.tmp.local.json' }
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $data = [Text.Encoding]::UTF8.GetBytes(($Plan.state | ConvertTo-Json -Depth 40))
        $stream.Write($data, 0, $data.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
    if ($Initial) {
        $Plan.started = $true
        Write-Host "Network recovery state: $([IO.Path]::GetFullPath($Plan.path))"
    }
    else { [IO.File]::Move($path, $Plan.path, $true) }
}

function Test-NspRules([array] $Rules, [string[]] $Tags) {
    if (-not $Tags.Count) { return $Rules.Count -eq 0 }
    if ($Rules.Count -ne $Tags.Count) { return $false }
    $actual = @()
    foreach ($rule in $Rules) {
        $p = if ($rule['properties']) { $rule.properties } else { $rule }
        $values = @($p['serviceTags'] | Where-Object { $null -ne $_ })
        if ($p['direction'] -ne 'Inbound' -or $values.Count -ne 1) { return $false }
        foreach ($key in @('addressPrefixes', 'subscriptions', 'fullyQualifiedDomainNames', 'networkSecurityPerimeters', 'emailAddresses', 'phoneNumbers')) {
            if (@($p[$key] | Where-Object { $null -ne $_ }).Count) { return $false }
        }
        $actual += $values[0].ToLowerInvariant()
    }
    return (($actual | Sort-Object) -join "`n") -eq (($Tags | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object) -join "`n")
}

function Test-NspConfiguration([hashtable] $Plan, [hashtable] $Configuration) {
    $p = $Configuration.properties
    return $p.provisioningState -eq 'Succeeded' -and
        $p.networkSecurityPerimeter.id -eq $Plan.nspId -and
        $p.profile.name -eq $Plan.configuration.nspProfileName -and
        (Test-NspRules @($p.profile['accessRules'] | Where-Object { $null -ne $_ }) $Plan.tags) -and
        $p.resourceAssociation.accessMode -eq $Plan.mode
}

function New-NetworkPlan([string] $Mode, [hashtable] $Configuration, [hashtable] $Account, [hashtable] $Workspace, [string] $Scope) {
    if ($Mode -notin @('Learning', 'Enforced', 'Firewall', 'Selected', 'SelectedLearning', 'SelectedEnforced', 'PrivateLearning', 'Secured', 'PrivateEnforcedTags', 'SecuredLearningTags', 'SecuredEnforcedTags')) { throw 'Invalid network scenario' }
    $fabricAccess = ''
    switch ($Mode) {
        'PrivateEnforcedTags' { $fabricAccess = 'Disabled'; $Mode = 'Enforced' }
        'SecuredLearningTags' { $fabricAccess = 'SecuredByPerimeter'; $Mode = 'Learning' }
        'SecuredEnforcedTags' { $fabricAccess = 'SecuredByPerimeter'; $Mode = 'Enforced' }
    }
    $selected = $Mode.StartsWith('Selected')
    $privateEndpoint = ($Mode -in @('PrivateLearning', 'Secured')) -or $fabricAccess
    if ($Mode -eq 'PrivateLearning') { $Mode = 'Learning' }
    if ($Mode -in @('SelectedLearning', 'SelectedEnforced')) { $Mode = $Mode.Substring(8) }
    if ($Account.location.Replace(' ', '') -ne $Workspace.capacityRegion.Replace(' ', '')) {
        throw 'These network scenarios require matching Cosmos hub and Fabric capacity regions'
    }
    $p = $Account.properties
    if ($p['disableLocalAuth'] -ne $true) { throw 'Disable account-key authentication before using this network scenario' }
    $path = $Configuration['networkStateFile']
    if ($path -isnot [string] -or -not $path.EndsWith('.local.json')) { throw 'networkStateFile must name an ignored *.local.json recovery file' }
    if ([IO.File]::Exists($path) -or -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($path)))) {
        throw 'networkStateFile must be a new file in an existing directory'
    }
    $plan = @{
        mode = $Mode; configuration = $Configuration; account = $Account; scope = $Scope
        accountUrl = "$Arm${Scope}?api-version=$Version"; path = $path; started = $false
        changed = $false; restored = $false; createdAssociation = $false
        fabricAccess = $fabricAccess; tags = @()
        state = @{ accountId = $Scope; status = 'preflight'; networkBefore = @{} }
        configUrl = "$Arm$Scope/networkSecurityPerimeterConfigurations?api-version=2025-05-01-preview"
    }
    $configurations = @(Get-Items $plan.configUrl)
    if ($selected) {
        if ($p.publicNetworkAccess -ne 'Enabled' -or $p['isVirtualNetworkFilterEnabled'] -ne $true -or
            -not @($p['virtualNetworkRules'] | Where-Object { $null -ne $_ }).Count -or
            -not @($p['ipRules'] | Where-Object { $null -ne $_ }).Count -or
            @($p['privateEndpointConnections'] | Where-Object { $null -ne $_ }).Count) {
            throw 'Selected networks requires VNet rules, scoped IP rules, and no private endpoint'
        }
    }
    if ($privateEndpoint) {
        $publicAccess = if ($fabricAccess) { $fabricAccess } elseif ($Mode -eq 'Secured') { 'SecuredByPerimeter' } else { 'Disabled' }
        if ($p.publicNetworkAccess -ne $publicAccess -or
            -not @($p['privateEndpointConnections'] | Where-Object { $_.properties.privateLinkServiceConnectionState.status -eq 'Approved' }).Count) {
            throw "This scenario requires public access $publicAccess with an approved private endpoint"
        }
    }
    if ($selected -or $privateEndpoint) {
        $null = [guid]::Parse($Configuration['tenantId'])
        $trusted = "/tenants/$($Configuration.tenantId)/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$($Configuration.workspaceId)"
        if ($p['networkAclBypass'] -ne 'AzureServices' -or $trusted -notin @($p['networkAclBypassResourceIds']) -or
            -not @($p['capabilities'] | Where-Object { $_.name -eq 'EnableFabricNetworkAclBypass' }).Count) {
            throw 'Configure Fabric trusted-workspace access on the account first'
        }
        if ($Mode -in @('Selected', 'Secured')) {
            if ($configurations.Count) { throw 'This prepared-network scenario requires no NSP association' }
            $plan.state.scenario = if ($Mode -eq 'Secured') { 'secured-no-association' } else { 'selected-networks' }
            return $plan
        }
    }
    if ($Mode -ne 'Firewall') {
        if (-not $selected -and -not $privateEndpoint -and (($p['publicNetworkAccess'] -and $p.publicNetworkAccess -ne 'Enabled') -or $p['isVirtualNetworkFilterEnabled'] -or @($p['ipRules'] | Where-Object { $null -ne $_ }).Count)) {
            throw 'This NSP scenario requires Public access: All networks'
        }
        if ($fabricAccess) {
            $region = $Account.location.Replace(' ', '').ToLowerInvariant()
            $available = @(Get-Items "$Arm/subscriptions/$($Configuration.subscriptionId)/providers/Microsoft.Network/locations/$region/nspServiceTags?api-version=2025-01-01" |
                ForEach-Object { $_.serviceTags })
            foreach ($requested in @("DataFactory.$region", 'PowerQueryOnline', "PowerBI.$region")) {
                $tag = @($available | Where-Object { $_ -eq $requested })
                if ($tag.Count -ne 1) { throw "Required NSP service tag is unavailable: $requested" }
                $plan.tags += $tag[0]
            }
        }
        foreach ($key in @('nspResourceGroup', 'nspName', 'nspProfileName')) {
            if ($Configuration[$key] -isnot [string] -or -not $Configuration[$key].Trim()) { throw "$key must not be empty" }
        }
        $group = "/subscriptions/$($Configuration.subscriptionId)/resourceGroups/$([uri]::EscapeDataString($Configuration.nspResourceGroup))"
        $null = Invoke-Api GET "$Arm${group}?api-version=2021-04-01"
        $plan.nspId = "$group/providers/Microsoft.Network/networkSecurityPerimeters/$([uri]::EscapeDataString($Configuration.nspName))"
        $plan.profileId = "$($plan.nspId)/profiles/$([uri]::EscapeDataString($Configuration.nspProfileName))"
        $plan.nspUrl = "$Arm$($plan.nspId)?api-version=2025-01-01"
        $plan.profileUrl = "$Arm$($plan.profileId)?api-version=2025-01-01"
        $plan.nsp = Get-OptionalNetworkResource $plan.nspUrl
        $plan.profile = $null
        if ($plan.nsp) {
            if ($plan.nsp.location.Replace(' ', '') -ne $Account.location.Replace(' ', '')) { throw 'Existing NSP is in a different region' }
            $plan.profile = Get-OptionalNetworkResource $plan.profileUrl
        }
        if ($plan.profile -and -not (Test-NspRules @(Get-Items "$Arm$($plan.profileId)/accessRules?api-version=2025-01-01") $plan.tags)) {
            throw 'Existing NSP profile does not match the scenario policy; existing rules will not be changed'
        }
        $plan.reuse = $configurations.Count -gt 0
        if ($plan.reuse -and ($configurations.Count -ne 1 -or -not (Test-NspConfiguration $plan $configurations[0]))) {
            throw 'Existing NSP association differs from the requested profile/mode; nothing was changed'
        }
        $name = if ($plan.reuse) { $configurations[0].properties.resourceAssociation.name } else { [guid]::NewGuid().ToString() }
        $plan.associationId = "$($plan.nspId)/resourceAssociations/$([uri]::EscapeDataString($name))"
        $plan.associationUrl = "$Arm$($plan.associationId)?api-version=2025-01-01"
        $plan.state += @{ scenario = 'nsp'; accessMode = $Mode; nspId = $plan.nspId; profileId = $plan.profileId; associationId = $plan.associationId; reusedAssociation = $plan.reuse; serviceTags = $plan.tags }
        return $plan
    }
    if ($p.publicNetworkAccess -ne 'Disabled') { throw 'This scenario requires public access Disabled with an approved private endpoint' }
    $approved = @($p['privateEndpointConnections'] | Where-Object { $_.properties.privateLinkServiceConnectionState.status -eq 'Approved' })
    if (-not $approved.Count) { throw 'An approved Cosmos private endpoint is required' }
    $null = [guid]::Parse($Configuration['tenantId'])
    if ($configurations.Count) { throw 'This temporary-firewall scenario does not support an NSP association' }
    $plan.original = @{
        publicNetworkAccess = 'Disabled'
        ipRules = @($p['ipRules'] | Where-Object { $null -ne $_ })
        isVirtualNetworkFilterEnabled = $p['isVirtualNetworkFilterEnabled'] -eq $true
        virtualNetworkRules = @($p['virtualNetworkRules'] | Where-Object { $null -ne $_ })
    }
    $plan.state.scenario = 'private-endpoint-firewall'
    $plan.state.networkBefore = $plan.original
    $region = $Account.location.Replace(' ', '').ToLowerInvariant()
    $tags = (Invoke-Api GET "$Arm/subscriptions/$($Configuration.subscriptionId)/providers/Microsoft.Network/locations/$region/serviceTags?api-version=2024-05-01").values
    $prefixes = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($service in @('DataFactory', 'PowerBI', 'PowerPlatformInfra', 'PowerQueryOnline')) {
        $matches = @($tags | Where-Object {
            if ($service -eq 'PowerQueryOnline') { $_.name -eq $service }
            else { $_.properties.systemService -eq $service -and $_.properties.region.Replace(' ', '') -eq $region }
        })
        $addresses = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($tag in $matches) {
            foreach ($prefix in $tag.properties.addressPrefixes) {
                $parts = $prefix.Split('/')
                $address = [Net.IPAddress]::Parse($parts[0])
                if ($address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) { continue }
                $bits = if ($parts.Count -eq 1) { 32 } else { [int]$parts[1] }
                if ($parts.Count -gt 2 -or $bits -lt 1 -or $bits -gt 32) { throw 'Invalid or overly broad IPv4 service-tag prefix' }
                $null = $addresses.Add("$address/$bits")
            }
        }
        if (-not $addresses.Count) { throw "No scoped IPv4 service-tag prefixes found for $service" }
        $prefixes.UnionWith($addresses)
    }
    $plan.temporary = $plan.original.Clone()
    $plan.temporary.publicNetworkAccess = 'Enabled'
    $plan.temporary.ipRules = @($prefixes | Sort-Object | ForEach-Object { @{ ipAddressOrRange = $_ } })
    $plan.trusted = "/tenants/$($Configuration.tenantId)/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/$($Configuration.workspaceId)"
    return $plan
}

function Start-NetworkPlan([hashtable] $Plan) {
    Write-NetworkState $Plan -Initial
    if ($Plan.mode -in @('Selected', 'Secured')) {
        Write-Host 'Using prepared account rules and trusted-workspace access; networking is unchanged'
        return
    }
    if ($Plan.mode -ne 'Firewall') {
        if ($Plan.fabricAccess) {
            $p = (Invoke-Api GET $Plan.accountUrl).properties
            foreach ($key in @('publicNetworkAccess', 'networkAclBypass', 'networkAclBypassResourceIds', 'capabilities', 'privateEndpointConnections')) {
                if (-not (Test-NetworkFields $p @{ $key = $Plan.account.properties[$key] })) {
                    throw 'Prepared account settings changed after preflight'
                }
            }
            $current = Get-OptionalNetworkResource $Plan.profileUrl
            if ([bool]$current -ne [bool]$Plan.profile -or
                ($current -and -not (Test-NspRules @(Get-Items "$Arm$($Plan.profileId)/accessRules?api-version=2025-01-01") $Plan.tags))) {
                throw 'NSP profile changed after preflight; nothing was overwritten'
            }
        }
        if ($Plan.reuse) { Write-Host "Reusing NSP association: $($Plan.associationId)"; return }
        if (-not $Plan.nsp) {
            $null = Invoke-Api PUT $Plan.nspUrl @{ location = $Plan.account.location; properties = @{} }
            Write-Host "NSP retained: $($Plan.nspId)"
        }
        if (-not $Plan.profile) {
            $null = Invoke-Api PUT $Plan.profileUrl @{ properties = @{} }
            for ($index = 0; $index -lt $Plan.tags.Count; $index++) {
                $url = "$Arm$($Plan.profileId)/accessRules/fabric-$($index + 1)?api-version=2025-01-01"
                if (Get-OptionalNetworkResource $url) { throw 'NSP rule appeared concurrently; refusing overwrite' }
                $null = Invoke-Api PUT $url @{ properties = @{ direction = 'Inbound'; serviceTags = @($Plan.tags[$index]) } }
            }
            if ($Plan.tags.Count -and -not (Test-NspRules @(Get-Items "$Arm$($Plan.profileId)/accessRules?api-version=2025-01-01") $Plan.tags)) {
                throw 'Created Fabric NSP rules could not be verified'
            }
        }
        if (@(Get-Items $Plan.configUrl).Count -or (Get-OptionalNetworkResource $Plan.associationUrl)) {
            throw 'NSP association changed after preflight; refusing to overwrite it'
        }
        $Plan.createdAssociation = $true
        $Plan.state.status = 'creating-association'
        Write-NetworkState $Plan
        $null = Invoke-Api PUT $Plan.associationUrl @{ properties = @{
            accessMode = $Plan.mode; privateLinkResource = @{ id = $Plan.scope }; profile = @{ id = $Plan.profileId }
        } }
        for ($i = 0; $i -lt 180; $i++) {
            $configurations = @(Get-Items $Plan.configUrl)
            if ($configurations.Count -eq 1 -and (Test-NspConfiguration $Plan $configurations[0])) {
                $Plan.state.status = 'association-ready'
                Write-NetworkState $Plan
                Write-Host "NSP association active: $($Plan.associationId) ($($Plan.mode))"
                return
            }
            Start-Sleep -Seconds 10
        }
        throw 'Cosmos NSP configuration did not synchronize'
    }
    $p = (Invoke-Api GET $Plan.accountUrl).properties
    if (-not (Test-NetworkFields $p $Plan.original)) { throw 'Account networking changed after preflight; refusing temporary access' }
    $capabilities = @($p['capabilities'] | Where-Object { $null -ne $_ })
    $resources = @($p['networkAclBypassResourceIds'] | Where-Object { $null -ne $_ })
    if (-not @($capabilities | Where-Object { $_.name -eq 'EnableFabricNetworkAclBypass' }).Count) {
        $capabilities += @{ name = 'EnableFabricNetworkAclBypass' }
    }
    if ($Plan.trusted -notin $resources) { $resources += $Plan.trusted }
    $trusted = @{ capabilities = $capabilities; networkAclBypass = 'AzureServices'; networkAclBypassResourceIds = $resources }
    if (-not (Test-NetworkFields $p $trusted)) {
        $null = Invoke-Api PATCH $Plan.accountUrl @{ properties = $trusted }
        Wait-NetworkAccount $Plan.accountUrl $trusted
    }
    $Plan.changed = $true
    $Plan.state.status = 'temporary-firewall'
    $Plan.state.temporaryNetwork = $Plan.temporary
    Write-NetworkState $Plan
    $null = Invoke-Api PATCH $Plan.accountUrl @{ properties = $Plan.temporary }
    Wait-NetworkAccount $Plan.accountUrl $Plan.temporary
}

function Restore-NetworkFirewall([hashtable] $Plan) {
    if (-not $Plan.changed -or $Plan.restored) { return }
    $p = (Invoke-Api GET $Plan.accountUrl).properties
    if (-not (Test-NetworkFields $p $Plan.original)) {
        if (-not (Test-NetworkFields $p $Plan.temporary)) { throw 'Account networking changed concurrently; use the recovery file instead of overwriting it' }
        $null = Invoke-Api PATCH $Plan.accountUrl @{ properties = $Plan.original }
    }
    Wait-NetworkAccount $Plan.accountUrl $Plan.original
    $Plan.restored = $true
    $Plan.state.status = 'firewall-restored'
    Write-NetworkState $Plan
    Write-Host 'Original public access and firewall rules restored; trusted-workspace access retained'
}

function Complete-NetworkPlan([hashtable] $Plan, [bool] $Succeeded) {
    if (-not $Plan.started) { return }
    if ($Plan.mode -in @('Selected', 'Secured')) {
        $Plan.state.status = if ($Succeeded) { 'completed-network-unchanged' } else { 'failed-network-unchanged' }
        Write-NetworkState $Plan
        return
    }
    if ($Plan.mode -eq 'Firewall') {
        Restore-NetworkFirewall $Plan
        $Plan.state.status = if ($Succeeded) { 'completed-firewall-restored' } else { 'failed-firewall-restored' }
    }
    else {
        if (-not $Succeeded -and $Plan.createdAssociation) {
            $association = Get-OptionalNetworkResource $Plan.associationUrl
            if ($association) {
                $p = $association.properties
                if ($p.privateLinkResource.id -ne $Plan.scope -or $p.profile.id -ne $Plan.profileId -or $p.accessMode -ne $Plan.mode) {
                    throw 'Created association changed concurrently; manual recovery required'
                }
                $null = Invoke-Api DELETE $Plan.associationUrl
            }
            $removed = $false
            for ($i = 0; $i -lt 180; $i++) {
                $found = @(Get-Items $Plan.configUrl | Where-Object {
                    $_.properties.networkSecurityPerimeter.id -eq $Plan.nspId -and
                    $_.properties.resourceAssociation.name -eq $Plan.associationId.Split('/')[-1]
                })
                if (-not $found.Count) { $removed = $true; break }
                Start-Sleep -Seconds 10
            }
            if (-not $removed) { throw 'NSP rollback could not be verified; use saved recovery state' }
            Write-Host "Removed only this run's NSP association; other created resources were retained"
        }
        $Plan.state.status = if ($Succeeded) { 'configured' } else { 'failed-association-restored' }
    }
    Write-NetworkState $Plan
}
