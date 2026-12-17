# Workspace Identity networking samples

These are standalone REST workflows. Check the root catalog for each
configuration's validation status and limitations. Every language has standalone entry points:

| Scenario | Configuration | Successful run | Failed run |
| --- | --- | --- | --- |
| All networks + NSP Transition | [nsp.example.json](../nsp.example.json) | Keeps the requested association in Transition | Removes only an association created by this run |
| All networks + NSP Enforced | [nsp.example.json](../nsp.example.json) | Keeps the requested association in Enforced | Removes only an association created by this run |
| Disabled + Private Endpoint + temporary firewall | [private-firewall.example.json](../private-firewall.example.json) | Restores original firewall settings, then restarts the newly created mirror | Restores temporary firewall changes |
| Prepared Selected networks + Workspace Identity | [selected-networks.example.json](../selected-networks.example.json) | Preserves existing network settings | Preserves existing network settings |
| Prepared Selected networks + NSP Transition or Enforced | [selected-networks.example.json](../selected-networks.example.json) | Keeps the requested association; preserves account firewall settings | Removes only an association created by this run |
| Prepared Disabled + Private Endpoint + NSP Transition | [private-nsp.example.json](../private-nsp.example.json) | Keeps Transition; leaves account networking and trusted access unchanged | Removes only an association created by this run |
| Prepared SecuredByPerimeter + Private Endpoint + no association | [secured-no-association.example.json](../secured-no-association.example.json) | Preserves existing network settings; does not create an association | Preserves existing network settings |
| Prepared Disabled + Private Endpoint + NSP Enforced + Fabric service tags | [fabric-nsp.example.json](../fabric-nsp.example.json) | Keeps scoped rules and Enforced association; account settings unchanged | Removes only an association created by this run |
| Prepared SecuredByPerimeter + Private Endpoint + NSP Transition or Enforced + Fabric service tags | [fabric-nsp.example.json](../fabric-nsp.example.json) | Keeps scoped rules and requested association; account settings unchanged | Removes only an association created by this run |

Use the [language commands](../README.md#available-samples) and start with
`--check-only` (`-CheckOnly` for PowerShell). This performs read-only preflight and
does not create a recovery file. Remove it only when ready to change resources.
No scenario switches credentials or invokes another language.

## Shared prerequisites

- An existing single-write-region NoSQL account, database, and containers.
- Account-key authentication already disabled.
- An existing Fabric workspace with a Workspace Identity and an active capacity.
  The Cosmos account hub and capacity must be in the same region.
- The signed-in Azure CLI user must be authorized for the target tenant, Fabric
  workspace, Cosmos account, data roles, and the network resources being modified.
  Use the [public workflow's permissions](../README.md#all-networks--workspace-identity-prerequisites)
  plus the network permissions described below.
- Continuous backup and Workspace Identity data roles are configured using the
  shared workflow. A periodic-to-continuous backup migration is irreversible.
  Existing continuous retention is preserved.

Use a unique mirror name. Existing mirrors are never overwritten. Matching
Workspace Identity cloud connections may be reused; an OAuth2 or different-account
connection with the same name is rejected.

## Configuration and recovery file

Copy the chosen example to an ignored `*.local.json` file. The common fields
have the same meanings as [mirror.example.json](../mirror.example.json).

| Additional field | Applies to | Meaning |
| --- | --- | --- |
| `networkStateFile` | All network entry points | A **new** file ending in `.local.json`, in an existing directory. Paths are relative to the process working directory, not the config file. |
| `mirroringRoleName` | All Workspace Identity workflows | Optional, defaults to `FabricMirroringRole`. Select an existing compatible custom role explicitly if the default name is occupied by a different role. Required actions and account assignment scope are still checked. |
| `nspResourceGroup` | NSP | Existing resource group in the Cosmos subscription for the perimeter. |
| `nspName` | NSP | Perimeter to create or reuse, in the Cosmos account hub region. |
| `nspProfileName` | NSP | Profile to create or reuse. Empty-profile scenarios require no rules. Fabric service-tag scenarios require a new profile or an existing exact three-rule policy. Existing rules are never modified. |
| `tenantId` | Private firewall, private NSP, SecuredByPerimeter, and Selected networks | Entra tenant containing the account and Fabric workspace. |

Before changing networking, the sample saves the resource IDs, original settings,
and subsequent operation state locally. A preexisting recovery file is rejected
to prevent overwriting recovery evidence. Keep it until you have checked the run's
outcome; use a different file for a later independent run.

Recovery is automatic on ordinary request/startup failures, but **not guaranteed
after process termination, machine shutdown, or a failed cleanup request**.
Read the saved file and verify Azure state before retrying. Concurrent changes
that differ from this run's expected settings are reported rather than overwritten.
Recovery failures return an error, not success.

## NSP Transition and Enforced

The `nsp-transition-workspace-identity` and `nsp-enforced-workspace-identity`
entry points require **Public access: All networks**. Use the separate
`selected-nsp-*` entry points for an already-prepared Selected networks account.
Neither group configures SecuredByPerimeter or creates Private Endpoints.

1. Validate the source, workspace, profile, name conflicts, and role definitions.
2. Configure continuous backup and Workspace Identity roles.
3. Create missing perimeter/profile resources. Create a uniquely named association,
   or reuse an already-synchronized association to exactly the requested profile
   and mode. Conflicting associations or nonempty profiles are rejected.
4. Wait for the Cosmos-side NSP configuration to report the requested mode.
5. Create/reuse the Workspace Identity cloud connection, create the mirror, and
   wait for `Running`.

The Transition entry point uses ARM's `Learning` access-mode value. With no profile
allow rules, it can fall back to public account access. The Enforced entry point
uses `Enforced`; it does not add a loader-IP rule or a public-access exception.
Data writers therefore need their own permitted path when enforcement is active.

An empty Enforced profile is a deny-by-default test configuration, not a general
Fabric network allow policy. Account firewall rules and trusted-service access
do not replace perimeter access rules in Enforced mode. The
[network-restricted mirroring guide](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network)
describes inbound rules for regional DataFactory and PowerBI service tags and
global PowerQueryOnline. These rules allow service-level traffic, not only one
workspace. The empty-profile samples do not install them. Check the catalog's
qualifications rather than treating an earlier initial-data result as proof of
continuous restricted-network replication.

The caller needs rights to read/create the perimeter and profile, associate the
Cosmos account, and delete an association for failure recovery. The NSP resource
group must already exist and the Network provider must be registered.

On success the association stays active. On failure, a newly created association
is removed and the Cosmos-side removal is checked. A reused association is never
deleted. Created perimeters, profiles, roles, connections, and mirrors are retained
for inspection; review these resources before deleting anything.

## Prepared Selected networks

The three `selected-*` entry points provision mirroring using **existing**
Selected networks settings. They do not silently open the account or add firewall
rules. Prepare the account through ARM REST or your existing network deployment:

- `publicNetworkAccess: Enabled`, `isVirtualNetworkFilterEnabled: true`, and
  allowed VNet subnet rules with Cosmos DB service endpoints.
- Scoped IP rules permitting cloud connection setup: the regional DataFactory,
  PowerBI, and PowerPlatformInfra service-tag prefixes, plus global PowerQueryOnline.
- The `EnableFabricNetworkAclBypass` capability, `networkAclBypass: AzureServices`,
  and the target Fabric workspace in `networkAclBypassResourceIds`.
- No private endpoint, to keep this scenario distinct from the private-endpoint tests.

Preflight checks the account mode, presence of VNet/IP rules, and the exact trusted
workspace binding. It does not prove individual firewall prefixes are sufficient;
the service's connection test runs during creation. See
[network-restricted mirroring](https://learn.microsoft.com/fabric/mirroring/azure-cosmos-db-private-network)
for the network prerequisites.

Use [selected-networks.example.json](../selected-networks.example.json). The
non-NSP entry point ignores the `nsp*` fields and requires no existing association.
The NSP entry points create/reuse an empty profile and the requested association
as described above. All three preserve the account's firewall and trusted-workspace
settings on both success and failure. This scope is intentionally different from
the temporary-firewall sample below.

Check the [scenario catalog](../README.md#configuration-support) for completed
validation; an implemented entry point is not evidence that an uncompleted test passed.

## Prepared Private Endpoint with NSP Transition

The `private-nsp-transition` entry points use [private-nsp.example.json](../private-nsp.example.json).
Prepare public access **Disabled**, an **Approved** Cosmos private endpoint, and
the exact Fabric trusted-workspace binding and bypass capability before running.
The samples do not create an endpoint, configure DNS, open public access, or
change account firewall rules. A pending endpoint or missing trusted-workspace
setting fails preflight before any writes.

The workflow creates or reuses an empty NSP profile and a Transition (`Learning`)
association, then creates the Workspace Identity cloud connection and mirror.
The association remains on success; ordinary failure removes only a newly
created association. Reused associations and the account's existing settings
are preserved. This is separate from the temporary-firewall workflow.

Initial replication and inserts/updates were verified with Disabled and
Transition active. This does not establish an Enforced result or prove that
Fabric's replication traffic uses the private endpoint.

## Prepared SecuredByPerimeter without an association

The `secured-no-association` entry points use
[secured-no-association.example.json](../secured-no-association.example.json).
They require an account already set to **SecuredByPerimeter**, an approved private
endpoint, Fabric trusted-workspace access, and **no NSP association**. Preflight
rejects a different mode or an existing association before writes.

The sample configures the usual backup/identity prerequisites and creates the
cloud connection and mirror. It does not change public access, firewall rules,
private endpoints, DNS, trusted-workspace settings, or perimeter resources.
Initial and incremental replication passed with these prepared settings.
That observation is specific to the tested deployment and does not prove that
the replication stream traverses the private endpoint or that public access is
permitted. This is not a sample for creating an NSP association.

## NSP with scoped Fabric service tags

Use [fabric-nsp.example.json](../fabric-nsp.example.json) for these independent
entry points:

- `private-nsp-enforced`: prepared **Disabled** account and **Enforced** association.
- `secured-nsp-transition`: prepared **SecuredByPerimeter** account and **Transition** association.
- `secured-nsp-enforced`: prepared **SecuredByPerimeter** account and **Enforced** association.

All three require an approved private endpoint and the existing Fabric
trusted-workspace settings. They do not change public access, account firewall
rules, endpoints, or DNS. Choose the command matching your prepared account.

The sample discovers the supported NSP service-tag names through ARM and
configures exactly three inbound rules: DataFactory and PowerBI for the shared
Cosmos/Fabric region, and global PowerQueryOnline. Missing regional tags cause an
explicit error, not a global-tag or IP-range fallback. **These rules trust service
address ranges, potentially shared by other tenants, not only your workspace.**
Review that scope before removing `--check-only`.

Use a new profile name, or an existing profile containing exactly that policy.
An existing empty, partial, broader, or different-region policy is rejected;
the sample does not overwrite or fill in a shared profile. New profiles/rules
are created before association, and the Cosmos-side effective policy must match
before connection creation proceeds. An existing association must match the
requested profile, mode, and rules; its mode is never silently changed.

Success retains the profile, rules, and association. Ordinary failure removes
only a newly created association, leaving its profile/rules for inspection.
A reused association and all preexisting rules are preserved. Recovery journals
record the intended service tags alongside the resource IDs.

Both replication phases passed for these exact configurations. In the tested
Disabled/Enforced case, adding these rules corrected the failure with an empty
profile without changing identity role assignments or relaxing the account mode.
An authentication error can include generic role/firewall advice: verify the
actual role and trust configuration, then check perimeter policy rather than
blindly granting additional permissions.

## Private Endpoint with temporary firewall setup

This sample requires **public access Disabled**, an approved private endpoint,
and **no NSP association**. It does not create the private endpoint or DNS.

1. Save the original public-access, IP-rule, VNet-filter, and VNet-rule settings.
2. Merge in the Fabric network-bypass capability and trusted workspace ID,
   preserving other capabilities and trusted resources.
3. Temporarily enable public access with scoped IPv4 service-tag prefixes:
   regional DataFactory, PowerBI, and PowerPlatformInfra, plus global PowerQueryOnline.
   The existing VNet settings are preserved. Missing service tags are errors.
4. Create/reuse the Workspace Identity cloud connection, create the mirror, and
   wait for `Running`.
5. Restore and verify the original firewall settings. Stop and restart only the
   newly created mirror to exercise startup with public access Disabled.

**Review this temporary exposure before running.** The rules permit service-tag
addresses, not just one client. They are discovered from ARM, never hard-coded,
and no `0.0.0.0/0` rule is used. On ordinary failure the original firewall is restored.

Trusted-workspace access and the Fabric bypass capability persist because ongoing
mirroring needs them. Roles and continuous backup also persist. This validates
mirroring from an account with a private endpoint; it does not prove that the
replication traffic traverses that endpoint.

## Verify actual data

`Running` confirms startup, not data arrival. Compare source rows and fields to
the mirror's SQL analytics endpoint, including an insert and update. Network
policy propagation and SQL schema synchronization can lag ARM completion.
The [scenario catalog](../README.md#configuration-support) distinguishes backend
validation from sample availability; offline tests and builds are not live data
validation of every language.
