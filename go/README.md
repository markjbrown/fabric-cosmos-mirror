# Go

Go 1.26+ and Azure CLI are required. Read the [shared setup and limitations](../README.md):
normal runs can permanently enable continuous backup and add RBAC assignments.

Copy and edit [mirror.example.json](../mirror.example.json) as `mirror.local.json`
at the repository root. Source: [public_workspace_identity.go](internal/mirroring/public_workspace_identity.go). Sign in to the correct tenant
with Azure CLI, then from `go` run
`go run ./cmd/public-workspace-identity --config ../mirror.local.json --check-only`. Remove `--check-only`
only when ready to create resources.

Use `containers: []` for the whole database or an array of existing names.
`AzureCLICredential` obtains user tokens; `net/http` sends ARM and Fabric requests.
OAuth2 source connections and private gateway connection creation are not supported
by the public sample. It does not change networking.

The previous workspace-name, connection-name lookup, managed-identity authentication,
and temporary-firewall flags have been replaced by the shared JSON configuration.

For the **separate private-endpoint/gateway/OAuth2 workflow**, run
`go run ./cmd/private-endpoint-gateway-oauth2 --config ../private-network.local.json --step gateway --check-only`.
Its source is [private_endpoint_gateway_oauth2.go](internal/mirroring/private_endpoint_gateway_oauth2.go). See the
[two-step instructions](../docs/private-network.md).

Each command has its own entry point under `cmd`; there is no scenario-switch
launcher. Common configuration, transport, mirror definitions, and monitoring
live in [shared.go](internal/mirroring/shared.go). From `go`, run `go test ./...`
to test shared behavior and compile all commands.

## Additional Workspace Identity scenarios

Copy [nsp.example.json](../nsp.example.json) or
[private-firewall.example.json](../private-firewall.example.json) to an ignored
local config at the repository root. Read the
[networking behavior and recovery guide](../docs/workspace-identity-networking.md).
From `go`:

| Scenario | Preflight command |
| --- | --- |
| [NSP Transition](cmd/nsp-transition-workspace-identity/main.go) | `go run ./cmd/nsp-transition-workspace-identity --config ../nsp.local.json --check-only` |
| [NSP Enforced](cmd/nsp-enforced-workspace-identity/main.go) | `go run ./cmd/nsp-enforced-workspace-identity --config ../nsp.local.json --check-only` |
| [Private Endpoint / temporary firewall](cmd/private-endpoint-firewall-workspace-identity/main.go) | `go run ./cmd/private-endpoint-firewall-workspace-identity --config ../private-firewall.local.json --check-only` |

Remove `--check-only` to run. Use unique mirror names and recovery files per run;
the recovery path is relative to the process working directory.
[workspace_identity.go](internal/mirroring/workspace_identity.go) shares identity
setup, and [network.go](internal/mirroring/network.go) handles network lifecycle.
Successful NSP associations persist; temporary firewall rules are restored.

## Prepared Selected networks

Use [selected-networks.example.json](../selected-networks.example.json) and the
[network prerequisites](../docs/workspace-identity-networking.md#prepared-selected-networks).
From `go`:

```shell
go run ./cmd/selected-networks --config ../selected-networks.local.json --check-only
go run ./cmd/selected-nsp-transition --config ../selected-networks.local.json --check-only
go run ./cmd/selected-nsp-enforced --config ../selected-networks.local.json --check-only
```

These commands preserve account firewall rules and trusted access. Remove
`--check-only` when ready, using distinct mirror names and recovery files.
Check the root catalog for each validation result.

## Prepared Private Endpoint + NSP Transition

Use [private-nsp.example.json](../private-nsp.example.json) and the
[prepared-network prerequisites](../docs/workspace-identity-networking.md#prepared-private-endpoint-with-nsp-transition).
From `go`:
`go run ./cmd/private-nsp-transition --config ../private-nsp.local.json --check-only`.
Remove `--check-only` to run. The sample preserves Disabled and trusted-workspace
settings; the Transition association remains on success.

## Prepared SecuredByPerimeter without an association

Use [secured-no-association.example.json](../secured-no-association.example.json)
and the [prerequisites](../docs/workspace-identity-networking.md#prepared-securedbyperimeter-without-an-association).
From `go`:
`go run ./cmd/secured-no-association --config ../secured-no-association.local.json --check-only`.
Remove `--check-only` to run. Account networking is preserved; no association is created.

## NSP with Fabric service-tag rules

Use [fabric-nsp.example.json](../fabric-nsp.example.json) and review the
[policy scope and recovery](../docs/workspace-identity-networking.md#nsp-with-scoped-fabric-service-tags).
From `go`, run the matching command with `--check-only` first:

| Prepared account / NSP mode | Command |
| --- | --- |
| Disabled / Enforced | `go run ./cmd/private-nsp-enforced --config ../fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Transition | `go run ./cmd/secured-nsp-transition --config ../fabric-nsp.local.json --check-only` |
| SecuredByPerimeter / Enforced | `go run ./cmd/secured-nsp-enforced --config ../fabric-nsp.local.json --check-only` |

Use distinct mirror names and recovery files. Remove `--check-only` to run.
