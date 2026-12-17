using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json.Nodes;

sealed class ApiException(int status, string body)
    : InvalidOperationException($"HTTP {status}: {body}")
{
    public int Status { get; } = status;
    public string Body { get; } = body;
}

sealed class Api(string baseUrl) : IDisposable
{
    readonly HttpClient client = new(new HttpClientHandler { AllowAutoRedirect = false })
    {
        Timeout = TimeSpan.FromSeconds(120),
    };
    readonly Dictionary<string, (string Value, DateTime Expires)> tokens = [];

    string Token(string resource)
    {
        // Cache CLI user tokens for setup; no source credentials are read from configuration.
        if (tokens.TryGetValue(resource, out var token) && token.Expires > DateTime.UtcNow)
        {
            return token.Value;
        }

        var command =
            $"az account get-access-token --resource {resource} --output json --only-show-errors";
        var start = OperatingSystem.IsWindows()
            ? new ProcessStartInfo("cmd.exe")
            : new ProcessStartInfo("/bin/sh");
        if (OperatingSystem.IsWindows())
        {
            start.ArgumentList.Add("/d");
            start.ArgumentList.Add("/c");
        }
        else
        {
            start.ArgumentList.Add("-c");
        }

        start.ArgumentList.Add(command); // resource is one of two constants, never configuration input.
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        using var process =
            Process.Start(start) ?? throw new InvalidOperationException("Cannot start Azure CLI");
        var output = process.StandardOutput.ReadToEndAsync();
        var error = process.StandardError.ReadToEndAsync();
        if (!process.WaitForExit(60000))
        {
            process.Kill(entireProcessTree: true);
            throw new InvalidOperationException("Azure CLI token request timed out");
        }

        if (process.ExitCode != 0)
        {
            throw new InvalidOperationException(
                "Token acquisition failed: " + error.GetAwaiter().GetResult()
            );
        }

        var value =
            JsonNode.Parse(output.GetAwaiter().GetResult())?["accessToken"]?.GetValue<string>()
            ?? throw new InvalidOperationException("Azure CLI returned no token");
        tokens[resource] = (value, DateTime.UtcNow.AddMinutes(4));
        return value;
    }

    public async Task<JsonNode> Call(string method, string url, object? body = null)
    {
        // Validate returned pagination/operation URLs too, before attaching a bearer token.
        var uri = new Uri(url);
        if (
            uri.Scheme != "https"
            || uri.Authority != new Uri(baseUrl).Authority
                && uri.Authority != "management.azure.com"
        )
        {
            throw new InvalidOperationException("Unexpected API host: " + url);
        }

        using var request = new HttpRequestMessage(new HttpMethod(method), url);
        request.Headers.Authorization = new AuthenticationHeaderValue(
            "Bearer",
            Token(
                uri.Host == "management.azure.com"
                    ? "https://management.azure.com"
                    : "https://api.fabric.microsoft.com"
            )
        );
        if (body != null)
        {
            request.Content = new StringContent(
                System.Text.Json.JsonSerializer.Serialize(body),
                Encoding.UTF8,
                "application/json"
            );
        }

        using var response = await client.SendAsync(request);
        var text = await response.Content.ReadAsStringAsync();
        if (!response.IsSuccessStatusCode)
        {
            throw new ApiException((int)response.StatusCode, text);
        }

        if (
            response.StatusCode == HttpStatusCode.Accepted
            && uri.Host == "management.azure.com"
            && method == "PATCH"
        )
        {
            return new JsonObject();
        }

        if (response.StatusCode == HttpStatusCode.Accepted)
        {
            var isArm = uri.Host == "management.azure.com";
            var header = isArm ? "Azure-AsyncOperation" : "Location";
            var location =
                response.Headers.TryGetValues(header, out var values) ? values.FirstOrDefault() : null;
            if (string.IsNullOrEmpty(location))
            {
                throw new InvalidOperationException($"202 omitted {header}");
            }
            var resultUrl = isArm ? url : location.TrimEnd('/') + "/result";
            for (var i = 0; i < 120; i++)
            {
                await Task.Delay(5000);
                var operation = await Call("GET", location);
                var status = operation["status"]?.GetValue<string>();
                if (status is "Failed" or "Canceled" or "Cancelled")
                {
                    throw new InvalidOperationException(operation.ToJsonString());
                }

                if (status == "Succeeded")
                {
                    if (isArm && method == "DELETE") return new JsonObject();
                    return await Call("GET", resultUrl);
                }
                if (string.IsNullOrEmpty(status))
                {
                    throw new InvalidOperationException("Operation response omitted status");
                }
            }

            throw new InvalidOperationException("Operation timed out");
        }

        return string.IsNullOrWhiteSpace(text) ? new JsonObject() : JsonNode.Parse(text)!;
    }

    public async Task<List<JsonNode>> Items(string url)
    {
        // Role, connection and mirror lists can span multiple pages.
        List<JsonNode> result = [];
        while (url != "")
        {
            var page = await Call("GET", url);
            result.AddRange(page["value"]!.AsArray().Select(v => v!));
            url = (page["continuationUri"] ?? page["nextLink"])?.GetValue<string>() ?? "";
        }

        return result;
    }

    public void Dispose() => client.Dispose();
}
