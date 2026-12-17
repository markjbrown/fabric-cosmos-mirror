import { randomUUID } from "node:crypto";
import {
  Api, asObject, asArray, asString, optionalString, sleep, fail, config,
  buildMirrorBody, startAndMonitor, ARM, VERSION,
} from "./shared.ts";
import type { ObjectValue } from "./shared.ts";
import type { Network } from "./network.ts";
const ACTIONS = [
  "Microsoft.DocumentDB/databaseAccounts/readMetadata",
  "Microsoft.DocumentDB/databaseAccounts/readAnalytics",
];
const ROLE = "FabricMirroringRole";

export async function run(config: ObjectValue, checkOnly: boolean, network?: Network) {
  // Finish read-only checks before enabling backup or granting data access.
  const api = new Api(asString(config.fabricApiBase));
  const scope =
    `/subscriptions/${asString(config.subscriptionId)}/resourceGroups/${encodeURIComponent(asString(config.resourceGroup))}` +
    `/providers/Microsoft.DocumentDB/databaseAccounts/${asString(config.accountName)}`;
  const accountUrl = `${ARM}${scope}?api-version=${VERSION}`;
  const arm = (path: string) => `${ARM}${scope}/${path}?api-version=${VERSION}`;
  const workspaceUrl = `${api.base}/workspaces/${asString(config.workspaceId)}`;
  let account = await api.request("GET", accountUrl);
  let properties = asObject(account.properties);
  if (
    !["Periodic", "Continuous"].includes(
      optionalString(asObject(properties.backupPolicy ?? {}).type),
    )
  ) {
    fail("Cannot determine the account backup policy");
  }
  if (
    asObject(asObject(properties.backupPolicy ?? {}).migrationState ?? {})
      .status === "Failed"
  ) {
    fail(
      "Continuous backup migration failed; resolve it before running this sample",
    );
  }
  const workspace = await api.request("GET", workspaceUrl);
  if (
    account.kind !== "GlobalDocumentDB" ||
    asArray(properties.capabilities ?? []).some((value) =>
      [
        "EnableCassandra",
        "EnableGremlin",
        "EnableTable",
        "EnableMongo",
      ].includes(asString(asObject(value).name)),
    )
  ) {
    fail("Only Cosmos DB for NoSQL is supported");
  }
  if (properties.enableMultipleWriteLocations) {
    fail("Multi-region write accounts are not supported");
  }
  // Cosmos role assignments use the workspace identity's object ID, not its App ID.
  const principal =
    optionalString(
      asObject(workspace.workspaceIdentity ?? {}).servicePrincipalId,
    ) ||
    fail(
      "Workspace has no identity; ask a Fabric workspace admin to create one",
    );
  if (
    optionalString(config.workspaceIdentityId) &&
    asString(config.workspaceIdentityId).toLowerCase() !==
      principal.toLowerCase()
  ) {
    fail("workspaceIdentityId must match servicePrincipalId, not App ID");
  }
  const hub = optionalString(account.location);
  const capacity = optionalString(workspace.capacityRegion);
  if (!hub || !capacity || !workspace.capacityId) {
    fail("Cannot determine hub/capacity region");
  }
  console.log(
    `Cosmos hub: ${hub}; Fabric capacity: ${capacity}; workspace identity: ${principal}`,
  );
  // Keep private networking in its separate sample instead of opening access or changing credentials.
  if (network) {
    await network.preflight(config, api, account, workspace, scope);
  } else if (
    (properties.publicNetworkAccess != null &&
      properties.publicNetworkAccess !== "Enabled") ||
    properties.isVirtualNetworkFilterEnabled ||
    asArray(properties.ipRules ?? []).length
  ) {
    if (
      hub.toLowerCase().replaceAll(" ", "") !==
      capacity.toLowerCase().replaceAll(" ", "")
    ) {
      fail(
        "Private networking requires matching Cosmos hub and Fabric capacity regions",
      );
    }
    fail(
      "Private-network region check passed, but VNet gateways rejected WorkspaceIdentity " +
        "(DMTS_InvalidCredentialTypeError). Use the separate private-network/OAuth2 sample. Networking was not changed.",
    );
  }
  await api.request(
    "GET",
    arm(`sqlDatabases/${encodeURIComponent(asString(config.database))}`),
  );
  const available = await api.items(
    arm(
      `sqlDatabases/${encodeURIComponent(asString(config.database))}/containers`,
    ),
  );
  for (const name of asArray(config.containers).map(asString)) {
    if (!available.some((value) => value.name === name)) {
      fail(`Container not found: ${name}`);
    }
  }
  const mirrors = await api.items(workspaceUrl + "/mirroredDatabases");
  if (
    mirrors.some(
      (m) =>
        optionalString(m.displayName).toLowerCase() ===
        asString(config.mirrorName).toLowerCase(),
    )
  ) {
    fail(
      "Mirror already exists; choose a new mirrorName. Nothing was changed.",
    );
  }
  const endpoint = asString(properties.documentEndpoint);
  // Reuse only a connection whose name, endpoint and Workspace Identity authentication match.
  const connections = (await api.items(api.base + "/connections")).filter(
    (value) =>
      optionalString(value.displayName).toLowerCase() ===
      asString(config.connectionName).toLowerCase(),
  );
  if (connections.length > 1) {
    fail("Ambiguous connectionName");
  }
  if (connections.length) {
    const existingConnection = connections[0];
    const details = asObject(existingConnection.connectionDetails);
    let host = asString(details.path);
    if (host.startsWith("{")) {
      host = asString(asObject(JSON.parse(host)).host);
    }
    if (
      details.type !== "CosmosDB" ||
      existingConnection.connectivityType !== "ShareableCloud" ||
      asObject(existingConnection.credentialDetails).credentialType !==
        "WorkspaceIdentity" ||
      host.replace(/\/$/, "").toLowerCase() !==
        endpoint.replace(/\/$/, "").toLowerCase()
    ) {
      fail("Existing connection has a different source or authentication type");
    }
  }
  // Reject conflicting roles rather than overwriting another application's permissions.
  const roleName = config.mirroringRoleName === undefined ? ROLE : asString(config.mirroringRoleName);
  if (!roleName.trim()) fail("mirroringRoleName must not be empty");
  const roles = (await api.items(arm("sqlRoleDefinitions"))).filter(
    (r) => asObject(r.properties).roleName === roleName,
  );
  if (roles.length > 1) {
    fail("Ambiguous FabricMirroringRole");
  }
  if (roles.length) {
    const actions = asArray(asObject(roles[0].properties).permissions).flatMap(
      (value) => asArray(asObject(value).dataActions).map(asString),
    );
    if (
      !ACTIONS.every((a) => actions.includes(a)) ||
      asArray(asObject(roles[0].properties).permissions).some(
        (value) => asArray(asObject(value).notDataActions ?? []).length,
      )
    ) {
      fail(
        "Existing FabricMirroringRole is missing required actions or has exclusions",
      );
    }
    if (
      !asArray(asObject(roles[0].properties).assignableScopes)
        .map(asString)
        .some((s) => s === "/" || s.toLowerCase() === scope.toLowerCase())
    ) {
      fail("Existing FabricMirroringRole cannot be assigned at account scope");
    }
  }
  const assignments = await api.items(arm("sqlRoleAssignments"));
  console.log(
    `Continuous backup: ${optionalString(asObject(properties.backupPolicy ?? {}).type)}; role: ${roles.length ? "present" : "missing"}`,
  );
  // All mutations are below this boundary, so preflight remains read-only.
  if (checkOnly) {
    console.log("CHECK ONLY: no changes made.");
    return;
  }
  // Preserve existing 7/30-day retention and do not restart an in-progress migration.
  if (
    asObject(properties.backupPolicy).type !== "Continuous" &&
    asObject(asObject(properties.backupPolicy).migrationState ?? {}).status !==
      "InProgress"
  ) {
    console.log(
      "Enabling Continuous7Days. Migration cannot be reversed to periodic backup.",
    );
    await api.request("PATCH", accountUrl, {
      properties: {
        backupPolicy: {
          type: "Continuous",
          continuousModeProperties: { tier: "Continuous7Days" },
        },
      },
    });
  }
  let ready = false;
  for (let i = 0; i < 180; i++) {
    properties = asObject((await api.request("GET", accountUrl)).properties);
    const backup = asObject(properties.backupPolicy);
    const migration = asObject(backup.migrationState ?? {}).status;
    if (
      migration === "Failed" ||
      ["Failed", "Canceled"].includes(
        optionalString(properties.provisioningState),
      )
    ) {
      fail("Backup/account update failed");
    }
    if (
      backup.type === "Continuous" &&
      migration !== "InProgress" &&
      properties.provisioningState === "Succeeded"
    ) {
      ready = true;
      break;
    }
    await sleep(10000);
  }
  if (!ready) {
    fail("Continuous backup not ready after 30 minutes");
  }
  const roleId = roles.length
    ? asString(roles[0].id)
    : asString(
        (
          await api.request("PUT", arm("sqlRoleDefinitions/" + randomUUID()), {
            properties: {
              roleName,
              type: "CustomRole",
              assignableScopes: [scope],
              permissions: [{ dataActions: ACTIONS }],
            },
          })
        ).id,
      );
  // Assign the tested account-level data roles to the workspace identity, not the caller.
  for (const roleDefinitionId of [
    roleId,
    `${scope}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002`,
  ]) {
    if (
      !assignments.some((a) => {
        const value = asObject(a.properties);
        return (
          optionalString(value.principalId).toLowerCase() ===
            principal.toLowerCase() &&
          optionalString(value.roleDefinitionId).toLowerCase() ===
            roleDefinitionId.toLowerCase() &&
          optionalString(value.scope).toLowerCase() === scope.toLowerCase()
        );
      })
    ) {
      await api.request("PUT", arm("sqlRoleAssignments/" + randomUUID()), {
        properties: {
          principalId: principal,
          roleDefinitionId: roleDefinitionId,
          scope,
        },
      });
    }
  }
  console.log(
    "RBAC configured; new assignments can take minutes to propagate.",
  );
  let succeeded = false;
  try {
    await network?.apply();
    await createAndStart(api, config, workspaceUrl, endpoint, connections, network);
    succeeded = true;
  } finally {
    await network?.finish(succeeded);
  }
}

async function createAndStart(
  api: Api, config: ObjectValue, workspaceUrl: string, endpoint: string,
  connections: ObjectValue[], network?: Network,
) {
  const connection =
    connections[0] ??
    (await api.request("POST", api.base + "/connections", {
      connectivityType: "ShareableCloud",
      displayName: config.connectionName!,
      connectionDetails: {
        type: "CosmosDB",
        creationMethod: "CosmosDB.Contents",
        parameters: [{ dataType: "Text", name: "host", value: endpoint }],
      },
      privacyLevel: "Organizational",
      credentialDetails: {
        singleSignOnType: "None",
        connectionEncryption: "NotEncrypted",
        skipTestConnection: false,
        credentials: { credentialType: "WorkspaceIdentity" },
      },
      allowUsageInUserControlledCode: true,
    }));
  console.log(
    `Connection ID: ${asString(connection.id)} (retained on later failure)`,
  );
  const body = buildMirrorBody(config, asString(connection.id));
  const mirror = await api.request(
    "POST",
    workspaceUrl + "/mirroredDatabases",
    body,
  );
  const url = workspaceUrl + "/mirroredDatabases/" + asString(mirror.id);
  console.log(
    `Mirror ID: ${asString(mirror.id)} (retained on startup failure)`,
  );
  await startAndMonitor(api, url, mirror, asString(connection.id));
  await network?.afterStart(url, mirror, connection);
}

export async function main(network?: Network) {
  try {
    const args = process.argv.slice(2);
    if (args.length === 1 && args[0] === "--help") {
      console.log("Usage: --config <file> [--check-only]");
      return;
    }
    const index = args.indexOf("--config");
    if (index < 0 || !args[index + 1]) {
      fail("Usage: --config <file> [--check-only]");
    }
    const remaining = args.filter((_, i) => i !== index && i !== index + 1);
    if (remaining.some((a) => a !== "--check-only") || remaining.length > 1) {
      fail(
        "Unknown or duplicate argument; only --config <file> and --check-only are supported",
      );
    }
    await run(config(args[index + 1]!), args.includes("--check-only"), network);
  } catch (e) {
    console.error(`ERROR: ${e instanceof Error ? e.message : String(e)}`);
    process.exitCode = 1;
  }
}
