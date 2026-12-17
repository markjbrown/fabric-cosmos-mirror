"""Shared Workspace Identity preflight, RBAC, connection, and mirror workflow."""
from __future__ import annotations

import argparse
import json
import sys
import time
import uuid
from pathlib import Path
from urllib.parse import quote

import requests
from shared import ARM, VERSION, Api, ApiError, validate_config, region, mirror_body, start_and_monitor

ROLE = "FabricMirroringRole"
ACTIONS = {
    "Microsoft.DocumentDB/databaseAccounts/readMetadata",
    "Microsoft.DocumentDB/databaseAccounts/readAnalytics",
}
CONTRIBUTOR = "00000000-0000-0000-0000-000000000002"


def load_config(path: str) -> dict:
    return validate_config(json.loads(Path(path).read_text(encoding="utf-8-sig")))


def validate_identity_source(account: dict, workspace: dict, config: dict) -> str:
    props = account["properties"]
    if account.get("kind") != "GlobalDocumentDB" or any(
        config["name"]
        in {"EnableCassandra", "EnableGremlin", "EnableTable", "EnableMongo"}
        for config in props.get("capabilities", [])
    ):
        raise ValueError("Only Azure Cosmos DB for NoSQL is supported")
    if props.get("enableMultipleWriteLocations"):
        raise ValueError(
            "Multi-region write accounts do not support this mirroring workflow"
        )
    # Cosmos RBAC needs the workspace identity's object ID, not its application/client ID.
    principal = (workspace.get("workspaceIdentity") or {}).get("servicePrincipalId")
    if not principal:
        raise ValueError(
            "Workspace has no identity. Ask a Fabric workspace admin to create one."
        )
    if (
        config.get("workspaceIdentityId")
        and config["workspaceIdentityId"].lower() != principal.lower()
    ):
        raise ValueError(
            "workspaceIdentityId does not match the workspace servicePrincipalId (not App ID)"
        )
    hub = account.get("location")
    capacity = workspace.get("capacityRegion")
    if not workspace.get("capacityId") or not capacity or not hub:
        raise ValueError(
            "Could not determine the account hub region and assigned Fabric capacity region"
        )
    print(f"Cosmos hub: {hub}; Fabric capacity: {capacity}")
    backup = props.get("backupPolicy", {})
    if backup.get("type") not in ("Periodic", "Continuous"):
        raise ValueError("Cannot determine the account backup policy")
    if (backup.get("migrationState") or {}).get("status") == "Failed":
        raise ValueError(
            "Continuous backup migration failed; resolve it before running this sample"
        )
    return principal


def validate_source(account: dict, workspace: dict, config: dict) -> str:
    principal = validate_identity_source(account, workspace, config)
    props = account["properties"]
    hub, capacity = account["location"], workspace["capacityRegion"]
    restricted = (
        props.get("publicNetworkAccess") not in (None, "Enabled")
        or props.get("isVirtualNetworkFilterEnabled")
        or bool(props.get("ipRules"))
    )
    if restricted:
        if region(hub) != region(capacity):
            raise ValueError(
                "Private networking requires the Cosmos account hub and Fabric capacity in the same region"
            )
        raise ValueError(
            "Private-network region check passed, but WorkspaceIdentity was rejected by the "
            "VNet data gateway (DMTS_InvalidCredentialTypeError). Use the separate "
            "private-network/OAuth2 sample. Networking was not changed. See docs/private-network.md."
        )
    return principal


def connection_matches(connection: dict, config: dict, endpoint: str) -> bool:
    # Fabric serializes the connector's host inside its JSON-valued path field.
    details = connection.get("connectionDetails", {})
    try:
        host = json.loads(details.get("path", "{}")).get("host", "")
    except json.JSONDecodeError:
        host = details.get("path", "")
    return (
        details.get("type") == "CosmosDB"
        and host.rstrip("/").lower() == endpoint.rstrip("/").lower()
        and connection.get("connectivityType") == "ShareableCloud"
        and connection.get("credentialDetails", {}).get("credentialType")
        == "WorkspaceIdentity"
    )


def ensure_continuous_backup(api: Api, account_url: str, account: dict):
    # Preserve existing continuous retention and wait for an already-started migration.
    backup = account["properties"]["backupPolicy"]
    if (
        backup["type"] != "Continuous"
        and (backup.get("migrationState") or {}).get("status") != "InProgress"
    ):
        print(
            "Enabling Continuous7Days backup. This migration cannot be reversed to periodic backup."
        )
        api.request(
            "PATCH",
            account_url,
            {
                "properties": {
                    "backupPolicy": {
                        "type": "Continuous",
                        "continuousModeProperties": {"tier": "Continuous7Days"},
                    }
                }
            },
        )
    for _ in range(180):
        account = api.request("GET", account_url)
        properties = account["properties"]
        migration = (
            properties.get("backupPolicy", {}).get("migrationState") or {}
        ).get("status")
        if (
            properties.get("provisioningState") in ("Failed", "Canceled")
            or migration == "Failed"
        ):
            raise RuntimeError("Account/backup migration failed")
        if (
            properties["backupPolicy"]["type"] == "Continuous"
            and migration != "InProgress"
            and properties.get("provisioningState") == "Succeeded"
        ):
            break
        time.sleep(10)
    else:
        raise TimeoutError(
            "Continuous backup not ready after 30 minutes; no mirror created"
        )


def run(config: dict, api: Api, check_only=False, network=None):
    scope = (
        f"/subscriptions/{config['subscriptionId']}/resourceGroups/"
        f"{quote(config['resourceGroup'], safe='')}/providers/Microsoft.DocumentDB/"
        f"databaseAccounts/{config['accountName']}"
    )
    account_url = f"{ARM}{scope}?api-version={VERSION}"
    arm = lambda suffix: f"{ARM}{scope}/{suffix}?api-version={VERSION}"
    workspace_url = f"{api.base}/workspaces/{config['workspaceId']}"
    # Complete read-only preflight before making irreversible backup or persistent RBAC changes.
    account = api.request("GET", account_url)
    workspace = api.request("GET", workspace_url)
    if network is None:
        principal = validate_source(account, workspace, config)
    else:
        principal = validate_identity_source(account, workspace, config)
        network.preflight(config, api, account, workspace, scope)
    print(f"Workspace identity service principal: {principal}")
    api.request("GET", arm("sqlDatabases/" + quote(config["database"], safe="")))
    available = {
        container["name"]
        for container in api.items(
            arm("sqlDatabases/" + quote(config["database"], safe="") + "/containers")
        )
    }
    missing = set(config["containers"]) - available
    if missing:
        raise ValueError(f"Containers do not exist: {sorted(missing)}")
    mirrors = api.items(workspace_url + "/mirroredDatabases")
    if any((m.get("displayName") or "").lower() == config["mirrorName"].lower() for m in mirrors):
        raise ValueError(
            "A mirror with this name already exists; choose a new mirrorName. Nothing was changed."
        )
    endpoint = account["properties"]["documentEndpoint"]
    # A name match alone is unsafe: reuse only a cloud Workspace Identity connection to this account.
    connections = [
        connection
        for connection in api.items(api.base + "/connections")
        if (connection.get("displayName") or "").lower()
        == config["connectionName"].lower()
    ]
    if len(connections) > 1 or (
        connections and not connection_matches(connections[0], config, endpoint)
    ):
        raise ValueError(
            "connectionName is ambiguous or belongs to a different source/authentication type"
        )
    # Never overwrite a same-named role whose permissions or assignment scope differ.
    definitions = api.items(arm("sqlRoleDefinitions"))
    role_name = config.get("mirroringRoleName", ROLE)
    if not isinstance(role_name, str) or not role_name.strip():
        raise ValueError("mirroringRoleName must be a nonempty string")
    roles = [r for r in definitions if r["properties"]["roleName"] == role_name]
    if len(roles) > 1:
        raise ValueError("Multiple FabricMirroringRole definitions found")
    if roles:
        role = roles[0]["properties"]
        if not ACTIONS.issubset(
            {
                action
                for permission in role["permissions"]
                for action in permission["dataActions"]
            }
        ) or any(
            permission.get("notDataActions") for permission in role["permissions"]
        ):
            raise ValueError(
                "Existing FabricMirroringRole is missing required actions or has exclusions"
            )
        if not any(s.lower() in ("/", scope.lower()) for s in role["assignableScopes"]):
            raise ValueError(
                "Existing FabricMirroringRole cannot be assigned at account scope"
            )
    assignments = api.items(arm("sqlRoleAssignments"))
    print(
        f"Continuous backup: {account['properties'].get('backupPolicy', {}).get('type', 'unknown')}; "
        f"mirroring role: {'present' if roles else 'missing'}"
    )
    # This boundary keeps check-only free of PATCH, PUT and POST requests.
    if check_only:
        print(
            "CHECK ONLY: no changes made. Run without --check-only to configure PITR/RBAC and create the mirror."
        )
        return
    ensure_continuous_backup(api, account_url, account)

    if roles:
        role_id = roles[0]["id"]
    else:
        role_id = api.request(
            "PUT",
            arm("sqlRoleDefinitions/" + str(uuid.uuid4())),
            {
                "properties": {
                    "roleName": role_name,
                    "type": "CustomRole",
                    "assignableScopes": [scope],
                    "permissions": [{"dataActions": sorted(ACTIONS)}],
                }
            },
        )["id"]
    # Grant the workspace identity, not the CLI user, the tested account-level data roles.
    for role_definition_id in (role_id, f"{scope}/sqlRoleDefinitions/{CONTRIBUTOR}"):
        if not any(
            a["properties"]["principalId"].lower() == principal.lower()
            and a["properties"]["roleDefinitionId"].lower()
            == role_definition_id.lower()
            and a["properties"]["scope"].lower() == scope.lower()
            for a in assignments
        ):
            api.request(
                "PUT",
                arm("sqlRoleAssignments/" + str(uuid.uuid4())),
                {
                    "properties": {
                        "principalId": principal,
                        "roleDefinitionId": role_definition_id,
                        "scope": scope,
                    }
                },
            )
    print(
        "Workspace identity RBAC configured. New assignments can take several minutes to propagate."
    )
    succeeded = False
    try:
        if network is not None:
            network.apply()
        create_and_start(config, api, workspace_url, endpoint, connections, network)
        succeeded = True
    finally:
        if network is not None:
            network.finish(succeeded)


def create_and_start(config, api, workspace_url, endpoint, connections, network=None):
    connection = (
        connections[0]
        if connections
        else api.request(
            "POST",
            api.base + "/connections",
            {
                "connectivityType": "ShareableCloud",
                "displayName": config["connectionName"],
                "connectionDetails": {
                    "type": "CosmosDB",
                    "creationMethod": "CosmosDB.Contents",
                    "parameters": [
                        {"dataType": "Text", "name": "host", "value": endpoint}
                    ],
                },
                "privacyLevel": "Organizational",
                "credentialDetails": {
                    "singleSignOnType": "None",
                    "connectionEncryption": "NotEncrypted",
                    "skipTestConnection": False,
                    "credentials": {"credentialType": "WorkspaceIdentity"},
                },
                "allowUsageInUserControlledCode": True,
            },
        )
    )
    print(f"Connection ID: {connection['id']} (retained if a later step fails)")
    # Keep created resources on failure and print their IDs so the user can inspect them.
    mirror = api.request(
        "POST",
        workspace_url + "/mirroredDatabases",
        mirror_body(config, connection["id"]),
    )
    mirror_url = workspace_url + "/mirroredDatabases/" + mirror["id"]
    print(f"Mirror ID: {mirror['id']} (retained if startup fails)")
    start_and_monitor(api, mirror_url, mirror, connection)
    if network is not None:
        network.after_start(mirror_url, mirror, connection)


def main(network=None, description="All networks + Workspace Identity"):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--config", required=True)
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    try:
        config = load_config(args.config)
        run(config, Api(config["fabricApiBase"]), args.check_only, network)
    except (
        ValueError,
        RuntimeError,
        requests.RequestException,
        OSError,
        TimeoutError,
    ) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
