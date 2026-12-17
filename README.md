# Fabric Cosmos DB mirroring REST samples

Runnable samples for creating and managing Azure Cosmos DB mirrors through the Fabric and Azure Resource Manager REST APIs. Use them as implementation examples and to validate backend behavior across authentication and networking configurations.

The source files are the artifacts; this documentation describes their scope, prerequisites, and limitations.

Scenarios are defined by the Cosmos DB account's **network configuration** and
the Fabric source connection's **authentication model: OAuth2 or Workspace Identity**.
Firewall rules and VNet data gateways are setup methods within those configurations,
not replacements for the account's network mode.

## Support at a glance

| Account networking | NSP / connection setup | Workspace Identity | OAuth2 |
| --- | --- | :---: | :---: |
| [All networks](#public-access-all-networks) | No NSP | ✅ | ⛔ |
| | NSP Transition | ✅ | ⛔ |
| | NSP Enforced | ✅ | ⛔ |
| [Selected networks](#public-access-selected-networks) | No NSP, cloud connection | ✅ | ⛔ |
| | No NSP, VNet data gateway | ⏸️ | ⛔ |
| | NSP Transition | ✅ | ⛔ |
| | NSP Enforced | ⚠️ | ⛔ |
| [Disabled + Private Endpoint](#private-endpoint-public-access-disabled) | No NSP, cloud connection | ✅ | ⛔ |
| | No NSP, VNet data gateway | ❌ | ⚠️ |
| | NSP Transition | ✅ | ⛔ |
| | NSP Enforced | ✅ | ⛔ |
| [Secured by perimeter](#public-access-secured-by-perimeter) | No NSP association | ✅ | ⛔ |
| | NSP Transition | ✅ | ⛔ |
| | NSP Enforced | ✅ | ⛔ |

✅ Passed: initial and incremental replication verified &nbsp;·&nbsp;
⚠️ Initial data only &nbsp;·&nbsp;
❌ Rejected by the service &nbsp;·&nbsp;
⛔ Blocked: not tested because new OAuth2 connections could not be created; not a claim of no support &nbsp;·&nbsp;
⏸️ Deferred: required feature unavailable

Every ✅ and ⚠️ configuration has a runnable sample in all six languages. Several
results depend on prerequisites such as trusted-workspace access, a private
endpoint, or Fabric service-tag rules; see the detailed tables below.

## Configuration support

Choose the Cosmos DB account's networking setting, then find the authentication
and Network Security Perimeter (NSP) mode you need:

- [Public access: All networks](#public-access-all-networks)
- [Public access: Selected networks](#public-access-selected-networks)
- [Private Endpoint: Public access disabled](#private-endpoint-public-access-disabled)
- [Public access: Secured by perimeter](#public-access-secured-by-perimeter)

**Test results and sample availability are separate.** A scenario can pass testing
without having a standalone sample yet. Language links are collected in
[Available samples](#available-samples).

| Test status | Meaning |
| --- | --- |
| Passed | Initial replication and an insert/update were verified. Qualifications are stated in the row or notes. |
| Initial only | Initial data was verified; incremental replication is unverified or failed verification, as noted. |
| Blocked | Replication tests could not proceed because new OAuth2 connection creation failed in the validation environment. |
| Deferred | A required feature is not available in the validation environment; replication was not tested. |
| Not tested | No completed validation for this configuration; this does not mean unsupported. |
| Rejected | The service rejected the tested setup path. |
| Failed verification | Setup completed, but exact replicated data could not be verified; this is not a universal support claim. |

Results apply to the tested configuration and deployment, not every production
rollout or Portal experience. **None** in the NSP column means no perimeter association.

### Public access: All networks

These scenarios use a cloud connection.

| Authentication | NSP mode | Replication tests | Runnable sample |
| --- | --- | --- | --- |
| Workspace Identity | None | Passed | [Available in all six languages](#available-samples) |
| Workspace Identity | Transition | Passed with public-access fallback | [Available in all six languages](#available-samples) |
| Workspace Identity | Enforced | Passed | [Available in all six languages](#available-samples) |
| OAuth2 | None | Blocked | Not yet implemented |
| OAuth2 | Transition | Blocked | Not yet implemented |
| OAuth2 | Enforced | Blocked | Not yet implemented |

### Public access: Selected networks

The account uses Virtual Network/service-endpoint restrictions. Passing a test
with All networks does not validate this configuration.

#### Without NSP

Both setup methods below also require trusted-workspace access.

| Authentication | Connection setup | Replication tests | Runnable sample |
| --- | --- | --- | --- |
| Workspace Identity | Cloud connection with firewall/service-tag rules | Passed | [Available in all six languages](#available-samples) |
| Workspace Identity | VNet data gateway | Deferred: gateway identity support | Not yet implemented |
| OAuth2 | Cloud connection with firewall/service-tag rules | Blocked | Not yet implemented |
| OAuth2 | VNet data gateway | Blocked | Not yet implemented |

#### With NSP

| Authentication | NSP mode | Replication tests | Runnable sample |
| --- | --- | --- | --- |
| Workspace Identity | Transition | Passed with resource-rule fallback | [Available in all six languages](#available-samples) |
| Workspace Identity | Enforced | Initial only; incremental verification failed | [Available; incremental validation incomplete](#available-samples) |
| OAuth2 | Transition | Blocked | Not yet implemented |
| OAuth2 | Enforced | Blocked | Not yet implemented |

### Private Endpoint: Public access disabled

#### Without NSP

The cloud setup temporarily enables Selected networks, configures the connection
and trusted-workspace access, then restores Disabled. The gateway setup keeps
public access Disabled throughout.

| Authentication | Connection setup | Replication tests | Runnable sample |
| --- | --- | --- | --- |
| Workspace Identity | Temporary firewall/cloud setup | Passed after restore/restart | [Available in all six languages](#available-samples) |
| Workspace Identity | VNet data gateway | Rejected at connection creation | Not available |
| OAuth2 | Temporary firewall/cloud setup | Blocked | Not yet implemented |
| OAuth2 | VNet data gateway | Initial only; existing OAuth2 connection | [Available in all six languages](#available-samples) |

#### With NSP

Workspace Identity tests use a cloud connection with trusted-workspace access.
The Transition result kept public access Disabled and the perimeter association
active during connection setup, initial replication, and incremental verification.
It does not prove that Fabric replication traffic traversed the private endpoint.

| Authentication | NSP mode | Replication tests | Runnable sample |
| --- | --- | --- | --- |
| Workspace Identity | Transition | Passed with trusted-workspace access | [Available in all six languages](#available-samples) |
| Workspace Identity | Enforced | Passed with scoped Fabric service-tag rules | [Available in all six languages](#available-samples) |
| OAuth2 | Transition | Blocked | Not yet implemented |
| OAuth2 | Enforced | Blocked | Not yet implemented |

### Public access: Secured by perimeter

This is the account setting `publicNetworkAccess: SecuredByPerimeter`, not merely
an NSP association on an Enabled account. With no association, it is a lockdown
baseline for public access. The no-association test below also had an approved
private endpoint and trusted-workspace access configured; its result does not
establish behavior without those prerequisites or a replication route through
the private endpoint.

| Authentication | NSP mode | Replication tests | Runnable sample |
| --- | --- | --- | --- |
| Workspace Identity | None | Passed with private endpoint and trusted-workspace access | [Available in all six languages](#available-samples) |
| Workspace Identity | Transition | Passed with private endpoint, trusted access, and scoped Fabric service-tag rules | [Available in all six languages](#available-samples) |
| Workspace Identity | Enforced | Passed with private endpoint, trusted access, and scoped Fabric service-tag rules | [Available in all six languages](#available-samples) |
| OAuth2 | None | Blocked | Not yet implemented |
| OAuth2 | Transition | Blocked | Not yet implemented |
| OAuth2 | Enforced | Blocked | Not yet implemented |

<details>
<summary>OAuth2 REST connection-creation limitation</summary>

The current validation environment rejects new Cosmos DB OAuth2 connections through
REST with `OAuthNotSupportedForConnection`. Rows marked **Blocked** have not had
their replication behavior tested; the common setup prerequisite is blocked.
This is not a claim that OAuth2 connections are unsupported everywhere.

The private-endpoint gateway sample consumes an **existing OAuth2 connection**.
Its successful replication does not prove REST-only creation of a new connection.
Microsoft Learn describes OAuth2 mirroring configurations, but documented
configuration support and availability of REST connection creation are different
questions.

</details>

<details>
<summary>NSP modes and what the successful tests prove</summary>

- The NSP resource owns profiles and access rules. An association attaches the
  account to a profile in **Transition** or **Enforced** mode; the account does
  not have to use SecuredByPerimeter to be associated.
- Transition can fall back to account rules when public access is Enabled.
  Enforced uses perimeter rules rather than the account's public firewall and
  trusted-service rules. SecuredByPerimeter requires perimeter rules even in
  Transition.
- **All networks + Transition + Workspace Identity:** connection creation,
  initial replication, and inserts/updates passed with the association active
  and no profile access rules. This validates public-access fallback, not enforcement.
- **All networks + Enforced + Workspace Identity:** connection creation, initial
  replication, and inserts/updates passed without stopping the mirror or leaving
  Enforced mode. A temporary, single-IP loader rule permitted source writes and
  was removed before the final exact target-data comparison. External source
  access was verified blocked with no profile access rules.
- Neither result validates Selected networks or SecuredByPerimeter.
- **Selected networks + Enforced + Workspace Identity:** initial data matched,
  but incremental inserts/updates did not converge within the verification window.
  Fabric reported an authentication/network error despite verified identity roles
  and trusted-workspace settings. The sample is not validated for continuous replication.
- **Disabled + Private Endpoint + Enforced:** an empty profile failed data
  verification despite the required identity roles and trusted-workspace settings.
  Adding inbound regional DataFactory and PowerBI service tags and global
  PowerQueryOnline corrected the tested configuration: initial and incremental
  data matched with Disabled and Enforced maintained.
- **SecuredByPerimeter + Transition or Enforced:** both passed initial and
  incremental verification with the same three service-tag rules, an approved
  private endpoint, and trusted-workspace access. These scoped rules are part of
  the validated configuration, not an optional fallback.
- Private Link access is not governed by perimeter public-access rules. That
  does not establish how the Fabric Replicator's internal path behaves; each
  configuration needs separate validation.

The Cosmos-specific NSP documentation describes preview status and restrictions
involving customer-managed keys and log-store features. Check those prerequisites;
listing a scenario here does not assert service support.

Sources: [NSP for Cosmos DB](https://learn.microsoft.com/azure/cosmos-db/how-to-configure-nsp)
and [NSP access modes and public-access settings](https://learn.microsoft.com/azure/private-link/network-security-perimeter-transition).

</details>

<details>
<summary>Private networking and gateway limitations</summary>

- The private-endpoint firewall result proves exact target data after restoring
  restrictions and restarting the mirror. It does not prove uninterrupted
  streaming, traffic through the private endpoint, or the service-endpoint-only
  Selected networks configuration.
- Workspace Identity on the private-endpoint VNet gateway path was rejected with
  `DMTS_InvalidCredentialTypeError`. The Selected networks gateway variant has
  not been separately tested and is deferred until gateway identity support is
  available in the validation environment. This is not a permanent support claim.
- The published gateway sample requires public access **Disabled**. It does not
  implement Selected networks, temporary firewall changes, or an authentication fallback.

Sources: [Cosmos DB mirroring](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-tutorial),
[network-restricted mirroring](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network),
and [Workspace Identity authentication limitations](https://learn.microsoft.com/fabric/security/workspace-identity-authenticate).

</details>

## Available samples

Thirteen combinations have implementations in all six languages. Each has an
independent entry point selecting its network/authentication behavior, with shared
helpers for identity setup, networking, REST transport, mirror definitions, and monitoring.
There is no shared `--private-network` dispatcher and no cross-language launcher.

| Scenario | Python | Go | C# | PowerShell | TypeScript | Bash |
| --- | --- | --- | --- | --- | --- | --- |
| All networks + Workspace Identity | [Run](python/public_workspace_identity.py) | [Run](go/cmd/public-workspace-identity/main.go) | [Run](csharp/public-workspace-identity/PublicWorkspaceIdentity.cs) | [Run](powershell/Public-WorkspaceIdentity.ps1) | [Run](typescript/public-workspace-identity.ts) | [Run](azure-cli/public-workspace-identity.sh) |
| All networks + NSP Transition + Workspace Identity | [Run](python/nsp_transition_workspace_identity.py) | [Run](go/cmd/nsp-transition-workspace-identity/main.go) | [Run](csharp/nsp-transition-workspace-identity/NspTransitionWorkspaceIdentity.cs) | [Run](powershell/Nsp-Transition-WorkspaceIdentity.ps1) | [Run](typescript/nsp-transition-workspace-identity.ts) | [Run](azure-cli/nsp-transition-workspace-identity.sh) |
| All networks + NSP Enforced + Workspace Identity | [Run](python/nsp_enforced_workspace_identity.py) | [Run](go/cmd/nsp-enforced-workspace-identity/main.go) | [Run](csharp/nsp-enforced-workspace-identity/NspEnforcedWorkspaceIdentity.cs) | [Run](powershell/Nsp-Enforced-WorkspaceIdentity.ps1) | [Run](typescript/nsp-enforced-workspace-identity.ts) | [Run](azure-cli/nsp-enforced-workspace-identity.sh) |
| Prepared Selected networks + Workspace Identity | [Run](python/selected_networks_workspace_identity.py) | [Run](go/cmd/selected-networks/main.go) | [Run](csharp/selected-networks/Program.cs) | [Run](powershell/SelectedNetworks-WorkspaceIdentity.ps1) | [Run](typescript/selected-networks-workspace-identity.ts) | [Run](azure-cli/selected-networks-workspace-identity.sh) |
| Prepared Selected networks + NSP Transition + Workspace Identity | [Run](python/selected_nsp_transition_workspace_identity.py) | [Run](go/cmd/selected-nsp-transition/main.go) | [Run](csharp/selected-nsp-transition/Program.cs) | [Run](powershell/SelectedNsp-Transition-WorkspaceIdentity.ps1) | [Run](typescript/selected-nsp-transition-workspace-identity.ts) | [Run](azure-cli/selected-nsp-transition-workspace-identity.sh) |
| Prepared Selected networks + NSP Enforced + Workspace Identity (incremental validation incomplete) | [Run](python/selected_nsp_enforced_workspace_identity.py) | [Run](go/cmd/selected-nsp-enforced/main.go) | [Run](csharp/selected-nsp-enforced/Program.cs) | [Run](powershell/SelectedNsp-Enforced-WorkspaceIdentity.ps1) | [Run](typescript/selected-nsp-enforced-workspace-identity.ts) | [Run](azure-cli/selected-nsp-enforced-workspace-identity.sh) |
| Disabled + Private Endpoint + temporary firewall + Workspace Identity | [Run](python/private_endpoint_firewall_workspace_identity.py) | [Run](go/cmd/private-endpoint-firewall-workspace-identity/main.go) | [Run](csharp/private-endpoint-firewall-workspace-identity/PrivateEndpointFirewallWorkspaceIdentity.cs) | [Run](powershell/PrivateEndpoint-Firewall-WorkspaceIdentity.ps1) | [Run](typescript/private-endpoint-firewall-workspace-identity.ts) | [Run](azure-cli/private-endpoint-firewall-workspace-identity.sh) |
| Prepared Disabled + Private Endpoint + NSP Transition + Workspace Identity | [Run](python/private_nsp_transition_workspace_identity.py) | [Run](go/cmd/private-nsp-transition/main.go) | [Run](csharp/private-nsp-transition/Program.cs) | [Run](powershell/PrivateNsp-Transition-WorkspaceIdentity.ps1) | [Run](typescript/private-nsp-transition-workspace-identity.ts) | [Run](azure-cli/private-nsp-transition-workspace-identity.sh) |
| Prepared SecuredByPerimeter + Private Endpoint + no association + Workspace Identity | [Run](python/secured_no_association_workspace_identity.py) | [Run](go/cmd/secured-no-association/main.go) | [Run](csharp/secured-no-association/Program.cs) | [Run](powershell/Secured-NoAssociation-WorkspaceIdentity.ps1) | [Run](typescript/secured-no-association-workspace-identity.ts) | [Run](azure-cli/secured-no-association-workspace-identity.sh) |
| Prepared Disabled + Private Endpoint + NSP Enforced + Fabric service tags + Workspace Identity | [Run](python/private_nsp_enforced_workspace_identity.py) | [Run](go/cmd/private-nsp-enforced/main.go) | [Run](csharp/private-nsp-enforced/Program.cs) | [Run](powershell/PrivateNsp-Enforced-WorkspaceIdentity.ps1) | [Run](typescript/private-nsp-enforced-workspace-identity.ts) | [Run](azure-cli/private-nsp-enforced-workspace-identity.sh) |
| Prepared SecuredByPerimeter + Private Endpoint + NSP Transition + Fabric service tags + Workspace Identity | [Run](python/secured_nsp_transition_workspace_identity.py) | [Run](go/cmd/secured-nsp-transition/main.go) | [Run](csharp/secured-nsp-transition/Program.cs) | [Run](powershell/SecuredNsp-Transition-WorkspaceIdentity.ps1) | [Run](typescript/secured-nsp-transition-workspace-identity.ts) | [Run](azure-cli/secured-nsp-transition-workspace-identity.sh) |
| Prepared SecuredByPerimeter + Private Endpoint + NSP Enforced + Fabric service tags + Workspace Identity | [Run](python/secured_nsp_enforced_workspace_identity.py) | [Run](go/cmd/secured-nsp-enforced/main.go) | [Run](csharp/secured-nsp-enforced/Program.cs) | [Run](powershell/SecuredNsp-Enforced-WorkspaceIdentity.ps1) | [Run](typescript/secured-nsp-enforced-workspace-identity.ts) | [Run](azure-cli/secured-nsp-enforced-workspace-identity.sh) |
| Disabled + Private Endpoint + gateway + existing OAuth2 connection | [Run](python/private_endpoint_gateway_oauth2.py) | [Run](go/cmd/private-endpoint-gateway-oauth2/main.go) | [Run](csharp/private-endpoint-gateway-oauth2/PrivateEndpointGatewayOAuth2.cs) | [Run](powershell/PrivateEndpoint-Gateway-OAuth2.ps1) | [Run](typescript/private-endpoint-gateway-oauth2.ts) | [Run](azure-cli/private-endpoint-gateway-oauth2.sh) |

Requirements, shared-code maps, and commands:
[Python 3.10+](python/README.md), [Go 1.26+](go/README.md),
[.NET 10](csharp/README.md), [PowerShell 7.4+](powershell/README.md),
[Node.js 24+](typescript/README.md), [Bash 4.4+ with curl/jq](azure-cli/README.md).

All samples require [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli)
and a signed-in user in the correct tenant. The same scenario configuration works
across languages. The public workflow uses [mirror.example.json](mirror.example.json);
NSP workflows use [nsp.example.json](nsp.example.json); temporary-firewall setup
uses [private-firewall.example.json](private-firewall.example.json);
prepared Selected networks workflows use [selected-networks.example.json](selected-networks.example.json);
prepared Private Endpoint + NSP Transition uses [private-nsp.example.json](private-nsp.example.json);
prepared SecuredByPerimeter without an association uses [secured-no-association.example.json](secured-no-association.example.json);
scoped Fabric service-tag NSP workflows use [fabric-nsp.example.json](fabric-nsp.example.json);
the gateway workflow uses [private-network.example.json](private-network.example.json).
The gateway scenario has separate preparation and mirroring steps because its
OAuth2 connection must already exist before mirroring can be configured.

Read the [Workspace Identity networking guide](docs/workspace-identity-networking.md)
before running a network sample. **Successful NSP associations stay in place**;
on failure only a newly created association is removed. **Temporary firewall
settings are always restored on ordinary completion or failure**, while the
trusted-workspace access needed by mirroring persists. Network samples save an
ignored recovery file before changing networking; `--check-only` makes no changes.
The Selected networks entry points require existing scoped firewall/service-endpoint
rules and trusted-workspace access; they do not configure or relax those account
rules. Their NSP variants manage only the perimeter resources and association.

Previous generic `main`/`mirror` entry points have been replaced by the named
commands above. Update saved launch commands accordingly; configuration fields
and cloud operations are unchanged. The scenario catalog separates verified
backend behavior from available sample implementations.

All samples use a signed-in user for ARM and Fabric calls. Service-principal and user-assigned managed-identity callers are outside the current sample coverage. Workspace creation and identity provisioning are also outside scope.

The Workspace Identity workflows retrieve an existing identity, handle continuous backup and Cosmos data roles, create/reuse a matching cloud connection, and create/start a mirror. All workflows support selected containers or the whole database, folder placement, and replication status reporting.

**OAuth sign-in and an OAuth2 source connection are different things.** All scenarios use delegated user tokens to call ARM and Fabric. The Workspace Identity workflows create a `WorkspaceIdentity` source connection; the gateway workflow uses an existing `OAuth2` source connection.

The All networks Workspace Identity sample requires a publicly reachable Cosmos DB
account, including an account with account-key authentication disabled. A private
endpoint can coexist with public access; the sample rejects Disabled, IP restrictions,
and VNet filtering. Use the dedicated NSP entry points for perimeter associations,
not the public entry point.

The separate temporary-firewall sample does not relax the public entry point's
checks. It configures scoped service-tag rules and trusted-workspace bypass,
restores the original restrictions, and restarts the new mirror. Success on an
account with a private endpoint does not mean replication traverses that endpoint.

## All networks + Workspace Identity: prerequisites

- Use an existing NoSQL account, database, and at least one container. Multi-region write accounts are not supported. The samples do not create or load source data.
- Use an existing Fabric workspace on a supported, active capacity with a workspace identity. The signed-in user should be a **workspace Admin** for this setup workflow.
- Use the **same Entra tenant** for the Cosmos account, Fabric workspace, and user.
- The user needs Azure permissions to read the account/database/containers, update the account's backup policy, and manage Cosmos DB SQL role definitions and assignments. Azure Owner or an equivalent custom role can provide these. Azure IAM roles are not substitutes for Cosmos DB data-plane roles.
- With your own application instead of Azure CLI, obtain delegated consent for `Workspace.ReadWrite.All`, `Connection.ReadWrite.All`, and `MirroredDatabase.ReadWrite.All` (or the documented generic item scope). Workspace
  permissions are also required. Azure CLI's first-party tokens can differ; see [Fabric delegated scopes](https://learn.microsoft.com/rest/api/fabric/articles/scopes).

> Running without `--check-only` automatically enables **7-day continuous backup** if the account uses periodic backup. **This cannot be reversed to periodic backup.** Existing 7-day or 30-day continuous policies are not changed. Backup migration and role assignments persist if a later step fails. Review [continuous backup limitations](https://learn.microsoft.com/azure/cosmos-db/continuous-backup-restore-introduction#current-limitations) and costs before running.

## All networks + Workspace Identity: configuration

Copy [`mirror.example.json`](mirror.example.json) to `mirror.local.json` and replace the placeholders. Do not commit local resource configuration.

| Field | Required | Meaning |
| --- | --- | --- |
| `subscriptionId` | Yes | Subscription containing the Cosmos DB account. This does not switch your CLI subscription. |
| `resourceGroup` | Yes | Cosmos DB resource group. |
| `accountName` | Yes | Cosmos DB account name. Its endpoint is retrieved from ARM. |
| `database` | Yes | Existing source database name. |
| `containers` | No | Array such as `["Orders", "Customers"]`; `[]` or omission selects the whole database. |
| `workspaceId` | Yes | Target Fabric workspace GUID, not its display name. |
| `workspaceIdentityId` | No | Expected identity **service-principal/object ID**, not its App ID. Retrieved automatically; if provided, it must match. |
| `mirrorName` | Yes | Name for a new mirrored database. An existing name causes an error; existing mirrors are never overwritten or restarted. |
| `connectionName` | Yes | Name for the new cloud connection. A matching Workspace Identity connection to the same account can be reused. |
| `mirroringRoleName` | No | Custom role to create or reuse, default `FabricMirroringRole`. Its actions and account assignment scope must match the workflow's requirements. |
| `folderId` | No | Existing Fabric workspace folder GUID. |
| `fabricApiBase` | No | Defaults to the production endpoint, `https://api.fabric.microsoft.com/v1`. Keep this value for production. |

## All networks + Workspace Identity: behavior

First sign in to the correct tenant with Azure CLI.

Follow the chosen language's README. Start with `--check-only` (`-CheckOnly` in PowerShell). This reads and validates resources, reports backup/role information, and makes **no changes**. It is a preflight check, not a test connection or a guarantee that mutations are permitted.

A normal run:

1. Reads the source account, database, containers, workspace, and workspace identity.
2. Checks networking, source type, selected containers, and name conflicts.
3. Enables missing continuous backup and waits for migration to complete.
4. Creates or checks `FabricMirroringRole` (`readMetadata` and `readAnalytics`), then assigns it and built-in Cosmos DB Data Contributor to the workspace identity at account scope. A conflicting custom role is reported, not overwritten.
5. Creates a tested `ShareableCloud` / `WorkspaceIdentity` connection or reuses a matching one. No OAuth2 or key fallback is attempted.
6. Creates the mirror with its definition, starts replication, waits for `Running`, and prints IDs and table status.

New RBAC assignments can take minutes to propagate. A connection or start error is reported instead of being treated as success. Connection and mirror IDs are printed as they are created and retained if a later step fails.

**`Running` does not prove that data has arrived.** Check per-table metrics and compare source data with the SQL analytics endpoint, including an insert/update. See the status calls and mirror-definition builder in your language's source; processed-row metrics need not equal the current row count after updates.

The samples print the first table-status page; follow `continuationUri` or `continuationToken` when displaying a large database in an application.

## Private networking

The Cosmos **account hub region** (ARM account `location`, not an arbitrary read replica or the resource group's location) must match the Fabric capacity and gateway VNet regions for the implemented private-endpoint gateway configuration.

The [private-network guide](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network) describes a different, working configuration: an **OAuth2 VNet gateway connection** plus trusted-workspace network ACL bypass. This does **not** establish support for Workspace Identity through the gateway or fully automated OAuth2 connection creation.

Creating the **gateway** through REST is supported; the authentication limitation is in creating the **source connection**. The [separate private-network workflow](docs/private-network.md) creates/reuses the gateway and configures trusted-workspace network ACL bypass. Existing VNets, delegated subnets, private endpoints, DNS, peering, and outbound connectivity remain prerequisites; no sample opens public network access. Ongoing mirroring uses the Fabric Replicator's internal network, not the gateway or the customer's private endpoint.

## Troubleshooting

| Error | Action |
| --- | --- |
| Workspace has no identity | Provision it before running. The samples read an existing identity; they do not create one. |
| 401 / 403 | Check the token's tenant/audience, delegated consent, workspace role, and Azure permissions. Do not change source credential type to fix caller authentication. |
| `workspaceIdentityId` mismatch | Supply the service-principal ID returned by the workspace, or leave the optional field empty. |
| Backup migration failure | Inspect the account's backup migration state. No mirror is created until continuous backup is ready. |
| `IncorrectCredentials` after role assignment | Allow RBAC propagation, inspect the identity's assignments, and retry. |
| Existing mirror name | Choose a new name or manage the existing mirror separately. Do not delete an existing mirror just to rerun the sample. |
| Connection exists after a failed run | Reuse its name if source/type match. No automatic deletion or credential replacement occurs. |
| Private-network region mismatch | Use a capacity in the Cosmos hub region. Adding a read replica is not a substitute for this check. |

For implementation details, follow the language entry points above and the [private-network code map](docs/private-network.md#code-layout).

## Validation

The [Python workflow tests](tests/test_workflow.py), [gateway tests](tests/test_private_network.py),
and [Go tests](go/internal/mirroring/shared_test.go) cover request contracts and failure
handling offline. They do not prove connector availability or cloud permissions.
Live tests should use approved disposable resources and verify actual target data.

All six All networks + Workspace Identity implementations have been exercised
against a NoSQL source with account keys disabled. Each resulting mirror was
verified through its SQL endpoint against all 101 source rows and every test field,
including the updated and inserted records. This does not extend validation to
Selected networks, gateways with Workspace Identity, or NSP.

## Cleanup

Delete test mirrors and unused connections in Fabric after testing. Deleting a mirror removes its mirrored data, not the source Cosmos DB database. Remove only the Cosmos role assignments you added and no longer need; they may be shared by other mirrors. The samples never delete resources automatically, and continuous backup migration cannot be undone by cleanup.

## License

See [LICENSE](LICENSE). These are samples, not a production provisioning service.
