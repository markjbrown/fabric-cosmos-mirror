using System.Text.Json.Nodes;
using static Sample;

static class WorkspaceIdentity
{
    public static async Task RunCommandAsync(string[] args, Network? network = null)
    {
        try
        {
            if (args.Length == 1 && args[0] is "--help" or "-h")
            {
                Console.WriteLine("Usage: --config <file> [--check-only]");
                return;
            }
            var index = Array.IndexOf(args, "--config");
            if (index < 0 || index + 1 >= args.Length)
                throw new ArgumentException("Usage: --config <file> [--check-only]");

            var remaining = args.Where((_, i) => i != index && i != index + 1).ToArray();
            if (remaining.Any(a => a != "--check-only") || remaining.Length > 1)
                throw new ArgumentException("Only --config <file> and --check-only are supported");
            await Run(args[index + 1], args.Contains("--check-only"), network);
        }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException
            or HttpRequestException or IOException or System.Text.Json.JsonException or TaskCanceledException)
        {
            Console.Error.WriteLine($"ERROR: {error.Message}");
            Environment.ExitCode = 1;
        }
    }
    static readonly string[] Actions =
    [
        "Microsoft.DocumentDB/databaseAccounts/readMetadata",
        "Microsoft.DocumentDB/databaseAccounts/readAnalytics",
    ];

    public static async Task Run(string path, bool checkOnly, Network? network = null)
    {
        var (config, containers, baseUrl) = LoadConfiguration(path,
            ["subscriptionId", "resourceGroup", "accountName", "database", "workspaceId", "mirrorName", "connectionName"],
            ["subscriptionId", "workspaceId", "workspaceIdentityId", "folderId"]);

        using var api = new Api(baseUrl);
        var scope =
            $"/subscriptions/{GetString(config["subscriptionId"])}/resourceGroups/{Encode(GetString(config["resourceGroup"]))}/providers/Microsoft.DocumentDB/databaseAccounts/{GetString(config["accountName"])}";
        var accountUrl = $"{Arm}{scope}?api-version={ArmApiVersion}";
        string Resource(string suffix) => $"{Arm}{scope}/{suffix}?api-version={ArmApiVersion}";
        var workspaceUrl = $"{baseUrl}/workspaces/{GetString(config["workspaceId"])}";
        // Complete source, workspace and name-conflict checks before backup/RBAC mutations.
        var account = await api.Call("GET", accountUrl);
        var accountProperties = account["properties"] ?? throw Error("Missing account properties");
        if (
            GetString(accountProperties["backupPolicy"]?["type"])
            is not ("Periodic" or "Continuous")
        )
        {
            throw Error("Cannot determine the account backup policy");
        }

        if (GetString(accountProperties["backupPolicy"]?["migrationState"]?["status"]) == "Failed")
        {
            throw Error(
                "Continuous backup migration failed; resolve it before running this sample"
            );
        }

        var workspace = await api.Call("GET", workspaceUrl);
        if (
            GetString(account["kind"]) != "GlobalDocumentDB"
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
            throw Error("Only Cosmos DB for NoSQL is supported");
        }

        if (accountProperties["enableMultipleWriteLocations"]?.GetValue<bool>() == true)
        {
            throw Error("Multi-region writes are not supported");
        }

        // Cosmos RBAC takes the workspace identity's object ID, not its application/client ID.
        var principal = GetString(workspace["workspaceIdentity"]?["servicePrincipalId"]);
        if (principal == "")
        {
            throw Error("Workspace has no identity; ask a Fabric workspace admin to create one");
        }

        if (
            GetString(config["workspaceIdentityId"]) != ""
            && !string.Equals(
                GetString(config["workspaceIdentityId"]),
                principal,
                StringComparison.OrdinalIgnoreCase
            )
        )
        {
            throw Error("workspaceIdentityId must match servicePrincipalId, not App ID");
        }

        var hub = GetString(account["location"]);
        var capacity = GetString(workspace["capacityRegion"]);
        if (hub == "" || capacity == "" || GetString(workspace["capacityId"]) == "")
        {
            throw Error("Cannot determine hub/capacity regions");
        }

        Console.WriteLine(
            $"Cosmos hub: {hub}; Fabric capacity: {capacity}; workspace identity: {principal}"
        );
        // Do not relax networking or silently substitute OAuth2 for Workspace Identity.
        if (network is not null)
        {
            await network.PreflightAsync(config, api, account, workspace, scope);
        }
        else if (
            (
                GetString(accountProperties["publicNetworkAccess"]) != ""
                && GetString(accountProperties["publicNetworkAccess"]) != "Enabled"
            )
            || accountProperties["isVirtualNetworkFilterEnabled"]?.GetValue<bool>() == true
            || GetArray(accountProperties["ipRules"]).Count > 0
        )
        {
            if (
                !string.Equals(
                    hub.Replace(" ", ""),
                    capacity.Replace(" ", ""),
                    StringComparison.OrdinalIgnoreCase
                )
            )
            {
                throw Error(
                    "Private networking requires matching Cosmos hub and Fabric capacity regions"
                );
            }

            throw Error(
                "Private-network region check passed, but VNet gateways rejected WorkspaceIdentity (DMTS_InvalidCredentialTypeError). Use the separate private-network/OAuth2 sample. Networking was not changed."
            );
        }

        await api.Call("GET", Resource("sqlDatabases/" + Encode(GetString(config["database"]))));
        var available = await api.Items(
            Resource("sqlDatabases/" + Encode(GetString(config["database"])) + "/containers")
        );
        foreach (var name in containers)
        {
            if (!available.Any(v => GetString(v["name"]) == name))
            {
                throw Error($"Container not found: {name}");
            }
        }

        var mirrors = await api.Items(workspaceUrl + "/mirroredDatabases");
        if (
            mirrors.Any(m =>
                string.Equals(
                    GetString(m["displayName"]),
                    GetString(config["mirrorName"]),
                    StringComparison.OrdinalIgnoreCase
                )
            )
        )
        {
            throw Error("Mirror already exists; choose a new mirrorName. Nothing was changed.");
        }

        var endpoint = GetString(accountProperties["documentEndpoint"]);
        // Name collisions are safe to reuse only when endpoint and authentication also match.
        var connections = (await api.Items(baseUrl + "/connections"))
            .Where(v =>
                string.Equals(
                    GetString(v["displayName"]),
                    GetString(config["connectionName"]),
                    StringComparison.OrdinalIgnoreCase
                )
            )
            .ToArray();
        if (connections.Length > 1)
        {
            throw Error("Ambiguous connectionName");
        }

        if (connections.Length == 1)
        {
            var existingConnection = connections[0];
            var details = existingConnection["connectionDetails"];
            var host = GetString(details?["path"]);
            if (host.StartsWith('{'))
            {
                host = GetString(JsonNode.Parse(host)?["host"]);
            }

            if (
                GetString(details?["type"]) != "CosmosDB"
                || GetString(existingConnection["connectivityType"]) != "ShareableCloud"
                || GetString(existingConnection["credentialDetails"]?["credentialType"])
                    != "WorkspaceIdentity"
                || !string.Equals(
                    host.TrimEnd('/'),
                    endpoint.TrimEnd('/'),
                    StringComparison.OrdinalIgnoreCase
                )
            )
            {
                throw Error("Existing connection has a different source or authentication type");
            }
        }

        // Reject incompatible existing roles instead of changing their permissions.
        var roleName = config["mirroringRoleName"] is null ? "FabricMirroringRole" : GetString(config["mirroringRoleName"]);
        if (string.IsNullOrWhiteSpace(roleName)) throw Error("mirroringRoleName must not be empty");
        var roles = (await api.Items(Resource("sqlRoleDefinitions")))
            .Where(v => GetString(v["properties"]?["roleName"]) == roleName)
            .ToArray();
        if (roles.Length > 1)
        {
            throw Error("Ambiguous FabricMirroringRole");
        }

        if (roles.Length == 1)
        {
            var actions = GetArray(roles[0]["properties"]?["permissions"])
                .SelectMany(v => GetArray(v?["dataActions"]))
                .Select(GetString)
                .ToArray();
            if (
                !Actions.All(actions.Contains)
                || GetArray(roles[0]["properties"]?["permissions"])
                    .Any(v => GetArray(v?["notDataActions"]).Count > 0)
            )
            {
                throw Error(
                    "Existing FabricMirroringRole is missing required actions or has exclusions"
                );
            }

            if (
                !GetArray(roles[0]["properties"]?["assignableScopes"])
                    .Select(GetString)
                    .Any(s =>
                        s == "/" || string.Equals(s, scope, StringComparison.OrdinalIgnoreCase)
                    )
            )
            {
                throw Error("Existing FabricMirroringRole cannot be assigned at account scope");
            }
        }

        var assignments = await api.Items(Resource("sqlRoleAssignments"));
        Console.WriteLine(
            $"Continuous backup: {GetString(accountProperties["backupPolicy"]?["type"])}; mirroring role present: {roles.Length == 1}"
        );
        // Nothing above this boundary changes resources; check-only exits here.
        if (checkOnly)
        {
            Console.WriteLine("CHECK ONLY: no changes made.");
            return;
        }

        await EnsureContinuousBackupAsync(api, accountUrl, accountProperties);

        var roleId =
            roles.Length == 1
                ? GetString(roles[0]["id"])
                : GetString(
                    (
                        await api.Call(
                            "PUT",
                            Resource("sqlRoleDefinitions/" + NewId()),
                            new
                            {
                                properties = new
                                {
                                    roleName,
                                    type = "CustomRole",
                                    assignableScopes = new[] { scope },
                                    permissions = new[] { new { dataActions = Actions } },
                                },
                            }
                        )
                    )["id"]
                );
        // Assign the tested data-plane roles to the workspace identity, not the signed-in user.
        foreach (
            var roleDefinitionId in new[]
            {
                roleId,
                $"{scope}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002",
            }
        )
        {
            if (
                !assignments.Any(a =>
                    string.Equals(
                        GetString(a["properties"]?["principalId"]),
                        principal,
                        StringComparison.OrdinalIgnoreCase
                    )
                    && string.Equals(
                        GetString(a["properties"]?["roleDefinitionId"]),
                        roleDefinitionId,
                        StringComparison.OrdinalIgnoreCase
                    )
                    && string.Equals(
                        GetString(a["properties"]?["scope"]),
                        scope,
                        StringComparison.OrdinalIgnoreCase
                    )
                )
            )
            {
                await api.Call(
                    "PUT",
                    Resource("sqlRoleAssignments/" + NewId()),
                    new
                    {
                        properties = new
                        {
                            principalId = principal,
                            roleDefinitionId = roleDefinitionId,
                            scope,
                        },
                    }
                );
            }
        }

        Console.WriteLine("RBAC configured; new assignments can take minutes to propagate.");
        var succeeded = false;
        try
        {
            if (network is not null) await network.ApplyAsync();
            await CreateAndStartAsync(api, config, containers, baseUrl, workspaceUrl, endpoint, connections, network);
            succeeded = true;
        }
        finally
        {
            if (network is not null) await network.FinishAsync(succeeded);
        }
    }

    static async Task CreateAndStartAsync(
        Api api, JsonObject config, string[] containers, string baseUrl, string workspaceUrl,
        string endpoint, JsonNode[] connections, Network? network)
    {
        var connection =
            connections.FirstOrDefault()
            ?? await api.Call(
                "POST",
                baseUrl + "/connections",
                new
                {
                    connectivityType = "ShareableCloud",
                    displayName = GetString(config["connectionName"]),
                    connectionDetails = new
                    {
                        type = "CosmosDB",
                        creationMethod = "CosmosDB.Contents",
                        parameters = new[]
                        {
                            new
                            {
                                dataType = "Text",
                                name = "host",
                                value = endpoint,
                            },
                        },
                    },
                    privacyLevel = "Organizational",
                    allowUsageInUserControlledCode = true,
                    credentialDetails = new
                    {
                        singleSignOnType = "None",
                        connectionEncryption = "NotEncrypted",
                        skipTestConnection = false,
                        credentials = new { credentialType = "WorkspaceIdentity" },
                    },
                }
            );
        Console.WriteLine(
            $"Connection ID: {GetString(connection["id"])} (retained on later failure)"
        );
        var body = BuildMirrorBody(config, containers, GetString(connection["id"]));
        var mirror = await api.Call("POST", workspaceUrl + "/mirroredDatabases", body);
        var mirrorUrl = workspaceUrl + "/mirroredDatabases/" + GetString(mirror["id"]);
        Console.WriteLine($"Mirror ID: {GetString(mirror["id"])} (retained on startup failure)");
        await StartAndMonitorAsync(api, mirrorUrl, mirror, connection);
        if (network is not null) await network.AfterStartAsync(mirrorUrl, mirror, connection);
    }

    static async Task EnsureContinuousBackupAsync(
        Api api,
        string accountUrl,
        JsonNode accountProperties
    )
    {
        // Preserve existing continuous retention and wait for any migration already underway.
        if (
            GetString(accountProperties["backupPolicy"]?["type"]) != "Continuous"
            && GetString(accountProperties["backupPolicy"]?["migrationState"]?["status"])
                != "InProgress"
        )
        {
            Console.WriteLine(
                "Enabling Continuous7Days. Migration cannot be reversed to periodic backup."
            );
            await api.Call(
                "PATCH",
                accountUrl,
                new
                {
                    properties = new
                    {
                        backupPolicy = new
                        {
                            type = "Continuous",
                            continuousModeProperties = new { tier = "Continuous7Days" },
                        },
                    },
                }
            );
        }

        var ready = false;
        for (var i = 0; i < 180; i++)
        {
            accountProperties = (await api.Call("GET", accountUrl))["properties"]!;
            var migration = GetString(
                accountProperties["backupPolicy"]?["migrationState"]?["status"]
            );
            if (
                GetString(accountProperties["provisioningState"]) is "Failed" or "Canceled"
                || migration == "Failed"
            )
            {
                throw Error("Account/backup update failed");
            }

            if (
                GetString(accountProperties["backupPolicy"]?["type"]) == "Continuous"
                && migration != "InProgress"
                && GetString(accountProperties["provisioningState"]) == "Succeeded"
            )
            {
                ready = true;
                break;
            }

            await Task.Delay(10000);
        }

        if (!ready)
        {
            throw Error("Continuous backup not ready after 30 minutes");
        }
    }

}
