"""Shared validation, transport, mirror definition, and replication monitoring."""
from __future__ import annotations

import base64
import json
import re
import time
import uuid
from urllib.parse import urlparse

import requests
from azure.identity import AzureCliCredential

ARM = "https://management.azure.com"
VERSION = "2024-11-15"


class ApiError(RuntimeError):
    def __init__(self, response: requests.Response):
        self.status = response.status_code
        self.body = response.text
        super().__init__(
            f"HTTP {self.status}: {self.body} "
            f"(requestId: {response.headers.get('RequestId', 'not returned')})"
        )


def validate_config(config: dict) -> dict:
    # Reject malformed resource names and untrusted API endpoints before requesting tokens.
    for key in (
        "subscriptionId",
        "resourceGroup",
        "accountName",
        "database",
        "workspaceId",
        "mirrorName",
        "connectionName",
    ):
        if not isinstance(config.get(key), str) or not config[key].strip():
            raise ValueError(f"{key} must be a nonempty string")
    for key in ("subscriptionId", "workspaceId", "workspaceIdentityId", "folderId"):
        if config.get(key):
            uuid.UUID(config[key])
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,48}[a-z0-9]", config["accountName"]):
        raise ValueError("Invalid Cosmos DB account name")
    containers = config.setdefault("containers", [])
    if (
        not isinstance(containers, list)
        or any(
            not isinstance(config, str) or not config.strip() for config in containers
        )
        or len(set(containers)) != len(containers)
    ):
        raise ValueError("containers must be an array of unique, nonempty names")
    base = config.setdefault("fabricApiBase", "https://api.fabric.microsoft.com/v1")
    parsed = urlparse(base)
    if (
        parsed.scheme != "https"
        or parsed.path != "/v1"
        or parsed.query
        or parsed.fragment
        or parsed.username
        or parsed.port not in (None, 443)
        or not (
            (parsed.hostname or "").endswith(".fabric.microsoft.com")
            or (parsed.hostname or "").endswith(".analysis.windows.net")
        )
    ):
        raise ValueError(
            "fabricApiBase must be a trusted Fabric HTTPS endpoint ending in /v1"
        )
    return config


class Api:
    def __init__(self, base: str):
        self.base = base
        self.credential = AzureCliCredential(process_timeout=60)
        self.session = requests.Session()

    def request(self, method: str, url: str, body=None):
        host = urlparse(url).netloc
        if urlparse(url).scheme != "https" or host not in {
            urlparse(self.base).netloc,
            "management.azure.com",
        }:
            raise ValueError(f"Refusing to send a token to unexpected host: {host}")
        scope = (
            ARM
            if host == "management.azure.com"
            else "https://api.fabric.microsoft.com"
        )
        # These are the caller's user tokens, not credentials for the Cosmos source connection.
        token = self.credential.get_token(scope + "/.default").token
        # Only idempotent reads are automatically retried.
        for attempt in range(4):
            response = self.session.request(
                method,
                url,
                json=body,
                headers={"Authorization": "Bearer " + token},
                timeout=(15, 120),
                allow_redirects=False,
            )
            if (
                response.status_code not in (429, 502, 503, 504)
                or method != "GET"
                or attempt == 3
            ):
                break
            time.sleep(min(60, max(1, int(response.headers.get("Retry-After", "5")))))
        if not 200 <= response.status_code < 300:
            raise ApiError(response)
        if (
            response.status_code == 202
            and host == "management.azure.com"
            and method == "PATCH"
        ):
            # Account updates are monitored by reading backup/provisioning state below.
            return {}
        if response.status_code == 202:
            is_arm = host == "management.azure.com"
            header = "Azure-AsyncOperation" if is_arm else "Location"
            location = response.headers.get(header)
            if not location:
                raise RuntimeError(f"202 response omitted {header}")
            # ARM polls a status endpoint, then reads the resource; Fabric uses /result.
            result_url = url if is_arm else location.rstrip("/") + "/result"
            for _ in range(120):
                time.sleep(5)
                operation = self.request("GET", location)
                status = operation.get("status")
                if status in ("Failed", "Canceled", "Cancelled"):
                    raise RuntimeError(f"Operation failed: {json.dumps(operation)}")
                if status == "Succeeded":
                    if is_arm and method == "DELETE":
                        return {}
                    return self.request("GET", result_url)
                if not status:
                    raise RuntimeError("Operation response omitted status")
            raise TimeoutError(f"Operation timed out: {location}")
        return response.json() if response.content else {}

    def items(self, url: str) -> list[dict]:
        # Connections, roles and workspace items may span multiple response pages.
        result = []
        while url:
            page = self.request("GET", url)
            result.extend(page["value"])
            url = page.get("continuationUri") or page.get("nextLink")
        return result


def region(value: str) -> str:
    return value.lower().replace(" ", "")


def mirror_body(config: dict, connection_id: str) -> dict:
    properties = {
        "source": {
            "type": "CosmosDb",
            "typeProperties": {
                "connection": connection_id,
                "database": config["database"],
            },
        },
        "target": {
            "type": "MountedRelationalDatabase",
            "typeProperties": {"defaultSchema": "dbo", "format": "Delta"},
        },
    }
    # Omitting mountedTables selects the whole database; otherwise list the requested tables.
    if config["containers"]:
        properties["mountedTables"] = [
            {"source": {"typeProperties": {"schemaName": "dbo", "tableName": name}}}
            for name in config["containers"]
        ]
    # Fabric expects both the source/target definition and item metadata as Base64 JSON parts.
    parts = [
        ("mirroring.json", {"properties": properties}),
        (
            ".platform",
            {
                "$schema": "https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json",
                "metadata": {
                    "type": "MirroredDatabase",
                    "displayName": config["mirrorName"],
                },
                "config": {"version": "2.0", "logicalId": str(uuid.uuid4())},
            },
        ),
    ]
    body = {
        "displayName": config["mirrorName"],
        "definition": {
            "parts": [
                {
                    "path": path,
                    "payload": base64.b64encode(json.dumps(data).encode()).decode(),
                    "payloadType": "InlineBase64",
                }
                for path, data in parts
            ]
        },
    }
    if config.get("folderId"):
        body["folderId"] = config["folderId"]
    return body


def start_and_monitor(api: Api, mirror_url: str, mirror: dict, connection: dict | None = None):
    # Retry only the explicit initializing response, not an ambiguous failed create/start.
    for _ in range(60):
        try:
            api.request("POST", mirror_url + "/startMirroring")
            break
        except ApiError as exc:
            if exc.status != 400 or "Initializing" not in exc.body:
                raise
            time.sleep(5)
    else:
        raise TimeoutError(
            "Mirror still initializing; start it later with the printed ID"
        )
    # Running confirms startup; table metrics separately show whether rows have arrived.
    for _ in range(60):
        state = api.request("POST", mirror_url + "/getMirroringStatus")
        if state["status"] == "Running":
            print(
                json.dumps(
                    {
                        "mirrorId": mirror["id"],
                        **({"connectionId": connection["id"]} if connection else {}),
                        "status": "Running",
                        "tables": api.request(
                            "POST", mirror_url + "/getTablesMirroringStatus"
                        ),
                    },
                    indent=2,
                )
            )
            print(
                "Running is not proof of data arrival; inspect table metrics for replicated rows."
            )
            return
        if state["status"] in ("Failed", "Stopped"):
            raise RuntimeError(f"Mirroring did not start: {state}")
        time.sleep(5)
    raise TimeoutError(
        "Mirroring not Running after five minutes; inspect the printed mirror ID"
    )
