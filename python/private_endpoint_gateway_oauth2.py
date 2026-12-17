"""Two steps: prepare a VNet gateway, then mirror using an existing OAuth2 connection."""

import argparse
import json
import sys
import time
import uuid
from pathlib import Path
from urllib.parse import quote

import requests

from shared import ARM, VERSION, Api, ApiError, validate_config, mirror_body, region, start_and_monitor


def load_private_config(path):
    raw = json.loads(Path(path).read_text(encoding="utf-8-sig"))
    # Reuse validation without making a source connection name part of this workflow.
    raw["connectionName"] = raw.get("gatewayName", "")
    for key in (
        "tenantId",
        "vnetResourceGroup",
        "vnetName",
        "subnetName",
        "gatewayName",
    ):
        if not isinstance(raw.get(key), str) or not raw[key].strip():
            raise ValueError(f"{key} must be a nonempty string")
    for key in ("tenantId", "connectionId"):
        if raw.get(key):
            uuid.UUID(raw[key])
    return validate_config(raw)


def gateway_body(config, capacity):
    # Bind a one-member gateway to the existing subnet and the workspace's capacity.
    return dict(
        type="VirtualNetwork",
        displayName=config["gatewayName"],
        capacityId=capacity,
        inactivityMinutesBeforeSleep=30,
        numberOfMemberGateways=1,
        virtualNetworkAzureResource=dict(
            subscriptionId=config["subscriptionId"],
            resourceGroupName=config["vnetResourceGroup"],
            virtualNetworkName=config["vnetName"],
            subnetName=config["subnetName"],
        ),
    )


def validate_gateway(gateway, expected):
    # Never reuse a name that points to another capacity or network.
    if (
        gateway["type"] != "VirtualNetwork"
        or gateway["capacityId"].lower() != expected["capacityId"].lower()
    ):
        raise ValueError("Existing gateway has a different type or capacity")
    actual = gateway["virtualNetworkAzureResource"]
    if any(
        actual[k].lower() != v.lower()
        for k, v in expected["virtualNetworkAzureResource"].items()
    ):
        raise ValueError("Existing gateway is bound to a different VNet/subnet")


def validate_connection(connection, gateway_id, endpoint):
    # The manually created connection must match all three: OAuth2, gateway and Cosmos account.
    details = connection["connectionDetails"]
    host = details["path"]
    if host.startswith("{"):
        host = json.loads(host)["host"]
    if (
        connection["connectivityType"] != "VirtualNetworkGateway"
        or connection["gatewayId"].lower() != gateway_id.lower()
        or connection["credentialDetails"]["credentialType"] != "OAuth2"
        or details["type"] != "CosmosDB"
        or host.rstrip("/").lower() != endpoint.rstrip("/").lower()
    ):
        raise ValueError(
            "Connection must be OAuth2 / CosmosDB on this gateway and source account"
        )


def run_private(config, api, step, check_only=False):
    encode_path = lambda value: quote(value, safe="")
    scope = (
        f"/subscriptions/{config['subscriptionId']}/resourceGroups/{encode_path(config['resourceGroup'])}"
        f"/providers/Microsoft.DocumentDB/databaseAccounts/{config['accountName']}"
    )
    account_url = f"{ARM}{scope}?api-version={VERSION}"
    vnet_url = (
        f"{ARM}/subscriptions/{config['subscriptionId']}/resourceGroups/{encode_path(config['vnetResourceGroup'])}"
        f"/providers/Microsoft.Network/virtualNetworks/{encode_path(config['vnetName'])}?api-version=2024-05-01"
    )
    provider_url = f"{ARM}/subscriptions/{config['subscriptionId']}/providers/Microsoft.PowerPlatform"
    workspace_url = f"{api.base}/workspaces/{config['workspaceId']}"
    # Both steps check the existing source/network before any provider or account updates.
    account = api.request("GET", account_url)
    properties = account["properties"]
    workspace = api.request("GET", workspace_url)
    vnet = api.request("GET", vnet_url)
    if (
        account["kind"] != "GlobalDocumentDB"
        or any(
            cap["name"]
            in {"EnableCassandra", "EnableGremlin", "EnableTable", "EnableMongo"}
            for cap in properties.get("capabilities", [])
        )
        or properties.get("enableMultipleWriteLocations")
    ):
        raise ValueError(
            "A single-write-region Cosmos DB for NoSQL account is required"
        )
    if properties.get("publicNetworkAccess") != "Disabled":
        raise ValueError(
            "This private-network sample requires publicNetworkAccess Disabled; it never changes that setting"
        )
    # This isolated scenario requires PITR/RBAC preparation; it does not run public setup.
    backup = properties.get("backupPolicy") or {}
    if (
        backup.get("type") != "Continuous"
        or (backup.get("migrationState") or {}).get("status")
        in ("InProgress", "Failed")
        or properties.get("provisioningState") != "Succeeded"
    ):
        raise ValueError(
            "Enable continuous backup and wait for the account to be ready before using this sample"
        )
    # Compare the account hub, not a secondary Cosmos read region.
    regions = [
        account["location"],
        workspace.get("capacityRegion", ""),
        vnet["location"],
    ]
    if (
        not workspace.get("capacityId")
        or not all(regions)
        or len({region(r) for r in regions}) != 1
    ):
        raise ValueError(
            "Cosmos hub, Fabric capacity, and gateway VNet must be in the same region"
        )
    subnet = next(
        (
            s
            for s in vnet["properties"]["subnets"]
            if s["name"].lower() == config["subnetName"].lower()
        ),
        None,
    )
    if not subnet or not any(
        d["properties"]["serviceName"] == "Microsoft.PowerPlatform/vnetaccesslinks"
        for d in subnet["properties"].get("delegations", [])
    ):
        raise ValueError(
            "An existing subnet delegated to Microsoft.PowerPlatform/vnetaccesslinks is required"
        )
    api.request(
        "GET",
        f"{ARM}{scope}/sqlDatabases/{encode_path(config['database'])}?api-version={VERSION}",
    )
    containers = api.items(
        f"{ARM}{scope}/sqlDatabases/{encode_path(config['database'])}/containers?api-version={VERSION}"
    )
    if set(config["containers"]) - {t["name"] for t in containers}:
        raise ValueError("One or more selected containers do not exist")
    # Reusing a matching gateway makes it safe to resume after the manual sign-in step.
    expected = gateway_body(config, workspace["capacityId"])
    matches = [
        g
        for g in api.items(api.base + "/gateways")
        if (g.get("displayName") or "").lower() == config["gatewayName"].lower()
    ]
    if len(matches) > 1:
        raise ValueError("Ambiguous gatewayName")
    gateway = matches[0] if matches else None
    if gateway:
        validate_gateway(gateway, expected)
    # Fabric's trusted-workspace resource ID uses this fixed subscription placeholder.
    trusted = (
        f"/tenants/{config['tenantId']}/subscriptions/00000000-0000-0000-0000-000000000000"
        f"/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{config['workspaceId']}"
    )
    capabilities = properties.get("capabilities") or []
    resources = properties.get("networkAclBypassResourceIds") or []
    configured = (
        any(cap["name"] == "EnableFabricNetworkAclBypass" for cap in capabilities)
        and properties.get("networkAclBypass") == "AzureServices"
        and trusted.lower() in {r.lower() for r in resources}
    )
    provider = api.request("GET", provider_url + "?api-version=2021-04-01")
    if step == "gateway":
        print(
            f"Gateway: {gateway['id'] if gateway else 'will create'}; trusted access configured: {configured}"
        )
        if check_only:
            print(
                "CHECK ONLY: no changes made. OAuth2 connection creation remains manual."
            )
            return
        # PowerPlatform registration allows the gateway service to link into the delegated subnet.
        if provider["registrationState"] != "Registered":
            api.request("POST", provider_url + "/register?api-version=2021-04-01")
            for _ in range(60):
                if (
                    api.request("GET", provider_url + "?api-version=2021-04-01")[
                        "registrationState"
                    ]
                    == "Registered"
                ):
                    break
                time.sleep(5)
            else:
                raise TimeoutError("PowerPlatform provider registration timed out")
        # Merge trusted access into existing lists; leave public access, IP rules and endpoints untouched.
        if not configured:
            if not any(
                cap["name"] == "EnableFabricNetworkAclBypass" for cap in capabilities
            ):
                capabilities = capabilities + [
                    dict(name="EnableFabricNetworkAclBypass")
                ]
            if trusted.lower() not in {r.lower() for r in resources}:
                resources = resources + [trusted]
            api.request(
                "PATCH",
                account_url,
                dict(
                    properties=dict(
                        capabilities=capabilities,
                        networkAclBypass="AzureServices",
                        networkAclBypassResourceIds=resources,
                    )
                ),
            )
            for _ in range(180):
                state = api.request("GET", account_url)["properties"][
                    "provisioningState"
                ]
                if state == "Succeeded":
                    break
                if state in ("Failed", "Canceled"):
                    raise RuntimeError("Trusted-access account update failed")
                time.sleep(10)
            else:
                raise TimeoutError("Trusted-access update timed out")
        # Stop at the manual OAuth2 handoff: creating a gateway does not create its connection.
        gateway = gateway or api.request("POST", api.base + "/gateways", expected)
        print(f"Gateway ID: {gateway['id']} (retained).")
        print(
            f"MANUAL STEP: In Fabric, create an Azure Cosmos DB v2 connection on gateway "
            f"'{config['gatewayName']}' using OAuth 2.0 and endpoint {properties['documentEndpoint']}. "
            "Test/save it, set connectionId in the config, then run --step mirror."
        )
        return
    # The mirror step only consumes prepared infrastructure; it never repairs networking.
    if not configured or not gateway or provider["registrationState"] != "Registered":
        raise ValueError(
            "Run --step gateway first to prepare trusted access and the gateway"
        )
    if not config.get("connectionId"):
        raise ValueError(
            "Create the OAuth2 connection manually in Fabric and set connectionId first"
        )
    connection = api.request("GET", api.base + "/connections/" + config["connectionId"])
    validate_connection(connection, gateway["id"], properties["documentEndpoint"])
    if any(
        (m.get("displayName") or "").lower() == config["mirrorName"].lower()
        for m in api.items(workspace_url + "/mirroredDatabases")
    ):
        raise ValueError(
            "Mirror already exists; choose a new mirrorName. Nothing was changed."
        )
    if check_only:
        print(
            "CHECK ONLY: gateway, trusted access and OAuth2 connection validated; no changes made."
        )
        return
    # Reference the existing connection ID, without copying OAuth tokens into the mirror definition.
    mirror = api.request(
        "POST",
        workspace_url + "/mirroredDatabases",
        mirror_body(config, connection["id"]),
    )
    url = workspace_url + "/mirroredDatabases/" + mirror["id"]
    print(f"Mirror ID: {mirror['id']} (retained on later failure)")
    start_and_monitor(api, url, mirror)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--step", choices=["gateway", "mirror"], required=True)
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    try:
        config = load_private_config(args.config)
        run_private(config, Api(config["fabricApiBase"]), args.step, args.check_only)
    except (ValueError, RuntimeError, OSError, requests.RequestException) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
