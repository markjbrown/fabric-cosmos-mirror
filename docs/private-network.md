# Public Access Disabled + Private Endpoint + VNet gateway + OAuth2

This scenario requires **Public Access - Disabled** and an existing Private Endpoint.
It is not the Selected networks/Virtual Network scenario and does not configure NSP.
It uses two resumable steps with explicit errors. The same scenario is implemented
natively in all six languages; see the [source-file map](#code-layout).

| Step | What the code does |
| --- | --- |
| `gateway` | Checks the source/VNet/capacity; registers `Microsoft.PowerPlatform` if needed; adds the Fabric bypass capability and trusted workspace without removing existing entries; creates or reuses a matching VNet Data Gateway. |
| Manual, in Fabric | Create and sign in to an **Azure Cosmos DB v2 / OAuth 2.0** connection bound to that gateway. Test and save it. |
| `mirror` | Checks the connection's authentication, gateway, and source account; creates a new mirror with the selected containers; starts it and reports status. |

**The code does not create OAuth2 connections.** A public REST method for fully
automating that interactive sign-in has not been established. The gateway samples
require an existing OAuth2 connection and reject other credential types.

## Supported configuration and limits

- Mirror creation and replication using an existing OAuth2 gateway connection
  have been validated with public access disabled.
- Workspace Identity gateway connection creation was rejected by the service
  with HTTP 400 / `CreateGatewayConnectionFailed` / `DMTS_InvalidCredentialTypeError`.
  No Workspace Identity gateway replication was established.
- A cloud connection with temporary firewall access is a different method.
  Backend validation succeeded with Workspace Identity, including data verified
  after public access was disabled again; no published sample implements that
  firewall procedure.
- These are observed backend outcomes, not guarantees of availability in every
  environment. See the [scenario catalog](../README.md#configuration-support).

## Prerequisites

- An existing Cosmos DB for NoSQL account with **public network access disabled**,
  continuous backup enabled and ready, an existing database and containers, and
  one write region. Unlike the public sample, this workflow does not migrate
  backup policies or assign Cosmos DB roles automatically.
- An approved Cosmos private endpoint, working private DNS, and a reachable VNet.
  Supply an existing dedicated subnet delegated to
  `Microsoft.PowerPlatform/vnetaccesslinks`. The sample does not create or alter
  VNets, subnets, private endpoints, DNS, peering, NAT, or routes.
- The **Cosmos account hub, gateway VNet, and Fabric capacity must share a region**.
  Supply an existing workspace on a supported active capacity. Adding a Cosmos
  read replica elsewhere does not replace this region requirement.
- The subscription in the config contains both the Cosmos account and VNet.
  They may be in different resource groups. Use the same Entra tenant for Azure,
  Fabric, and the OAuth2 connection.
- The user must be able to create/use VNet gateways, access the Fabric capacity
  and workspace, read the VNet/subnet, register resource providers, and update the
  Cosmos account. The OAuth2 connection's signed-in identity must have the Cosmos
  data permissions required by the
  [private-network guide](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network).
  Use the tested metadata/analytics role and Data Contributor setup described in
  the root README if preparing a test account; do not assume Azure IAM Contributor
  grants Cosmos data access.
- Azure CLI user sign-in (`az login --tenant <tenant-id>`) and the chosen language's
  normal prerequisites. For a custom delegated application, also obtain
  `Gateway.ReadWrite.All`, the appropriate connection read scope, and mirror/workspace
  scopes. Gateway creation can consume billable capacity.

Follow the current
[private-network requirements](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network),
including subnet sizing and outbound connectivity. Preflight checks validate
resource configuration, **not** actual private DNS resolution or network reachability.
The manual connection test and per-table replication metrics establish those later.

## Configuration

Copy [`private-network.example.json`](../private-network.example.json) to
`private-network.local.json`. Replace the placeholders; leave `connectionId`
empty for the first step.

| Field | Meaning |
| --- | --- |
| `subscriptionId`, `resourceGroup`, `accountName`, `database` | Existing Cosmos source. |
| `tenantId` | Entra tenant GUID, used in the trusted-workspace resource ID. |
| `containers` | `[]` for the whole database, or one/more existing names. |
| `workspaceId`, `mirrorName` | Target workspace and a **new** mirror name. |
| `vnetResourceGroup`, `vnetName`, `subnetName` | Existing gateway VNet and delegated subnet. |
| `gatewayName` | Gateway to create or reuse. Existing type/capacity/subnet must match. |
| `connectionId` | Existing OAuth2 gateway connection GUID; required only for `mirror`. Not a gateway ID. |
| `fabricApiBase` | Use the production endpoint, `https://api.fabric.microsoft.com/v1`. |
| `folderId` | Optional existing Fabric folder GUID. |

The workspace's capacity ID is retrieved automatically. New gateways use one member
and a 30-minute inactivity timeout. A reused gateway's sizing/settings are not changed.
No workspace identity ID is required by this separate workflow.

## Running the workflow

Run these from the repository root, except Go (run from `go`).
Start each step with its read-only switch before running without it.

| Language | Gateway step |
| --- | --- |
| Python | `python python/private_endpoint_gateway_oauth2.py --config private-network.local.json --step gateway --check-only` |
| TypeScript | `node typescript/private-endpoint-gateway-oauth2.ts --config private-network.local.json --step gateway --check-only` |
| C# | `dotnet run --project csharp/private-endpoint-gateway-oauth2 -- --config private-network.local.json --step gateway --check-only` |
| PowerShell | `.\powershell\PrivateEndpoint-Gateway-OAuth2.ps1 -Config .\private-network.local.json -Step gateway -CheckOnly` |
| Go | `go run ./cmd/private-endpoint-gateway-oauth2 --config ../private-network.local.json --step gateway --check-only` |
| Azure CLI / Bash | `bash azure-cli/private-endpoint-gateway-oauth2.sh --config private-network.local.json --step gateway --check-only` |

Remove `--check-only` (PowerShell: `-CheckOnly`) to run the gateway step.
It prints the gateway ID and the manual connection instructions, then exits.
No mirror or source connection is created by this step.

The required manual handoff is an existing Cosmos OAuth2 connection in Fabric
bound to the prepared gateway and source account. Follow the
[Fabric connection guidance](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network)
for that setup. Copy its **connection ID** into `connectionId` in your local config.
Run the same command with `--step mirror` (PowerShell: `-Step mirror`), initially
with the read-only switch, then without it.

The mirror step never creates a connection or changes Azure networking/RBAC.
It rejects a connection for a different gateway, account, or credential type.
`Running` is not proof of data arrival: inspect table status and processed-row counts.

## Safety and cleanup

The gateway step makes **persistent trusted-access changes**: it enables
`EnableFabricNetworkAclBypass`, sets `networkAclBypass` to `AzureServices`, and adds
the workspace resource ID. Existing capabilities and trusted-workspace entries
are preserved. Public access stays disabled; IP rules and private endpoints are
not changed. Ongoing replication uses Fabric's internal network, not the gateway.

Errors are reported; resources are not rolled back automatically. If a create
request times out, inspect existing resources before rerunning. Matching gateways
are reused, but existing mirrors are never overwritten or restarted. Do not run
multiple provisioners against the same names/account concurrently.

When finished, delete test mirrors, unused connections and gateways in Fabric.
Remove only trusted-workspace entries/capabilities that are no longer needed by
any mirror. No automatic cleanup is performed.

## Code layout

| Language | Isolated scenario file/class | Shared infrastructure |
| --- | --- | --- |
| Python | [private_endpoint_gateway_oauth2.py](../python/private_endpoint_gateway_oauth2.py) | [shared.py](../python/shared.py) |
| TypeScript | [private-endpoint-gateway-oauth2.ts](../typescript/private-endpoint-gateway-oauth2.ts) | [shared.ts](../typescript/shared.ts) |
| C# | [PrivateEndpointGatewayOAuth2.cs](../csharp/private-endpoint-gateway-oauth2/PrivateEndpointGatewayOAuth2.cs), its own executable project | [Sample.cs](../csharp/shared/Sample.cs) and [Api.cs](../csharp/shared/Api.cs) |
| Go | [private_endpoint_gateway_oauth2.go](../go/internal/mirroring/private_endpoint_gateway_oauth2.go), launched by its [own command](../go/cmd/private-endpoint-gateway-oauth2/main.go) | [shared.go](../go/internal/mirroring/shared.go) |
| PowerShell | [PrivateEndpoint-Gateway-OAuth2.ps1](../powershell/PrivateEndpoint-Gateway-OAuth2.ps1) | [Shared.ps1](../powershell/Shared.ps1) |
| Bash | [private-endpoint-gateway-oauth2.sh](../azure-cli/private-endpoint-gateway-oauth2.sh) | [shared.sh](../azure-cli/shared.sh) |

There is no cross-language launcher or hidden switch that changes a Workspace
Identity source connection into an OAuth2 one.
