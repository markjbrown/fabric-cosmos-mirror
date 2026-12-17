import { readFileSync } from "node:fs";
import {
  Api,
  asObject,
  asArray,
  asString,
  optionalString,
  sleep,
  fail,
  validateConfig,
  buildMirrorBody,
  startAndMonitor,
  ARM,
  VERSION,
} from "./shared.ts";
import type { ObjectValue } from "./shared.ts";
const equalsIgnoreCase = (a: string, b: string) =>
  a.toLowerCase() === b.toLowerCase();
const region = (s: string) => s.toLowerCase().replaceAll(" ", "");
async function run(config: ObjectValue, step: string, checkOnly: boolean) {
  const api = new Api(asString(config.fabricApiBase));
  const encodePath = encodeURIComponent;
  const scope =
    `/subscriptions/${asString(config.subscriptionId)}/resourceGroups/${encodePath(asString(config.resourceGroup))}` +
    `/providers/Microsoft.DocumentDB/databaseAccounts/${asString(config.accountName)}`;
  const accountUrl = `${ARM}${scope}?api-version=${VERSION}`;
  const providerUrl = `${ARM}/subscriptions/${asString(config.subscriptionId)}/providers/Microsoft.PowerPlatform`;
  const workspaceUrl = `${api.base}/workspaces/${asString(config.workspaceId)}`;
  const account = await api.request("GET", accountUrl);
  const properties = asObject(account.properties);
  const workspace = await api.request("GET", workspaceUrl);
  const vnet = await api.request(
    "GET",
    `${ARM}/subscriptions/${asString(config.subscriptionId)}` +
      `/resourceGroups/${encodePath(asString(config.vnetResourceGroup))}/providers/Microsoft.Network/virtualNetworks/${encodePath(asString(config.vnetName))}?api-version=2024-05-01`,
  );
  if (
    account.kind !== "GlobalDocumentDB" ||
    properties.enableMultipleWriteLocations ||
    asArray(properties.capabilities ?? []).some((value) =>
      [
        "EnableCassandra",
        "EnableGremlin",
        "EnableTable",
        "EnableMongo",
      ].includes(asString(asObject(value).name)),
    )
  ) {
    fail("A single-write-region Cosmos DB for NoSQL account is required");
  }
  if (properties.publicNetworkAccess !== "Disabled") {
    fail(
      "This private-network sample requires publicNetworkAccess Disabled; it never changes that setting",
    );
  }
  // Unlike public setup, this isolated workflow requires continuous backup to be ready already.
  const backup = asObject(properties.backupPolicy ?? {});
  if (
    backup.type !== "Continuous" ||
    ["InProgress", "Failed"].includes(
      optionalString(asObject(backup.migrationState ?? {}).status),
    ) ||
    properties.provisioningState !== "Succeeded"
  ) {
    fail(
      "Enable continuous backup and wait for the account to be ready before using this sample",
    );
  }
  // Use the Cosmos account hub, not the location of a secondary read replica.
  const regions = [
    asString(account.location),
    optionalString(workspace.capacityRegion),
    asString(vnet.location),
  ];
  if (
    !workspace.capacityId ||
    regions.some((r) => !r) ||
    new Set(regions.map(region)).size !== 1
  ) {
    fail(
      "Cosmos hub, Fabric capacity, and gateway VNet must be in the same region",
    );
  }
  const subnet = asArray(asObject(vnet.properties).subnets)
    .map(asObject)
    .find((s) =>
      equalsIgnoreCase(asString(s.name), asString(config.subnetName)),
    );
  if (
    !subnet ||
    !asArray(asObject(subnet.properties).delegations ?? []).some(
      (d) =>
        asObject(asObject(d).properties).serviceName ===
        "Microsoft.PowerPlatform/vnetaccesslinks",
    )
  ) {
    fail(
      "An existing subnet delegated to Microsoft.PowerPlatform/vnetaccesslinks is required",
    );
  }
  await api.request(
    "GET",
    `${ARM}${scope}/sqlDatabases/${encodePath(asString(config.database))}?api-version=${VERSION}`,
  );
  const containers = await api.items(
    `${ARM}${scope}/sqlDatabases/${encodePath(asString(config.database))}/containers?api-version=${VERSION}`,
  );
  if (
    asArray(config.containers).some(
      (containerName) => !containers.some((t) => t.name === containerName),
    )
  ) {
    fail("One or more selected containers do not exist");
  }
  // Bind the gateway to the supplied delegated subnet and the workspace's capacity.
  const network: ObjectValue = {
    subscriptionId: config.subscriptionId!,
    resourceGroupName: config.vnetResourceGroup!,
    virtualNetworkName: config.vnetName!,
    subnetName: config.subnetName!,
  };
  const expected = {
    type: "VirtualNetwork",
    displayName: config.gatewayName!,
    capacityId: workspace.capacityId!,
    inactivityMinutesBeforeSleep: 30,
    numberOfMemberGateways: 1,
    virtualNetworkAzureResource: network,
  };
  // A matching name is not enough: capacity and subnet must also agree before reuse.
  const gateways = (await api.items(api.base + "/gateways")).filter((g) =>
    equalsIgnoreCase(optionalString(g.displayName), asString(config.gatewayName)),
  );
  if (gateways.length > 1) {
    fail("Ambiguous gatewayName");
  }
  let gateway = gateways[0];
  if (
    gateway &&
    (gateway.type !== "VirtualNetwork" ||
      !equalsIgnoreCase(
        asString(gateway.capacityId),
        asString(workspace.capacityId),
      ) ||
      Object.entries(network).some(
        ([key, value]) =>
          !equalsIgnoreCase(
            asString(asObject(gateway!.virtualNetworkAzureResource)[key]),
            asString(value),
          ),
      ))
  ) {
    fail("Existing gateway has a different type, capacity, or VNet/subnet");
  }
  // The all-zero subscription segment is part of Fabric's trusted-workspace resource ID.
  const trusted =
    `/tenants/${asString(config.tenantId)}/subscriptions/00000000-0000-0000-0000-000000000000` +
    `/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/${asString(config.workspaceId)}`;
  const capabilities = asArray(properties.capabilities ?? []);
  const resources = asArray(properties.networkAclBypassResourceIds ?? []).map(
    asString,
  );
  const hasCapability = capabilities.some(
    (value) => asObject(value).name === "EnableFabricNetworkAclBypass",
  );
  const hasWorkspace = resources.some((r) => equalsIgnoreCase(r, trusted));
  const configured =
    hasCapability &&
    hasWorkspace &&
    properties.networkAclBypass === "AzureServices";
  const provider = await api.request(
    "GET",
    providerUrl + "?api-version=2021-04-01",
  );
  if (step === "gateway") {
    console.log(
      `Gateway: ${gateway ? asString(gateway.id) : "will create"}; trusted access configured: ${configured}`,
    );
    if (checkOnly) {
      console.log(
        "CHECK ONLY: no changes made. OAuth2 connection creation remains manual.",
      );
      return;
    }
    // Registration lets PowerPlatform link the gateway service into the delegated subnet.
    if (provider.registrationState !== "Registered") {
      await api.request(
        "POST",
        providerUrl + "/register?api-version=2021-04-01",
      );
      let ready = false;
      for (let i = 0; i < 60; i++) {
        if (
          (await api.request("GET", providerUrl + "?api-version=2021-04-01"))
            .registrationState === "Registered"
        ) {
          ready = true;
          break;
        }
        await sleep(5000);
      }
      if (!ready) {
        fail("PowerPlatform provider registration timed out");
      }
    }
    // Append to existing capability/workspace lists; do not change public access or IP rules.
    if (!configured) {
      await api.request("PATCH", accountUrl, {
        properties: {
          capabilities: hasCapability
            ? capabilities
            : [...capabilities, { name: "EnableFabricNetworkAclBypass" }],
          networkAclBypass: "AzureServices",
          networkAclBypassResourceIds: hasWorkspace
            ? resources
            : [...resources, trusted],
        },
      });
      let ready = false;
      for (let i = 0; i < 180; i++) {
        const state = asObject(
          (await api.request("GET", accountUrl)).properties,
        ).provisioningState;
        if (state === "Succeeded") {
          ready = true;
          break;
        }
        if (state === "Failed" || state === "Canceled") {
          fail("Trusted-access account update failed");
        }
        await sleep(10000);
      }
      if (!ready) {
        fail("Trusted-access update timed out");
      }
    }
    // Pause here for interactive OAuth2 setup; the gateway and its connection are separate resources.
    gateway ??= await api.request("POST", api.base + "/gateways", expected);
    console.log(`Gateway ID: ${asString(gateway.id)} (retained).`);
    console.log(
      `MANUAL STEP: In Fabric, create an Azure Cosmos DB v2 connection on gateway '${asString(config.gatewayName)}'` +
        ` using OAuth 2.0 and endpoint ${asString(properties.documentEndpoint)}. Test/save it, set connectionId, then run --step mirror.`,
    );
    return;
  }
  // The second step consumes prepared infrastructure and never repairs networking.
  if (!configured || !gateway || provider.registrationState !== "Registered") {
    fail("Run --step gateway first to prepare trusted access and the gateway");
  }
  if (!config.connectionId) {
    fail(
      "Create the OAuth2 connection manually in Fabric and set connectionId first",
    );
  }
  // Reject a pasted connection ID unless authentication, gateway and account all match.
  const connection = await api.request(
    "GET",
    api.base + "/connections/" + asString(config.connectionId),
  );
  const details = asObject(connection.connectionDetails);
  let host = asString(details.path);
  if (host.startsWith("{")) {
    host = asString(asObject(JSON.parse(host)).host);
  }
  if (
    connection.connectivityType !== "VirtualNetworkGateway" ||
    !equalsIgnoreCase(asString(connection.gatewayId), asString(gateway.id)) ||
    asObject(connection.credentialDetails).credentialType !== "OAuth2" ||
    details.type !== "CosmosDB" ||
    !equalsIgnoreCase(
      host.replace(/\/$/, ""),
      asString(properties.documentEndpoint).replace(/\/$/, ""),
    )
  ) {
    fail(
      "Connection must be OAuth2 / CosmosDB on this gateway and source account",
    );
  }
  if (
    (await api.items(workspaceUrl + "/mirroredDatabases")).some((m) =>
      equalsIgnoreCase(optionalString(m.displayName), asString(config.mirrorName)),
    )
  ) {
    fail(
      "Mirror already exists; choose a new mirrorName. Nothing was changed.",
    );
  }
  if (checkOnly) {
    console.log(
      "CHECK ONLY: gateway, trusted access and OAuth2 connection validated; no changes made.",
    );
    return;
  }
  const body = buildMirrorBody(config, asString(connection.id));
  const mirror = await api.request(
    "POST",
    workspaceUrl + "/mirroredDatabases",
    body,
  );
  const url = workspaceUrl + "/mirroredDatabases/" + asString(mirror.id);
  console.log(`Mirror ID: ${asString(mirror.id)} (retained on later failure)`);
  await startAndMonitor(api, url, mirror);
}
try {
  const args = process.argv.slice(2);
  const configIndex = args.indexOf("--config");
  const stepIndex = args.indexOf("--step");
  if (
    configIndex < 0 ||
    stepIndex < 0 ||
    !args[configIndex + 1] ||
    !["gateway", "mirror"].includes(args[stepIndex + 1] ?? "")
  ) {
    fail(
      "Usage: node private-endpoint-gateway-oauth2.ts --config <file> --step gateway|mirror [--check-only]",
    );
  }
  const remaining = args.filter(
    (_, i) =>
      ![configIndex, configIndex + 1, stepIndex, stepIndex + 1].includes(i),
  );
  if (remaining.some((a) => a !== "--check-only") || remaining.length > 1) {
    fail("Unknown or duplicate argument");
  }
  const raw = asObject(
    JSON.parse(
      readFileSync(args[configIndex + 1]!, "utf8").replace(/^\uFEFF/, ""),
    ),
  );
  raw.connectionName = raw.gatewayName!;
  for (const key of [
    "tenantId",
    "vnetResourceGroup",
    "vnetName",
    "subnetName",
    "gatewayName",
  ]) {
    if (!asString(raw[key]).trim()) {
      fail(`${key} must be a nonempty string`);
    }
  }
  for (const key of ["tenantId", "connectionId"]) {
    if (
      optionalString(raw[key]) &&
      !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(asString(raw[key]))
    ) {
      fail(`${key} must be a GUID`);
    }
  }
  await run(
    validateConfig(raw),
    args[stepIndex + 1]!,
    remaining.includes("--check-only"),
  );
} catch (e) {
  console.error(`ERROR: ${e instanceof Error ? e.message : String(e)}`);
  process.exitCode = 1;
}
