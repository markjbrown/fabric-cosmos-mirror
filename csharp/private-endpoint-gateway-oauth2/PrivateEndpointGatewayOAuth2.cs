using System.Text.Json.Nodes;
using static Sample;

try
{
    if (args.Length == 1 && args[0] is "--help" or "-h")
    {
        Console.WriteLine("Usage: --config <file> --step gateway|mirror [--check-only]");
        return;
    }
    await PrivateEndpointGatewayOAuth2.Run(args);
}
catch (Exception error)
    when (error
            is ArgumentException
                or InvalidOperationException
                or HttpRequestException
                or IOException
                or System.Text.Json.JsonException
                or TaskCanceledException
    )
{
    Console.Error.WriteLine($"ERROR: {error.Message}");
    Environment.ExitCode = 1;
}

static class PrivateEndpointGatewayOAuth2
{
    static bool EqualsIgnoreCase(string a, string b) =>
        string.Equals(a, b, StringComparison.OrdinalIgnoreCase);

    static string Region(string s) => s.Replace(" ", "").ToLowerInvariant();

    public static async Task Run(string[] args)
    {
        // Require an explicit step so gateway preparation cannot also create a mirror.
        var configIndex = Array.IndexOf(args, "--config");
        var stepIndex = Array.IndexOf(args, "--step");
        if (
            configIndex < 0
            || stepIndex < 0
            || configIndex + 1 >= args.Length
            || stepIndex + 1 >= args.Length
            || args[stepIndex + 1] is not ("gateway" or "mirror")
        )
        {
            throw Error(
                "Usage: --config <file> --step gateway|mirror [--check-only]"
            );
        }

        var remaining = args.Where(
                (_, i) =>
                    i != configIndex && i != configIndex + 1 && i != stepIndex && i != stepIndex + 1
            )
            .ToArray();
        if (remaining.Any(a => a != "--check-only") || remaining.Length > 1)
        {
            throw Error("Unknown or duplicate argument");
        }

        var checkOnly = remaining.Contains("--check-only");
        var step = args[stepIndex + 1];
        var (config, containers, baseUrl) = LoadConfiguration(args[configIndex + 1],
            ["subscriptionId", "tenantId", "resourceGroup", "accountName", "database", "workspaceId", "mirrorName",
             "vnetResourceGroup", "vnetName", "subnetName", "gatewayName"],
            ["subscriptionId", "tenantId", "workspaceId", "connectionId", "folderId"]);

        using var api = new Api(baseUrl);
        var scope =
            $"/subscriptions/{GetString(config["subscriptionId"])}/resourceGroups/{Encode(GetString(config["resourceGroup"]))}/providers/Microsoft.DocumentDB/databaseAccounts/{GetString(config["accountName"])}";
        var accountUrl = $"{Arm}{scope}?api-version={ArmApiVersion}";
        var providerUrl =
            $"{Arm}/subscriptions/{GetString(config["subscriptionId"])}/providers/Microsoft.PowerPlatform";
        var workspaceUrl = $"{baseUrl}/workspaces/{GetString(config["workspaceId"])}";
        // Both steps validate the existing source/network before any provider or account updates.
        var account = await api.Call("GET", accountUrl);
        var accountProperties = account["properties"] ?? throw Error("Missing account properties");
        var workspace = await api.Call("GET", workspaceUrl);
        var vnet = await api.Call(
            "GET",
            $"{Arm}/subscriptions/{GetString(config["subscriptionId"])}/resourceGroups/{Encode(GetString(config["vnetResourceGroup"]))}/providers/Microsoft.Network/virtualNetworks/{Encode(GetString(config["vnetName"]))}?api-version=2024-05-01"
        );
        if (
            GetString(account["kind"]) != "GlobalDocumentDB"
            || accountProperties["enableMultipleWriteLocations"]?.GetValue<bool>() == true
            || GetArray(accountProperties["capabilities"])
                .Any(v =>
                    new[]
                    {
                        "EnableCassandra",
                        "EnableGremlin",
                        "EnableTable",
                        "EnableMongo",
                    }.Contains(GetString(v?["name"]))
                )
        )
        {
            throw Error("A single-write-region Cosmos DB for NoSQL account is required");
        }

        if (GetString(accountProperties["publicNetworkAccess"]) != "Disabled")
        {
            throw Error(
                "This private-network sample requires publicNetworkAccess Disabled; it never changes that setting"
            );
        }

        // This isolated workflow requires backup and data permissions to be prepared beforehand.
        if (
            GetString(accountProperties["backupPolicy"]?["type"]) != "Continuous"
            || GetString(accountProperties["backupPolicy"]?["migrationState"]?["status"])
                is "InProgress"
                    or "Failed"
            || GetString(accountProperties["provisioningState"]) != "Succeeded"
        )
        {
            throw Error(
                "Enable continuous backup and wait for the account to be ready before using this sample"
            );
        }

        // Compare the Cosmos account hub, not a secondary read replica's region.
        var regions = new[]
        {
            GetString(account["location"]),
            GetString(workspace["capacityRegion"]),
            GetString(vnet["location"]),
        };
        if (
            GetString(workspace["capacityId"]) == ""
            || regions.Any(r => r == "")
            || regions.Select(Region).Distinct().Count() != 1
        )
        {
            throw Error("Cosmos hub, Fabric capacity, and gateway VNet must be in the same region");
        }

        var subnet = GetArray(vnet["properties"]?["subnets"])
            .FirstOrDefault(s =>
                EqualsIgnoreCase(GetString(s?["name"]), GetString(config["subnetName"]))
            );
        if (
            subnet == null
            || !GetArray(subnet["properties"]?["delegations"])
                .Any(d =>
                    GetString(d?["properties"]?["serviceName"])
                    == "Microsoft.PowerPlatform/vnetaccesslinks"
                )
        )
        {
            throw Error(
                "An existing subnet delegated to Microsoft.PowerPlatform/vnetaccesslinks is required"
            );
        }

        await api.Call(
            "GET",
            $"{Arm}{scope}/sqlDatabases/{Encode(GetString(config["database"]))}?api-version={ArmApiVersion}"
        );
        var available = await api.Items(
            $"{Arm}{scope}/sqlDatabases/{Encode(GetString(config["database"]))}/containers?api-version={ArmApiVersion}"
        );
        if (containers.Any(n => !available.Any(t => GetString(t["name"]) == n)))
        {
            throw Error("One or more selected containers do not exist");
        }

        // Bind a one-member gateway to the supplied delegated subnet and workspace capacity.
        var network = new JsonObject
        {
            ["subscriptionId"] = GetString(config["subscriptionId"]),
            ["resourceGroupName"] = GetString(config["vnetResourceGroup"]),
            ["virtualNetworkName"] = GetString(config["vnetName"]),
            ["subnetName"] = GetString(config["subnetName"]),
        };
        var expected = new
        {
            type = "VirtualNetwork",
            displayName = GetString(config["gatewayName"]),
            capacityId = GetString(workspace["capacityId"]),
            inactivityMinutesBeforeSleep = 30,
            numberOfMemberGateways = 1,
            virtualNetworkAzureResource = network,
        };
        // A name match is reusable only if gateway type, capacity and subnet match too.
        var gateways = (await api.Items(baseUrl + "/gateways"))
            .Where(g =>
                EqualsIgnoreCase(GetString(g["displayName"]), GetString(config["gatewayName"]))
            )
            .ToArray();
        if (gateways.Length > 1)
        {
            throw Error("Ambiguous gatewayName");
        }

        var gateway = gateways.FirstOrDefault();
        if (
            gateway != null
            && (
                GetString(gateway["type"]) != "VirtualNetwork"
                || !EqualsIgnoreCase(
                    GetString(gateway["capacityId"]),
                    GetString(workspace["capacityId"])
                )
                || network.Any(entry =>
                    !EqualsIgnoreCase(
                        GetString(gateway["virtualNetworkAzureResource"]?[entry.Key]),
                        GetString(entry.Value)
                    )
                )
            )
        )
        {
            throw Error("Existing gateway has a different type, capacity, or VNet/subnet");
        }

        // Fabric's trusted-workspace resource ID deliberately uses an all-zero subscription ID.
        var trusted =
            $"/tenants/{GetString(config["tenantId"])}/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{GetString(config["workspaceId"])}";
        var capabilities = GetArray(accountProperties["capabilities"]);
        var resources = GetArray(accountProperties["networkAclBypassResourceIds"])
            .Select(GetString)
            .ToList();
        var hasCapability = capabilities.Any(v =>
            GetString(v?["name"]) == "EnableFabricNetworkAclBypass"
        );
        var hasWorkspace = resources.Any(r => EqualsIgnoreCase(r, trusted));
        var configured =
            hasCapability
            && hasWorkspace
            && GetString(accountProperties["networkAclBypass"]) == "AzureServices";
        var provider = await api.Call("GET", providerUrl + "?api-version=2021-04-01");
        if (step == "gateway")
        {
            Console.WriteLine(
                $"Gateway: {(gateway == null ? "will create" : GetString(gateway["id"]))}; trusted access configured: {configured}"
            );
            if (checkOnly)
            {
                Console.WriteLine(
                    "CHECK ONLY: no changes made. OAuth2 connection creation remains manual."
                );
                return;
            }

            // Registration enables PowerPlatform to link the gateway into the delegated subnet.
            if (GetString(provider["registrationState"]) != "Registered")
            {
                await api.Call("POST", providerUrl + "/register?api-version=2021-04-01");
                var ready = false;
                for (var i = 0; i < 60; i++)
                {
                    if (
                        GetString(
                            (await api.Call("GET", providerUrl + "?api-version=2021-04-01"))[
                                "registrationState"
                            ]
                        ) == "Registered"
                    )
                    {
                        ready = true;
                        break;
                    }

                    await Task.Delay(5000);
                }

                if (!ready)
                {
                    throw Error("PowerPlatform provider registration timed out");
                }
            }

            // Preserve other capabilities/trusted workspaces; do not open public access or edit IP rules.
            if (!configured)
            {
                var updated = capabilities.DeepClone().AsArray();
                if (!hasCapability)
                {
                    updated.Add(new JsonObject { ["name"] = "EnableFabricNetworkAclBypass" });
                }

                if (!hasWorkspace)
                {
                    resources.Add(trusted);
                }

                await api.Call(
                    "PATCH",
                    accountUrl,
                    new
                    {
                        properties = new
                        {
                            capabilities = updated,
                            networkAclBypass = "AzureServices",
                            networkAclBypassResourceIds = resources,
                        },
                    }
                );
                var ready = false;
                for (var i = 0; i < 180; i++)
                {
                    var state = GetString(
                        (await api.Call("GET", accountUrl))["properties"]?["provisioningState"]
                    );
                    if (state == "Succeeded")
                    {
                        ready = true;
                        break;
                    }

                    if (state is "Failed" or "Canceled")
                    {
                        throw Error("Trusted-access account update failed");
                    }

                    await Task.Delay(10000);
                }

                if (!ready)
                {
                    throw Error("Trusted-access update timed out");
                }
            }

            // Hand off for manual OAuth2 sign-in: gateway creation does not create its connection.
            gateway ??= await api.Call("POST", baseUrl + "/gateways", expected);
            Console.WriteLine($"Gateway ID: {GetString(gateway["id"])} (retained).");
            Console.WriteLine(
                $"MANUAL STEP: In Fabric create an Azure Cosmos DB v2 connection on gateway '{GetString(config["gatewayName"])}' using OAuth 2.0 and endpoint {GetString(accountProperties["documentEndpoint"])}. Test/save it, set connectionId, then run --step mirror."
            );
            return;
        }

        // The mirror step only consumes prepared infrastructure; it never repairs networking.
        if (
            !configured
            || gateway == null
            || GetString(provider["registrationState"]) != "Registered"
        )
        {
            throw Error("Run --step gateway first to prepare trusted access and the gateway");
        }

        if (GetString(config["connectionId"]) == "")
        {
            throw Error(
                "Create the OAuth2 connection manually in Fabric and set connectionId first"
            );
        }

        // Validate the supplied ID against OAuth2 authentication, this gateway and this account.
        var connection = await api.Call(
            "GET",
            baseUrl + "/connections/" + GetString(config["connectionId"])
        );
        var host = GetString(connection["connectionDetails"]?["path"]);
        if (host.StartsWith('{'))
        {
            host = GetString(JsonNode.Parse(host)?["host"]);
        }

        if (
            GetString(connection["connectivityType"]) != "VirtualNetworkGateway"
            || !EqualsIgnoreCase(GetString(connection["gatewayId"]), GetString(gateway["id"]))
            || GetString(connection["credentialDetails"]?["credentialType"]) != "OAuth2"
            || GetString(connection["connectionDetails"]?["type"]) != "CosmosDB"
            || !EqualsIgnoreCase(
                host.TrimEnd('/'),
                GetString(accountProperties["documentEndpoint"]).TrimEnd('/')
            )
        )
        {
            throw Error("Connection must be OAuth2 / CosmosDB on this gateway and source account");
        }

        if (
            (await api.Items(workspaceUrl + "/mirroredDatabases")).Any(m =>
                EqualsIgnoreCase(GetString(m["displayName"]), GetString(config["mirrorName"]))
            )
        )
        {
            throw Error("Mirror already exists; choose a new mirrorName. Nothing was changed.");
        }

        if (checkOnly)
        {
            Console.WriteLine(
                "CHECK ONLY: gateway, trusted access and OAuth2 connection validated; no changes made."
            );
            return;
        }

        var body = BuildMirrorBody(config, containers, GetString(connection["id"]));
        var mirror = await api.Call("POST", workspaceUrl + "/mirroredDatabases", body);
        var url = workspaceUrl + "/mirroredDatabases/" + GetString(mirror["id"]);
        Console.WriteLine($"Mirror ID: {GetString(mirror["id"])} (retained on later failure)");
        await StartAndMonitorAsync(api, url, mirror);
    }

}
