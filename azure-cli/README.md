# Azure CLI / Bash

Requires Bash 4.4+, Azure CLI, curl, and jq. Use Azure Cloud Shell, Linux, macOS with
Bash 4.4+, or Git Bash on Windows with jq installed. This is a Bash script, not a
PowerShell script.

Read the [shared setup and limitations](../README.md): normal runs can permanently
enable continuous backup and add RBAC assignments.

Copy and edit [mirror.example.json](../mirror.example.json) as `mirror.local.json`.
Source: [public-workspace-identity.sh](public-workspace-identity.sh). Sign in to the correct tenant with Azure CLI.
From the repository root in Bash, run
`bash azure-cli/public-workspace-identity.sh --config mirror.local.json --check-only`.
Remove `--check-only` only when ready to create resources.

Azure CLI obtains user tokens; curl sends REST requests and jq builds JSON.
Use `containers: []` for the whole database. OAuth2 source connections and private
gateway connection creation are not supported by the public sample. It does not change networking.

For the **separate private-network/OAuth2 workflow**, use
[`private-endpoint-gateway-oauth2.sh`](private-endpoint-gateway-oauth2.sh) and the
[two-step instructions](../docs/private-network.md). [shared.sh](shared.sh) contains
common configuration validation, REST transport, mirror definitions, and monitoring.
Both scenarios are independent runnable scripts.

## Additional Workspace Identity scenarios

Copy [nsp.example.json](../nsp.example.json) or
[private-firewall.example.json](../private-firewall.example.json) to an ignored
local config. Read the [networking behavior and recovery guide](../docs/workspace-identity-networking.md).
From the repository root in Bash:

| Scenario | Preflight command |
| --- | --- |
| [NSP Transition](nsp-transition-workspace-identity.sh) | `bash azure-cli/nsp-transition-workspace-identity.sh --config nsp.local.json --check-only` |
| [NSP Enforced](nsp-enforced-workspace-identity.sh) | `bash azure-cli/nsp-enforced-workspace-identity.sh --config nsp.local.json --check-only` |
| [Private Endpoint / temporary firewall](private-endpoint-firewall-workspace-identity.sh) | `bash azure-cli/private-endpoint-firewall-workspace-identity.sh --config private-firewall.local.json --check-only` |

Remove `--check-only` to run. Use unique mirror names and recovery files per run.
[workspace-identity.sh](workspace-identity.sh) shares identity setup;
[network.sh](network.sh) keeps successful NSP associations in place and restores
temporary firewall rules, including via its failure exit handler.

## Prepared Selected networks

Use [selected-networks.example.json](../selected-networks.example.json) and the
[network prerequisites](../docs/workspace-identity-networking.md#prepared-selected-networks).
From the repository root in Bash:

```bash
bash azure-cli/selected-networks-workspace-identity.sh --config selected-networks.local.json --check-only
bash azure-cli/selected-nsp-transition-workspace-identity.sh --config selected-networks.local.json --check-only
bash azure-cli/selected-nsp-enforced-workspace-identity.sh --config selected-networks.local.json --check-only
```

These commands preserve account firewall rules and trusted access. Remove
`--check-only` when ready, using distinct mirror names and recovery files.
Check the root catalog for each validation result.

## Prepared Private Endpoint + NSP Transition

Use [private-nsp.example.json](../private-nsp.example.json) and the
[prepared-network prerequisites](../docs/workspace-identity-networking.md#prepared-private-endpoint-with-nsp-transition).
From the repository root in Bash:
`bash azure-cli/private-nsp-transition-workspace-identity.sh --config private-nsp.local.json --check-only`.
Remove `--check-only` to run. The sample preserves Disabled and trusted-workspace
settings; the Transition association remains on success.

## Prepared SecuredByPerimeter without an association

Use [secured-no-association.example.json](../secured-no-association.example.json)
and the [prerequisites](../docs/workspace-identity-networking.md#prepared-securedbyperimeter-without-an-association).
From the repository root in Bash:
`bash azure-cli/secured-no-association-workspace-identity.sh --config secured-no-association.local.json --check-only`.
Remove `--check-only` to run. Account networking is preserved; no association is created.

## NSP with Fabric service-tag rules

Use [fabric-nsp.example.json](../fabric-nsp.example.json) and review the
[policy scope and recovery](../docs/workspace-identity-networking.md#nsp-with-scoped-fabric-service-tags).
From the repository root in Bash, run the matching command with `--check-only` first:

| Prepared account / NSP mode | Command |
| --- | --- |
| Disabled / Enforced | `bash azure-cli/private-nsp-enforced-workspace-identity.sh --config fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Transition | `bash azure-cli/secured-nsp-transition-workspace-identity.sh --config fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Enforced | `bash azure-cli/secured-nsp-enforced-workspace-identity.sh --config fabric-nsp.local.json --check-only` |

Use distinct mirror names and recovery files. Remove `--check-only` to run.
