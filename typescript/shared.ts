import { readFileSync } from "node:fs";
import { execSync } from "node:child_process";
import { randomUUID } from "node:crypto";
type ObjectValue = {
  [key: string]: Value;
};
type Value = string | number | boolean | null | ObjectValue | Value[];
const asObject = (value: Value | undefined): ObjectValue => {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("Expected JSON object");
  }
  return value;
};
const asArray = (value: Value | undefined): Value[] => {
  if (!Array.isArray(value)) {
    throw new Error("Expected JSON array");
  }
  return value;
};
const asString = (value: Value | undefined): string => {
  if (typeof value !== "string") {
    throw new Error("Expected JSON string");
  }
  return value;
};
const optionalString = (value: Value | undefined): string =>
  value == null ? "" : asString(value);
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const fail = (message: string): never => {
  throw new Error(message);
};
const ARM = "https://management.azure.com";
const VERSION = "2024-11-15";
const GUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
class ApiError extends Error {
  status: number;
  body: string;
  constructor(status: number, body: string, id: string | null) {
    super(`HTTP ${status}: ${body} (requestId: ${id ?? "not returned"})`);
    this.status = status;
    this.body = body;
  }
}
function config(path: string): ObjectValue {
  return validateConfig(
    asObject(JSON.parse(readFileSync(path, "utf8").replace(/^\uFEFF/, ""))),
  );
}
function validateConfig(config: ObjectValue): ObjectValue {
  // Validate names, IDs and the API host before any token acquisition or resource changes.
  for (const key of [
    "subscriptionId",
    "resourceGroup",
    "accountName",
    "database",
    "workspaceId",
    "mirrorName",
    "connectionName",
  ]) {
    if (!asString(config[key]).trim()) {
      fail(`${key} must not be empty`);
    }
  }
  for (const key of [
    "subscriptionId",
    "workspaceId",
    "workspaceIdentityId",
    "folderId",
  ]) {
    if (optionalString(config[key]) && !GUID.test(asString(config[key]))) {
      fail(`${key} must be a GUID`);
    }
  }
  if (!/^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$/.test(asString(config.accountName))) {
    fail("Invalid accountName");
  }
  config.containers ??= [];
  const containers = asArray(config.containers).map(asString);
  if (
    containers.some((containerName) => !containerName.trim()) ||
    new Set(containers).size !== containers.length
  ) {
    fail("containers must be unique nonempty names");
  }
  config.fabricApiBase ??= "https://api.fabric.microsoft.com/v1";
  const u = new URL(asString(config.fabricApiBase));
  if (
    u.protocol !== "https:" ||
    u.pathname !== "/v1" ||
    u.search ||
    u.hash ||
    u.username ||
    u.password ||
    u.port ||
    !(
      u.hostname.endsWith(".fabric.microsoft.com") ||
      u.hostname.endsWith(".analysis.windows.net")
    )
  ) {
    fail("Invalid fabricApiBase");
  }
  return config;
}
class Api {
  tokens = new Map<
    string,
    {
      value: string;
      expires: number;
    }
  >();
  base: string;
  constructor(base: string) {
    this.base = base;
  }
  token(resource: string): string {
    // Use the signed-in user's token for setup; this is not the source connection's identity.
    const cached = this.tokens.get(resource);
    if (cached && cached.expires > Date.now()) {
      return cached.value;
    }
    // Both command strings are constants; no user input is interpolated into a shell.
    const command =
      resource === ARM
        ? "az account get-access-token --resource https://management.azure.com --output json --only-show-errors"
        : "az account get-access-token --resource https://api.fabric.microsoft.com --output json --only-show-errors";
    const t = asObject(
      JSON.parse(
        execSync(command, {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
        }),
      ),
    );
    const value = asString(t.accessToken);
    this.tokens.set(resource, { value, expires: Date.now() + 240000 });
    return value;
  }
  async request(
    method: string,
    url: string,
    body?: ObjectValue,
  ): Promise<ObjectValue> {
    const u = new URL(url);
    // Apply the same host restriction to pagination and operation URLs returned by the service.
    if (![new URL(this.base).origin, ARM].includes(u.origin)) {
      fail(`Unexpected API host: ${url}`);
    }
    let response: Response | undefined;
    for (let i = 0; i < 4; i++) {
      response = await fetch(url, {
        method,
        signal: AbortSignal.timeout(120000),
        redirect: "error",
        headers: {
          Authorization: `Bearer ${this.token(u.origin === ARM ? ARM : "fabric")}`,
          "Content-Type": "application/json",
        },
        body: body ? JSON.stringify(body) : undefined,
      });
      if (
        method !== "GET" ||
        ![429, 502, 503, 504].includes(response.status) ||
        i === 3
      ) {
        break;
      }
      await sleep(5000);
    }
    if (!response) {
      return fail("No response");
    }
    const text = await response.text();
    if (!response.ok) {
      throw new ApiError(
        response.status,
        text,
        response.headers.get("RequestId"),
      );
    }
    if (response.status === 202 && u.origin === ARM && method === "PATCH") {
      return {};
    }
    if (response.status === 202) {
      const isArm = u.origin === ARM;
      const header = isArm ? "Azure-AsyncOperation" : "Location";
      const location =
        response.headers.get(header) ?? fail(`202 omitted ${header}`);
      const resultUrl = isArm ? url : location.replace(/\/$/, "") + "/result";
      for (let i = 0; i < 120; i++) {
        await sleep(5000);
        const operation = await this.request("GET", location);
        if (
          ["Failed", "Canceled", "Cancelled"].includes(optionalString(operation.status))
        ) {
          fail(JSON.stringify(operation));
        }
        if (operation.status === "Succeeded") {
          if (isArm && method === "DELETE") return {};
          return this.request("GET", resultUrl);
        }
        if (!operation.status) {
          fail("Operation response omitted status");
        }
      }
      return fail("Operation timed out");
    }
    return text ? asObject(JSON.parse(text)) : {};
  }
  async items(url: string): Promise<ObjectValue[]> {
    // Do not assume connections, roles or mirrors fit on a single page.
    const items: ObjectValue[] = [];
    while (url) {
      const properties = await this.request("GET", url);
      items.push(...asArray(properties.value).map(asObject));
      url = optionalString(properties.continuationUri ?? properties.nextLink);
    }
    return items;
  }
}
function buildMirrorBody(
  config: ObjectValue,
  connectionId: string,
): ObjectValue {
  const mirrorProperties: ObjectValue = {
    source: {
      type: "CosmosDb",
      typeProperties: {
        connection: connectionId,
        database: config.database!,
      },
    },
    target: {
      type: "MountedRelationalDatabase",
      typeProperties: { defaultSchema: "dbo", format: "Delta" },
    },
  };
  // Omit mountedTables for the whole database; otherwise enumerate the selected containers.
  if (asArray(config.containers).length) {
    mirrorProperties.mountedTables = asArray(config.containers).map((name) => ({
      source: { typeProperties: { schemaName: "dbo", tableName: name } },
    }));
  }
  // Fabric accepts the definition and item metadata as two Base64-encoded JSON files.
  const parts = [
    { path: "mirroring.json", data: { properties: mirrorProperties } },
    {
      path: ".platform",
      data: {
        $schema:
          "https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json",
        metadata: { type: "MirroredDatabase", displayName: config.mirrorName },
        config: { version: "2.0", logicalId: randomUUID() },
      },
    },
  ].map((part) => ({
    path: part.path,
    payload: Buffer.from(JSON.stringify(part.data)).toString("base64"),
    payloadType: "InlineBase64",
  }));
  const body: ObjectValue = {
    displayName: config.mirrorName!,
    definition: { parts },
  };
  if (config.folderId) {
    body.folderId = config.folderId;
  }
  return body;
}


async function startAndMonitor(api: Api, url: string, mirror: ObjectValue, connectionId?: string) {
  // Retry only the explicit initializing response; do not hide other startup failures.
  let started = false;
  for (let i = 0; i < 60; i++) {
    try {
      await api.request("POST", url + "/startMirroring");
      started = true;
      break;
    } catch (e) {
      if (!(
        e instanceof ApiError &&
        e.status === 400 &&
        e.body.includes("Initializing")
      )) {
        throw e;
      }
    }
    await sleep(5000);
  }
  if (!started) {
    fail("Mirror initialization timed out");
  }
  // Running confirms startup, while per-table metrics show actual data arrival.
  for (let i = 0; i < 60; i++) {
    const state = await api.request("POST", url + "/getMirroringStatus");
    if (state.status === "Running") {
      console.log(
        JSON.stringify(
          {
            mirrorId: mirror.id,
            ...(connectionId ? { connectionId } : {}),
            status: "Running",
            tables: await api.request(
              "POST",
              url + "/getTablesMirroringStatus",
            ),
          },
          null,
          2,
        ),
      );
      console.log("Inspect table metrics to confirm data arrival.");
      return;
    }
    if (["Failed", "Stopped"].includes(optionalString(state.status))) {
      fail(JSON.stringify(state));
    }
    await sleep(5000);
  }
  fail("Mirroring did not reach Running within five minutes");
}

export {
  Api, ApiError, asObject, asArray, asString, optionalString, sleep, fail,
  config, validateConfig, buildMirrorBody, startAndMonitor, ARM, VERSION,
};
export type { ObjectValue };
