# PowerShell

PowerShell 7.4+ and Azure CLI are required; Az PowerShell modules are not required.
Read the [shared setup and limitations](../README.md): normal runs can permanently
enable continuous backup and add RBAC assignments.

Copy and edit [mirror.example.json](../mirror.example.json) as `mirror.local.json`.
Source: [Public-WorkspaceIdentity.ps1](Public-WorkspaceIdentity.ps1). Sign in to the correct tenant
with Azure CLI. From the repository root, run
`.\powershell\Public-WorkspaceIdentity.ps1 -Config .\mirror.local.json -CheckOnly`.
Remove `-CheckOnly` only when ready to create resources.

Uses Azure CLI user tokens and `Invoke-WebRequest`.
Use `containers: []` for the whole database. OAuth2 source connections and private
gateway connection creation are not supported by the public sample. It does not change networking.

For the **separate private-network/OAuth2 workflow**, use
[`PrivateEndpoint-Gateway-OAuth2.ps1`](PrivateEndpoint-Gateway-OAuth2.ps1) and the
[two-step instructions](../docs/private-network.md). Both scripts load
[Shared.ps1](Shared.ps1) for common validation, transport, mirror definitions,
and monitoring; neither scenario invokes the other.

## Additional Workspace Identity scenarios

Copy [nsp.example.json](../nsp.example.json) or
[private-firewall.example.json](../private-firewall.example.json) to an ignored
local config. Read the [networking behavior and recovery guide](../docs/workspace-identity-networking.md).
From the repository root:

| Scenario | Preflight command |
| --- | --- |
| [NSP Transition](Nsp-Transition-WorkspaceIdentity.ps1) | `.\powershell\Nsp-Transition-WorkspaceIdentity.ps1 -Config .\nsp.local.json -CheckOnly` |
| [NSP Enforced](Nsp-Enforced-WorkspaceIdentity.ps1) | `.\powershell\Nsp-Enforced-WorkspaceIdentity.ps1 -Config .\nsp.local.json -CheckOnly` |
| [Private Endpoint / temporary firewall](PrivateEndpoint-Firewall-WorkspaceIdentity.ps1) | `.\powershell\PrivateEndpoint-Firewall-WorkspaceIdentity.ps1 -Config .\private-firewall.local.json -CheckOnly` |

Remove `-CheckOnly` to run. Use unique mirror names and recovery files per run.
[WorkspaceIdentity.ps1](WorkspaceIdentity.ps1) shares identity setup;
[Network.ps1](Network.ps1) keeps successful NSP associations in place and restores
temporary firewall rules.

## Prepared Selected networks

Use [selected-networks.example.json](../selected-networks.example.json) and the
[network prerequisites](../docs/workspace-identity-networking.md#prepared-selected-networks).
From the repository root:

```powershell
.\powershell\SelectedNetworks-WorkspaceIdentity.ps1 -Config .\selected-networks.local.json -CheckOnly
.\powershell\SelectedNsp-Transition-WorkspaceIdentity.ps1 -Config .\selected-networks.local.json -CheckOnly
.\powershell\SelectedNsp-Enforced-WorkspaceIdentity.ps1 -Config .\selected-networks.local.json -CheckOnly
```

These commands preserve account firewall rules and trusted access. Remove
`-CheckOnly` when ready, using distinct mirror names and recovery files.
Check the root catalog for each validation result.

## Prepared Private Endpoint + NSP Transition

Use [private-nsp.example.json](../private-nsp.example.json) and the
[prepared-network prerequisites](../docs/workspace-identity-networking.md#prepared-private-endpoint-with-nsp-transition).
From the repository root:
`.\powershell\PrivateNsp-Transition-WorkspaceIdentity.ps1 -Config .\private-nsp.local.json -CheckOnly`.
Remove `-CheckOnly` to run. The sample preserves Disabled and trusted-workspace
settings; the Transition association remains on success.

## Prepared SecuredByPerimeter without an association

Use [secured-no-association.example.json](../secured-no-association.example.json)
and the [prerequisites](../docs/workspace-identity-networking.md#prepared-securedbyperimeter-without-an-association).
From the repository root:
`.\powershell\Secured-NoAssociation-WorkspaceIdentity.ps1 -Config .\secured-no-association.local.json -CheckOnly`.
Remove `-CheckOnly` to run. Account networking is preserved; no association is created.

## NSP with Fabric service-tag rules

Use [fabric-nsp.example.json](../fabric-nsp.example.json) and review the
[policy scope and recovery](../docs/workspace-identity-networking.md#nsp-with-scoped-fabric-service-tags).
From the repository root, run the matching command with `-CheckOnly` first:

| Prepared account / NSP mode | Command |
| --- | --- |
| Disabled / Enforced | `.\powershell\PrivateNsp-Enforced-WorkspaceIdentity.ps1 -Config .\fabric-nsp.local.json -CheckOnly` |
| SecuredByPerimeter / Transition | `.\powershell\SecuredNsp-Transition-WorkspaceIdentity.ps1 -Config .\fabric-nsp.local.json -CheckOnly` |
| SecuredByPerimeter / Enforced | `.\powershell\SecuredNsp-Enforced-WorkspaceIdentity.ps1 -Config .\fabric-nsp.local.json -CheckOnly` |

Use distinct mirror names and recovery files. Remove `-CheckOnly` to run.
