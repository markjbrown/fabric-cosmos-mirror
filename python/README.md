# Python

Python 3.10+ and Azure CLI are required. Read the [shared setup and limitations](../README.md)
before running: normal runs can permanently enable continuous backup and add RBAC assignments.

Source: [public_workspace_identity.py](public_workspace_identity.py). From the repository root, install
[requirements.txt](requirements.txt) into your virtual environment and sign in
to the correct tenant with Azure CLI. Run
`python python/public_workspace_identity.py --config mirror.local.json --check-only` first; remove
`--check-only` only when ready to create resources.

Copy and edit [mirror.example.json](../mirror.example.json) first. Use `containers: []`
for the whole database or an array of existing container names.

This implementation uses `AzureCliCredential`, ARM REST, and Fabric REST. It only
creates Workspace Identity cloud connections. OAuth2 and private gateway connection
creation are not supported by this public sample. It does not change networking.

For the **separate private-network/OAuth2 workflow**, use
[`private_endpoint_gateway_oauth2.py`](private_endpoint_gateway_oauth2.py) and the
[two-step instructions](../docs/private-network.md).

## Additional Workspace Identity scenarios

Copy [nsp.example.json](../nsp.example.json) to `nsp.local.json`, or
[private-firewall.example.json](../private-firewall.example.json) to `private-firewall.local.json`.
Read the [networking behavior and recovery guide](../docs/workspace-identity-networking.md).
From the repository root:

| Scenario | Preflight command |
| --- | --- |
| [NSP Transition](nsp_transition_workspace_identity.py) | `python python/nsp_transition_workspace_identity.py --config nsp.local.json --check-only` |
| [NSP Enforced](nsp_enforced_workspace_identity.py) | `python python/nsp_enforced_workspace_identity.py --config nsp.local.json --check-only` |
| [Private Endpoint / temporary firewall](private_endpoint_firewall_workspace_identity.py) | `python python/private_endpoint_firewall_workspace_identity.py --config private-firewall.local.json --check-only` |

Remove `--check-only` to run. Use unique mirror names and recovery files per run.
Successful NSP associations persist; temporary firewall rules are restored.

All scenario files are independent commands; none imports another entry point.
[workspace_identity.py](workspace_identity.py) shares the identity workflow and
[network.py](network.py) handles network setup and recovery.
[shared.py](shared.py) owns common configuration validation, REST transport,
mirror definitions, and replication monitoring.

## Prepared Selected networks

Use [selected-networks.example.json](../selected-networks.example.json) and the
[network prerequisites](../docs/workspace-identity-networking.md#prepared-selected-networks).
These commands preserve existing account firewall rules and trusted-workspace access:

```shell
python python/selected_networks_workspace_identity.py --config selected-networks.local.json --check-only
python python/selected_nsp_transition_workspace_identity.py --config selected-networks.local.json --check-only
python python/selected_nsp_enforced_workspace_identity.py --config selected-networks.local.json --check-only
```

Run from the repository root. Remove `--check-only` when ready, using distinct
mirror names and recovery files. Check the root catalog for each validation result.

## Prepared Private Endpoint + NSP Transition

Use [private-nsp.example.json](../private-nsp.example.json) and the
[prepared-network prerequisites](../docs/workspace-identity-networking.md#prepared-private-endpoint-with-nsp-transition).
From the repository root:
`python python/private_nsp_transition_workspace_identity.py --config private-nsp.local.json --check-only`.
Remove `--check-only` to run. The sample preserves Disabled and trusted-workspace
settings; the Transition association remains on success.

## Prepared SecuredByPerimeter without an association

Use [secured-no-association.example.json](../secured-no-association.example.json)
and the [prerequisites](../docs/workspace-identity-networking.md#prepared-securedbyperimeter-without-an-association).
From the repository root:
`python python/secured_no_association_workspace_identity.py --config secured-no-association.local.json --check-only`.
Remove `--check-only` to run. Account networking is preserved; no association is created.

## NSP with Fabric service-tag rules

Use [fabric-nsp.example.json](../fabric-nsp.example.json) and review the
[policy scope and recovery](../docs/workspace-identity-networking.md#nsp-with-scoped-fabric-service-tags).
From the repository root, run the matching command with `--check-only` first:

| Prepared account / NSP mode | Command |
| --- | --- |
| Disabled / Enforced | `python python/private_nsp_enforced_workspace_identity.py --config fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Transition | `python python/secured_nsp_transition_workspace_identity.py --config fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Enforced | `python python/secured_nsp_enforced_workspace_identity.py --config fabric-nsp.local.json --check-only` |

Use distinct mirror names and recovery files. Remove `--check-only` to run.
