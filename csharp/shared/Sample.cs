using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

static class Sample
{
    public const string Arm = "https://management.azure.com";
    public const string ArmApiVersion = "2024-11-15";
    public static string GetString(JsonNode? node) => node?.GetValue<string>() ?? "";
    public static JsonArray GetArray(JsonNode? node) => node?.AsArray() ?? [];
    public static string NewId() => Guid.NewGuid().ToString();
    public static string Encode(string text) => Uri.EscapeDataString(text);
    public static InvalidOperationException Error(string message) => new(message);

    public static (JsonObject Config, string[] Containers, string FabricApiBase) LoadConfiguration(
        string path, string[] requiredFields, string[] guidFields
    )
    {
        // Validate local inputs before acquiring tokens or modifying Azure/Fabric resources.
        var config =
            JsonNode.Parse(File.ReadAllText(path))?.AsObject() ?? throw Error("Invalid config");
        foreach (var key in requiredFields)
        {
            if (string.IsNullOrWhiteSpace(GetString(config[key])))
                throw Error($"{key} must be a nonempty string");
        }
        foreach (var key in guidFields)
        {
            if (GetString(config[key]) != "" && !Guid.TryParse(GetString(config[key]), out _))
                throw Error($"{key} must be a GUID");
        }

        if (!Regex.IsMatch(GetString(config["accountName"]), "^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$"))
        {
            throw Error("Invalid accountName");
        }

        config["containers"] ??= new JsonArray();
        var containers = GetArray(config["containers"]).Select(GetString).ToArray();
        if (
            containers.Any(string.IsNullOrWhiteSpace)
            || containers.Distinct().Count() != containers.Length
        )
        {
            throw Error("containers must be unique nonempty names");
        }

        var baseUrl = GetString(config["fabricApiBase"]);
        if (baseUrl == "")
        {
            baseUrl = "https://api.fabric.microsoft.com/v1";
        }

        var uri = new Uri(baseUrl);
        if (
            uri.Scheme != "https"
            || uri.AbsolutePath != "/v1"
            || uri.Query != ""
            || uri.Fragment != ""
            || uri.UserInfo != ""
            || uri.Port != 443
            || !(
                uri.Host.EndsWith(".fabric.microsoft.com", StringComparison.OrdinalIgnoreCase)
                || uri.Host.EndsWith(".analysis.windows.net", StringComparison.OrdinalIgnoreCase)
            )
        )
        {
            throw Error("Invalid fabricApiBase");
        }
        return (config, containers, baseUrl);
    }

    public static JsonObject BuildMirrorBody(JsonObject config, string[] containers, string connectionId)
    {
        var properties = new JsonObject
        {
            ["source"] = System.Text.Json.JsonSerializer.SerializeToNode(
                new
                {
                    type = "CosmosDb",
                    typeProperties = new
                    {
                        connection = connectionId,
                        database = GetString(config["database"]),
                    },
                }
            ),
            ["target"] = System.Text.Json.JsonSerializer.SerializeToNode(
                new
                {
                    type = "MountedRelationalDatabase",
                    typeProperties = new { defaultSchema = "dbo", format = "Delta" },
                }
            ),
        };
        // Omitting mountedTables selects the entire database, not a default container.
        if (containers.Length > 0)
        {
            properties["mountedTables"] = System.Text.Json.JsonSerializer.SerializeToNode(
                containers.Select(name => new
                {
                    source = new { typeProperties = new { schemaName = "dbo", tableName = name } },
                })
            );
        }

        // Fabric expects source/target settings and item metadata as Base64 JSON parts.
        object Part(string name, object data) =>
            new
            {
                path = name,
                payloadType = "InlineBase64",
                payload = Convert.ToBase64String(
                    Encoding.UTF8.GetBytes(System.Text.Json.JsonSerializer.Serialize(data))
                ),
            };
        var platform = new JsonObject
        {
            ["$schema"] =
                "https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json",
            ["metadata"] = new JsonObject
            {
                ["type"] = "MirroredDatabase",
                ["displayName"] = GetString(config["mirrorName"]),
            },
            ["config"] = new JsonObject { ["version"] = "2.0", ["logicalId"] = NewId() },
        };
        var body = System
            .Text.Json.JsonSerializer.SerializeToNode(
                new
                {
                    displayName = GetString(config["mirrorName"]),
                    definition = new
                    {
                        parts = new[]
                        {
                            Part("mirroring.json", new { properties }),
                            Part(".platform", platform),
                        },
                    },
                }
            )!
            .AsObject();
        if (GetString(config["folderId"]) != "")
        {
            body["folderId"] = GetString(config["folderId"]);
        }
        return body;
    }

    public static async Task StartAndMonitorAsync(
        Api api,
        string mirrorUrl,
        JsonNode mirror,
        JsonNode? connection = null
    )
    {
        // Retry only the known initializing response; leave other startup failures visible.
        var started = false;
        for (var i = 0; i < 60; i++)
        {
            try
            {
                await api.Call("POST", mirrorUrl + "/startMirroring");
                started = true;
                break;
            }
            catch (ApiException e)
                when (e.Status == 400 && e.Body.Contains("Initializing", StringComparison.Ordinal))
            {
                await Task.Delay(5000);
            }
        }

        if (!started)
        {
            throw Error("Mirror initialization timed out");
        }

        // Running confirms startup; per-table metrics indicate whether data has arrived.
        for (var i = 0; i < 60; i++)
        {
            var state = await api.Call("POST", mirrorUrl + "/getMirroringStatus");
            if (GetString(state["status"]) == "Running")
            {
                var result = new JsonObject
                {
                    ["mirrorId"] = GetString(mirror["id"]),
                    ["status"] = "Running",
                    ["tables"] = await api.Call("POST", mirrorUrl + "/getTablesMirroringStatus"),
                };
                if (connection != null)
                    result["connectionId"] = GetString(connection["id"]);
                Console.WriteLine(result.ToJsonString());
                Console.WriteLine("Inspect table metrics to confirm data arrival.");
                return;
            }

            if (GetString(state["status"]) is "Failed" or "Stopped")
            {
                throw Error(state.ToJsonString());
            }

            await Task.Delay(5000);
        }

        throw Error("Mirroring not Running after five minutes");
    }
}
