# TypeScript

Node.js 24+, npm, and Azure CLI are required. Read the
[shared setup and limitations](../README.md): normal runs can permanently enable
continuous backup and add RBAC assignments.

Copy and edit [mirror.example.json](../mirror.example.json) as `mirror.local.json`
at the repository root. Source: [public-workspace-identity.ts](public-workspace-identity.ts). Sign in to the correct tenant
with Azure CLI. From `typescript`, run `npm ci` to install the locked dependencies,
then `npm run check`. Start with
`npm run public-workspace-identity -- --config ../mirror.local.json --check-only`; remove `--check-only`
only when ready to create resources.

Node runs the TypeScript source directly using type stripping; `tsc` checks types.
Uses Azure CLI user tokens and built-in `fetch`.
Use `containers: []` for the whole database. OAuth2 source connections and private
gateway connection creation are not supported by the public sample. It does not change networking.

For the **separate private-network/OAuth2 workflow**, use
[`private-endpoint-gateway-oauth2.ts`](private-endpoint-gateway-oauth2.ts), runnable with
`npm run private-endpoint-gateway-oauth2 -- --config ../private-network.local.json --step gateway --check-only`.
See the [two-step instructions](../docs/private-network.md).

## Additional Workspace Identity scenarios

Copy [nsp.example.json](../nsp.example.json) or
[private-firewall.example.json](../private-firewall.example.json) to an ignored
local config at the repository root. Read the
[networking behavior and recovery guide](../docs/workspace-identity-networking.md).
From `typescript`:

| Scenario | Preflight command |
| --- | --- |
| [NSP Transition](nsp-transition-workspace-identity.ts) | `npm run nsp-transition-workspace-identity -- --config ../nsp.local.json --check-only` |
| [NSP Enforced](nsp-enforced-workspace-identity.ts) | `npm run nsp-enforced-workspace-identity -- --config ../nsp.local.json --check-only` |
| [Private Endpoint / temporary firewall](private-endpoint-firewall-workspace-identity.ts) | `npm run private-endpoint-firewall-workspace-identity -- --config ../private-firewall.local.json --check-only` |

Remove `--check-only` to run. Use unique mirror names and recovery files per run;
the recovery path is relative to the process working directory.
Successful NSP associations persist; temporary firewall rules are restored.

[workspace-identity.ts](workspace-identity.ts) shares identity setup,
[network.ts](network.ts) handles networking and recovery, and
[shared.ts](shared.ts) provides transport and mirror helpers.
No entry point imports or dispatches to another scenario.

## Prepared Selected networks

Use [selected-networks.example.json](../selected-networks.example.json) and the
[network prerequisites](../docs/workspace-identity-networking.md#prepared-selected-networks).
From `typescript`, these commands preserve account firewall rules and trusted access:

```shell
npm run selected-networks-workspace-identity -- --config ../selected-networks.local.json --check-only
npm run selected-nsp-transition-workspace-identity -- --config ../selected-networks.local.json --check-only
npm run selected-nsp-enforced-workspace-identity -- --config ../selected-networks.local.json --check-only
```

Remove `--check-only` when ready, using distinct mirror names and recovery files.
Check the root catalog for each validation result.

## Prepared Private Endpoint + NSP Transition

Use [private-nsp.example.json](../private-nsp.example.json) and the
[prepared-network prerequisites](../docs/workspace-identity-networking.md#prepared-private-endpoint-with-nsp-transition).
From `typescript`:
`npm run private-nsp-transition-workspace-identity -- --config ../private-nsp.local.json --check-only`.
Remove `--check-only` to run. The sample preserves Disabled and trusted-workspace
settings; the Transition association remains on success.

## Prepared SecuredByPerimeter without an association

Use [secured-no-association.example.json](../secured-no-association.example.json)
and the [prerequisites](../docs/workspace-identity-networking.md#prepared-securedbyperimeter-without-an-association).
From `typescript`:
`npm run secured-no-association-workspace-identity -- --config ../secured-no-association.local.json --check-only`.
Remove `--check-only` to run. Account networking is preserved; no association is created.

## NSP with Fabric service-tag rules

Use [fabric-nsp.example.json](../fabric-nsp.example.json) and review the
[policy scope and recovery](../docs/workspace-identity-networking.md#nsp-with-scoped-fabric-service-tags).
From `typescript`, run the matching command with `--check-only` first:

| Prepared account / NSP mode | Command |
| --- | --- |
| Disabled / Enforced | `npm run private-nsp-enforced-workspace-identity -- --config ../fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Transition | `npm run secured-nsp-transition-workspace-identity -- --config ../fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Enforced | `npm run secured-nsp-enforced-workspace-identity -- --config ../fabric-nsp.local.json --check-only` |

Use distinct mirror names and recovery files. Remove `--check-only` to run.
