# C#

.NET 10 SDK and Azure CLI are required. Read the [shared setup and limitations](../README.md):
normal runs can permanently enable continuous backup and add RBAC assignments.

Copy and edit [mirror.example.json](../mirror.example.json) as `mirror.local.json`.
Sign in to the correct tenant with Azure CLI. From the repository root, run
`dotnet run --project csharp/public-workspace-identity -- --config mirror.local.json --check-only`.
Remove `--check-only` only when ready to create resources.

Uses Azure CLI user tokens and `HttpClient`, with no NuGet dependencies.
Use `containers: []` for the whole database. OAuth2 source connections and private
gateway connection creation are not supported by the public sample. It does not change networking.

[PublicWorkspaceIdentity.cs](public-workspace-identity/PublicWorkspaceIdentity.cs)
selects the public workflow in [WorkspaceIdentity.cs](shared/WorkspaceIdentity.cs).
[Sample.cs](shared/Sample.cs) shares configuration
validation, mirror definitions, and startup monitoring.
[Api.cs](shared/Api.cs) shares token acquisition, REST calls, and operation polling.

For the **separate private-endpoint/gateway/OAuth2 workflow**, run
`dotnet run --project csharp/private-endpoint-gateway-oauth2 -- --config private-network.local.json --step gateway --check-only`.
Its source is [PrivateEndpointGatewayOAuth2.cs](private-endpoint-gateway-oauth2/PrivateEndpointGatewayOAuth2.cs). See the
[two-step instructions](../docs/private-network.md).

Each scenario is an independent executable project that includes the common
sources from `shared`. Building one does not compile or dispatch to the other.

## Additional Workspace Identity scenarios

Copy [nsp.example.json](../nsp.example.json) or
[private-firewall.example.json](../private-firewall.example.json) to an ignored
local config. Read the [networking behavior and recovery guide](../docs/workspace-identity-networking.md).
From the repository root:

| Scenario | Preflight command |
| --- | --- |
| [NSP Transition](nsp-transition-workspace-identity/NspTransitionWorkspaceIdentity.cs) | `dotnet run --project csharp/nsp-transition-workspace-identity -- --config nsp.local.json --check-only` |
| [NSP Enforced](nsp-enforced-workspace-identity/NspEnforcedWorkspaceIdentity.cs) | `dotnet run --project csharp/nsp-enforced-workspace-identity -- --config nsp.local.json --check-only` |
| [Private Endpoint / temporary firewall](private-endpoint-firewall-workspace-identity/PrivateEndpointFirewallWorkspaceIdentity.cs) | `dotnet run --project csharp/private-endpoint-firewall-workspace-identity -- --config private-firewall.local.json --check-only` |

Remove `--check-only` to run. Use unique mirror names and recovery files per run.
[Network.cs](shared/Network.cs) keeps successful NSP associations in place and
restores temporary firewall rules. Each new project can be built separately.

## Prepared Selected networks

Use [selected-networks.example.json](../selected-networks.example.json) and the
[network prerequisites](../docs/workspace-identity-networking.md#prepared-selected-networks).
From the repository root:

```shell
dotnet run --project csharp/selected-networks -- --config selected-networks.local.json --check-only
dotnet run --project csharp/selected-nsp-transition -- --config selected-networks.local.json --check-only
dotnet run --project csharp/selected-nsp-enforced -- --config selected-networks.local.json --check-only
```

These commands preserve account firewall rules and trusted access. Remove
`--check-only` when ready, using distinct mirror names and recovery files.
Check the root catalog for each validation result.

## Prepared Private Endpoint + NSP Transition

Use [private-nsp.example.json](../private-nsp.example.json) and the
[prepared-network prerequisites](../docs/workspace-identity-networking.md#prepared-private-endpoint-with-nsp-transition).
From the repository root:
`dotnet run --project csharp/private-nsp-transition -- --config private-nsp.local.json --check-only`.
Remove `--check-only` to run. The sample preserves Disabled and trusted-workspace
settings; the Transition association remains on success.

## Prepared SecuredByPerimeter without an association

Use [secured-no-association.example.json](../secured-no-association.example.json)
and the [prerequisites](../docs/workspace-identity-networking.md#prepared-securedbyperimeter-without-an-association).
From the repository root:
`dotnet run --project csharp/secured-no-association -- --config secured-no-association.local.json --check-only`.
Remove `--check-only` to run. Account networking is preserved; no association is created.

## NSP with Fabric service-tag rules

Use [fabric-nsp.example.json](../fabric-nsp.example.json) and review the
[policy scope and recovery](../docs/workspace-identity-networking.md#nsp-with-scoped-fabric-service-tags).
From the repository root, run the matching command with `--check-only` first:

| Prepared account / NSP mode | Command |
| --- | --- |
| Disabled / Enforced | `dotnet run --project csharp/private-nsp-enforced -- --config fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Transition | `dotnet run --project csharp/secured-nsp-transition -- --config fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Enforced | `dotnet run --project csharp/secured-nsp-enforced -- --config fabric-nsp.local.json --check-only` |

Use distinct mirror names and recovery files. Remove `--check-only` to run.
