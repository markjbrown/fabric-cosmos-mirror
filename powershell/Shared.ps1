# Shared validation, REST transport, mirror definitions, and monitoring.
$Arm = 'https://management.azure.com'
$Version = '2024-11-15'
$Tokens = @{
}

function Invoke-Api([string] $Method, [string] $Url, $Body = $null) {
    # Check returned operation/pagination URLs too, before attaching a user token.
    $uri = [uri]$Url
    if ($uri.Scheme -ne 'https' -or $uri.Authority -notin @('management.azure.com', ([uri]$script:Base).Authority)) {
        throw "Refusing unexpected API host: $Url"
    }
    # ARM and Fabric need different token audiences; these tokens are only for setup requests.
    $resource = if ($uri.Host -eq 'management.azure.com') {
        $Arm
    }
    else {
        'https://api.fabric.microsoft.com'
    }
    if (-not $Tokens.ContainsKey($resource) -or $Tokens[$resource].Expires -lt [datetime]::UtcNow) {
        $raw = & az account get-access-token --resource $resource --output json --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            throw 'Azure CLI token acquisition failed; run az login as a user.'
        }
        $Tokens[$resource] = @{
            Value = ($raw | ConvertFrom-Json).accessToken
            Expires = [datetime]::UtcNow.AddMinutes(4)
        }
    }
    $parameters = @{
        Method = $Method
        Uri = $Url
        Headers = @{
            Authorization = ('Bearer ' + $Tokens[$resource].Value)
        }
        ContentType = 'application/json'
        SkipHttpErrorCheck = $true
        ConnectionTimeoutSeconds = 120
        OperationTimeoutSeconds = 120
        MaximumRedirection = 0
    }
    if ($null -ne $Body) {
        $parameters.Body = $Body | ConvertTo-Json -Depth 40 -Compress
    }
    # Only reads are retried automatically: retrying a timed-out create could duplicate resources.
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $response = Invoke-WebRequest @parameters
        if ($Method -ne 'GET' -or [int]$response.StatusCode -notin @(429, 502, 503, 504) -or $attempt -eq 3) {
            break
        }
        Start-Sleep -Seconds 5
    }
    if ([int]$response.StatusCode -ge 300) {
        $error = [InvalidOperationException]::new("HTTP $([int]$response.StatusCode): $($response.Content)")
        $error.Data['StatusCode'] = [int]$response.StatusCode
        throw $error
    }
    # Account PATCH completion is checked by reading provisioning state in the scenario script.
    if ([int]$response.StatusCode -eq 202 -and $uri.Host -eq 'management.azure.com' -and $Method -eq 'PATCH') {
        return @{
        }
    }
    if ([int]$response.StatusCode -eq 202) {
        $isArm = $uri.Host -eq 'management.azure.com'
        $header = if ($isArm) { 'Azure-AsyncOperation' } else { 'Location' }
        $location = [string]($response.Headers[$header] | Select-Object -First 1)
        if (-not $location) {
            throw "202 response omitted $header"
        }
        $resultUrl = if ($isArm) { $Url } else { $location.TrimEnd('/') + '/result' }
        for ($i = 0; $i -lt 120; $i++) {
            Start-Sleep -Seconds 5
            $operation = Invoke-Api GET $location
            if ($operation.status -in @('Failed', 'Canceled', 'Cancelled')) {
                throw ($operation | ConvertTo-Json -Depth 20)
            }
            if ($operation.status -eq 'Succeeded') {
                if ($isArm -and $Method -eq 'DELETE') { return @{} }
                return Invoke-Api GET $resultUrl
            }
            if (-not $operation.status) {
                throw 'Operation response omitted status'
            }
        }
        throw 'Operation timed out'
    }
    if ($response.Content) {
        return $response.Content | ConvertFrom-Json -AsHashtable
    }
    return @{
    }
}

function Get-Items([string] $Url) {
    # A connection, role or mirror lookup must include all response pages.
    $items = @()
    while ($Url) {
        $page = Invoke-Api GET $Url
        $items += @($page.value)
        $Url = if ($page['continuationUri']) {
            $page.continuationUri
        }
        else {
            $page['nextLink']
        }
    }
    return $items
}

function ConvertTo-Part([string] $Path, $Data) {
    # Fabric definition files carry UTF-8 JSON encoded as Base64, not raw JSON.
    return @{
        path = $Path
        payloadType = 'InlineBase64'
        payload = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes(($Data | ConvertTo-Json -Depth 30 -Compress)))
    }
}

function Read-SampleConfiguration([string] $Config, [string[]] $RequiredFields, [string[]] $GuidFields) {
    $configuration = Get-Content -Raw -LiteralPath $Config | ConvertFrom-Json -AsHashtable
    foreach ($key in $RequiredFields) {
        if ($configuration[$key] -isnot [string] -or -not $configuration[$key].Trim()) {
            throw "$key must be a nonempty string"
        }
    }
    foreach ($key in $GuidFields) {
        if ($configuration[$key]) {
            $null = [guid]::Parse($configuration[$key])
        }
    }
    if ($configuration.accountName -notmatch '^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$') {
        throw 'Invalid accountName'
    }
    if (-not $configuration.ContainsKey('containers')) {
        $configuration.containers = @()
    }
    if ($configuration.containers -isnot [array] -or @($configuration.containers | Where-Object { $_ -isnot [string] -or -not $_.Trim() }).Count -gt 0) {
        throw 'containers must be an array of nonempty names'
    }
    if (@($configuration.containers | Select-Object -Unique).Count -ne $configuration.containers.Count) {
        throw 'Duplicate containers'
    }
    $script:Base = if ($configuration['fabricApiBase']) {
        $configuration.fabricApiBase
    }
    else {
        'https://api.fabric.microsoft.com/v1'
    }
    $uri = [uri]$Base
    if ($uri.Scheme -ne 'https' -or $uri.AbsolutePath -ne '/v1' -or $uri.Query -or $uri.Fragment -or $uri.UserInfo -or $uri.Port -ne 443 -or
        (-not $uri.Host.EndsWith('.fabric.microsoft.com') -and -not $uri.Host.EndsWith('.analysis.windows.net'))) {
        throw 'Invalid fabricApiBase'
    }
    return $configuration
}

function New-MirrorBody([hashtable] $configuration, [string] $ConnectionId) {
    $properties = @{
        source = @{
            type = 'CosmosDb'
            typeProperties = @{
                connection = $ConnectionId
                database = $configuration.database
            }
        }
        target = @{
            type = 'MountedRelationalDatabase'
            typeProperties = @{
                defaultSchema = 'dbo'
                format = 'Delta'
            }
        }
    }
    # Omit mountedTables to select the entire database instead of individual containers.
    if ($configuration.containers.Count) {
        $properties.mountedTables = @(
            $configuration.containers | ForEach-Object {
                @{
                    source = @{
                        typeProperties = @{
                            schemaName = 'dbo'
                            tableName = $_
                        }
                    }
                }
            }
        )
    }
    # Fabric requires both the mirror definition and item metadata as encoded file parts.
    $body = @{
        displayName = $configuration.mirrorName
        definition = @{
            parts = @(
                (ConvertTo-Part 'mirroring.json' @{
                    properties = $properties
                }),
                (ConvertTo-Part '.platform' @{
                    '$schema' = 'https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json'
                    metadata = @{
                        type = 'MirroredDatabase'
                        displayName = $configuration.mirrorName
                    }
                    config = @{
                        version = '2.0'
                        logicalId = [guid]::NewGuid().ToString()
                    }
                })
            )
        }
    }
    if ($configuration['folderId']) {
        $body.folderId = $configuration.folderId
    }
    return $body
}

function Start-MirrorAndMonitor([string] $mirrorUrl, [hashtable] $mirror, [string] $ConnectionId = '') {
    # Retry only the explicit initializing response; other errors must remain visible.
    $started = $false
    for ($i = 0; $i -lt 60; $i++) {
        try {
            $null = Invoke-Api POST "$mirrorUrl/startMirroring"
            $started = $true
            break
        }
        catch {
            if ($_.Exception.Message -notmatch '^HTTP 400:.*Initializing') {
                throw
            }
            Start-Sleep -Seconds 5
        }
    }
    if (-not $started) {
        throw 'Mirror initialization timed out'
    }
    # Running confirms startup, while table metrics show whether source rows have arrived.
    for ($i = 0; $i -lt 60; $i++) {
        $state = Invoke-Api POST "$mirrorUrl/getMirroringStatus"
        if ($state.status -eq 'Running') {
            $result = @{
                mirrorId = $mirror.id
                status = 'Running'
                tables = (Invoke-Api POST "$mirrorUrl/getTablesMirroringStatus")
            }
            if ($ConnectionId) { $result.connectionId = $ConnectionId }
            $result | ConvertTo-Json -Depth 30
            Write-Host 'Inspect table metrics to confirm data arrival.'
            return
        }
        if ($state.status -in @('Failed', 'Stopped')) {
            throw "Mirroring status: $($state.status)"
        }
        Start-Sleep -Seconds 5
    }
    throw 'Mirroring not Running after five minutes'
}
