"""Network setup shared by the restricted Workspace Identity scenarios."""
import copy
import ipaddress
import json
import os
import time
import uuid
from pathlib import Path
from urllib.parse import quote

from shared import ARM, VERSION, ApiError, region, start_and_monitor

NETWORK_VERSION = "2025-01-01"
NSP_CONFIG_VERSION = "2025-05-01-preview"

def validate_selected(config, account):
    properties = account["properties"]
    if (
        properties.get("publicNetworkAccess") != "Enabled"
        or properties.get("isVirtualNetworkFilterEnabled") is not True
        or not properties.get("virtualNetworkRules")
        or not properties.get("ipRules")
        or properties.get("privateEndpointConnections")
    ):
        raise ValueError("Selected networks requires VNet rules, scoped IP rules, and no private endpoint")
    validate_trusted_workspace(config, account)


def validate_trusted_workspace(config, account):
    properties = account["properties"]
    uuid.UUID(config.get("tenantId", ""))
    trusted = (
        f"/tenants/{config['tenantId']}/subscriptions/00000000-0000-0000-0000-000000000000"
        f"/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{config['workspaceId']}"
    )
    if (
        properties.get("networkAclBypass") != "AzureServices"
        or trusted.lower() not in {value.lower() for value in properties.get("networkAclBypassResourceIds", [])}
        or not any(c["name"] == "EnableFabricNetworkAclBypass" for c in properties.get("capabilities", []))
    ):
        raise ValueError("Configure Fabric trusted-workspace access on the account first")


def validate_private(config, account, public_access="Disabled"):
    properties = account["properties"]
    if properties.get("publicNetworkAccess") != public_access or not any(
        p.get("properties", {}).get("privateLinkServiceConnectionState", {}).get("status") == "Approved"
        for p in properties.get("privateEndpointConnections", [])
    ):
        raise ValueError(f"This scenario requires public access {public_access} with an approved private endpoint")
    validate_trusted_workspace(config, account)


def optional_resource(api, url):
    try:
        return api.request("GET", url)
    except ApiError as error:
        if error.status != 404:
            raise
        return None


def same_value(left, right):
    if isinstance(left, list) and isinstance(right, list):
        return sorted(json.dumps(v, sort_keys=True) for v in left) == sorted(
            json.dumps(v, sort_keys=True) for v in right
        )
    return left == right


def wait_account(api, url, expected):
    for _ in range(180):
        properties = api.request("GET", url)["properties"]
        if properties["provisioningState"] in ("Failed", "Canceled"):
            raise RuntimeError("Account network update failed")
        if properties["provisioningState"] == "Succeeded" and all(
            same_value(properties.get(key), value) for key, value in expected.items()
        ):
            return
        time.sleep(10)
    raise TimeoutError("Account network settings did not converge; inspect the saved network state")


class Network:
    def preflight(self, config, api, account, workspace, scope):
        self.api, self.config, self.scope = api, config, scope
        self.account_url = f"{ARM}{scope}?api-version={VERSION}"
        self.account = copy.deepcopy(account)
        self.workspace = workspace
        if region(account["location"]) != region(workspace["capacityRegion"]):
            raise ValueError("These network scenarios require matching Cosmos hub and Fabric capacity regions")
        if account["properties"].get("disableLocalAuth") is not True:
            raise ValueError("Disable account-key authentication before using this network scenario")
        path = config.get("networkStateFile")
        if not isinstance(path, str) or not path.endswith(".local.json"):
            raise ValueError("networkStateFile must name an ignored *.local.json recovery file")
        self.path = Path(path)
        if self.path.exists() or not self.path.parent.is_dir():
            raise ValueError("networkStateFile must be a new file in an existing directory")
        self.state = {"accountId": scope, "status": "preflight", "networkBefore": {}}
        self.started = False

    def begin(self):
        with self.path.open("x", encoding="utf-8") as file:
            json.dump(self.state, file, indent=2)
            file.flush()
            os.fsync(file.fileno())
        self.started = True
        print(f"Network recovery state: {self.path.resolve()}")

    def save(self):
        temporary = self.path.with_name(self.path.stem + ".tmp.local.json")
        with temporary.open("x", encoding="utf-8") as file:
            json.dump(self.state, file, indent=2)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, self.path)

    def after_start(self, mirror_url, mirror, connection):
        pass


class PreparedNetwork(Network):
    def apply(self):
        self.begin()
        print("Using prepared account rules and trusted-workspace access; networking is unchanged")

    def finish(self, succeeded):
        if self.started:
            self.state["status"] = "completed-network-unchanged" if succeeded else "failed-network-unchanged"
            self.save()


class SelectedNetwork(PreparedNetwork):
    def preflight(self, config, api, account, workspace, scope):
        super().preflight(config, api, account, workspace, scope)
        validate_selected(config, account)
        if api.items(f"{ARM}{scope}/networkSecurityPerimeterConfigurations?api-version={NSP_CONFIG_VERSION}"):
            raise ValueError("Use the dedicated Selected networks NSP entry point for an associated account")
        self.state["scenario"] = "selected-networks"


class SecuredNetwork(PreparedNetwork):
    def preflight(self, config, api, account, workspace, scope):
        super().preflight(config, api, account, workspace, scope)
        validate_private(config, account, "SecuredByPerimeter")
        if api.items(f"{ARM}{scope}/networkSecurityPerimeterConfigurations?api-version={NSP_CONFIG_VERSION}"):
            raise ValueError("This SecuredByPerimeter scenario requires no NSP association")
        self.state["scenario"] = "secured-no-association"


class NspNetwork(Network):
    def __init__(self, mode, selected=False, private_endpoint=False, fabric_access=None):
        if mode not in ("Learning", "Enforced"):
            raise ValueError("NSP mode must be Learning (Transition) or Enforced")
        if sum((selected, private_endpoint, fabric_access is not None)) > 1:
            raise ValueError("Select exactly one prepared account network configuration")
        if fabric_access not in (None, "Disabled", "SecuredByPerimeter"):
            raise ValueError("Invalid prepared Fabric NSP account mode")
        self.mode = mode
        self.selected = selected
        self.private_endpoint = private_endpoint
        self.fabric_access = fabric_access
        self.tags = []
        self.created_association = False

    def preflight(self, config, api, account, workspace, scope):
        super().preflight(config, api, account, workspace, scope)
        properties = account["properties"]
        if self.selected:
            validate_selected(config, account)
        elif self.fabric_access:
            validate_private(config, account, self.fabric_access)
            available = {
                tag.lower(): tag
                for item in api.items(
                    f"{ARM}/subscriptions/{config['subscriptionId']}/providers/Microsoft.Network"
                    f"/locations/{region(account['location'])}/nspServiceTags?api-version={NETWORK_VERSION}"
                )
                for tag in item["serviceTags"]
            }
            requested = [f"DataFactory.{region(account['location'])}", "PowerQueryOnline", f"PowerBI.{region(account['location'])}"]
            for tag in requested:
                if tag.lower() not in available:
                    raise ValueError(f"Required NSP service tag is unavailable: {tag}")
            self.tags = [available[tag.lower()] for tag in requested]
        elif self.private_endpoint:
            validate_private(config, account)
        elif (
            properties.get("publicNetworkAccess", "Enabled") != "Enabled"
            or properties.get("isVirtualNetworkFilterEnabled")
            or properties.get("ipRules")
        ):
            raise ValueError("This NSP scenario requires Public access: All networks")
        for key in ("nspResourceGroup", "nspName", "nspProfileName"):
            if not isinstance(config.get(key), str) or not config[key].strip():
                raise ValueError(f"{key} must be a nonempty string")
        group = f"/subscriptions/{config['subscriptionId']}/resourceGroups/{quote(config['nspResourceGroup'], safe='')}"
        api.request("GET", f"{ARM}{group}?api-version=2021-04-01")
        self.nsp_id = f"{group}/providers/Microsoft.Network/networkSecurityPerimeters/{quote(config['nspName'], safe='')}"
        self.profile_id = self.nsp_id + "/profiles/" + quote(config["nspProfileName"], safe="")
        self.nsp_url = f"{ARM}{self.nsp_id}?api-version={NETWORK_VERSION}"
        self.profile_url = f"{ARM}{self.profile_id}?api-version={NETWORK_VERSION}"
        self.config_url = f"{ARM}{scope}/networkSecurityPerimeterConfigurations?api-version={NSP_CONFIG_VERSION}"
        self.nsp = optional_resource(api, self.nsp_url)
        if self.nsp and region(self.nsp["location"]) != region(account["location"]):
            raise ValueError("Existing NSP is in a different region")
        self.profile = optional_resource(api, self.profile_url) if self.nsp else None
        self.rules_url = f"{ARM}{self.profile_id}/accessRules?api-version={NETWORK_VERSION}"
        if self.profile and not self.rules_match(api.items(self.rules_url)):
            raise ValueError("Existing NSP profile does not match the scenario policy; existing rules will not be changed")
        configurations = api.items(self.config_url)
        self.reuse = bool(configurations)
        if configurations:
            if len(configurations) != 1 or not self.matches(configurations[0]):
                raise ValueError("Existing NSP association differs from the requested profile/mode; nothing was changed")
            name = configurations[0]["properties"]["resourceAssociation"]["name"]
        else:
            name = str(uuid.uuid4())
        self.association_id = self.nsp_id + "/resourceAssociations/" + quote(name, safe="")
        self.association_url = f"{ARM}{self.association_id}?api-version={NETWORK_VERSION}"
        self.state.update(
            scenario="nsp", accessMode=self.mode, nspId=self.nsp_id,
            profileId=self.profile_id, associationId=self.association_id,
            reusedAssociation=self.reuse,
            serviceTags=self.tags,
        )

    def rules_match(self, rules):
        if not self.tags:
            return not rules
        if len(rules) != len(self.tags):
            return False
        actual = []
        for rule in rules:
            p = rule.get("properties", rule)
            if p.get("direction") != "Inbound" or len(p.get("serviceTags", [])) != 1 or any(
                p.get(key) for key in ("addressPrefixes", "subscriptions", "fullyQualifiedDomainNames",
                                      "networkSecurityPerimeters", "emailAddresses", "phoneNumbers")
            ):
                return False
            actual.extend(tag.lower() for tag in p["serviceTags"])
        return sorted(actual) == sorted(tag.lower() for tag in self.tags)

    def matches(self, configuration):
        properties = configuration["properties"]
        return (
            properties.get("provisioningState") == "Succeeded"
            and properties["networkSecurityPerimeter"]["id"].lower() == self.nsp_id.lower()
            and properties["profile"]["name"].lower() == self.config["nspProfileName"].lower()
            and self.rules_match(properties["profile"].get("accessRules", []))
            and properties["resourceAssociation"]["accessMode"] == self.mode
        )

    def apply(self):
        self.begin()
        if self.fabric_access:
            validate_private(self.config, self.api.request("GET", self.account_url), self.fabric_access)
            current_profile = optional_resource(self.api, self.profile_url)
            if bool(current_profile) != bool(self.profile) or (
                current_profile and not self.rules_match(self.api.items(self.rules_url))
            ):
                raise RuntimeError("NSP profile changed after preflight; nothing was overwritten")
        if self.reuse:
            print(f"Reusing NSP association: {self.association_id}")
            return
        if not self.nsp:
            self.api.request("PUT", self.nsp_url, {"location": self.account["location"], "properties": {}})
            print(f"NSP retained: {self.nsp_id}")
        if not self.profile:
            self.api.request("PUT", self.profile_url, {"properties": {}})
            for index, tag in enumerate(self.tags):
                rule_url = f"{ARM}{self.profile_id}/accessRules/fabric-{index + 1}?api-version={NETWORK_VERSION}"
                if optional_resource(self.api, rule_url):
                    raise RuntimeError("NSP rule appeared concurrently; refusing overwrite")
                self.api.request("PUT", rule_url, {"properties": {"direction": "Inbound", "serviceTags": [tag]}})
            if self.tags and not self.rules_match(self.api.items(self.rules_url)):
                raise RuntimeError("Created Fabric NSP rules could not be verified")
        if self.api.items(self.config_url) or optional_resource(self.api, self.association_url):
            raise RuntimeError("NSP association changed after preflight; refusing to overwrite it")
        self.created_association = True
        self.state["status"] = "creating-association"
        self.save()
        self.api.request("PUT", self.association_url, {"properties": {
            "accessMode": self.mode,
            "privateLinkResource": {"id": self.scope},
            "profile": {"id": self.profile_id},
        }})
        for _ in range(180):
            configurations = self.api.items(self.config_url)
            if len(configurations) == 1 and self.matches(configurations[0]):
                self.state["status"] = "association-ready"
                self.save()
                print(f"NSP association active: {self.association_id} ({self.mode})")
                return
            time.sleep(10)
        raise TimeoutError("Cosmos NSP configuration did not synchronize")

    def finish(self, succeeded):
        if not self.started:
            return
        if not succeeded and self.created_association:
            association = optional_resource(self.api, self.association_url)
            if association:
                properties = association["properties"]
                if (
                    properties["privateLinkResource"]["id"].lower() != self.scope.lower()
                    or properties["profile"]["id"].lower() != self.profile_id.lower()
                    or properties["accessMode"] != self.mode
                ):
                    raise RuntimeError("Created association changed concurrently; manual recovery required")
                self.api.request("DELETE", self.association_url)
            for _ in range(180):
                configurations = self.api.items(self.config_url)
                if not any(
                    c["properties"]["networkSecurityPerimeter"]["id"].lower() == self.nsp_id.lower()
                    and c["properties"]["resourceAssociation"]["name"] == self.association_id.rsplit("/", 1)[1]
                    for c in configurations
                ):
                    break
                time.sleep(10)
            else:
                raise TimeoutError("NSP rollback could not be verified; use the saved recovery state")
            print("Removed only this run's NSP association; other created resources were retained")
        self.state["status"] = "configured" if succeeded else "failed-association-restored"
        self.save()


class FirewallNetwork(Network):
    def __init__(self):
        self.changed = False
        self.restored = False

    def preflight(self, config, api, account, workspace, scope):
        super().preflight(config, api, account, workspace, scope)
        properties = account["properties"]
        if properties.get("publicNetworkAccess") != "Disabled":
            raise ValueError("This scenario requires public access Disabled with an approved private endpoint")
        endpoints = properties.get("privateEndpointConnections") or []
        if not any(
            p.get("properties", {}).get("privateLinkServiceConnectionState", {}).get("status") == "Approved"
            for p in endpoints
        ):
            raise ValueError("An approved Cosmos private endpoint is required")
        uuid.UUID(config.get("tenantId", ""))
        config_url = f"{ARM}{scope}/networkSecurityPerimeterConfigurations?api-version={NSP_CONFIG_VERSION}"
        if api.items(config_url):
            raise ValueError("This temporary-firewall scenario does not support an NSP association")
        self.original = {
            "publicNetworkAccess": "Disabled",
            "ipRules": copy.deepcopy(properties.get("ipRules") or []),
            "isVirtualNetworkFilterEnabled": bool(properties.get("isVirtualNetworkFilterEnabled")),
            "virtualNetworkRules": copy.deepcopy(properties.get("virtualNetworkRules") or []),
        }
        self.state.update(scenario="private-endpoint-firewall", networkBefore=self.original)
        tags_url = f"{ARM}/subscriptions/{config['subscriptionId']}/providers/Microsoft.Network/locations/{region(account['location'])}/serviceTags?api-version=2024-05-01"
        tags = api.request("GET", tags_url)["values"]
        prefixes = set()
        for service in ("DataFactory", "PowerBI", "PowerPlatformInfra", "PowerQueryOnline"):
            matches = [
                tag for tag in tags
                if (
                    tag["name"] == service if service == "PowerQueryOnline"
                    else tag["properties"].get("systemService") == service
                    and region(tag["properties"].get("region", "")) == region(account["location"])
                )
            ]
            addresses = {
                str(network) for tag in matches
                for prefix in tag["properties"]["addressPrefixes"]
                if (network := ipaddress.ip_network(prefix)).version == 4 and network.prefixlen > 0
            }
            if not addresses:
                raise ValueError(f"No scoped IPv4 service-tag prefixes found for {service}")
            prefixes.update(addresses)
        self.temporary = self.original | {
            "publicNetworkAccess": "Enabled",
            "ipRules": [{"ipAddressOrRange": prefix} for prefix in sorted(prefixes)],
        }
        self.trusted = (
            f"/tenants/{config['tenantId']}/subscriptions/00000000-0000-0000-0000-000000000000"
            f"/resourceGroups/Fabric/providers/Microsoft.Fabric/workspaces/{config['workspaceId']}"
        )

    def apply(self):
        self.begin()
        properties = self.api.request("GET", self.account_url)["properties"]
        if not all(same_value(properties.get(k), v) for k, v in self.original.items()):
            raise RuntimeError("Account networking changed after preflight; refusing temporary access")
        capabilities = properties.get("capabilities") or []
        resources = properties.get("networkAclBypassResourceIds") or []
        if not any(c["name"] == "EnableFabricNetworkAclBypass" for c in capabilities):
            capabilities = capabilities + [{"name": "EnableFabricNetworkAclBypass"}]
        if self.trusted.lower() not in {r.lower() for r in resources}:
            resources = resources + [self.trusted]
        trusted = {
            "capabilities": capabilities, "networkAclBypass": "AzureServices",
            "networkAclBypassResourceIds": resources,
        }
        if not all(same_value(properties.get(k), v) for k, v in trusted.items()):
            self.api.request("PATCH", self.account_url, {"properties": trusted})
            wait_account(self.api, self.account_url, trusted)
        self.changed = True
        self.state["status"] = "temporary-firewall"
        self.state["temporaryNetwork"] = self.temporary
        self.save()
        self.api.request("PATCH", self.account_url, {"properties": self.temporary})
        wait_account(self.api, self.account_url, self.temporary)

    def restore(self):
        if not self.changed or self.restored:
            return
        current = self.api.request("GET", self.account_url)["properties"]
        if not all(same_value(current.get(k), v) for k, v in self.original.items()):
            if not all(same_value(current.get(k), v) for k, v in self.temporary.items()):
                raise RuntimeError("Account networking changed concurrently; use the recovery file instead of overwriting it")
            self.api.request("PATCH", self.account_url, {"properties": self.original})
        wait_account(self.api, self.account_url, self.original)
        self.restored = True
        self.state["status"] = "firewall-restored"
        self.save()
        print("Original public access and firewall rules restored; trusted-workspace access retained")

    def after_start(self, mirror_url, mirror, connection):
        self.restore()
        self.api.request("POST", mirror_url + "/stopMirroring")
        for _ in range(120):
            status = self.api.request("POST", mirror_url + "/getMirroringStatus")["status"]
            if status == "Stopped":
                break
            if status == "Failed":
                raise RuntimeError("Mirror failed while stopping after firewall restoration")
            time.sleep(5)
        else:
            raise TimeoutError("Mirror did not stop after firewall restoration")
        start_and_monitor(self.api, mirror_url, mirror, connection)

    def finish(self, succeeded):
        if self.started:
            self.restore()
            self.state["status"] = "completed-firewall-restored" if succeeded else "failed-firewall-restored"
            self.save()
