import { closeSync, existsSync, fsyncSync, openSync, renameSync, statSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { randomUUID } from "node:crypto";
import { isIP } from "node:net";
import { Api, ApiError, ARM, VERSION, asArray, asObject, asString, optionalString, fail, sleep, startAndMonitor } from "./shared.ts";
import type { ObjectValue } from "./shared.ts";

const NETWORK_VERSION = "2025-01-01";
const NSP_CONFIG_VERSION = "2025-05-01-preview";
const region = (value: string) => value.toLowerCase().replaceAll(" ", "");
const equal = (left: string, right: string) => left.toLowerCase() === right.toLowerCase();
function validateSelected(config: ObjectValue, account: ObjectValue) {
  const p = asObject(account.properties);
  if (p.publicNetworkAccess !== "Enabled" || p.isVirtualNetworkFilterEnabled !== true ||
      !asArray(p.virtualNetworkRules ?? []).length || !asArray(p.ipRules ?? []).length ||
      asArray(p.privateEndpointConnections ?? []).length) {
    fail("Selected networks requires VNet rules, scoped IP rules, and no private endpoint");
  }
  validateTrustedWorkspace(config, account);
}
function validateTrustedWorkspace(config: ObjectValue, account: ObjectValue) {
  const p = asObject(account.properties);
  const tenant = asString(config.tenantId);
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(tenant)) fail("tenantId must be a GUID");
  const trusted = `/tenants/${tenant}/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/${asString(config.workspaceId)}`;
  if (p.networkAclBypass !== "AzureServices" ||
      !asArray(p.networkAclBypassResourceIds ?? []).map(asString).some(id => equal(id, trusted)) ||
      !asArray(p.capabilities ?? []).map(asObject).some(c => c.name === "EnableFabricNetworkAclBypass")) {
    fail("Configure Fabric trusted-workspace access on the account first");
  }
}
function validatePrivate(config: ObjectValue, account: ObjectValue, publicAccess = "Disabled") {
  const p = asObject(account.properties);
  if (p.publicNetworkAccess !== publicAccess ||
      !asArray(p.privateEndpointConnections ?? []).map(asObject).some(endpoint =>
        asObject(asObject(endpoint.properties).privateLinkServiceConnectionState).status === "Approved")) {
    fail(`This scenario requires public access ${publicAccess} with an approved private endpoint`);
  }
  validateTrustedWorkspace(config, account);
}
function canonical(value: ObjectValue[string] | undefined): string {
  if (Array.isArray(value)) return "[" + value.map(canonical).sort().join(",") + "]";
  if (value && typeof value === "object") {
    return "{" + Object.entries(value).sort(([a], [b]) => a.localeCompare(b))
      .map(([key, item]) => JSON.stringify(key) + ":" + canonical(item)).join(",") + "}";
  }
  return JSON.stringify(value ?? null);
}
const matchesFields = (properties: ObjectValue, expected: ObjectValue) =>
  Object.entries(expected).every(([key, value]) => canonical(properties[key]) === canonical(value));

async function optionalResource(api: Api, url: string): Promise<ObjectValue | undefined> {
  try { return await api.request("GET", url); }
  catch (error) {
    if (error instanceof ApiError && error.status === 404) return undefined;
    throw error;
  }
}

async function waitAccount(api: Api, url: string, expected: ObjectValue) {
  for (let i = 0; i < 180; i++) {
    const properties = asObject((await api.request("GET", url)).properties);
    if (["Failed", "Canceled"].includes(optionalString(properties.provisioningState))) fail("Account network update failed");
    if (properties.provisioningState === "Succeeded" && matchesFields(properties, expected)) return;
    await sleep(10000);
  }
  fail("Account network settings did not converge; inspect the saved network state");
}

export abstract class Network {
  protected api!: Api;
  protected configuration: ObjectValue = {};
  protected account: ObjectValue = {};
  protected scope = "";
  protected accountUrl = "";
  protected statePath = "";
  protected state: ObjectValue = {};
  protected started = false;

  async preflight(config: ObjectValue, api: Api, account: ObjectValue, workspace: ObjectValue, scope: string) {
    this.api = api;
    this.configuration = config;
    this.account = structuredClone(account);
    this.scope = scope;
    this.accountUrl = `${ARM}${scope}?api-version=${VERSION}`;
    if (region(asString(account.location)) !== region(asString(workspace.capacityRegion))) {
      fail("These network scenarios require matching Cosmos hub and Fabric capacity regions");
    }
    if (asObject(account.properties).disableLocalAuth !== true) fail("Disable account-key authentication before using this network scenario");
    this.statePath = asString(config.networkStateFile);
    if (!this.statePath.endsWith(".local.json")) fail("networkStateFile must name an ignored *.local.json recovery file");
    if (existsSync(this.statePath) || !statSync(dirname(this.statePath)).isDirectory()) {
      fail("networkStateFile must be a new file in an existing directory");
    }
    this.state = { accountId: scope, status: "preflight", networkBefore: {} };
  }

  protected write(path: string) {
    const file = openSync(path, "wx");
    try {
      writeFileSync(file, JSON.stringify(this.state, null, 2));
      fsyncSync(file);
    } finally { closeSync(file); }
  }
  protected begin() {
    this.write(this.statePath);
    this.started = true;
    console.log(`Network recovery state: ${resolve(this.statePath)}`);
  }
  protected save() {
    const temporary = this.statePath + ".tmp.local.json";
    this.write(temporary);
    renameSync(temporary, this.statePath);
  }
  abstract apply(): Promise<void>;
  abstract finish(succeeded: boolean): Promise<void>;
  async afterStart(_url: string, _mirror: ObjectValue, _connection: ObjectValue) {}
}

abstract class PreparedNetwork extends Network {
  async apply() {
    this.begin();
    console.log("Using prepared account rules and trusted-workspace access; networking is unchanged");
  }
  async finish(succeeded: boolean) {
    if (!this.started) return;
    this.state.status = succeeded ? "completed-network-unchanged" : "failed-network-unchanged";
    this.save();
  }
}

export class SelectedNetwork extends PreparedNetwork {
  override async preflight(config: ObjectValue, api: Api, account: ObjectValue, workspace: ObjectValue, scope: string) {
    await super.preflight(config, api, account, workspace, scope);
    validateSelected(config, account);
    if ((await api.items(`${ARM}${scope}/networkSecurityPerimeterConfigurations?api-version=${NSP_CONFIG_VERSION}`)).length) {
      fail("Use the dedicated Selected networks NSP entry point for an associated account");
    }
    this.state.scenario = "selected-networks";
  }
}

export class SecuredNetwork extends PreparedNetwork {
  override async preflight(config: ObjectValue, api: Api, account: ObjectValue, workspace: ObjectValue, scope: string) {
    await super.preflight(config, api, account, workspace, scope);
    validatePrivate(config, account, "SecuredByPerimeter");
    if ((await api.items(`${ARM}${scope}/networkSecurityPerimeterConfigurations?api-version=${NSP_CONFIG_VERSION}`)).length) {
      fail("This SecuredByPerimeter scenario requires no NSP association");
    }
    this.state.scenario = "secured-no-association";
  }
}

export class NspNetwork extends Network {
  private mode: "Learning" | "Enforced";
  private selected: boolean;
  private privateEndpoint: boolean;
  private nspId = "";
  private profileId = "";
  private nspUrl = "";
  private profileUrl = "";
  private configUrl = "";
  private associationId = "";
  private associationUrl = "";
  private nsp?: ObjectValue;
  private profile?: ObjectValue;
  private reuse = false;
  private createdAssociation = false;
  private fabricAccess?: "Disabled" | "SecuredByPerimeter";
  private tags: string[] = [];

  constructor(mode: "Learning" | "Enforced", selected = false, privateEndpoint = false, fabricAccess?: "Disabled" | "SecuredByPerimeter") {
    super();
    if (Number(selected) + Number(privateEndpoint) + Number(fabricAccess !== undefined) > 1) fail("Select exactly one prepared account network configuration");
    this.mode = mode;
    this.selected = selected;
    this.privateEndpoint = privateEndpoint;
    this.fabricAccess = fabricAccess;
  }

  override async preflight(config: ObjectValue, api: Api, account: ObjectValue, workspace: ObjectValue, scope: string) {
    await super.preflight(config, api, account, workspace, scope);
    const properties = asObject(account.properties);
    if (this.selected) validateSelected(config, account);
    else if (this.fabricAccess) {
      validatePrivate(config, account, this.fabricAccess);
      const location = region(asString(account.location));
      const available = (await api.items(`${ARM}/subscriptions/${asString(config.subscriptionId)}/providers/Microsoft.Network/locations/${location}/nspServiceTags?api-version=${NETWORK_VERSION}`))
        .flatMap(item => asArray(item.serviceTags).map(asString));
      this.tags = [`DataFactory.${location}`, "PowerQueryOnline", `PowerBI.${location}`].map(requested => {
        const tag = available.find(value => equal(value, requested));
        return tag ?? fail(`Required NSP service tag is unavailable: ${requested}`);
      });
    }
    else if (this.privateEndpoint) validatePrivate(config, account);
    else if ((properties.publicNetworkAccess ?? "Enabled") !== "Enabled" ||
        properties.isVirtualNetworkFilterEnabled || asArray(properties.ipRules ?? []).length) {
      fail("This NSP scenario requires Public access: All networks");
    }
    for (const key of ["nspResourceGroup", "nspName", "nspProfileName"]) {
      if (!asString(config[key]).trim()) fail(`${key} must not be empty`);
    }
    const group = `/subscriptions/${asString(config.subscriptionId)}/resourceGroups/${encodeURIComponent(asString(config.nspResourceGroup))}`;
    await api.request("GET", `${ARM}${group}?api-version=2021-04-01`);
    this.nspId = `${group}/providers/Microsoft.Network/networkSecurityPerimeters/${encodeURIComponent(asString(config.nspName))}`;
    this.profileId = this.nspId + "/profiles/" + encodeURIComponent(asString(config.nspProfileName));
    this.nspUrl = `${ARM}${this.nspId}?api-version=${NETWORK_VERSION}`;
    this.profileUrl = `${ARM}${this.profileId}?api-version=${NETWORK_VERSION}`;
    this.configUrl = `${ARM}${scope}/networkSecurityPerimeterConfigurations?api-version=${NSP_CONFIG_VERSION}`;
    this.nsp = await optionalResource(api, this.nspUrl);
    if (this.nsp && region(asString(this.nsp.location)) !== region(asString(account.location))) fail("Existing NSP is in a different region");
    this.profile = this.nsp ? await optionalResource(api, this.profileUrl) : undefined;
    if (this.profile && !this.rulesMatch(await api.items(`${ARM}${this.profileId}/accessRules?api-version=${NETWORK_VERSION}`))) {
      fail("Existing NSP profile does not match the scenario policy; existing rules will not be changed");
    }
    const configurations = await api.items(this.configUrl);
    this.reuse = configurations.length > 0;
    if (this.reuse && (configurations.length !== 1 || !this.matches(configurations[0]))) {
      fail("Existing NSP association differs from the requested profile/mode; nothing was changed");
    }
    const name = this.reuse
      ? asString(asObject(asObject(configurations[0].properties).resourceAssociation).name)
      : randomUUID();
    this.associationId = this.nspId + "/resourceAssociations/" + encodeURIComponent(name);
    this.associationUrl = `${ARM}${this.associationId}?api-version=${NETWORK_VERSION}`;
    Object.assign(this.state, { scenario: "nsp", accessMode: this.mode, nspId: this.nspId,
      profileId: this.profileId, associationId: this.associationId, reusedAssociation: this.reuse, serviceTags: this.tags });
  }

  private rulesMatch(rules: ObjectValue[]) {
    if (!this.tags.length) return rules.length === 0;
    if (rules.length !== this.tags.length) return false;
    const actual: string[] = [];
    for (const rule of rules) {
      const p = asObject(rule.properties ?? rule);
      if (p.direction !== "Inbound" || asArray(p.serviceTags ?? []).length !== 1 ||
          ["addressPrefixes", "subscriptions", "fullyQualifiedDomainNames", "networkSecurityPerimeters", "emailAddresses", "phoneNumbers"]
            .some(key => asArray(p[key] ?? []).length)) return false;
      actual.push(...asArray(p.serviceTags).map(asString).map(tag => tag.toLowerCase()));
    }
    return canonical(actual) === canonical(this.tags.map(tag => tag.toLowerCase()));
  }

  private matches(configuration: ObjectValue) {
    const p = asObject(configuration.properties);
    return p.provisioningState === "Succeeded" &&
      equal(asString(asObject(p.networkSecurityPerimeter).id), this.nspId) &&
      equal(asString(asObject(p.profile).name), asString(this.configuration.nspProfileName)) &&
      this.rulesMatch(asArray(asObject(p.profile).accessRules ?? []).map(asObject)) &&
      asObject(p.resourceAssociation).accessMode === this.mode;
  }

  async apply() {
    this.begin();
    if (this.fabricAccess) {
      validatePrivate(this.configuration, await this.api.request("GET", this.accountUrl), this.fabricAccess);
      const current = await optionalResource(this.api, this.profileUrl);
      if (Boolean(current) !== Boolean(this.profile) ||
          (current && !this.rulesMatch(await this.api.items(`${ARM}${this.profileId}/accessRules?api-version=${NETWORK_VERSION}`)))) {
        fail("NSP profile changed after preflight; nothing was overwritten");
      }
    }
    if (this.reuse) {
      console.log(`Reusing NSP association: ${this.associationId}`);
      return;
    }
    if (!this.nsp) {
      await this.api.request("PUT", this.nspUrl, { location: this.account.location!, properties: {} });
      console.log(`NSP retained: ${this.nspId}`);
    }
    if (!this.profile) {
      await this.api.request("PUT", this.profileUrl, { properties: {} });
      for (const [index, tag] of this.tags.entries()) {
        const url = `${ARM}${this.profileId}/accessRules/fabric-${index + 1}?api-version=${NETWORK_VERSION}`;
        if (await optionalResource(this.api, url)) fail("NSP rule appeared concurrently; refusing overwrite");
        await this.api.request("PUT", url, { properties: { direction: "Inbound", serviceTags: [tag] } });
      }
      if (this.tags.length && !this.rulesMatch(await this.api.items(`${ARM}${this.profileId}/accessRules?api-version=${NETWORK_VERSION}`))) {
        fail("Created Fabric NSP rules could not be verified");
      }
    }
    if ((await this.api.items(this.configUrl)).length || await optionalResource(this.api, this.associationUrl)) {
      fail("NSP association changed after preflight; refusing to overwrite it");
    }
    this.createdAssociation = true;
    this.state.status = "creating-association";
    this.save();
    await this.api.request("PUT", this.associationUrl, { properties: {
      accessMode: this.mode, privateLinkResource: { id: this.scope }, profile: { id: this.profileId },
    }});
    for (let i = 0; i < 180; i++) {
      const configurations = await this.api.items(this.configUrl);
      if (configurations.length === 1 && this.matches(configurations[0])) {
        this.state.status = "association-ready";
        this.save();
        console.log(`NSP association active: ${this.associationId} (${this.mode})`);
        return;
      }
      await sleep(10000);
    }
    fail("Cosmos NSP configuration did not synchronize");
  }

  async finish(succeeded: boolean) {
    if (!this.started) return;
    if (!succeeded && this.createdAssociation) {
      const association = await optionalResource(this.api, this.associationUrl);
      if (association) {
        const p = asObject(association.properties);
        if (!equal(asString(asObject(p.privateLinkResource).id), this.scope) ||
            !equal(asString(asObject(p.profile).id), this.profileId) || p.accessMode !== this.mode) {
          fail("Created association changed concurrently; manual recovery required");
        }
        await this.api.request("DELETE", this.associationUrl);
      }
      let removed = false;
      for (let i = 0; i < 180; i++) {
        const configurations = await this.api.items(this.configUrl);
        if (!configurations.some(c => {
          const p = asObject(c.properties);
          return equal(asString(asObject(p.networkSecurityPerimeter).id), this.nspId) &&
            asObject(p.resourceAssociation).name === this.associationId.split("/").at(-1);
        })) { removed = true; break; }
        await sleep(10000);
      }
      if (!removed) fail("NSP rollback could not be verified; use the saved recovery state");
      console.log("Removed only this run's NSP association; other created resources were retained");
    }
    this.state.status = succeeded ? "configured" : "failed-association-restored";
    this.save();
  }
}

export class FirewallNetwork extends Network {
  private original: ObjectValue = {};
  private temporary: ObjectValue = {};
  private trusted = "";
  private changed = false;
  private restored = false;

  override async preflight(config: ObjectValue, api: Api, account: ObjectValue, workspace: ObjectValue, scope: string) {
    await super.preflight(config, api, account, workspace, scope);
    const properties = asObject(account.properties);
    if (properties.publicNetworkAccess !== "Disabled") fail("This scenario requires public access Disabled with an approved private endpoint");
    if (!asArray(properties.privateEndpointConnections ?? []).some(p =>
      asObject(asObject(asObject(p).properties ?? {}).privateLinkServiceConnectionState ?? {}).status === "Approved")) {
      fail("An approved Cosmos private endpoint is required");
    }
    if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(asString(config.tenantId))) fail("tenantId must be a GUID");
    if ((await api.items(`${ARM}${scope}/networkSecurityPerimeterConfigurations?api-version=${NSP_CONFIG_VERSION}`)).length) {
      fail("This temporary-firewall scenario does not support an NSP association");
    }
    this.original = { publicNetworkAccess: "Disabled", ipRules: structuredClone(properties.ipRules ?? []),
      isVirtualNetworkFilterEnabled: properties.isVirtualNetworkFilterEnabled === true,
      virtualNetworkRules: structuredClone(properties.virtualNetworkRules ?? []) };
    Object.assign(this.state, { scenario: "private-endpoint-firewall", networkBefore: this.original });
    const url = `${ARM}/subscriptions/${asString(config.subscriptionId)}/providers/Microsoft.Network/locations/${region(asString(account.location))}/serviceTags?api-version=2024-05-01`;
    const tags = asArray((await api.request("GET", url)).values).map(asObject);
    const prefixes = new Set<string>();
    for (const service of ["DataFactory", "PowerBI", "PowerPlatformInfra", "PowerQueryOnline"]) {
      const matches = tags.filter(tag => {
        const p = asObject(tag.properties);
        return service === "PowerQueryOnline" ? tag.name === service
          : p.systemService === service && region(optionalString(p.region)) === region(asString(account.location));
      });
      const addresses = new Set<string>();
      for (const tag of matches) {
        for (const prefix of asArray(asObject(tag.properties).addressPrefixes).map(asString)) {
          const parts = prefix.split("/");
          if (isIP(parts[0]) === 6) continue;
          const bits = parts[1] === undefined ? 32 : Number(parts[1]);
          if (isIP(parts[0]) !== 4 || parts.length > 2 || !Number.isInteger(bits) || bits < 1 || bits > 32) {
            fail("Invalid or overly broad IPv4 service-tag prefix");
          }
          addresses.add(`${parts[0]}/${bits}`);
        }
      }
      if (!addresses.size) fail(`No scoped IPv4 service-tag prefixes found for ${service}`);
      for (const prefix of addresses) prefixes.add(prefix);
    }
    this.temporary = { ...this.original, publicNetworkAccess: "Enabled",
      ipRules: [...prefixes].sort().map(ipAddressOrRange => ({ ipAddressOrRange })) };
    this.trusted = `/tenants/${asString(config.tenantId)}/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/${asString(config.workspaceId)}`;
  }

  async apply() {
    this.begin();
    const properties = asObject((await this.api.request("GET", this.accountUrl)).properties);
    if (!matchesFields(properties, this.original)) fail("Account networking changed after preflight; refusing temporary access");
    const capabilities = asArray(properties.capabilities ?? []).map(asObject);
    const resources = asArray(properties.networkAclBypassResourceIds ?? []).map(asString);
    if (!capabilities.some(c => c.name === "EnableFabricNetworkAclBypass")) capabilities.push({ name: "EnableFabricNetworkAclBypass" });
    if (!resources.some(r => equal(r, this.trusted))) resources.push(this.trusted);
    const trusted = { capabilities, networkAclBypass: "AzureServices", networkAclBypassResourceIds: resources };
    if (!matchesFields(properties, trusted)) {
      await this.api.request("PATCH", this.accountUrl, { properties: trusted });
      await waitAccount(this.api, this.accountUrl, trusted);
    }
    this.changed = true;
    this.state.status = "temporary-firewall";
    this.state.temporaryNetwork = this.temporary;
    this.save();
    await this.api.request("PATCH", this.accountUrl, { properties: this.temporary });
    await waitAccount(this.api, this.accountUrl, this.temporary);
  }

  private async restore() {
    if (!this.changed || this.restored) return;
    const properties = asObject((await this.api.request("GET", this.accountUrl)).properties);
    if (!matchesFields(properties, this.original)) {
      if (!matchesFields(properties, this.temporary)) fail("Account networking changed concurrently; use the recovery file instead of overwriting it");
      await this.api.request("PATCH", this.accountUrl, { properties: this.original });
    }
    await waitAccount(this.api, this.accountUrl, this.original);
    this.restored = true;
    this.state.status = "firewall-restored";
    this.save();
    console.log("Original public access and firewall rules restored; trusted-workspace access retained");
  }

  override async afterStart(url: string, mirror: ObjectValue, connection: ObjectValue) {
    await this.restore();
    await this.api.request("POST", url + "/stopMirroring");
    let stopped = false;
    for (let i = 0; i < 120; i++) {
      const status = (await this.api.request("POST", url + "/getMirroringStatus")).status;
      if (status === "Stopped") { stopped = true; break; }
      if (status === "Failed") fail("Mirror failed while stopping after firewall restoration");
      await sleep(5000);
    }
    if (!stopped) fail("Mirror did not stop after firewall restoration");
    await startAndMonitor(this.api, url, mirror, asString(connection.id));
  }

  async finish(succeeded: boolean) {
    if (!this.started) return;
    await this.restore();
    this.state.status = succeeded ? "completed-firewall-restored" : "failed-firewall-restored";
    this.save();
  }
}
