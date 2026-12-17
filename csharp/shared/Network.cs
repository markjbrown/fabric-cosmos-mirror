using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.Json.Nodes;
using static Sample;

abstract class Network
{
    protected const string NetworkVersion = "2025-01-01";
    protected const string NspConfigVersion = "2025-05-01-preview";
    protected Api Api = null!;
    protected JsonObject Configuration = [];
    protected JsonNode Account = new JsonObject();
    protected string Scope = "", AccountUrl = "", StatePath = "";
    protected JsonObject State = [];
    protected bool Started;

    protected static string Region(string value) => value.Replace(" ", "").ToLowerInvariant();
    protected static bool Equal(string left, string right) => string.Equals(left, right, StringComparison.OrdinalIgnoreCase);
    protected static void ValidateSelected(JsonObject config, JsonNode account)
    {
        var p = account["properties"] ?? throw Error("Account properties missing");
        if (GetString(p["publicNetworkAccess"]) != "Enabled" || p["isVirtualNetworkFilterEnabled"]?.GetValue<bool>() != true
            || GetArray(p["virtualNetworkRules"]).Count == 0 || GetArray(p["ipRules"]).Count == 0
            || GetArray(p["privateEndpointConnections"]).Count > 0)
            throw Error("Selected networks requires VNet rules, scoped IP rules, and no private endpoint");
        ValidateTrustedWorkspace(config, account);
    }
    protected static void ValidateTrustedWorkspace(JsonObject config, JsonNode account)
    {
        var p = account["properties"] ?? throw Error("Account properties missing");
        if (!Guid.TryParse(GetString(config["tenantId"]), out _)) throw Error("tenantId must be a GUID");
        var trusted = $"/tenants/{GetString(config["tenantId"])}/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{GetString(config["workspaceId"])}";
        if (GetString(p["networkAclBypass"]) != "AzureServices"
            || !GetArray(p["networkAclBypassResourceIds"]).Any(id => Equal(GetString(id), trusted))
            || !GetArray(p["capabilities"]).Any(c => GetString(c?["name"]) == "EnableFabricNetworkAclBypass"))
            throw Error("Configure Fabric trusted-workspace access on the account first");
    }
    protected static void ValidatePrivate(JsonObject config, JsonNode account, string publicAccess = "Disabled")
    {
        var p = account["properties"] ?? throw Error("Account properties missing");
        if (GetString(p["publicNetworkAccess"]) != publicAccess
            || !GetArray(p["privateEndpointConnections"]).Any(endpoint =>
                GetString(endpoint?["properties"]?["privateLinkServiceConnectionState"]?["status"]) == "Approved"))
            throw Error($"This scenario requires public access {publicAccess} with an approved private endpoint");
        ValidateTrustedWorkspace(config, account);
    }
    static string Canonical(JsonNode? value) => value switch
    {
        JsonArray array => "[" + string.Join(",", array.Select(Canonical).Order(StringComparer.Ordinal)) + "]",
        JsonObject obj => "{" + string.Join(",", obj.OrderBy(p => p.Key, StringComparer.Ordinal)
            .Select(p => JsonSerializer.Serialize(p.Key) + ":" + Canonical(p.Value))) + "}",
        _ => value?.ToJsonString() ?? "null",
    };
    protected static bool MatchesFields(JsonNode properties, JsonObject expected) =>
        expected.All(p => Canonical(properties[p.Key]) == Canonical(p.Value));

    protected static async Task<JsonNode?> OptionalAsync(Api api, string url)
    {
        try { return await api.Call("GET", url); }
        catch (ApiException error) when (error.Status == 404) { return null; }
    }

    protected static async Task WaitAccountAsync(Api api, string url, JsonObject expected)
    {
        for (var i = 0; i < 180; i++)
        {
            var properties = (await api.Call("GET", url))["properties"] ?? throw Error("Account properties missing");
            if (GetString(properties["provisioningState"]) is "Failed" or "Canceled")
                throw Error("Account network update failed");
            if (GetString(properties["provisioningState"]) == "Succeeded" && MatchesFields(properties, expected)) return;
            await Task.Delay(10000);
        }
        throw Error("Account network settings did not converge; inspect the saved network state");
    }

    public virtual Task PreflightAsync(JsonObject config, Api api, JsonNode account, JsonNode workspace, string scope)
    {
        Api = api;
        Configuration = config;
        Account = account.DeepClone();
        Scope = scope;
        AccountUrl = $"{Arm}{scope}?api-version={ArmApiVersion}";
        if (Region(GetString(account["location"])) != Region(GetString(workspace["capacityRegion"])))
            throw Error("These network scenarios require matching Cosmos hub and Fabric capacity regions");
        if (account["properties"]?["disableLocalAuth"]?.GetValue<bool>() != true)
            throw Error("Disable account-key authentication before using this network scenario");
        StatePath = GetString(config["networkStateFile"]);
        if (!StatePath.EndsWith(".local.json", StringComparison.Ordinal))
            throw Error("networkStateFile must name an ignored *.local.json recovery file");
        if (File.Exists(StatePath) || !Directory.Exists(Path.GetDirectoryName(Path.GetFullPath(StatePath))))
            throw Error("networkStateFile must be a new file in an existing directory");
        State = new JsonObject { ["accountId"] = scope, ["status"] = "preflight", ["networkBefore"] = new JsonObject() };
        return Task.CompletedTask;
    }

    void WriteState(string path)
    {
        using var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        stream.Write(JsonSerializer.SerializeToUtf8Bytes(State, new JsonSerializerOptions { WriteIndented = true }));
        stream.Flush(true);
    }
    protected void Begin()
    {
        WriteState(StatePath);
        Started = true;
        Console.WriteLine($"Network recovery state: {Path.GetFullPath(StatePath)}");
    }
    protected void Save()
    {
        var temporary = StatePath + ".tmp.local.json";
        WriteState(temporary);
        File.Move(temporary, StatePath, true);
    }
    public abstract Task ApplyAsync();
    public abstract Task FinishAsync(bool succeeded);
    public virtual Task AfterStartAsync(string url, JsonNode mirror, JsonNode connection) => Task.CompletedTask;
}

abstract class PreparedNetwork : Network
{
    public override Task ApplyAsync()
    {
        Begin();
        Console.WriteLine("Using prepared account rules and trusted-workspace access; networking is unchanged");
        return Task.CompletedTask;
    }
    public override Task FinishAsync(bool succeeded)
    {
        if (Started)
        {
            State["status"] = succeeded ? "completed-network-unchanged" : "failed-network-unchanged";
            Save();
        }
        return Task.CompletedTask;
    }
}

sealed class SelectedNetwork : PreparedNetwork
{
    public override async Task PreflightAsync(JsonObject config, Api api, JsonNode account, JsonNode workspace, string scope)
    {
        await base.PreflightAsync(config, api, account, workspace, scope);
        ValidateSelected(config, account);
        if ((await api.Items($"{Arm}{scope}/networkSecurityPerimeterConfigurations?api-version={NspConfigVersion}")).Count > 0)
            throw Error("Use the dedicated Selected networks NSP entry point for an associated account");
        State["scenario"] = "selected-networks";
    }
}

sealed class SecuredNetwork : PreparedNetwork
{
    public override async Task PreflightAsync(JsonObject config, Api api, JsonNode account, JsonNode workspace, string scope)
    {
        await base.PreflightAsync(config, api, account, workspace, scope);
        ValidatePrivate(config, account, "SecuredByPerimeter");
        if ((await api.Items($"{Arm}{scope}/networkSecurityPerimeterConfigurations?api-version={NspConfigVersion}")).Count > 0)
            throw Error("This SecuredByPerimeter scenario requires no NSP association");
        State["scenario"] = "secured-no-association";
    }
}

sealed class NspNetwork : Network
{
    readonly string mode;
    readonly bool selected;
    readonly bool privateEndpoint;
    readonly string? fabricAccess;
    string[] serviceTags = [];
    string nspId = "", profileId = "", nspUrl = "", profileUrl = "", configUrl = "", associationId = "", associationUrl = "";
    JsonNode? nsp, profile;
    bool reuse, createdAssociation;

    public NspNetwork(string accessMode, bool selectedNetworks = false, bool privateEndpoint = false, string? fabricAccess = null)
    {
        if (accessMode is not ("Learning" or "Enforced")) throw Error("NSP mode must be Learning (Transition) or Enforced");
        if ((selectedNetworks ? 1 : 0) + (privateEndpoint ? 1 : 0) + (fabricAccess is null ? 0 : 1) > 1)
            throw Error("Select exactly one prepared account network configuration");
        if (fabricAccess is not (null or "Disabled" or "SecuredByPerimeter")) throw Error("Invalid prepared Fabric NSP account mode");
        mode = accessMode;
        selected = selectedNetworks;
        this.privateEndpoint = privateEndpoint;
        this.fabricAccess = fabricAccess;
    }

    public override async Task PreflightAsync(JsonObject config, Api api, JsonNode account, JsonNode workspace, string scope)
    {
        await base.PreflightAsync(config, api, account, workspace, scope);
        var properties = account["properties"] ?? throw Error("Account properties missing");
        if (selected) ValidateSelected(config, account);
        else if (fabricAccess is not null)
        {
            ValidatePrivate(config, account, fabricAccess);
            var location = Region(GetString(account["location"]));
            var available = (await api.Items($"{Arm}/subscriptions/{GetString(config["subscriptionId"])}/providers/Microsoft.Network/locations/{location}/nspServiceTags?api-version={NetworkVersion}"))
                .SelectMany(item => GetArray(item["serviceTags"])).Select(GetString).ToArray();
            serviceTags = new[] { $"DataFactory.{location}", "PowerQueryOnline", $"PowerBI.{location}" }
                .Select(requested => available.FirstOrDefault(tag => Equal(tag, requested))
                    ?? throw Error($"Required NSP service tag is unavailable: {requested}")).ToArray();
        }
        else if (privateEndpoint) ValidatePrivate(config, account);
        else if (GetString(properties["publicNetworkAccess"]) is not ("" or "Enabled")
            || properties["isVirtualNetworkFilterEnabled"]?.GetValue<bool>() == true
            || GetArray(properties["ipRules"]).Count > 0)
            throw Error("This NSP scenario requires Public access: All networks");
        foreach (var key in new[] { "nspResourceGroup", "nspName", "nspProfileName" })
            if (string.IsNullOrWhiteSpace(GetString(config[key]))) throw Error($"{key} must not be empty");
        var group = $"/subscriptions/{GetString(config["subscriptionId"])}/resourceGroups/{Encode(GetString(config["nspResourceGroup"]))}";
        await api.Call("GET", $"{Arm}{group}?api-version=2021-04-01");
        nspId = $"{group}/providers/Microsoft.Network/networkSecurityPerimeters/{Encode(GetString(config["nspName"]))}";
        profileId = nspId + "/profiles/" + Encode(GetString(config["nspProfileName"]));
        nspUrl = $"{Arm}{nspId}?api-version={NetworkVersion}";
        profileUrl = $"{Arm}{profileId}?api-version={NetworkVersion}";
        configUrl = $"{Arm}{scope}/networkSecurityPerimeterConfigurations?api-version={NspConfigVersion}";
        nsp = await OptionalAsync(api, nspUrl);
        if (nsp is not null && Region(GetString(nsp["location"])) != Region(GetString(account["location"])))
            throw Error("Existing NSP is in a different region");
        profile = nsp is null ? null : await OptionalAsync(api, profileUrl);
        if (profile is not null && !RulesMatch(await api.Items($"{Arm}{profileId}/accessRules?api-version={NetworkVersion}")))
            throw Error("Existing NSP profile does not match the scenario policy; existing rules will not be changed");
        var configurations = await api.Items(configUrl);
        reuse = configurations.Count > 0;
        if (reuse && (configurations.Count != 1 || !Matches(configurations[0])))
            throw Error("Existing NSP association differs from the requested profile/mode; nothing was changed");
        var name = reuse ? GetString(configurations[0]["properties"]?["resourceAssociation"]?["name"]) : NewId();
        associationId = nspId + "/resourceAssociations/" + Encode(name);
        associationUrl = $"{Arm}{associationId}?api-version={NetworkVersion}";
        State["scenario"] = "nsp";
        State["accessMode"] = mode;
        State["nspId"] = nspId;
        State["profileId"] = profileId;
        State["associationId"] = associationId;
        State["reusedAssociation"] = reuse;
        State["serviceTags"] = JsonSerializer.SerializeToNode(serviceTags);
    }

    bool RulesMatch(IEnumerable<JsonNode?> rules)
    {
        var entries = rules.ToArray();
        if (serviceTags.Length == 0) return entries.Length == 0;
        if (entries.Length != serviceTags.Length) return false;
        var actual = new List<string>();
        foreach (var rule in entries)
        {
            var p = rule?["properties"] ?? rule ?? throw Error("Invalid NSP rule");
            if (GetString(p["direction"]) != "Inbound" || GetArray(p["serviceTags"]).Count != 1
                || new[] { "addressPrefixes", "subscriptions", "fullyQualifiedDomainNames", "networkSecurityPerimeters", "emailAddresses", "phoneNumbers" }
                    .Any(key => GetArray(p[key]).Count > 0)) return false;
            actual.Add(GetString(GetArray(p["serviceTags"])[0]).ToLowerInvariant());
        }
        return actual.Order(StringComparer.Ordinal).SequenceEqual(serviceTags.Select(tag => tag.ToLowerInvariant()).Order(StringComparer.Ordinal));
    }

    bool Matches(JsonNode configuration)
    {
        var p = configuration["properties"] ?? throw Error("NSP configuration properties missing");
        return GetString(p["provisioningState"]) == "Succeeded"
            && Equal(GetString(p["networkSecurityPerimeter"]?["id"]), nspId)
            && Equal(GetString(p["profile"]?["name"]), GetString(Configuration["nspProfileName"]))
            && RulesMatch(GetArray(p["profile"]?["accessRules"]))
            && GetString(p["resourceAssociation"]?["accessMode"]) == mode;
    }

    public override async Task ApplyAsync()
    {
        Begin();
        if (fabricAccess is not null)
        {
            ValidatePrivate(Configuration, await Api.Call("GET", AccountUrl), fabricAccess);
            var current = await OptionalAsync(Api, profileUrl);
            if ((current is null) != (profile is null)
                || (current is not null && !RulesMatch(await Api.Items($"{Arm}{profileId}/accessRules?api-version={NetworkVersion}"))))
                throw Error("NSP profile changed after preflight; nothing was overwritten");
        }
        if (reuse)
        {
            Console.WriteLine($"Reusing NSP association: {associationId}");
            return;
        }
        if (nsp is null)
        {
            await Api.Call("PUT", nspUrl, new { location = GetString(Account["location"]), properties = new { } });
            Console.WriteLine($"NSP retained: {nspId}");
        }
        if (profile is null)
        {
            await Api.Call("PUT", profileUrl, new { properties = new { } });
            for (var index = 0; index < serviceTags.Length; index++)
            {
                var url = $"{Arm}{profileId}/accessRules/fabric-{index + 1}?api-version={NetworkVersion}";
                if (await OptionalAsync(Api, url) is not null) throw Error("NSP rule appeared concurrently; refusing overwrite");
                await Api.Call("PUT", url, new { properties = new { direction = "Inbound", serviceTags = new[] { serviceTags[index] } } });
            }
            if (serviceTags.Length > 0 && !RulesMatch(await Api.Items($"{Arm}{profileId}/accessRules?api-version={NetworkVersion}")))
                throw Error("Created Fabric NSP rules could not be verified");
        }
        if ((await Api.Items(configUrl)).Count > 0 || await OptionalAsync(Api, associationUrl) is not null)
            throw Error("NSP association changed after preflight; refusing to overwrite it");
        createdAssociation = true;
        State["status"] = "creating-association";
        Save();
        await Api.Call("PUT", associationUrl, new { properties = new
        {
            accessMode = mode, privateLinkResource = new { id = Scope }, profile = new { id = profileId },
        } });
        for (var i = 0; i < 180; i++)
        {
            var configurations = await Api.Items(configUrl);
            if (configurations.Count == 1 && Matches(configurations[0]))
            {
                State["status"] = "association-ready";
                Save();
                Console.WriteLine($"NSP association active: {associationId} ({mode})");
                return;
            }
            await Task.Delay(10000);
        }
        throw Error("Cosmos NSP configuration did not synchronize");
    }

    public override async Task FinishAsync(bool succeeded)
    {
        if (!Started) return;
        if (!succeeded && createdAssociation)
        {
            var association = await OptionalAsync(Api, associationUrl);
            if (association is not null)
            {
                var p = association["properties"] ?? throw Error("Association properties missing");
                if (!Equal(GetString(p["privateLinkResource"]?["id"]), Scope)
                    || !Equal(GetString(p["profile"]?["id"]), profileId) || GetString(p["accessMode"]) != mode)
                    throw Error("Created association changed concurrently; manual recovery required");
                await Api.Call("DELETE", associationUrl);
            }
            var removed = false;
            for (var i = 0; i < 180; i++)
            {
                if (!(await Api.Items(configUrl)).Any(c =>
                    Equal(GetString(c["properties"]?["networkSecurityPerimeter"]?["id"]), nspId)
                    && GetString(c["properties"]?["resourceAssociation"]?["name"]) == associationId.Split('/')[^1]))
                {
                    removed = true;
                    break;
                }
                await Task.Delay(10000);
            }
            if (!removed) throw Error("NSP rollback could not be verified; use the saved recovery state");
            Console.WriteLine("Removed only this run's NSP association; other created resources were retained");
        }
        State["status"] = succeeded ? "configured" : "failed-association-restored";
        Save();
    }
}

sealed class FirewallNetwork : Network
{
    JsonObject original = [], temporary = [];
    string trusted = "";
    bool changed, restored;

    public override async Task PreflightAsync(JsonObject config, Api api, JsonNode account, JsonNode workspace, string scope)
    {
        await base.PreflightAsync(config, api, account, workspace, scope);
        var properties = account["properties"] ?? throw Error("Account properties missing");
        if (GetString(properties["publicNetworkAccess"]) != "Disabled")
            throw Error("This scenario requires public access Disabled with an approved private endpoint");
        if (!GetArray(properties["privateEndpointConnections"]).Any(p =>
            GetString(p?["properties"]?["privateLinkServiceConnectionState"]?["status"]) == "Approved"))
            throw Error("An approved Cosmos private endpoint is required");
        if (!Guid.TryParse(GetString(config["tenantId"]), out _)) throw Error("tenantId must be a GUID");
        if ((await api.Items($"{Arm}{scope}/networkSecurityPerimeterConfigurations?api-version={NspConfigVersion}")).Count > 0)
            throw Error("This temporary-firewall scenario does not support an NSP association");
        original = new JsonObject
        {
            ["publicNetworkAccess"] = "Disabled",
            ["ipRules"] = GetArray(properties["ipRules"]).DeepClone(),
            ["isVirtualNetworkFilterEnabled"] = properties["isVirtualNetworkFilterEnabled"]?.GetValue<bool>() == true,
            ["virtualNetworkRules"] = GetArray(properties["virtualNetworkRules"]).DeepClone(),
        };
        State["scenario"] = "private-endpoint-firewall";
        State["networkBefore"] = original.DeepClone();
        var url = $"{Arm}/subscriptions/{GetString(config["subscriptionId"])}/providers/Microsoft.Network/locations/{Region(GetString(account["location"]))}/serviceTags?api-version=2024-05-01";
        var tags = GetArray((await api.Call("GET", url))["values"]);
        var prefixes = new HashSet<string>(StringComparer.Ordinal);
        foreach (var service in new[] { "DataFactory", "PowerBI", "PowerPlatformInfra", "PowerQueryOnline" })
        {
            var matches = tags.Where(tag => service == "PowerQueryOnline"
                ? GetString(tag?["name"]) == service
                : GetString(tag?["properties"]?["systemService"]) == service
                    && Region(GetString(tag?["properties"]?["region"])) == Region(GetString(account["location"])));
            var addresses = new HashSet<string>(StringComparer.Ordinal);
            foreach (var tag in matches)
            foreach (var value in GetArray(tag?["properties"]?["addressPrefixes"]))
            {
                var parts = GetString(value).Split('/');
                if (!IPAddress.TryParse(parts[0], out var address)) throw Error("Invalid service-tag address");
                if (address.AddressFamily == AddressFamily.InterNetworkV6) continue;
                if (parts.Length > 2 || !int.TryParse(parts.Length == 1 ? "32" : parts[1], out var bits) || bits is < 1 or > 32)
                    throw Error("Invalid or overly broad IPv4 service-tag prefix");
                addresses.Add($"{address}/{bits}");
            }
            if (addresses.Count == 0) throw Error($"No scoped IPv4 service-tag prefixes found for {service}");
            prefixes.UnionWith(addresses);
        }
        temporary = original.DeepClone().AsObject();
        temporary["publicNetworkAccess"] = "Enabled";
        var rules = new JsonArray();
        foreach (var prefix in prefixes.Order(StringComparer.Ordinal)) rules.Add(new JsonObject { ["ipAddressOrRange"] = prefix });
        temporary["ipRules"] = rules;
        trusted = $"/tenants/{GetString(config["tenantId"])}/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{GetString(config["workspaceId"])}";
    }

    public override async Task ApplyAsync()
    {
        Begin();
        var properties = (await Api.Call("GET", AccountUrl))["properties"] ?? throw Error("Account properties missing");
        if (!MatchesFields(properties, original)) throw Error("Account networking changed after preflight; refusing temporary access");
        var capabilities = GetArray(properties["capabilities"]).DeepClone().AsArray();
        var resources = GetArray(properties["networkAclBypassResourceIds"]).DeepClone().AsArray();
        if (!capabilities.Any(c => GetString(c?["name"]) == "EnableFabricNetworkAclBypass"))
            capabilities.Add(new JsonObject { ["name"] = "EnableFabricNetworkAclBypass" });
        if (!resources.Any(r => Equal(GetString(r), trusted))) resources.Add(trusted);
        var trust = new JsonObject
        {
            ["capabilities"] = capabilities, ["networkAclBypass"] = "AzureServices", ["networkAclBypassResourceIds"] = resources,
        };
        if (!MatchesFields(properties, trust))
        {
            await Api.Call("PATCH", AccountUrl, new { properties = trust });
            await WaitAccountAsync(Api, AccountUrl, trust);
        }
        changed = true;
        State["status"] = "temporary-firewall";
        State["temporaryNetwork"] = temporary.DeepClone();
        Save();
        await Api.Call("PATCH", AccountUrl, new { properties = temporary });
        await WaitAccountAsync(Api, AccountUrl, temporary);
    }

    async Task RestoreAsync()
    {
        if (!changed || restored) return;
        var properties = (await Api.Call("GET", AccountUrl))["properties"] ?? throw Error("Account properties missing");
        if (!MatchesFields(properties, original))
        {
            if (!MatchesFields(properties, temporary))
                throw Error("Account networking changed concurrently; use the recovery file instead of overwriting it");
            await Api.Call("PATCH", AccountUrl, new { properties = original });
        }
        await WaitAccountAsync(Api, AccountUrl, original);
        restored = true;
        State["status"] = "firewall-restored";
        Save();
        Console.WriteLine("Original public access and firewall rules restored; trusted-workspace access retained");
    }

    public override async Task AfterStartAsync(string url, JsonNode mirror, JsonNode connection)
    {
        await RestoreAsync();
        await Api.Call("POST", url + "/stopMirroring");
        var stopped = false;
        for (var i = 0; i < 120; i++)
        {
            var status = GetString((await Api.Call("POST", url + "/getMirroringStatus"))["status"]);
            if (status == "Stopped") { stopped = true; break; }
            if (status == "Failed") throw Error("Mirror failed while stopping after firewall restoration");
            await Task.Delay(5000);
        }
        if (!stopped) throw Error("Mirror did not stop after firewall restoration");
        await StartAndMonitorAsync(Api, url, mirror, connection);
    }

    public override async Task FinishAsync(bool succeeded)
    {
        if (!Started) return;
        await RestoreAsync();
        State["status"] = succeeded ? "completed-firewall-restored" : "failed-firewall-restored";
        Save();
    }
}
